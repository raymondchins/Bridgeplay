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
    export appcast
    export -f app_running
    export -f die say merge_mappings txn_for replace check_app_path verify_app recover_app publish_app check_update is_beta verify_steam publish_steam install_steam verify_toolkit recover_components place_components install_components
    "$replace_helper" lock "$lock" /bin/bash -u -o pipefail -c '"$@"' bridgeplay-replace "$@"
)

# The transaction folder replace-tree journals a replacement in, shared with the native installer.
# shellcheck disable=SC2329 # called by the lock helper
txn_for() {
    printf '%s/.%s.replace-%s' "${1%/*}" "${1##*/}" "$(id -u)"
}

# replace TARGET SOURCE VERIFY [KEEP]: stages SOURCE beside TARGET, runs VERIFY on the copy, then
# commits it. A stop at any point finishes or rolls back on the next run (replace-tree recover).
# shellcheck disable=SC2329 # called by the lock helper
replace() {
    local target="$1" source="$2" verify="$3" txn outcome
    txn=$(txn_for "$target")
    "$replace_helper" begin "$txn" >/dev/null || return 1
    if ! ditto "$source" "$txn/new" || ! "$verify" "$txn/new"; then
        "$replace_helper" recover "$txn" >/dev/null
        return 1
    fi
    outcome=$("$replace_helper" commit "$txn" "${target##*/}" -) || return 1
    [ "$outcome" = committed ] && return 0
    # Steam is first-install only. A concurrent install wins, just as it does before staging.
    [ "$verify" = verify_steam ] && [ "$outcome" = abandoned ] && [ -d "$target" ] && [ ! -L "$target" ]
}

# shellcheck disable=SC2329 # called by the lock helper
check_app_path() {
    [ ! -L "$1" ] && [ -d "$1" ] &&
        [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null)" = com.bridgeplay.Bridgeplay ]
}

app_running() {
    local pids pid
    pids=$(pgrep -x 'BridgeplayApp|Autoupdate') || { [ "$?" -eq 1 ] && return 1; return 0; }
    for pid in $pids; do
        "$replace_helper" idle "$pid" || return 0
    done
    return 1
}

# shellcheck disable=SC2329 # called by the lock helper
verify_app() {
    check_app_path "$1" && codesign --verify --strict --deep -R "$app_requirement" "$1" && ! app_running
}

# shellcheck disable=SC2329 # called by the lock helper
recover_app() {
    local target="$1" backup="${1%/*}/.Bridgeplay.app.previous"
    [ ! -L "$target" ] || return 1
    if [ -e "$(txn_for "$target")/journal" ] && app_running; then return 1; fi
    "$replace_helper" recover "$(txn_for "$target")" >/dev/null || return 1
    # The native installer keeps the previous release here; it covers a missing app.
    if [ ! -e "$target" ] && verify_app "$backup"; then
        "$replace_helper" restore "$backup" "$target" || return 1
    fi
}

is_beta() {
    /usr/libexec/PlistBuddy -c 'Print :BridgeplayChannel' "$1/Contents/Info.plist" 2>/dev/null |
        grep -Ei '^[[:space:]]*beta[[:space:]]*$' >/dev/null
}

