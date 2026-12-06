#!/bin/bash
# Bridgeplay one-click installer.
# Downloads the latest Bridgeplay from GitHub, copies Apple's Game Porting Toolkit
# (D3DMetal), the DXMT and DXVK archives and the default configs, installs Steam from
# Valve's CDN when it is missing, then opens Bridgeplay, whose Setup Assistant does the
# rest: Rosetta, sign-in, the App Management permission, the WineCX engine (downloaded
# from dappermint/winecx-gptk, see NOTICE) and the Steam setup. Assembled into a zip by scripts/package-installer.sh.
set -uo pipefail

# Bridgeplay Installer.app runs this script too, after it has installed the app itself:
# BRIDGEPLAY_INSTALL_APP=0 skips the app, BRIDGEPLAY_NONINTERACTIVE=1 never waits for Enter
# and leaves opening Bridgeplay and the Terminal window to the caller.
install_app=${BRIDGEPLAY_INSTALL_APP:-1}
noninteractive=${BRIDGEPLAY_NONINTERACTIVE:-0}

here="$(cd "$(dirname "$0")" && pwd)"
replace_helper="$here/replace-tree"
applications=/Applications
support="$HOME/Library/Application Support/bridgeplay"
caches="$HOME/Library/Caches/bridgeplay"
# Bridgeplay before 3.0.0 kept its files under "notproton". The app moves them to
# "bridgeplay" itself on first launch (with a backup), so the installer never moves them.
# While only the old folders exist, it writes into them so that move carries the new
# files along; a bridgeplay folder made next to them would get in the migration's way.
legacy_support="$HOME/Library/Application Support/notproton"
legacy_caches="$HOME/Library/Caches/notproton"
migrate_later=0
if [ ! -d "$support" ] && [ -d "$legacy_support" ]; then
    support="$legacy_support"
    migrate_later=1
fi
if [ ! -d "$caches" ] && [ -d "$legacy_caches" ]; then
    caches="$legacy_caches"
    migrate_later=1
fi

