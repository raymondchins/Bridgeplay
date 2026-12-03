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

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
replace_helper="$here/replace-tree"
scratch_root="${TMPDIR:-/tmp}/bridgeplay-installer-$(id -u)"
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

replace_tree() {
    run_tree_locked "$2" replace_tree_locked "$@"
}

run_tree_locked() (
    local target="$1"
    shift
    export app_tmp app_requirement steam_requirement replace_helper
    export -f recover_tree_locked discard_tree writable_tree app_is_closed replace_tree_locked verify_app verify_app_structure verify_toolkit verify_steam
    "$replace_helper" lock "${target%/*}/.${target##*/}.install.lock" \
        /bin/bash -u -o pipefail -c '"$@"' replace-tree "$@"
)

# shellcheck disable=SC2329 # called by the lock helper
recover_tree_locked() {
    local target="$1" parent name backup candidate stage
    parent=${target%/*}
    name=${target##*/}
    [ ! -L "$target" ] && { [ ! -e "$target" ] || [ -d "$target" ]; } || return 1
    if [ "$name" = Bridgeplay.app ]; then
        backup="$parent/.$name.previous"
        if [ ! -e "$target" ]; then
            candidate=""
            if verify_app "$backup"; then
                candidate="$backup"
            else
                # Older releases used a previous/ folder or a retired backup.
                for stage in "$parent/.$name.install."?????? "$backup-"*; do
                    [ -d "$stage" ] && [ ! -L "$stage" ] || continue
                    local legacy="$stage"
                    if [[ "$stage" == "$parent/.$name.install."* ]]; then
                        [ ! -L "$stage/previous" ] || continue
                        legacy="$stage/previous/$name"
                    fi
                    if verify_app "$legacy"; then candidate="$legacy"; break; fi
                done
            fi
            if [ -n "$candidate" ]; then
                app_is_closed && "$replace_helper" restore "$candidate" "$target" || return 1
            elif [ -e "$backup" ] || [ -L "$backup" ]; then
                return 1
            fi
        fi
        for stage in "$parent"/.BridgeplayStage-*; do
            [[ "${stage##*/}" =~ ^\.BridgeplayStage-[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || continue
            discard_tree "$stage"
        done
    else
        for stage in "$parent/.$name.install."??????; do discard_tree "$stage"; done
    fi
}

# shellcheck disable=SC2329,SC2016 # the find child receives directory paths as arguments
writable_tree() {
    [ -d "$1" ] && [ ! -L "$1" ] &&
        find "$1" -type d -exec /bin/bash -c 'for dir; do [ -O "$dir" ] && [ -w "$dir" ] || exit 1; done' check {} +
}

# shellcheck disable=SC2329 # called under the transaction lock
discard_tree() {
    if writable_tree "$1"; then rm -rf "$1"; fi
}

# shellcheck disable=SC2329 # called immediately before a live rename
app_is_closed() {
    local status
    pgrep -qx BridgeplayApp
    status=$?
    [ "$status" = 1 ]
}

# Only disposable copies enter .BridgeplayStage-*. The signed backup is installed before the live swap.
# shellcheck disable=SC2329 # called by the lock helper
replace_tree_locked() {
    local source="$1" target="$2" verify="$3" parent name work staged changes backup copy
    parent=${target%/*}
    name=${target##*/}
    recover_tree_locked "$target" || return 1
    if [ "$name" = Bridgeplay.app ]; then
        work="$parent/.BridgeplayStage-$(uuidgen)"
        mkdir -m 700 "$work" || return 1
        mkdir "$work/payload" || return 1
        staged="$work/payload/$name"
    else
        work=$(mktemp -d "$parent/.$name.install.XXXXXX") || return 1
        staged="$work/$name"
    fi
    # shellcheck disable=SC2064 # capture the local path before the function returns
    trap "discard_tree $(printf '%q' "$work")" EXIT
    ditto "$source" "$staged" || return 1
    "$verify" "$staged" || return 1
    changes=$(/usr/bin/rsync -rlpnci --delete "$source/" "$staged/") || return 1
    [ -z "$changes" ] || return 1
    if [ "$verify" = verify_steam ]; then
        "$replace_helper" restore "$staged" "$target"
        return $?
    fi
    if [ "$verify" = verify_app ]; then
        if [ -d "$target" ]; then
            verify_app_structure "$target" || return 1
            changes=$(/usr/bin/rsync -rlpnci --delete "$staged/" "$target/") || return 1
            [ -n "$changes" ] || return 0
            backup="$parent/.$name.previous"
            local identity=""
            if [ -d "$backup" ] && [ ! -L "$backup" ]; then
                identity=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$backup/Contents/Info.plist" 2>/dev/null) || identity=""
                [ -z "$identity" ] || [ "$identity" = com.bridgeplay.Bridgeplay ] || return 1
            fi
            # Leave protected backups in place. An untrusted app is never a backup.
            if verify_app "$target"; then
                if [ -z "$identity" ] || writable_tree "$backup"; then
                    copy="$work/backup"
                    "$replace_helper" clone "$target" "$copy" || ditto "$target" "$copy" || return 1
                    verify_app "$copy" || return 1
                    if [ -z "$identity" ] && { [ -e "$backup" ] || [ -L "$backup" ]; }; then
                        "$replace_helper" restore "$backup" "$parent/.BridgeplayUnverified-$(uuidgen)" || return 1
                    fi
                    "$replace_helper" publish "$copy" "$backup" || return 1
                else
                    verify_app "$backup" || return 1
                fi
            fi
        fi
        app_is_closed || return 1
    fi
    "$replace_helper" publish "$staged" "$target"
}

# shellcheck disable=SC2329 # called under the transaction lock
verify_app() {
    [ -d "$1" ] && [ ! -L "$1" ] && verify_app_structure "$1" &&
        /usr/bin/codesign --verify --strict --deep -R "$app_requirement" "$1" 2>/dev/null
}

# shellcheck disable=SC2329 # called by app verification
verify_app_structure() {
    local plist="$1/Contents/Info.plist" executable
    [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null)" = "com.bridgeplay.Bridgeplay" ] || return 1
    executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist" 2>/dev/null) || return 1
    case "$executable" in ''|*/*) return 1 ;; esac
    executable="$1/Contents/MacOS/$executable"
    [ ! -L "$executable" ] && [ -f "$executable" ] && [ -s "$executable" ] && [ -x "$executable" ]
}

# shellcheck disable=SC2329 # called by replace_tree
verify_toolkit() {
    local framework="$1/external/D3DMetal.framework/D3DMetal" shared="$1/external/libd3dshared.dylib" dll
    [ -f "$framework" ] && [ -s "$framework" ] && [ -f "$shared" ] && [ -s "$shared" ] || return 1
    # Match WinecxD3DMetal.isBuiltin, including the NUL at the end of the marker.
    for dll in "$1/wine/x86_64-windows/"{d3d10,d3d11,d3d12,dxgi}.dll; do
        [ -f "$dll" ] && printf 'Wine builtin DLL\0' | cmp -s - <(dd if="$dll" bs=1 skip=64 count=17 2>/dev/null) || return 1
    done
}

# shellcheck disable=SC2329 # called by replace_tree
verify_steam() {
    /usr/bin/codesign --verify --strict -R "$steam_requirement" "$1" 2>/dev/null
}

# Valve's official macOS Steam installer, and the Team ID Valve signs Steam.app with.
steam_url="https://cdn.cloudflare.steamstatic.com/client/installer/steam.dmg"
valve_team="MXGJJ98X76"
steam_identifier="com.valvesoftware.steam"
# A grep -q pipe can SIGPIPE codesign under pipefail; let codesign check the trust chain,
# Valve's Team ID and Steam's bundle identifier as one requirement.
steam_requirement="=anchor apple generic and certificate leaf[subject.OU] = \"$valve_team\" and identifier \"$steam_identifier\""
steam_tmp=""
steam_mnt=""
# The installer carries no app, so it never goes stale: it installs the Latest release.
app_url="https://github.com/raymondchins/Bridgeplay/releases/latest/download/Bridgeplay.zip"
# Release builds are signed with the maintainer's Developer ID (Team AF38EA29BA); releases
# before it carry the self-signed "Bridgeplay Release" leaf. An ad-hoc or other-signed zip fails.
app_requirement='=identifier "com.bridgeplay.Bridgeplay" and (anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = "AF38EA29BA" or certificate leaf = H"63cd686b8e4c1123ef885e90e1127fefd5bd42b1")'
app_tmp=""
# shellcheck disable=SC2329 # runs from the EXIT trap
cleanup() {
    if [ -n "$steam_mnt" ]; then hdiutil detach -quiet "$steam_mnt" >/dev/null 2>&1; fi
    if [ -z "$steam_mnt" ] || [ ! -d "$steam_mnt" ] || rmdir "$steam_mnt"; then
        rm -rf "$scratch_root/work"
    fi
    return 0
}

[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = "1" ] || die "Mac ini bukan Apple Silicon (M1/M2/M3/...). Bridgeplay tidak jalan di Mac Intel."
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 26 ] || die "Butuh macOS 26 atau lebih baru (sekarang $(sw_vers -productVersion)). Update macOS dulu."
[ -w /Applications ] || die "Akun ini tidak bisa menulis ke folder Applications. Login dengan akun admin, lalu jalankan Install.command lagi."
# The re-executed shell and its download children inherit the scratch lock.
if [ "$0" != bridgeplay-scratch-locked ]; then
    mkdir -m 700 "$scratch_root" 2>/dev/null || true
    [ -d "$scratch_root" ] && [ ! -L "$scratch_root" ] && [ -O "$scratch_root" ] &&
        [ "$(stat -f %Lp "$scratch_root")" = 700 ] || die "Folder sementara tidak aman."
    # shellcheck disable=SC2016 # the new shell expands its own argument
    exec "$replace_helper" lock "$scratch_root/install.lock" \
        /bin/bash -u -o pipefail -c '. "$1"' bridgeplay-scratch-locked "$here/Install.command"
fi
if [ "$install_app" = 1 ]; then
    if [ ! -e /Applications/Bridgeplay.app ]; then
        run_tree_locked /Applications/Bridgeplay.app recover_tree_locked /Applications/Bridgeplay.app \
            || die "Salinan Bridgeplay sebelumnya gagal dipulihkan."
    else
        for stale in /Applications/.BridgeplayStage-*; do
            [ -d "$stale" ] && [ ! -L "$stale" ] && [ -O "$stale" ] || continue
            # A running app can hold the shared lock. Retry cleanup after it quits.
            run_tree_locked /Applications/Bridgeplay.app recover_tree_locked /Applications/Bridgeplay.app || true
            break
        done
    fi
fi
stale_mount="$scratch_root/work/steam/mnt"
for path in "$scratch_root/work" "$scratch_root/work/steam" "$stale_mount"; do
    [ ! -L "$path" ] || die "Folder sementara tidak aman."
done
if [ -d "$stale_mount" ] && ! rmdir "$stale_mount" 2>/dev/null; then
    hdiutil detach -quiet "$stale_mount" >/dev/null 2>&1 || die "Installer Steam sebelumnya gagal dilepas."
    rmdir "$stale_mount" || die "Folder sementara lama tidak bisa dihapus."
fi
rm -rf "$scratch_root/work" || die "Folder sementara lama tidak bisa dihapus."
trap cleanup EXIT
for stale in /Applications/.Steam.app.install.??????; do
    [ -d "$stale" ] && [ ! -L "$stale" ] && [ -O "$stale" ] || continue
    run_tree_locked /Applications/Steam.app recover_tree_locked /Applications/Steam.app \
        || die "Salinan sementara Steam gagal dihapus."
    break
done
# An installer from before the app was left out still carries Bridgeplay.app; use it.
app_src="$here/Bridgeplay.app"
if [ "$install_app" = 1 ] && [ ! -d "$app_src" ]; then
    say "Mengunduh Bridgeplay versi terbaru..."
    app_tmp="$scratch_root/work/app"
    mkdir -p "$app_tmp" || die "Folder sementara tidak bisa dibuat."
    curl -fL --retry 3 --connect-timeout 20 -o "$app_tmp/Bridgeplay.zip" "$app_url" \
        || die "Bridgeplay gagal diunduh. Cek koneksi internet, lalu jalankan Install.command lagi."
    ditto -x -k "$app_tmp/Bridgeplay.zip" "$app_tmp" || die "File Bridgeplay yang diunduh rusak. Jalankan Install.command lagi."
    app_src="$app_tmp/Bridgeplay.app"
    [ -d "$app_src" ] || die "File Bridgeplay yang diunduh tidak berisi Bridgeplay.app. Jalankan Install.command lagi."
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
    replace_tree "$app_src" /Applications/Bridgeplay.app verify_app || die "Bridgeplay gagal disalin atau diverifikasi."
    xattr -dr com.apple.quarantine /Applications/Bridgeplay.app 2>/dev/null || true
fi

if [ ! -d /Applications/Steam.app ]; then
    say "Steam belum terpasang. Mengunduh installer Steam resmi dari Valve..."
    steam_tmp="$scratch_root/work/steam"
    mkdir -p "$steam_tmp" || die "Folder sementara tidak bisa dibuat."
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
    if ! verify_steam "$steam_mnt/Steam.app"; then
        die "Steam yang diunduh tidak ditandatangani Valve. Instalasi dibatalkan."
    fi
    replace_tree "$steam_mnt/Steam.app" /Applications/Steam.app verify_steam \
        || die "Steam gagal disalin atau diverifikasi di Applications."
    hdiutil detach -quiet "$steam_mnt" >/dev/null 2>&1 || die "Installer Steam gagal dilepas."
    steam_mnt=""
    xattr -dr com.apple.quarantine /Applications/Steam.app 2>/dev/null || true
fi

say "Menyalin Game Porting Toolkit, DXMT, DXVK dan config..."
if [ "$migrate_later" -eq 1 ]; then
    say "Data Bridgeplay lama ditemukan di folder notproton. File baru ditaruh di sana dulu; Bridgeplay memindahkannya ke folder bridgeplay saat pertama dibuka (tutup Steam dan game dulu)."
fi
mkdir -p "$support/gamefixes" "$support/gamefixes-default" "$support/.installer" "$caches" \
    || die "Folder Bridgeplay di Library tidak bisa dibuat."
# A zip made with --no-gptk has no toolkit; the one already on this Mac stays.
if [ -d "$here/gptk" ]; then
    replace_tree "$here/gptk" "$support/gptk" verify_toolkit || die "Game Porting Toolkit gagal disalin atau diverifikasi."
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
# Show the Setup Assistant again even if an earlier Bridgeplay was dismissed.
defaults delete com.bridgeplay.Bridgeplay setupAssistantFinished >/dev/null 2>&1 || true

say "Selesai. Bridgeplay terbuka, ikuti Setup Assistant-nya."
[ "$noninteractive" = 1 ] && exit 0
open /Applications/Bridgeplay.app
sleep 2
osascript -e 'tell application "Terminal" to close (every window whose name contains "Install.command")' >/dev/null 2>&1 &
exit 0