check_update() {
    local source="$1" target="$2" current offered list item
    [ -e "$target" ] || return 0
    if ! check_app_path "$target"; then
        die "Identitas Bridgeplay.app lama tidak bisa diperiksa. Pindahkan app itu dari Applications, lalu coba lagi."
    fi
    # A damaged app can't open, so replace it whatever its version. Any valid signature will do,
    # so a build the user made is kept.
    [ -x "$target/Contents/MacOS/BridgeplayApp" ] && codesign --verify --deep "$target" 2>/dev/null || return 0
    current=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$target/Contents/Info.plist") || return 0
    [[ "$current" =~ ^[0-9]+$ ]] || return 0
    offered=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$source/Contents/Info.plist") || return 1
    [[ "$offered" =~ ^[0-9]+$ ]] && [ "$offered" -ge "$current" ] || return 1
    if [ "$offered" -eq "$current" ]; then
        current=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$target/Contents/Info.plist") || return 1
        offered=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$source/Contents/Info.plist") || return 1
        [ -n "$current" ] && [ "$current" = "$offered" ]
        return
    fi
    is_beta "$target" || return 0
    [ -f "${appcast:-}" ] || return 1
    item="/rss/channel/item[not(*[local-name()='channel'])][1][*[name()='sparkle:version']='$offered']"
    list=$(xmllint --nonet --xpath "string(${item}[count(*[name()='bridgeplay:containsBetas'])=1]/*[name()='bridgeplay:containsBetas'])" "$appcast") || return 1
    awk -v build="$current" -v list="$list" 'BEGIN {
        n = split(list, tokens, ",")
        for (i = 1; i <= n; i++) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", tokens[i])
            if (tokens[i] !~ /^[0-9]+(-[0-9]+)?$/) exit 1
            last = split(tokens[i], bounds, "-")
            low = bounds[1]+0; high = bounds[last]+0
            if (low > high || (i > 1 && low <= previous)) exit 1
            if (low <= build && build <= high) found = 1
            previous = high
        }
        exit !found
    }'
}

# shellcheck disable=SC2329 # called by the lock helper
publish_app() {
    local source="$1" target="$2"
    recover_app "$target" || return 1
    check_update "$source" "$target" || return 1
    replace "$target" "$source" verify_app
}

# shellcheck disable=SC2329 # called by the lock helper
verify_steam() {
    codesign --verify --strict -R "$steam_requirement" "$1" || return 1
    xattr -dr com.apple.quarantine "$1" 2>/dev/null || true
}