# merge_mappings SHIPPED FILE: appends the SHIPPED mappings whose GUID (the text before the first
# comma) FILE lacks, with the comment lines right above them that FILE does not have yet.
# shellcheck disable=SC2329 # called by the lock helper
merge_mappings() {
    local add
    add=$(awk -F, '
        { sub(/\r$/, ""); sub(/^[[:space:]]+/, "") }
        FILENAME == ARGV[1] { if (/^#/) have_c[$0] = 1; else if ($0 != "") have[tolower($1)] = 1; next }
        $0 == "" { n = 0; next }
        /^#/ { c[++n] = $0; next }
        { if (!(tolower($1) in have)) { have[tolower($1)] = 1; for (i = 1; i <= n; i++) if (!(c[i] in have_c)) print c[i]; print }
          n = 0 }
    ' "$2" "$1") || return 1
    [ -z "$add" ] && return 0
    [ -n "$(tail -c1 "$2")" ] && printf '\n' >> "$2"
    printf '%s\n' "$add" >> "$2"
}

say()  { printf '\n\033[1;32m==>\033[0m %s\n' "$*"; }
die()  {
    printf '\n\033[1;31mGagal:\033[0m %s\n' "$*" >&2
    [ "$noninteractive" = 1 ] || read -r -p "Tekan Enter untuk menutup..." _
    exit 1
}

run_locked() (
    local lock="$1"
    shift
    export replace_helper app_requirement steam_requirement steam_url noninteractive here support caches migrate_later applications
    export -f die say merge_mappings stage_tree discard_stage clear_swap check_app_path recover_app publish_app publish_steam install_steam toolkit_inode verify_payload verify_toolkit finish_toolkit_swap place_components install_components
    "$replace_helper" lock "$lock" /bin/bash -u -o pipefail -c '"$@"' bridgeplay-replace "$@"
)

# Stage beside the target. Only a completed publication can put the old tree here.
# shellcheck disable=SC2329 # called by the lock helper
stage_tree() {
    local source="$1" stage="$2"
    mkdir -m 700 "$stage" || return 1
    ditto "$source" "$stage/payload"
}

# shellcheck disable=SC2329 # called by the lock helper
discard_stage() {
    local unsafe
    unsafe=$(find -P "$1" \( ! -uid "$(id -u)" -o \( -type d ! -perm -u=w \) \) -print -quit) || return 1
    [ -z "$unsafe" ] && rm -rf "$1"
}

# shellcheck disable=SC2329 # called by the lock helper
clear_swap() {
    [ ! -L "$1" ] || return 1
    [ -e "$1" ] || return 0
    [ -d "$1" ] || return 1
    if ! discard_stage "$1"; then
        "$replace_helper" restore "$1" "$1-$(uuidgen)"
    fi
}

# shellcheck disable=SC2329 # called by the lock helper
check_app_path() {
    [ ! -L "$1" ] && [ -d "$1" ] &&
        [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null)" = com.bridgeplay.Bridgeplay ]
}

# shellcheck disable=SC2329 # called by the lock helper
recover_app() {
    local target="$1" backup="${1%/*}/.Bridgeplay.app.previous"
    local swap stage native copy
    swap="${1%/*}/.Bridgeplay.app.shell-swap-$(id -u)"
    stage="${1%/*}/.Bridgeplay.app.shell-prepare-$(id -u)"
    [ ! -L "$target" ] && [ ! -L "$swap" ] || return 1
    clear_swap "$stage" || return 1
    # Publish the newest verified copy: a staged update from either installer, then the app
    # this installer moved aside, then the older backup. A copy that fails the check stays.
    native="${1%/*}/.Bridgeplay.app.native-swap-$(id -u)/payload/Bridgeplay.app"
    for copy in "$swap/payload" "$native" "$swap/previous" "$backup"; do
        [ ! -e "$target" ] || break
        if check_app_path "$copy" && codesign --verify --strict --deep -R "$app_requirement" "$copy" 2>/dev/null; then
            ! pgrep -qx BridgeplayApp && "$replace_helper" restore "$copy" "$target" || return 1
        fi
    done
    # Nothing verified: put back the app either installer moved aside, which was live before.
    for copy in "$swap/previous" "${1%/*}/.Bridgeplay.app.native-swap-$(id -u)/replaced"; do
        if [ ! -e "$target" ] && check_app_path "$copy"; then
            ! pgrep -qx BridgeplayApp && "$replace_helper" restore "$copy" "$target" || return 1
        fi
    done
    clear_swap "$swap"
}

# shellcheck disable=SC2329 # called by the lock helper
publish_app() {
    local source="$1" target="$2" stage swap
    recover_app "$target" || return 1
    swap="${target%/*}/.Bridgeplay.app.shell-swap-$(id -u)"
    stage="${target%/*}/.Bridgeplay.app.shell-prepare-$(id -u)"
    if [ -e "$target" ] && ! check_app_path "$target"; then
        die "Identitas Bridgeplay.app lama tidak bisa diperiksa. Pindahkan app itu dari Applications, lalu coba lagi."
    fi
    if ! stage_tree "$source" "$stage" ||
        ! codesign --verify --strict --deep -R "$app_requirement" "$stage/payload" ||
        pgrep -qx BridgeplayApp; then
        clear_swap "$stage"
        return 1
    fi
    "$replace_helper" restore "$stage" "$swap" || return 1
    "$replace_helper" publish "$swap/payload" "$target" || return 1
    discard_stage "$swap" || true
}

# shellcheck disable=SC2329 # called by the lock helper
publish_steam() {
    local source="$1" target="$2" stage
    stage="${target%/*}/.Steam.app.prepare-$(id -u)"
    clear_swap "$stage" || return 1
    if [ -d "$target" ] && [ ! -L "$target" ]; then return 0; fi
    if [ -e "$target" ] || [ -L "$target" ]; then return 1; fi
    stage_tree "$source" "$stage" &&
        codesign --verify --strict -R "$steam_requirement" "$stage/payload" || return 1
    xattr -dr com.apple.quarantine "$stage/payload" 2>/dev/null || true
    "$replace_helper" restore "$stage/payload" "$target" && clear_swap "$stage"
}

# shellcheck disable=SC2329 # called under the components lock
install_steam() (
    steam_mnt=''
    steam_tmp=''
    trap 'if [ -n "$steam_mnt" ]; then hdiutil detach -quiet "$steam_mnt" >/dev/null 2>&1; fi
          if [ -n "$steam_tmp" ]; then rm -rf "$steam_tmp"; fi' EXIT
    say "Steam belum terpasang. Mengunduh installer Steam resmi dari Valve..."
    steam_tmp="$(mktemp -d)" || die "Folder sementara tidak bisa dibuat."
    dmg="$steam_tmp/steam.dmg"
    curl -fL --retry 3 --connect-timeout 20 -o "$dmg" "$steam_url" \
        || die "Steam gagal diunduh. Pastikan Mac tersambung ke internet, lalu jalankan Install.command lagi."
    # A UDIF disk image ends with a 512-byte trailer that starts with "koly".
    [ "$(tail -c 512 "$dmg" | head -c 4)" = "koly" ] \
        || die "File yang diunduh bukan installer Steam (bukan DMG). Coba lagi nanti."
    say "Memasang Steam..."
    steam_mnt="$steam_tmp/mnt"
    mkdir "$steam_mnt" || die "Folder sementara tidak bisa dibuat."
    hdiutil attach -nobrowse -readonly -noautoopen -quiet -mountpoint "$steam_mnt" "$dmg" </dev/null \
        || { steam_mnt=""; die "Installer Steam tidak bisa dibuka."; }
    "$replace_helper" lock "$applications/.Steam.app.install.lock" /bin/bash -u -o pipefail \
        -c 'publish_steam "$@"' steam-replace "$steam_mnt/Steam.app" "$applications/Steam.app" \
        || die "Steam gagal disalin atau tanda tangan Valve tidak valid."
)

# shellcheck disable=SC2329 # called by the lock helper
toolkit_inode() {
    [ ! -L "$1" ] && [ -d "$1" ] && stat -f '%i' "$1"
}

# shellcheck disable=SC2329 # called by the lock helper
verify_payload() {
    local dll
    # Match WinecxD3DMetal.isPayloadRoot, the check Bridgeplay's own toolkit import makes.
    [ -e "$1/external/libd3dshared.dylib" ] && [ -d "$1/external/D3DMetal.framework" ] || return 1
    # Match WinecxD3DMetal.isBuiltin, including the NUL at the end of the marker.
    for dll in "$1/wine/x86_64-windows/"{d3d10,d3d11,d3d12,dxgi}.dll; do
        [ -f "$dll" ] && printf 'Wine builtin DLL\0' | cmp -s - <(dd if="$dll" bs=1 skip=64 count=17 2>/dev/null) || return 1
    done
}

# shellcheck disable=SC2329 # called by the lock helper
verify_toolkit() {
    local framework="$1/external/D3DMetal.framework/D3DMetal" shared="$1/external/libd3dshared.dylib"
    [ -s "$1/License.rtf" ] || return 1
    [ -f "$framework" ] && [ -s "$framework" ] && [ -f "$shared" ] && [ -s "$shared" ] || return 1
    verify_payload "$1"
}

# shellcheck disable=SC2329 # called by the lock helper
finish_toolkit_swap() {
    local swap="$1" target="$2" expected live
    [ ! -L "$swap" ] && [ -d "$swap" ] && [ ! -L "$swap/incoming-inode" ] || return 1
    expected=$(cat "$swap/incoming-inode") || return 1
    [ -n "$expected" ] || return 1
    if [ -e "$target" ] || [ -L "$target" ]; then
        live=$(toolkit_inode "$target") || return 1
        if [ "$live" = "$expected" ]; then return 0; fi
        # The swap finished and Bridgeplay later imported another toolkit.
        if [ "$(toolkit_inode "$swap/payload")" != "$expected" ]; then verify_payload "$target"; return; fi
    fi
    [ "$(toolkit_inode "$swap/payload")" = "$expected" ] &&
        verify_toolkit "$swap/payload" &&
        "$replace_helper" publish "$swap/payload" "$target"
}

# shellcheck disable=SC2329 # called by the lock helper
place_components() {
    local stage="$support/.gptk.prepare" pending="$support/.installer/components-pending" swap="$support/.gptk.swap"
    local retired="$support/.gptk.cleanup" steam_stage
    steam_stage="$applications/.Steam.app.prepare-$(id -u)"
    say "Menyalin Game Porting Toolkit, DXMT, DXVK dan config..."
    if [ "$migrate_later" -eq 1 ]; then
        say "Data Bridgeplay lama ditemukan di folder notproton. File baru ditaruh di sana dulu; Bridgeplay memindahkannya ke folder bridgeplay saat pertama dibuka (tutup Steam dan game dulu)."
    fi
    mkdir -p "$support/gamefixes" "$support/gamefixes-default" "$support/.installer" "$caches" \
        || die "Folder Bridgeplay di Library tidak bisa dibuat."
    if { [ -e "$swap" ] || [ -d "$here/gptk" ]; } &&
       { [ -e "$support/gptk" ] || [ -L "$support/gptk" ]; }; then
        toolkit_inode "$support/gptk" >/dev/null || die "Game Porting Toolkit gagal disalin."
    fi
    if [ -L "$pending" ] || ! touch "$pending"; then
        die "Status pemasangan tidak bisa disimpan."
    fi
    # Show the Setup Assistant again even if an earlier Bridgeplay was dismissed. Before any
    # copy, so a stop part way still shows it on the next launch.
    defaults delete com.bridgeplay.Bridgeplay setupAssistantFinished >/dev/null 2>&1 || true
    if [ ! -d "$applications/Steam.app" ]; then
        install_steam || die "Steam gagal dipasang."
    elif [ -e "$steam_stage" ] || [ -L "$steam_stage" ]; then
        "$replace_helper" lock "$applications/.Steam.app.install.lock" /bin/bash -u -o pipefail \
            -c '"$@"' steam-cleanup clear_swap "$steam_stage" || die "Salinan sementara Steam tidak bisa dibersihkan."
    fi
    clear_swap "$retired" || die "Salinan toolkit lama tidak bisa dibersihkan."
    clear_swap "$stage" || die "Salinan toolkit dari pemasangan sebelumnya tidak bisa dibersihkan."
    # Settle an interrupted swap first. A retry from a newer package then places its own toolkit.
    if { [ -e "$swap" ] || [ -L "$swap" ]; } && [ -d "$here/gptk" ]; then
        if ! finish_toolkit_swap "$swap" "$support/gptk" ||
           ! "$replace_helper" restore "$swap" "$retired" || ! clear_swap "$retired"; then
            die "Game Porting Toolkit gagal disalin."
        fi
    fi
    if [ ! -e "$swap" ] && [ ! -L "$swap" ] && [ -d "$here/gptk" ]; then
        if ! stage_tree "$here/gptk" "$stage" ||
           ! verify_toolkit "$stage/payload" ||
           ! toolkit_inode "$stage/payload" > "$stage/incoming-inode" ||
           ! "$replace_helper" restore "$stage" "$swap"; then
            die "Game Porting Toolkit gagal disalin."
        fi
    fi
    if [ -e "$swap" ] || [ -L "$swap" ]; then
        finish_toolkit_swap "$swap" "$support/gptk" || die "Game Porting Toolkit gagal disalin."
    fi
    # Bridgeplay reuses any cached file whose hash matches its pin, so DXMT and DXVK are not
    # downloaded again. The WineCX runtime is not in the zip; the app downloads it.
    ditto "$here/cache" "$caches" || die "File engine gagal disalin."

    # Per-game confs and seeds are Bridgeplay's shipped defaults (gamefixes/ in the repository). They go
    # to gamefixes-default/, which the app owns and refreshes on every update, so a newer
    # default is never hidden behind an old copy. The user's gamefixes/ holds only overrides.
    for conf in "$here/config/gamefixes-default/"*.conf "$here/config/gamefixes-default/"*.seed; do
        [ -f "$conf" ] || continue
        cp -f "$conf" "$support/gamefixes-default/" || die "Config game gagal disalin."
    done
    # Installers up to 3.0.1 copied their own per-game confs into the user's gamefixes/,
    # where they override the shipped defaults. A copy still byte-identical to one of those
    # was never edited, so it goes; an edited one stays.
    for old in 1422450:3ec703897532711d09717384333bce001642c16e9b33875e20f685af8fd09279 \
               3669870:e5aa727e1f42de9db3a0975a1837974334dd3691fab13138b299902a68737f02 \
               3764200:fef67384fb54b17d0f9818273f09548b699186e320eeae933b388f3b0aeda02f; do
        f="$support/gamefixes/${old%%:*}.conf"
        [ -f "$f" ] || continue
        [ "$(shasum -a 256 "$f" | cut -d' ' -f1)" = "${old#*:}" ] || continue
        rm -f "$f" || die "Config game lama tidak bisa dihapus: $f"
    done

    # Bridgeplay's defaults for every game are gamefixes-default/default.conf, copied above with
    # the per-game confs. The user's gamefixes/default.conf holds only their own changes and is
    # never written here. On its next start the app trims a copy earlier installers wrote there,
    # using .installer/default.conf, the record of that copy, which therefore stays as it is.

    # The user's own controller mappings: seeded when there are none yet, otherwise only the
    # shipped mappings whose GUID they lack are appended (their own lines stay).
    if [ ! -f "$support/gamecontrollerdb.txt" ]; then
        cp "$here/config/gamecontrollerdb.txt" "$support/" || die "gamecontrollerdb.txt gagal disalin."
    else
        merge_mappings "$here/config/gamecontrollerdb.txt" "$support/gamecontrollerdb.txt" || say "gamecontrollerdb.txt tidak bisa diperbarui, dilewati."
    fi
    if [ -d "$swap" ]; then
        "$replace_helper" restore "$swap" "$retired" || die "Salinan toolkit lama tidak bisa disimpan."
    fi
    rm -f "$pending" || die "Status pemasangan tidak bisa dihapus."
    clear_swap "$retired" || die "Salinan toolkit lama tidak bisa dibersihkan."
}

# shellcheck disable=SC2329 # called by the lock helper
install_components() {
    local source="$1" target="$2" pending="$support/.installer/components-pending"
    # Under the components lock, so no other installer clears the marker before setup is done.
    if [ -L "$pending" ] || ! touch "$pending"; then die "Status pemasangan tidak bisa disimpan."; fi
    if [ -n "$target" ]; then
        "$replace_helper" lock "${target%/*}/.Bridgeplay.app.install.lock" /bin/bash -u -o pipefail \
            -c '"$@"' bridgeplay-replace publish_app "$source" "$target" \
            || die "Bridgeplay gagal disalin ke Applications."
        xattr -dr com.apple.quarantine "$target" 2>/dev/null || true
    fi
    place_components
}

# Valve's official macOS Steam installer, and the Team ID Valve signs Steam.app with.
steam_url="https://cdn.cloudflare.steamstatic.com/client/installer/steam.dmg"
valve_team="MXGJJ98X76"
steam_identifier="com.valvesoftware.steam"
# A grep -q pipe can SIGPIPE codesign under pipefail; let codesign check the trust chain,
# Valve's Team ID and Steam's bundle identifier as one requirement.
steam_requirement="=anchor apple generic and certificate leaf[subject.OU] = \"$valve_team\" and identifier \"$steam_identifier\""
# The installer carries no app, so it never goes stale: it installs the Latest release.
app_url="https://github.com/raymondchins/Bridgeplay/releases/latest/download/Bridgeplay.zip"
# Release builds are signed with the maintainer's Developer ID (Team AF38EA29BA); releases
# before it carry the self-signed "Bridgeplay Release" leaf. An ad-hoc or other-signed zip fails.
app_requirement='=identifier "com.bridgeplay.Bridgeplay" and (anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "AF38EA29BA" or certificate leaf = H"63cd686b8e4c1123ef885e90e1127fefd5bd42b1")'
app_tmp=""
# shellcheck disable=SC2329 # runs from the EXIT trap
cleanup() {
    if [ -n "$app_tmp" ]; then rm -rf "$app_tmp"; fi
    return 0
}
trap cleanup EXIT

[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = "1" ] || die "Mac ini bukan Apple Silicon (M1/M2/M3/...). Bridgeplay tidak jalan di Mac Intel."
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 26 ] || die "Butuh macOS 26 atau lebih baru (sekarang $(sw_vers -productVersion)). Update macOS dulu."
[ -w /Applications ] || die "Akun ini tidak bisa menulis ke folder Applications. Login dengan akun admin, lalu jalankan Install.command lagi."
if [ "$install_app" = 1 ]; then
    run_locked /Applications/.Bridgeplay.app.install.lock recover_app /Applications/Bridgeplay.app \
        || die "Bridgeplay lama tidak bisa dipulihkan."
fi
# An installer from before the app was left out still carries Bridgeplay.app; use it.
app_src="$here/Bridgeplay.app"
if [ "$install_app" = 1 ] && [ ! -d "$app_src" ]; then
    say "Mengunduh Bridgeplay versi terbaru..."
    app_tmp="$(mktemp -d)"
    curl -fL --retry 3 --connect-timeout 20 -o "$app_tmp/Bridgeplay.zip" "$app_url" \
        || die "Bridgeplay gagal diunduh. Cek koneksi internet, lalu jalankan Install.command lagi."
    ditto -x -k "$app_tmp/Bridgeplay.zip" "$app_tmp" || die "File Bridgeplay yang diunduh rusak. Jalankan Install.command lagi."
    app_src="$app_tmp/Bridgeplay.app"
    [ -d "$app_src" ] || die "File Bridgeplay yang diunduh tidak berisi Bridgeplay.app. Jalankan Install.command lagi."
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_src/Contents/Info.plist" 2>/dev/null)" = "com.bridgeplay.Bridgeplay" ] \
        || die "File yang diunduh bukan Bridgeplay. Jalankan Install.command lagi."
    codesign --verify --strict -R "$app_requirement" "$app_src" 2>/dev/null \
        || die "Tanda tangan Bridgeplay yang diunduh tidak valid. Jalankan Install.command lagi."
fi

if [ "$install_app" = 1 ]; then
    say "Memasang Bridgeplay..."
    # quit is asynchronous: wait until the app has gone before its bundle is removed.
    osascript -e 'tell application id "com.bridgeplay.Bridgeplay" to quit' >/dev/null 2>&1 || true
    waited=0
    while pgrep -qx BridgeplayApp; do
        [ "$waited" -lt 30 ] || die "Bridgeplay masih berjalan. Tutup Bridgeplay dulu, lalu jalankan Install.command lagi."
        sleep 1
        waited=$((waited + 1))
    done
    app_target=/Applications/Bridgeplay.app
else
    app_src='' app_target=''
fi

mkdir -p "$support/.installer" || die "Folder Bridgeplay di Library tidak bisa dibuat."
run_locked "$support/.installer/components.lock" install_components "$app_src" "$app_target" \
    || die "File Bridgeplay gagal disalin."

say "Selesai. Bridgeplay terbuka, ikuti Setup Assistant-nya."
[ "$noninteractive" = 1 ] && exit 0
open /Applications/Bridgeplay.app
sleep 2
osascript -e 'tell application "Terminal" to close (every window whose name contains "Install.command")' >/dev/null 2>&1 &
exit 0