# shellcheck disable=SC2329 # called by the lock helper
publish_steam() {
    local source="$1" target="$2"
    "$replace_helper" recover "$(txn_for "$target")" >/dev/null || return 1
    if [ -d "$target" ] && [ ! -L "$target" ]; then return 0; fi
    if [ -e "$target" ] || [ -L "$target" ]; then return 1; fi
    replace "$target" "$source" verify_steam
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
    curl -fL --retry 3 --connect-timeout 20 --speed-limit 1 --speed-time 60 -o "$dmg" "$steam_url" \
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
verify_toolkit() {
    local framework="$1/external/D3DMetal.framework/D3DMetal" shared="$1/external/libd3dshared.dylib" dll
    [ -s "$1/License.rtf" ] || return 1
    [ -f "$framework" ] && [ -s "$framework" ] && [ -f "$shared" ] && [ -s "$shared" ] || return 1
    # Match WinecxD3DMetal.isBuiltin, including the NUL at the end of the marker.
    for dll in "$1/wine/x86_64-windows/"{d3d10,d3d11,d3d12,dxgi}.dll; do
        [ -f "$dll" ] && printf 'Wine builtin DLL\0' | cmp -s - <(dd if="$dll" bs=1 skip=64 count=17 2>/dev/null) || return 1
    done
}

# shellcheck disable=SC2329 # called by the lock helper
recover_components() {
    # An interrupted replacement finishes, or is dropped when something replaced the toolkit since.
    "$replace_helper" recover "$(txn_for "$support/gptk")" >/dev/null \
        || die "Penggantian Game Porting Toolkit yang terputus tidak bisa diselesaikan."
    if [ -e "$(txn_for "$applications/Steam.app")" ]; then
        "$replace_helper" lock "$applications/.Steam.app.install.lock" "$replace_helper" recover \
            "$(txn_for "$applications/Steam.app")" >/dev/null || die "Salinan sementara Steam tidak bisa dibersihkan."
    fi
}

# shellcheck disable=SC2329 # called by the lock helper
place_components() {
    local pending="$support/.installer/components-pending"
    say "Menyalin Game Porting Toolkit, DXMT, DXVK dan config..."
    if [ "$migrate_later" -eq 1 ]; then
        say "Data Bridgeplay lama ditemukan di folder notproton. File baru ditaruh di sana dulu; Bridgeplay memindahkannya ke folder bridgeplay saat pertama dibuka (tutup Steam dan game dulu)."
    fi
    mkdir -p "$support/gamefixes" "$support/gamefixes-default" "$support/.installer" "$caches" \
        || die "Folder Bridgeplay di Library tidak bisa dibuat."
    if [ -L "$pending" ] || ! touch "$pending"; then
        die "Status pemasangan tidak bisa disimpan."
    fi
    # Show the Setup Assistant again even if an earlier Bridgeplay was dismissed. Before any
    # copy, so a stop part way still shows it on the next launch.
    defaults delete com.bridgeplay.Bridgeplay setupAssistantFinished >/dev/null 2>&1 || true
    recover_components || return 1
    if [ ! -d "$applications/Steam.app" ]; then
        install_steam || die "Steam gagal dipasang."
    fi
    if [ -d "$here/gptk" ]; then
        replace "$support/gptk" "$here/gptk" verify_toolkit || die "Game Porting Toolkit gagal disalin."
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
        merge_mappings "$here/config/gamecontrollerdb.txt" "$support/gamecontrollerdb.txt" || die "gamecontrollerdb.txt tidak bisa diperbarui."
    fi
    rm -f "$pending" || die "Status pemasangan tidak bisa dihapus."
}

# shellcheck disable=SC2329 # called by the lock helper
install_components() {
    local source="$1" target="$2" pending="$support/.installer/components-pending"
    # Under the components lock, so no other installer clears the marker before setup is done.
    if [ -L "$pending" ] || ! touch "$pending"; then die "Status pemasangan tidak bisa disimpan."; fi
    # Before the new app appears, so a stop before place_components still shows the Setup Assistant.
    defaults delete com.bridgeplay.Bridgeplay setupAssistantFinished >/dev/null 2>&1 || true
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
if [ -e "$(txn_for "$support/gptk")" ] || [ -e "$(txn_for "$applications/Steam.app")" ]; then
    mkdir -p "$support/.installer" || die "Folder Bridgeplay di Library tidak bisa dibuat."
    run_locked "$support/.installer/components.lock" recover_components || die "Pemulihan komponen gagal."
fi
# An installer from before the app was left out still carries Bridgeplay.app; use it.
app_src="$here/Bridgeplay.app"
if [ "$install_app" = 1 ] && [ ! -d "$app_src" ]; then
    say "Mengunduh Bridgeplay versi terbaru..."
    app_tmp="$(mktemp -d)"
    curl -fL --retry 3 --connect-timeout 20 --speed-limit 1 --speed-time 60 -o "$app_tmp/Bridgeplay.zip" "$app_url" \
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
    app_target=/Applications/Bridgeplay.app
    appcast=""
    if is_beta "$app_target"; then
        if [ -z "$app_tmp" ]; then app_tmp=$(mktemp -d) || exit 1; fi
        appcast="$app_tmp/appcast.xml"
        curl -fL --retry 3 --connect-timeout 20 --max-time 60 -o "$appcast" "${app_url%/*}/appcast.xml" || appcast=""
    fi
    if check_update "$app_src" "$app_target"; then
        say "Memasang Bridgeplay..."
    else
        say "Versi Bridgeplay yang terpasang tetap dipertahankan."
        app_src='' app_target=''
    fi
    # quit is asynchronous: wait until the app has gone before its bundle is removed. A kept app
    # quits so that it opens on its Setup Assistant, but one that stays open is no obstacle.
    osascript -e 'tell application id "com.bridgeplay.Bridgeplay" to quit' >/dev/null 2>&1 || true
    waited=0
    while app_running; do
        if [ "$waited" -ge 30 ]; then
            [ -n "$app_target" ] || break
            die "Bridgeplay masih berjalan. Tutup Bridgeplay dulu, lalu jalankan Install.command lagi."
        fi
        sleep 1
        waited=$((waited + 1))
    done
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
