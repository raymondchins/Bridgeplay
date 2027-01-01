#!/bin/sh
# bridgeplay CrossOver compatibility tool shim
set -e

verb="$1"
shift || true

# hook_launch.c passes the launch options through a shell before this script runs, matching
# Linux Steam. A NAME=value option placed ahead of %command% is an environment variable,
# and anything after %command% is a launch argument passed to the game.
launch_args="$*"

# The environment Steam started this with, for a launch Bridgeplay ARM64 hands to WineCX
# (arm64_fallback), before anything below changes it.
np_entry_env=""
case "$verb" in run|waitforexitandrun) np_entry_env=$(export -p) ;; esac

# Steam launch options and gamefix confs spell the settings BRIDGEPLAY_<X>; everything below
# reads NOTPROTON_<X>, the name upstream NotProton uses. NOTPROTON_<X> stays honored and wins
# when both are set, so launch options written before Bridgeplay 3.0 keep working.
for np_name in $(env | LC_ALL=C sed -n 's/^BRIDGEPLAY_\([A-Z0-9_]*\)=.*/\1/p'); do
  eval "np_new=\${BRIDGEPLAY_$np_name+x} np_old=\${NOTPROTON_$np_name+x}"
  # shellcheck disable=SC2154 # eval assigns np_new and np_old on the line above
  if [ -n "$np_new" ] && [ -z "$np_old" ]; then
    eval "export NOTPROTON_$np_name=\"\$BRIDGEPLAY_$np_name\""
  fi
done

case "$verb" in
  getcompatpath)
    printf '%s\n' "$STEAM_COMPAT_DATA_PATH"
    exit 0
    ;;
esac

np_support="$HOME/Library/Application Support/bridgeplay"
# Before the app moves the support folder over, a game still runs from the old one.
if [ ! -d "$np_support" ] && [ -d "$HOME/Library/Application Support/notproton" ]; then
  np_support="$HOME/Library/Application Support/notproton"
fi
iconmaker="$np_support/iconmaker"

find_client_root() {
  client_root="$1"
  while [ -n "$client_root" ] && [ "$client_root" != "/" ] && [ ! -d "$client_root/appcache" ]; do
    client_root=$(dirname "$client_root")
  done
}

read_app_meta() {
  appinfo_tool="$np_support/appinfo"
  appinfo_vdf="$client_root/appcache/appinfo.vdf"
  meta_name=""
  meta_icon=""
  meta_clienticon=""
  if [ -x "$appinfo_tool" ] && { [ -f "$appinfo_vdf" ] || [ -d "${appinfo_vdf%.vdf}" ]; }; then
    meta=$("$appinfo_tool" "$appinfo_vdf" "$app_id" 2>> "$log") || meta=""
    meta_name=$(printf '%s\n' "$meta" | sed -n 's/^name=//p')
    meta_icon=$(printf '%s\n' "$meta" | sed -n 's/^icon=//p')
    meta_clienticon=$(printf '%s\n' "$meta" | sed -n 's/^clienticon=//p')
    case "$meta_icon" in *[!0-9a-f]*) meta_icon="" ;; esac
    case "$meta_clienticon" in *[!0-9a-f]*) meta_clienticon="" ;; esac
  fi
}

fetch_client_icon() {
  url="https://shared.fastly.steamstatic.com/community_assets/images/apps/$app_id/$meta_clienticon.ico"
  code=$(curl -fsL --connect-timeout 5 --max-time 20 -w '%{http_code}' -o "$ico.new.$$" "$url" 2>>"$log")
  magic=$(od -An -tx1 -N4 "$ico.new.$$" 2>/dev/null | tr -d ' \n')
  if [ "$magic" = "00000100" ]; then
    mv -f "$ico.new.$$" "$ico"
    echo "fetched client icon $meta_clienticon" >> "$log" 2>&1 || true
  else
    rm -f "$ico.new.$$"
    if [ "$code" = "404" ]; then
      : > "$absent"
      echo "no client icon published for $meta_clienticon" >> "$log" 2>&1 || true
    else
      : > "$failed"
      echo "client icon fetch for $meta_clienticon failed (http ${code:-none}), will retry in an hour" >> "$log" 2>&1 || true
    fi
  fi
}

# With icon_fetch_bg=1 (a game launch) the download runs beside the launch, which uses other art
# until a later launch finds the icon cached, so an offline Mac does not wait up to 20 s.
resolve_icon() {
  set +e
  art_dir="$client_root/appcache/librarycache/$app_id"
  art=""
  ico=""
  if [ -n "$meta_clienticon" ]; then
    ico="$icon_root/clienticon-$meta_clienticon.ico"
    absent="$icon_root/clienticon-$meta_clienticon.absent"
    failed="$icon_root/clienticon-$meta_clienticon.failed"
    fetching="$icon_root/clienticon-$meta_clienticon.fetching"
    find "$icon_root" -maxdepth 1 -name 'clienticon-*'   ! -name "clienticon-$meta_clienticon.*" -delete 2>/dev/null || true
    find "$absent" -mtime +14 -delete 2>/dev/null || true
    find "$failed" -mmin +60 -delete 2>/dev/null || true
    find "$fetching" -mmin +2 -delete 2>/dev/null || true
    if [ ! -s "$ico" ] && [ ! -f "$absent" ] && [ ! -f "$failed" ]; then
      if [ "${icon_fetch_bg:-0}" != 1 ]; then
        fetch_client_icon
      elif (set -C; : > "$fetching") 2>/dev/null; then
        (fetch_client_icon; rm -f "$fetching") < /dev/null > /dev/null 2>&1 5>&- 6>&- 7>&- 8>&- 9>&- &
        echo "client icon $meta_clienticon is downloading beside the launch, a later launch uses it" >> "$log" 2>&1 || true
      fi
    fi
    [ -s "$ico" ] && art="$ico"
  fi
  if [ -z "$art" ] && [ -n "$meta_icon" ] && [ -f "$art_dir/$meta_icon.jpg" ]; then
    art="$art_dir/$meta_icon.jpg"
  fi
  if [ -z "$art" ]; then
    art=$(find "$art_dir" -maxdepth 1 -type f -name '*.jpg' 2>/dev/null |   grep -E '/[0-9a-f]{40}\.jpg$' | head -1)
  fi
  # Capsule art (horrible) fallback if no icon at all exists...
  if [ -z "$art" ]; then
    for name in library_600x900.jpg header.jpg; do
      found=$(find "$art_dir" -name "$name" 2>/dev/null | head -1)
      [ -n "$found" ] && { art="$found"; break; }
    done
  fi
  # non-Steam shortcuts have no art, so (as a temporary measure while I think of
  # better ways to solve for this) let's use the icon in the EXE itself instead.
  if [ -z "$art" ] && [ -f "$target" ]; then
    case "$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')" in
      *.exe) art="$target" ;;
    esac
  fi
  icon_source=""
  if [ -n "$art" ]; then
    icon_source="$art $(stat -f %m "$art" 2>/dev/null || echo 0)"
  fi
  icon_cache="$icon_root/game.icns"
  icon_status=1
  if [ -n "$art" ] && [ -s "$icon_cache" ] &&   [ "$(cat "$icon_root/bridgeplay-icon.source" 2>/dev/null)" =   "$icon_source" ]; then
    icon_status=0
    echo "icon reused from $art" >> "$log" 2>&1 || true
  elif [ -n "$art" ] && [ -x "$iconmaker" ]; then
    if "$iconmaker" "$art" "$icon_cache" >> "$log" 2>&1; then
      icon_status=0
      printf '%s\n' "$icon_source" > "$icon_root/bridgeplay-icon.source"
      echo "icon built from $art" >> "$log" 2>&1 || true
    elif [ "$art" = "$ico" ]; then
      # A cached .ico that iconmaker rejects is corrupt and passes the size
      # guard on every launch, so drop it to force a clean fetch next time.
      rm -f "$ico"
      echo "discarded unreadable client icon $meta_clienticon" >> "$log" 2>&1 || true
    fi
  fi
  set -e
  return $icon_status
}

case "$verb" in
  shortcut-icons)
    app_id="$1"
    case "$app_id" in ''|0|*[!0-9]*) exit 1 ;; esac
    case "$2" in /*) ;; *) exit 1 ;; esac
    find_client_root "$2"
    icon_root="$np_support/shortcut-icons/$app_id"
    mkdir -p "$icon_root"
    log="$icon_root/icon.log"
    : > "$log"
    target=""
    read_app_meta
    resolve_icon && "$iconmaker" --shortcuts "$app_id" "$icon_cache" "$2/steam.icns" >> "$log" 2>&1 || true
    [ ! -x "$iconmaker" ] || "$iconmaker" --games-category "$app_id" >> "$log" 2>&1 || true
    exit 0
    ;;
esac

# cxcompatdb resolves its database through CX_HOME and logs an error for
# every module loaded without it :(
export CX_HOME="$HOME/Library/Application Support/CrossOver"
np_flavor=""
np_build=""
CDPATH=''
np_tool_dir=$(cd -- "$(dirname -- "$0")" 2>/dev/null && pwd) || np_tool_dir=""
if [ -n "$np_tool_dir" ] && [ -r "$np_tool_dir/flavor" ]; then
  read -r np_flavor < "$np_tool_dir/flavor" || np_flavor=""
fi
if [ -n "$np_tool_dir" ] && [ -r "$np_tool_dir/build" ]; then
  read -r np_build < "$np_tool_dir/build" || np_build=""
fi
case "$np_build" in *[!A-Za-z0-9.-]*) np_build="" ;; esac
np_display=$(sed -n 's/.*"display_name"[[:space:]]*"\(.*\)".*/\1/p' \
  "$np_tool_dir/compatibilitytool.vdf" 2>/dev/null | head -1) || np_display=""
[ -n "$np_display" ] || np_display="CrossOver build ${np_build:-unknown}"
CX_ROOT="$np_support/runners/crossover-$np_build/CrossOver"
export CX_ROOT
# CrossOver initializes Rosetta's Windows thread-state support even without D3DMetal.
if [ -f "$CX_ROOT/lib64/apple_gptk/external/libd3dshared.dylib" ]; then
  export CX_APPLEGPTK_LIBD3DSHARED_PATH="$CX_ROOT/lib64/apple_gptk/external/libd3dshared.dylib"
fi
# WineCX with a Game Porting Toolkit linked in keeps libd3dshared in its own lib/external.
if [ -z "${CX_APPLEGPTK_LIBD3DSHARED_PATH:-}" ] \
  && [ -f "$CX_ROOT/lib/notproton-backends/d3dmetal.enabled" ] \
  && [ -f "$CX_ROOT/lib/external/libd3dshared.dylib" ]; then
  export CX_APPLEGPTK_LIBD3DSHARED_PATH="$CX_ROOT/lib/external/libd3dshared.dylib"
fi

wine_unix="$CX_ROOT/lib/wine/aarch64-unix"
WINELOADER="$wine_unix/wine.app/Contents/MacOS/wine"
WINESERVER="$CX_ROOT/bin/wineserver-arm64"
# Bridgeplay ARM64 has only arm64 Wine (no x86_64-unix), so its bin/wineserver is the arm64 one.
np_arm64_engine=0
if [ ! -d "$CX_ROOT/lib/wine/x86_64-unix" ] && [ -d "$wine_unix" ]; then
  np_arm64_engine=1
  [ -x "$WINESERVER" ] || WINESERVER="$CX_ROOT/bin/wineserver"
fi
# The 64-bit Windows DLLs a prefix's system32 takes: ARM64X ones on Bridgeplay ARM64.
np_win64=x86_64-windows
[ "$np_arm64_engine" = 0 ] || np_win64=aarch64-windows
if [ "$np_flavor" = rosetta ] || [ ! -x "$WINELOADER" ] || [ ! -x "$WINESERVER" ]; then
  wine_unix="$CX_ROOT/lib/wine/x86_64-unix"
  WINELOADER="$wine_unix/wine"
  WINESERVER="$CX_ROOT/bin/wineserver"
  [ -x "$WINESERVER" ] || WINESERVER="$CX_ROOT/bin/wineserver-x86"
fi
export WINELOADER WINESERVER

# Keeps Wine from inheriting the prefix and template locks (fd 8 and 9). A redirection on a
# shell function makes /bin/sh (bash 3.2) keep a copy of the fd, at 10 or above, open in every
# program the function starts, so boot_client closes the locks on its own programs instead.
without_lock_fds() {
  if [ "$1" = boot_client ]; then "$@"; else "$@" 8>&- 9>&-; fi
}

# If two WINEDLLPATH directories have the same DLL, Wine uses the one listed first.
export WINEDLLPATH="$CX_ROOT/lib/wine/x86_64-windows:$wine_unix${WINEDLLPATH:+:$WINEDLLPATH}"
# Bridgeplay ARM64 without wine-mono or Gecko in share/wine (WineCX and CrossOver ship both)
# would stop wineboot on Wine's install dialog, so those DLLs are off; launch options win.
np_addon_overrides=""
np_launch_overrides=${WINEDLLOVERRIDES:-}
if [ "$np_arm64_engine" = 1 ]; then
  [ -d "$CX_ROOT/share/wine/mono" ] || np_addon_overrides="mscoree="
  [ -d "$CX_ROOT/share/wine/gecko" ] || np_addon_overrides="${np_addon_overrides:+$np_addon_overrides;}mshtml="
fi
[ -z "$np_addon_overrides" ] || export WINEDLLOVERRIDES="$np_addon_overrides${WINEDLLOVERRIDES:+;$WINEDLLOVERRIDES}"
export PATH="$CX_ROOT/bin:$PATH"

# Milliseconds since 1970 in np_ms, for the step times. /bin/date has %N on macOS 27; without
# it perl, then whole seconds.
np_clock=seconds
np_ms=$(/bin/date +%s%N 2>/dev/null) || np_ms=""
case "$np_ms" in
  *[!0-9]*|'') [ ! -x /usr/bin/perl ] || ! /usr/bin/perl -MTime::HiRes -e 1 2>/dev/null || np_clock=perl-hires ;;
  *) [ "${#np_ms}" -lt 19 ] || np_clock=date-ns ;;
esac
np_now_ms() {
  case "$np_clock" in
    date-ns) np_ms=$(/bin/date +%s%N 2>/dev/null) || np_ms=""; np_ms=${np_ms%??????} ;;
    perl-hires) np_ms=$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%d", time * 1000' 2>/dev/null) || np_ms="" ;;
    *) np_ms=$(date +%s 2>/dev/null)000 ;;
  esac
  # Never anything set -e or the arithmetic could stop the launch on.
  case "$np_ms" in ''|*[!0-9]*) np_ms=${np_t0:-0} ;; esac
}
# Milliseconds as seconds with three decimals, in np_sec.
np_seconds() {
  [ "$1" -ge 0 ] || set -- 0
  np_sec=$(($1 % 1000))
  case "$np_sec" in [0-9]) np_sec=00$np_sec ;; [0-9][0-9]) np_sec=0$np_sec ;; esac
  np_sec="$(($1 / 1000)).$np_sec"
}
np_now_ms
np_t0=$np_ms

if [ -n "$STEAM_COMPAT_DATA_PATH" ]; then
  log="$STEAM_COMPAT_DATA_PATH/bridgeplay-run.log"
else
  log=/dev/null
fi
[ "$(stat -f %z "$log" 2>/dev/null || echo 0)" -gt 262144 ] \
  && : > "$log" || true
{
  echo "=== bridgeplay run $(date) ==="
  echo "time: steps are seconds since this run started (clock: $np_clock)"
  echo "verb=$verb"
  echo "args:"; for a in "$@"; do printf '  [%s]\n' "$a"; done
  echo "cwd=$(pwd)"
  echo "STEAM_COMPAT_DATA_PATH=$STEAM_COMPAT_DATA_PATH"
  echo "STEAM_COMPAT_INSTALL_PATH=$STEAM_COMPAT_INSTALL_PATH"
  echo "STEAM_COMPAT_APP_ID=$STEAM_COMPAT_APP_ID"
  echo "-- steam env passed through --"
  # Players attach this log to public issues, so the login name and video token stay out.
  env | grep -iE '^(Steam|SDL_)' | grep -ivE '^(SteamUser|SteamAppUser|STEAMVIDEOTOKEN)=' | sort
} >> "$log" 2>&1 || true

# Wine keeps its server socket in <tmp>/.wine-<uid> and the wineserver refuses to start when
# others can read it ("must not be accessible by other users"). A directory of ours with a
# looser mode goes back to 0700. A link, or a directory someone else owns, is only reported:
# it is never followed or changed.
heal_wine_tmp() {
  wine_tmp="$1/.wine-$(id -u)"
  if [ -L "$wine_tmp" ]; then
    echo "=== warning: $wine_tmp is a symlink, left alone; wineserver may refuse to start ===" >> "$log" 2>&1 || true
    return 0
  fi
  [ -e "$wine_tmp" ] || return 0
  wine_tmp_info=$(stat -f '%u %Lp %HT' "$wine_tmp" 2>/dev/null) || return 0
  wine_tmp_owner=${wine_tmp_info%% *}
  wine_tmp_rest=${wine_tmp_info#* }
  wine_tmp_mode=${wine_tmp_rest%% *}
  wine_tmp_type=${wine_tmp_rest#* }
  if [ "$wine_tmp_type" != Directory ]; then
    echo "=== warning: $wine_tmp is not a directory ($wine_tmp_type), left alone ===" >> "$log" 2>&1 || true
    return 0
  fi
  if [ "$wine_tmp_owner" != "$(id -u)" ]; then
    echo "=== warning: $wine_tmp belongs to uid $wine_tmp_owner, left alone; wineserver may refuse to start ===" >> "$log" 2>&1 || true
    return 0
  fi
  [ "$wine_tmp_mode" != 700 ] || return 0
  # -h: should the directory have been swapped for a link since the checks, the link
  # itself changes, never what it points at.
  if chmod -h 700 "$wine_tmp" 2>> "$log"; then
    echo "=== $wine_tmp was mode $wine_tmp_mode, set to 700 ===" >> "$log" 2>&1 || true
  else
    echo "=== warning: could not set $wine_tmp to mode 700 ===" >> "$log" 2>&1 || true
  fi
}
heal_wine_tmp /tmp

# The step the launch is on, for the abort line, logged with its time.
mark() {
  stage_step=$1
  np_now_ms
  np_seconds $((np_ms - np_t0))
  echo "time: $1 at ${np_sec}s" >> "$log" 2>&1 || true
}

# The Steam client's build and branch at this launch, for play reports, read as the dylib's
# np_steam_build and np_steam_channel read them: the newest .installed package whose manifest
# names a version, and package/beta. Both empty when Steam's package folder is not there.
steam_facts() {
  steam_build="" steam_channel=""
  sf_pkg="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/package"
  [ -d "$sf_pkg" ] || return 0
  # shellcheck disable=SC2012 # ls -t is sh's only order by time; Steam's package names are plain
  steam_build=$(ls -t "$sf_pkg" 2>/dev/null | while IFS= read -r sf_name; do
    case "$sf_name" in (*.installed) ;; (*) continue ;; esac
    [ -f "$sf_pkg/$sf_name" ] || continue
    sf_build=$(sed -n 's/^[[:space:]]*"version"[[:space:]]*"\([0-9]*\)".*/\1/p' \
      "$sf_pkg/${sf_name%.installed}.manifest" 2>/dev/null | head -n 1)
    case "$sf_build" in (''|*[!0-9]*) continue ;; esac
    [ "${#sf_build}" -ge 6 ] && [ "${#sf_build}" -le 12 ] || continue
    printf '%s\n' "$sf_build"
    break
  done)
  steam_channel=stable
  if [ -f "$sf_pkg/beta" ]; then
    sf_beta=$(head -c 256 "$sf_pkg/beta" 2>/dev/null | tr -d ' \t\r\n') || sf_beta=""
    case "$sf_beta" in
      '') ;;
      *[!A-Za-z0-9_.-]*) steam_channel=unknown ;;
      *) if [ "${#sf_beta}" -le 63 ]; then steam_channel=$sf_beta; else steam_channel=unknown; fi ;;
    esac
  fi
}
steam_facts

# How the last game launch ended, for Bridgeplay's Status page: KEY=VALUE lines, written aside
# and renamed over. code is one word from the list in docs/DEVELOPING.md, never a sentence.
# Arguments: code, game exit status (empty when it never ran), seconds it ran, who stopped it
# (steam, game or unknown), seconds to its first window (empty when the launch panel watched
# and saw none, - when nothing watched, which leaves the key out).
write_last_launch() {
  [ "$verb" = waitforexitandrun ] && [ -n "$STEAM_COMPAT_DATA_PATH" ] || return 0
  ll_file="$STEAM_COMPAT_DATA_PATH/bridgeplay-last-launch"
  rm -f "$ll_file.new" 2>/dev/null || true
  ll_window="window=$5
"
  [ "$5" != - ] || ll_window=""
  # The Steam this launch ran under; a report sent days later must not name a newer one.
  ll_steam=""
  [ -z "${steam_build:-}" ] || ll_steam="steam_build=$steam_build
"
  [ -z "${steam_channel:-}" ] || ll_steam="${ll_steam}steam_channel=$steam_channel
"
  if ! { printf 'version=1\ncode=%s\nexit=%s\nseconds=%s\nstopped=%s\nbackend=%s\nengine=%s\n%s%sended=%s\n' \
      "$1" "$2" "$3" "$4" "${backend:-}" "${np_build:-}" "$ll_steam" "$ll_window" "$(date +%s)" > "$ll_file.new" \
    && mv -f "$ll_file.new" "$ll_file"; } 2>/dev/null; then
    rm -f "$ll_file.new" 2>/dev/null || true
    echo "=== could not record the outcome in $ll_file ===" >> "$log" 2>&1 || true
  fi
}

# Only stage_hwgl_shim sets it: a value from the environment must never reach rm.
hwgl_mark=""
# shellcheck disable=SC2329 # the exit traps invoke this
hwgl_shim_release() {
  [ -z "${hwgl_mark:-}" ] || rm -f "$hwgl_mark" 2>/dev/null || true
}

# Discord Rich Presence: register the launch with the per-user discord-presence daemon, then
# run the Windows named-pipe bridge in the game's prefix. BRIDGEPLAY_DISCORD_PRESENCE=0 in the
# launch options or DISCORD_PRESENCE=0 in a conf turns it off. One daemon serves every running
# game, keeps one synthetic activity (the focused game's, else the last focused or most
# recently started) and yields when the selected game speaks RPC.
discord_presence_pid=""
discord_presence_bridge_pid=""
# shellcheck disable=SC2329 # the exit traps and termination trap invoke this
discord_presence_stop() {
  if [ -n "${discord_presence_pid:-}" ]; then
    "$np_support/discord-presence" --support-dir "$np_support" unregister --pid "$discord_presence_pid" >> "$log" 2>&1 || true
    discord_presence_pid=""
  fi
  if [ -n "${discord_presence_bridge_pid:-}" ]; then
    kill "$discord_presence_bridge_pid" 2>/dev/null || true
    discord_presence_bridge_pid=""
  fi
}

discord_ipc_has_socket() {
  for np_sock in "$1"/discord-ipc-*; do
    if [ -S "$np_sock" ]; then return 0; fi
  done
  return 1
}

discord_ipc_socket() {
  np_discord_seen=0
  for np_discord_tmp in "${XDG_RUNTIME_DIR:-}" "${TMPDIR:-}" "${TMP:-}" "${TEMP:-}"; do
    [ -n "$np_discord_tmp" ] || continue
    np_discord_seen=1
    discord_ipc_has_socket "${np_discord_tmp%/}" && return 0
  done
  if [ "$np_discord_seen" = 0 ] && command -v getconf >/dev/null 2>&1; then
    np_discord_tmp=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) || np_discord_tmp=""
    if [ -n "$np_discord_tmp" ] && discord_ipc_has_socket "${np_discord_tmp%/}"; then
      return 0
    fi
  fi
  discord_ipc_has_socket /tmp
}

stage_discord_presence() {
  [ "${verb:-}" = waitforexitandrun ] || return 0
  [ "${np_terminated:-0}" = 0 ] || return 0
  case "${NOTPROTON_DISCORD_PRESENCE:-1}" in
    0|[Oo][Ff][Ff]|[Ff][Aa][Ll][Ss][Ee]|[Nn][Oo])
      echo "discord: off by BRIDGEPLAY_DISCORD_PRESENCE" >> "$log" 2>&1 || true
      return 0 ;;
  esac
  np_discord_helper="$np_support/discord-presence"
  np_discord_bridge="$np_support/discord-bridge.exe"
  if [ ! -x "$np_discord_helper" ]; then
    echo "discord: helper missing, presence off" >> "$log" 2>&1 || true
    return 0
  fi
  if [ ! -f "$np_discord_bridge" ]; then
    echo "discord: bridge missing, presence off" >> "$log" 2>&1 || true
    return 0
  fi
  if ! discord_ipc_socket; then
    echo "discord: no Discord IPC socket, presence off" >> "$log" 2>&1 || true
    return 0
  fi
  ( "$np_discord_helper" --support-dir "$np_support" --daemon < /dev/null >> "$log" 2>&1 5>&- 6>&- 7>&- 8>&- 9>&- & ) || true
  np_discord_registration=$("$np_discord_helper" --support-dir "$np_support" register --pid "$$" --appid "$app_id" --name "${game_name:-}" 2>> "$log") || np_discord_registration=""
  np_discord_port=${np_discord_registration%% *}
  np_discord_token=${np_discord_registration#* }
  case "$np_discord_port" in
    ''|*[!0-9]*)
      echo "discord: register failed, presence off" >> "$log" 2>&1 || true
      return 0 ;;
  esac
  case "$np_discord_token" in
    ''|*[!0-9a-fA-F]*)
      echo "discord: register failed, presence off" >> "$log" 2>&1 || true
      return 0 ;;
  esac
  if [ "${#np_discord_token}" -ne 32 ]; then
    echo "discord: register failed, presence off" >> "$log" 2>&1 || true
    return 0
  fi
  discord_presence_pid="$$"
  echo "=== discord: relay port $np_discord_port ===" >> "$log" 2>&1 || true
  BRIDGEPLAY_DISCORD_TOKEN="$np_discord_token" "$WINELOADER" "$np_discord_bridge" "$np_discord_port" >> "$log" 2>&1 &
  discord_presence_bridge_pid=$!
  return 0
}

# Set before an exit that has its own outcome code.
np_outcome=""
mark startup
# shellcheck disable=SC2329 # the trap below invokes this
report_early_exit() {
  status=$?
  hwgl_shim_release
  discord_presence_stop
  # A signal (Steam's Stop) reaches this with status 0, as does only the anti-cheat
  # prompt's exit, which sets its outcome. One the seed's traps caught carries its status.
  if [ "$status" != 0 ] && [ "${np_signalled:-0}" != 1 ]; then
    echo "=== aborted during $stage_step (exit $status) before launch ===" \
      >> "$log" 2>&1 || true
    write_last_launch "${np_outcome:-aborted}" "" 0 unknown -
  elif [ -z "$np_outcome" ]; then
    echo "=== stopped during $stage_step before launch ===" >> "$log" 2>&1 || true
    write_last_launch aborted "" 0 steam -
  else
    write_last_launch "$np_outcome" "" 0 unknown -
  fi
}
trap report_early_exit EXIT

while :; do
  case "$STEAM_COMPAT_INSTALL_PATH" in
    ?*/) STEAM_COMPAT_INSTALL_PATH="${STEAM_COMPAT_INSTALL_PATH%/}" ;;
    *) break ;;
  esac
done
export STEAM_COMPAT_INSTALL_PATH

app_id="$STEAM_COMPAT_APP_ID"
case "$app_id" in ''|0) app_id="$SteamAppId" ;; esac
case "$app_id" in ''|0) app_id=$(basename "$STEAM_COMPAT_DATA_PATH" 2>/dev/null) ;; esac
case "$app_id" in ''|*[!0-9]*) app_id=0 ;; esac
echo "app_id=$app_id (STEAM_COMPAT_APP_ID=$STEAM_COMPAT_APP_ID)" >> "$log" 2>&1 || true

# SDL has no built-in mapping for some pads (GameSir G7 Pro dongle, 3537:1022), so
# winebus hands games their raw button order. Mappings in gamecontrollerdb.txt reach
# winebus through the environment; its registry "map" loader crashes in this Wine.
# macOS Steam has no virtual gamepad Wine could read, so a pad Steam Input claims (and
# lists in SDL_GAMECONTROLLER_IGNORE_DEVICES) would reach the game as nothing. Games read
# pads directly unless the launch options set BRIDGEPLAY_RAW_CONTROLLERS=0.
if [ "${NOTPROTON_RAW_CONTROLLERS:-1}" = "1" ]; then
  NOTPROTON_RAW_CONTROLLERS=1
  SDL_GAMECONTROLLER_IGNORE_DEVICES=
  export NOTPROTON_RAW_CONTROLLERS SDL_GAMECONTROLLER_IGNORE_DEVICES
fi

# Use the same opt-in as Steam before the Wine SDL driver claims USB interfaces.
SDL_JOYSTICK_IOUSBXINPUT=0
if [ "${BRIDGEPLAY_RELEASE_XINPUT_USB:-${NOTPROTON_RELEASE_XINPUT_USB:-0}}" = 1 ] || [ -e "$np_support/release-xinput-usb" ]; then
  SDL_JOYSTICK_IOUSBXINPUT=1
fi
export SDL_JOYSTICK_IOUSBXINPUT

# SDL hands pads that macOS GameController.framework knows (GameSir G7 Pro over Bluetooth)
# to its MFi driver, which finds nothing outside an app run loop such as winedevice.exe's,
# so the pad never reached Wine. IOKit reads them instead.
SDL_JOYSTICK_MFI=0
export SDL_JOYSTICK_MFI

# The full database, gamecontrollerdb.merged.txt from scripts/update-gamecontrollerdb.sh
# (~90 KB), reaches SDL as a file: SDL_Init reads SDL_GAMECONTROLLERCONFIG_FILE (SDL 2.0.22+),
# then the variable's lines, which outrank the file's. Only the hand-written lines ride in
# the variable, which every Wine process inherits. A runner SDL without the hint gets the
# database in the variable instead. The variable keeps the last line per GUID, newest
# first, up to pad_cap bytes.
np_pad_mappings() {
  pad_db="$np_support/gamecontrollerdb.txt"
  pad_full="$np_support/gamecontrollerdb.merged.txt"
  pad_sdl="$CX_ROOT/lib/libSDL2-2.0.0.dylib"
  pad_cap=32768
  pad_env_src=""
  if [ -f "$pad_full" ] && [ -z "$SDL_GAMECONTROLLERCONFIG_FILE" ]; then
    if [ -f "$pad_sdl" ] && LC_ALL=C grep -q -a SDL_GAMECONTROLLERCONFIG_FILE "$pad_sdl" 2>/dev/null; then
      SDL_GAMECONTROLLERCONFIG_FILE="$pad_full"
      export SDL_GAMECONTROLLERCONFIG_FILE
      echo "controllers: mapping file $pad_full" >> "$log" 2>&1 || true
    else
      pad_env_src="$pad_full"
      echo "controllers: $pad_sdl lacks SDL_GAMECONTROLLERCONFIG_FILE, $pad_full goes in the environment (capped)" >> "$log" 2>&1 || true
    fi
  fi
  [ -f "$pad_db" ] || pad_db=""
  [ -n "$pad_env_src$pad_db" ] || return 0
  # Last line per GUID, newest first until pad_cap bytes, printed in file order
  pad_maps=$(cat ${pad_env_src:+"$pad_env_src"} ${pad_db:+"$pad_db"} | tr -d '\r' \
    | sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' \
    | awk -v cap="$pad_cap" '
      { line[NR] = $0 }
      END {
        for (i = NR; i >= 1; i--) {
          g = tolower(substr(line[i], 1, 32))
          if (g in seen) continue
          seen[g] = 1
          if (size + length(line[i]) + 1 > cap) { dropped++; continue }
          size += length(line[i]) + 1
          keep[i] = 1
        }
        for (i = 1; i <= NR; i++) if (i in keep) print line[i]
        if (dropped) printf "controllers: %d mapping(s) over the %d-byte cap dropped\n", dropped, cap > "/dev/stderr"
      }' 2>> "$log")
  [ -n "$pad_maps" ] || return 0
  if [ -n "$SDL_GAMECONTROLLERCONFIG" ]; then
    SDL_GAMECONTROLLERCONFIG="$SDL_GAMECONTROLLERCONFIG
$pad_maps"
  else
    SDL_GAMECONTROLLERCONFIG="$pad_maps"
  fi
  export SDL_GAMECONTROLLERCONFIG
  echo "controllers: $(printf '%s\n' "$pad_maps" | wc -l | tr -d ' ') mapping(s) in SDL_GAMECONTROLLERCONFIG from ${pad_env_src:+$pad_env_src }${pad_db}" >> "$log" 2>&1 || true
}
np_pad_mappings

# The pads attached at launch, for "controller not detected" reports: vendor:product,
# transport and whether a gamecontrollerdb file maps it (SDL's built-in list may know pads
# these files don't). A USB XInput pad has no HID interface on macOS, and Steam's SDL can
# hold it exclusively (#4934). Read-only, in the background; no names or serials.
np_pad_report() {
  pad_ioreg=${np_ioreg:-/usr/sbin/ioreg}
  pads=$({ "$pad_ioreg" -r -c IOHIDDevice -d 1 -w 0; echo '#usb'; "$pad_ioreg" -r -c IOUSBHostDevice -d 2 -w 0; } 2>/dev/null \
    | awk '
      function flush() {
        u = p["PrimaryUsage"]
        if (!usb && p["PrimaryUsagePage"] == 1 && (u == 4 || u == 5 || u == 8))
          printf "hid %04x:%04x %s\n", p["VendorID"], p["ProductID"], (p["Transport"] == "" ? "?" : p["Transport"])
        if (usb && cls == "IOUSBHostInterface" && p["bInterfaceClass"] == 255 \
            && ((p["bInterfaceSubClass"] == 93 && p["bInterfaceProtocol"] == 1) \
              || (p["bInterfaceSubClass"] == 71 && p["bInterfaceProtocol"] == 208))) {
          v = ("idVendor" in p) ? p["idVendor"] : dv
          d = ("idProduct" in p) ? p["idProduct"] : dp
          printf "xinput %04x:%04x %s\n", v, d, (p["UsbExclusiveOwner"] != "" ? p["UsbExclusiveOwner"] : downer)
        }
        split("", p)
      }
      /^#usb$/ { flush(); usb = 1; cls = ""; next }
      /\+-o / {
        flush(); cls = $0; sub(/.*<class /, "", cls); sub(/,.*/, "", cls)
        if (cls == "IOUSBHostDevice") { dv = ""; dp = ""; downer = "" }
        next
      }
      /^[ |]*"[A-Za-z]+" = / {
        key = $0; sub(/^[ |]*"/, "", key); sub(/".*/, "", key)
        val = $0; sub(/^[^=]*= /, "", val); gsub(/"/, "", val)
        p[key] = val
        if (cls == "IOUSBHostDevice") {
          if (key == "idVendor") dv = val
          else if (key == "idProduct") dp = val
          else if (key == "UsbExclusiveOwner") downer = val
        }
      }
      END { flush() }' | awk '!seen[$1 " " $2]++')
  [ -n "$pads" ] || { echo "controllers: no gamepad attached at launch"; return 0; }
  printf '%s\n' "$pads" | while read -r kind id rest; do
    v=${id%:*}; d=${id#*:}
    le=$(printf '%s' "$v$d" | sed 's/^\(..\)\(..\)\(..\)\(..\)$/\2\10000\4\3/')
    map="none in Bridgeplay's files"
    for f in "$np_support/gamecontrollerdb.txt" "$np_support/gamecontrollerdb.merged.txt"; do
      [ -f "$f" ] && LC_ALL=C cut -c9-20 "$f" | tr 'A-F' 'a-f' | grep -qx "$le" && { map=${f##*/}; break; }
    done
    case "$kind" in
      hid) echo "controllers: pad $id over $rest, mapping: $map" ;;
      xinput) echo "controllers: pad $id is USB XInput, which has no HID interface on macOS${rest:+; held exclusively by $rest}" ;;
    esac
  done
}
if [ "$verb" = waitforexitandrun ]; then
  np_pad_report < /dev/null >> "$log" 2>&1 6>&- 7>&- 8>&- 9>&- &
fi

# Settings for every game, then per-game fixes, the later file winning per key: the shipped
# gamefixes-default/default.conf, the user's gamefixes/default.conf (Game Defaults in the
# app), the shipped gamefixes-default/<appid>.conf, then the user's gamefixes/<appid>.conf.
# KEY=VALUE lines are checked against an allow-list and never sourced, and the launch
# options win over every file.
gamefix_keys=""
gamefix_backend=""
gamefix_dlloverrides=""
gamefix_msync=""
gamefix_nvapi=""
gamefix_dlss_fg=""
gamefix_args=""
gamefix_rockstar_shim=""
gamefix_hwgl_shim=""
gamefix_hwgl_dir=""
gamefix_int2e_shim=""
gamefix_anticheat=""
gamefix_engine=""
gamefix_exe=""
gamefix_exe_from=""

gamefix_log() {
  echo "gamefix: $*" >> "$log" 2>&1 || true
}

# Wine syntax: name[,name...]=[n|b|n,b|b,n|d] entries joined by semicolons.
valid_dll_overrides() {
  rest=$1
  [ -n "$rest" ] || return 1
  while [ -n "$rest" ]; do
    entry=${rest%%;*}
    case "$rest" in *';'*) rest=${rest#*;} ;; *) rest="" ;; esac
    [ -n "$entry" ] || continue
    case "$entry" in *=*) ;; *) return 1 ;; esac
    case "${entry%%=*}" in ''|,*|*,|*,,*|*[!A-Za-z0-9_.,+-]*) return 1 ;; esac
    case "${entry#*=}" in ''|n|b|d|n,b|b,n) ;; *) return 1 ;; esac
  done
}

# Prints why a pair is refused, and nothing when it is allowed.
gamefix_reason() {
  # shellcheck disable=SC2016 # the patterns match these characters literally
  case "$2" in
    *'`'*|*'$('*|*'"'*|*"'"*) echo "a backtick, \$( or a quote in the value"; return 0 ;;
    *[[:cntrl:]]*) echo "a control character in the value"; return 0 ;;
  esac
  if [ "${#2}" -gt 1024 ]; then echo "a value over 1024 characters"; return 0; fi
  case "$1" in
    BACKEND)
      case "$2" in dxmt|dxvk|wined3d|d3dmetal) ;; *) echo "not dxmt, dxvk, wined3d or d3dmetal" ;; esac ;;
    MSYNC|RETINA|NVAPI|DLSS_FG|STDOUT_NULL|VSYNC|GAME_MODE|HIDE_WINE_EXPORTS|FRAMEGEN_UI|FRAMEGEN_FALLBACK|STEAMDECK|ROCKSTAR_SHIM|HWGL_SHIM|FPS_LIMIT_OFF|SUSTAINED|INT2E_SHIM|DISCORD_PRESENCE)
      case "$2" in 0|1) ;; *) echo "not 0 or 1" ;; esac ;;
    FRAMEGEN)
      # 1 is the 2x of the first release.
      case "$2" in 0|1|2|3|adaptive) ;; *) echo "not 0, 1, 2, 3 or adaptive" ;; esac ;;
    FRAMEGEN_QUALITY)
      case "$2" in performance|balanced|quality) ;; *) echo "not performance, balanced or quality" ;; esac ;;
    FRAMEGEN_ENGINE)
      case "$2" in own|metalfx) ;; *) echo "not own or metalfx" ;; esac ;;
    PERF_OVERLAY)
      case "$2" in 0|fps|summary|detailed) ;; *) echo "not 0, fps, summary or detailed" ;; esac ;;
    SCALING_FILTER)
      case "$2" in 0|linear|nearest|integer) ;; *) echo "not 0, linear, nearest or integer" ;; esac ;;
    FPS_LIMIT)
      case "$2" in
        0|display|half|[1-9][0-9]|[1-3][0-9][0-9])
          case "$2" in [1-3][0-9][0-9]) [ "$2" -le 360 ] || echo "not 0, display, half or 10 to 360" ;; esac ;;
        *) echo "not 0, display, half or 10 to 360" ;;
      esac ;;
    DLLOVERRIDES)
      valid_dll_overrides "$2" || echo "not Wine override syntax" ;;
    ARGS)
      # Space-separated arguments, each of A-Za-z0-9_+./:=,@- only, so none can glob or quote.
      case "$2" in *[!A-Za-z0-9_+./:=,@\ -]*) echo "an argument with characters outside A-Za-z0-9_+./:=,@-" ;; esac ;;
    EXE)
      # A path inside the game folder, / between folders; 0 starts what Steam starts.
      case "$2" in
        0) ;;
        /*|*\\*|.|..|./*|../*|*/.|*/..|*/./*|*/../*|*//*|*/) echo "not a path inside the game folder" ;;
        *[!A-Za-z0-9\ _+.,\(\)/-]*) echo "a character outside A-Za-z0-9 _+.,()/-" ;;
        *.[eE][xX][eE]) ;;
        *) echo "not an .exe" ;;
      esac ;;
    EXE_FROM)
      case "$2" in
        */*|*\\*|.*) echo "not a file name" ;;
        *[!A-Za-z0-9\ _+.,\(\)-]*) echo "a character outside A-Za-z0-9 _+.,()-" ;;
        *.[eE][xX][eE]) ;;
        *) echo "not an .exe" ;;
      esac ;;
    MTL_HUD_ENABLED|WINEDEBUG|WINE_LARGE_ADDRESS_AWARE|WINE_CPU_TOPOLOGY|CX_FWD_COMPAT_GL_CTX) ;;
    ROSETTA_ADVERTISE_AVX)
      case "$2" in 0|1) ;; *) echo "not 0 or 1" ;; esac ;;
    HWGL_SHIM_DIR)
      # A folder inside the game's install folder.
      case "$2" in
        ''|/*|*/|*//*|.|..|./*|../*|*/.|*/..|*/./*|*/../*) echo "not a relative folder" ;;
        *[!A-Za-z0-9\ _+.,\(\)/-]*) echo "a character outside A-Za-z0-9 _+.,()/-" ;;
      esac ;;
    MOD_LOADERS)
      case "$2" in 0|1) ;; *) echo "not 0 or 1" ;; esac ;;
    DXMT_?*|DXVK_?*|MVK_?*|VKD3D_?*|D3DM_?*|STAGING_?*) ;;
    ENGINE)
      case "$2" in arm64|rosetta) ;; *) echo "not arm64 or rosetta" ;; esac ;;
    ANTICHEAT)
      case "$2" in eac|battleye|ricochet|vanguard|ace|xigncode3|nprotect|javelin|denuvo|other) ;;
        *) echo "not eac, battleye, ricochet, vanguard, ace, xigncode3, nprotect, javelin, denuvo or other" ;; esac ;;
    *) echo "not on the allow-list" ;;
  esac
}

gamefix_read() {
  [ -f "$1" ] || return 0
  if [ ! -r "$1" ] || [ "$(stat -f %z "$1" 2>/dev/null || echo 0)" -gt 65536 ]; then
    gamefix_log "$2 conf $1 is unreadable or over 64 KiB, ignored"
    return 0
  fi
  gamefix_log "reading the $2 conf $1"
  lineno=0
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    while :; do case "$line" in [[:space:]]*) line=${line#?} ;; *) break ;; esac; done
    while :; do case "$line" in *[[:space:]]) line=${line%?} ;; *) break ;; esac; done
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*}
    case "$line" in
      [A-Z]*=*) case "$key" in *[!A-Z0-9_]*) key="" ;; esac ;;
      *) key="" ;;
    esac
    if [ -z "$key" ]; then
      gamefix_log "$2 conf line $lineno rejected: not KEY=VALUE"
      continue
    fi
    # The keys that set a BRIDGEPLAY_ variable also take its full name: BRIDGEPLAY_RETINA=1 is RETINA=1.
    case "$key" in
      BRIDGEPLAY_STDOUT_NULL|BRIDGEPLAY_VSYNC|BRIDGEPLAY_GAME_MODE|BRIDGEPLAY_HIDE_WINE_EXPORTS|BRIDGEPLAY_NVAPI|BRIDGEPLAY_RETINA|BRIDGEPLAY_FRAMEGEN|BRIDGEPLAY_FRAMEGEN_?*|BRIDGEPLAY_PERF_OVERLAY|BRIDGEPLAY_FPS_LIMIT|BRIDGEPLAY_FPS_LIMIT_OFF|BRIDGEPLAY_SCALING_FILTER|BRIDGEPLAY_SUSTAINED|BRIDGEPLAY_EXE|BRIDGEPLAY_EXE_FROM|BRIDGEPLAY_DISCORD_PRESENCE)
        key=${key#BRIDGEPLAY_} ;;
    esac
    value=${line#*=}
    reason=$(gamefix_reason "$key" "$value")
    if [ -n "$reason" ]; then
      gamefix_log "$2 conf line $lineno rejected $key: $reason"
      continue
    fi
    case " $gamefix_keys " in
      *" $key "*) gamefix_log "$2 conf line $lineno replaces the earlier $key" ;;
      *) gamefix_keys="${gamefix_keys:+$gamefix_keys }$key" ;;
    esac
    # key is [A-Z0-9_] only, so the eval names a variable and copies the value verbatim
    eval "gamefix_value_$key=\$value gamefix_from_$key=\$2"
  done < "$1"
}

gamefix_apply_env() {
  eval "launch_set=\${$1+x}"
  if [ -n "$launch_set" ]; then
    gamefix_log "$1 kept from the launch options, the $3 conf value is not applied"
  else
    export "$1=$2"
    gamefix_log "applied $1=$2 from the $3 conf"
  fi
}

load_gamefixes() {
  case "$app_id" in ''|0) return 0 ;; esac
  gamefix_read "$np_support/gamefixes-default/default.conf" shipped-global
  gamefix_read "$np_support/gamefixes/default.conf" global
  gamefix_read "$np_support/gamefixes-default/$app_id.conf" default
  gamefix_read "$np_support/gamefixes/$app_id.conf" user
  for key in $gamefix_keys; do
    eval "value=\$gamefix_value_$key from=\$gamefix_from_$key"
    # shellcheck disable=SC2154 # eval assigns from on the line above
    case "$key" in
      BACKEND) gamefix_backend=$value; gamefix_log "BACKEND=$value from the $from conf" ;;
      DLLOVERRIDES) gamefix_dlloverrides=$value
        gamefix_log "DLLOVERRIDES=$value from the $from conf, launch options still win per DLL" ;;
      MSYNC) gamefix_msync=$value; gamefix_log "MSYNC=$value from the $from conf" ;;
      NVAPI) gamefix_nvapi=$value; gamefix_log "NVAPI=$value from the $from conf" ;;
      DLSS_FG) gamefix_dlss_fg=$value; gamefix_log "DLSS_FG=$value from the $from conf" ;;
      ROCKSTAR_SHIM) gamefix_rockstar_shim=$value; gamefix_log "ROCKSTAR_SHIM=$value from the $from conf" ;;
      # Read by stage_hwgl_shim, never exported.
      HWGL_SHIM) gamefix_hwgl_shim=$value; gamefix_log "HWGL_SHIM=$value from the $from conf" ;;
      HWGL_SHIM_DIR) gamefix_hwgl_dir=$value; gamefix_log "HWGL_SHIM_DIR=$value from the $from conf" ;;
      INT2E_SHIM) gamefix_int2e_shim=$value; gamefix_log "INT2E_SHIM=$value from the $from conf" ;;
      # Read by fex_graphics_notice, never exported: Steam, not the run script, picks the tool.
      ENGINE) gamefix_engine=$value; gamefix_log "ENGINE=$value from the $from conf" ;;
      # Read by kernel_anticheat_notice, never exported.
      ANTICHEAT) gamefix_anticheat=$value; gamefix_log "ANTICHEAT=$value from the $from conf" ;;
      # Read by launcher_skip, which the launch options can override.
      EXE) gamefix_exe=$value; gamefix_log "EXE=$value from the $from conf" ;;
      EXE_FROM) gamefix_exe_from=$value; gamefix_log "EXE_FROM=$value from the $from conf" ;;
      STDOUT_NULL) gamefix_apply_env NOTPROTON_STDOUT_NULL "$value" "$from" ;;
      VSYNC) gamefix_apply_env NOTPROTON_VSYNC "$value" "$from" ;;
      GAME_MODE) gamefix_apply_env NOTPROTON_GAME_MODE "$value" "$from" ;;
      HIDE_WINE_EXPORTS) gamefix_apply_env NOTPROTON_HIDE_WINE_EXPORTS "$value" "$from" ;;
      ARGS)
        if [ "$verb" = waitforexitandrun ]; then
          gamefix_args=$value
          gamefix_log "ARGS=$value from the $from conf, added after the launch options' arguments"
        else
          gamefix_log "ARGS not applied, $verb is not the game launch"
        fi ;;
      RETINA) gamefix_apply_env NOTPROTON_RETINA "$value" "$from" ;;
      # Steam reads SteamDeck in mixed case, which a conf key cannot spell.
      STEAMDECK) gamefix_apply_env SteamDeck "$value" "$from" ;;
      MOD_LOADERS) gamefix_apply_env NOTPROTON_MOD_LOADERS "$value" "$from" ;;
      DISCORD_PRESENCE) gamefix_apply_env NOTPROTON_DISCORD_PRESENCE "$value" "$from" ;;
      FRAMEGEN|FRAMEGEN_QUALITY|FRAMEGEN_UI|FRAMEGEN_FALLBACK|FRAMEGEN_ENGINE|PERF_OVERLAY|FPS_LIMIT|FPS_LIMIT_OFF|SCALING_FILTER|SUSTAINED)
        gamefix_apply_env "NOTPROTON_$key" "$value" "$from" ;;
      *) gamefix_apply_env "$key" "$value" "$from" ;;
    esac
  done
  # Report an NVIDIA GPU in Steam Properties writes BRIDGEPLAY_NVAPI, which wins over every conf.
  case "${NOTPROTON_NVAPI-}" in
    '') ;;
    0|1) gamefix_nvapi=$NOTPROTON_NVAPI; gamefix_log "NVAPI=$NOTPROTON_NVAPI from the launch options" ;;
    *) gamefix_log "BRIDGEPLAY_NVAPI in the launch options ignored: not 0 or 1" ;;
  esac
}

# Prints the main display's size as "width height", nothing when system_profiler does not
# say: points, or pixels in Retina mode, the sizes Wine lists as the desktop. Its pixels are
# NSScreen's backing size, the displays field of compatibility reports (GameReport.swift).
# A full-screen game opens on the main display.
main_display_size() {
  if [ "$NOTPROTON_RETINA" = "1" ]; then size_key=_spdisplays_pixels; else size_key=_spdisplays_resolution; fi
  system_profiler -json SPDisplaysDataType 2>/dev/null | awk -v key="\"$size_key\"" '
    $1 == "\"_name\"" { size = ""; main = 0 }
    $1 == key { v = $0; sub(/^[^:]*:[^0-9]*/, "", v); split(v, n, /[^0-9]+/); size = n[1] " " n[2] }
    $1 == "\"spdisplays_main\"" && $3 ~ /spdisplays_yes/ { main = 1 }
    main && size != "" { print size; exit }'
}

# ARGS=-xres @DISPLAY_WIDTH@ -yres @DISPLAY_HEIGHT@ runs a game at the desktop size, so Wine
# never switches the display to a mode the screen may not show.
fill_display_args() {
  case "$gamefix_args" in *@DISPLAY_WIDTH@* | *@DISPLAY_HEIGHT@*) ;; *) return 0 ;; esac
  size=$(main_display_size) || size=""
  case "$size" in
    [1-9]*' '[1-9]*) case "$size" in *[!0-9\ ]*) size="" ;; esac ;;
    *) size="" ;;
  esac
  if [ -z "$size" ]; then
    echo "gamefix: ARGS dropped, the main display's size is unknown" >> "$log" 2>&1 || true
    gamefix_args=""
    return 0
  fi
  gamefix_args=$(printf '%s\n' "$gamefix_args" | sed "s/@DISPLAY_WIDTH@/${size% *}/g; s/@DISPLAY_HEIGHT@/${size#* }/g")
  echo "gamefix: main display is ${size% *}x${size#* }, ARGS are $gamefix_args" >> "$log" 2>&1 || true
}

# gamefixes-default/<appid>.seed holds files a game needs before its first start, such as a
# settings file it would otherwise create with values that break it. It is data, never shell
# code: "[lf] path" or "[crlf] path" starts a file, a path under drive_c/users/steamuser, and
# each "|text" line after it is one line of that file. "#" lines and blank lines are skipped.
# The first file decides: if it holds data the player has their own setup and nothing is written.
# Otherwise each file that is missing or empty is written and each one with data is kept, so a
# profile Steam Cloud restored without the file that lists it still starts. A player's data is
# never replaced; one malformed line or unsafe target and nothing is written.
gameseed_log() {
  echo "gamefix: seed: $*" >> "$log" 2>&1 || true
}

gameseed_path_ok() {
  case "$1" in
    '' | /* | */ | *//* | *\\* | . | .. | ./* | ../* | */. | */.. | */./* | */../*) return 1 ;;
    *[[:cntrl:]]*) return 1 ;;
  esac
  [ "${#1}" -le 400 ]
}

# Parses the seed into "$gameseed_list" (one "mode<TAB>path" per file). Returns 1 on any fault.
gameseed_parse() {
  gameseed_list="" gameseed_lclist=""
  gameseed_in_file=0
  gameseed_lineno=0
  gameseed_tab=$(printf '\t')
  while IFS= read -r gameseed_line || [ -n "$gameseed_line" ]; do
    gameseed_lineno=$((gameseed_lineno + 1))
    case "$gameseed_line" in *"$(printf '\r')") gameseed_line=${gameseed_line%?} ;; esac
    case "$gameseed_line" in
      '' | '#'*) continue ;;
      *[[:cntrl:]]*) gameseed_log "line $gameseed_lineno has a control character, nothing seeded"; return 1 ;;
      '|'*)
        if [ "$gameseed_in_file" -eq 0 ]; then gameseed_log "line $gameseed_lineno is text before any file, nothing seeded"; return 1; fi
        [ "${#gameseed_line}" -le 1025 ] || { gameseed_log "line $gameseed_lineno is over 1024 characters, nothing seeded"; return 1; } ;;
      '[lf] '* | '[crlf] '*)
        gameseed_mode=${gameseed_line%%]*}; gameseed_mode=${gameseed_mode#[}
        gameseed_path=${gameseed_line#*] }
        if ! gameseed_path_ok "$gameseed_path"; then gameseed_log "line $gameseed_lineno names an unsafe path, nothing seeded"; return 1; fi
        # Names that differ only in case are one file on a case-insensitive volume.
        gameseed_lc=$(printf '%s' "$gameseed_path" | tr '[:upper:]' '[:lower:]')
        case "
$gameseed_lclist" in *"
$gameseed_lc
"*) gameseed_log "line $gameseed_lineno names $gameseed_path twice, nothing seeded"; return 1 ;; esac
        # A path can't be both a file and another path's folder.
        while IFS= read -r gameseed_other; do
          [ -n "$gameseed_other" ] || continue
          gameseed_nested=0
          case "$gameseed_lc/" in "$gameseed_other/"*) gameseed_nested=1 ;; esac
          case "$gameseed_other/" in "$gameseed_lc/"*) gameseed_nested=1 ;; esac
          if [ "$gameseed_nested" -eq 1 ]; then
            gameseed_log "line $gameseed_lineno names $gameseed_path inside another file's path, nothing seeded"; return 1
          fi
        done <<EOF
$gameseed_lclist
EOF
        gameseed_lclist="$gameseed_lclist$gameseed_lc
"
        gameseed_list="$gameseed_list$gameseed_mode$gameseed_tab$gameseed_path
"
        gameseed_in_file=1 ;;
      *) gameseed_log "line $gameseed_lineno is not a file, a |text line or a comment, nothing seeded"; return 1 ;;
    esac
  done < "$1"
  [ -n "$gameseed_list" ] || { gameseed_log "names no files"; return 1; }
}

# The deepest existing folder above $1 must resolve inside the profile, and $1 itself must be
# missing or an empty regular file that is not a link.
gameseed_target_state() {
  if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then echo unsafe; return 0; fi
  gameseed_dir=${1%/*}
  while [ ! -d "$gameseed_dir" ]; do
    if [ -e "$gameseed_dir" ] || [ -L "$gameseed_dir" ]; then echo unsafe; return 0; fi
    gameseed_dir=${gameseed_dir%/*}
  done
  gameseed_real=$(cd -P "$gameseed_dir" 2>/dev/null && pwd -P) || { echo unsafe; return 0; }
  case "$gameseed_real/" in "$gameseed_root_real"/*) ;; *) echo unsafe; return 0 ;; esac
  if [ -s "$1" ]; then echo kept; elif [ -e "$1" ]; then echo empty; else echo free; fi
}

gameseed_write() {
  gameseed_mode=$1 gameseed_path=$2 gameseed_target=$3
  gameseed_how=missing
  case "
$gameseed_empty" in *"
$gameseed_path
"*) gameseed_how=empty ;; esac
  mkdir -p "${gameseed_target%/*}" || return 1
  # mktemp makes a new file and never follows a name that is already there.
  gameseed_tmp=$(mktemp "${gameseed_target%/*}/.bridgeplay-seed.XXXXXX" 2>/dev/null) || return 1
  if chmod "$(printf '%o' $((0666 & ~$(umask))))" "$gameseed_tmp" && awk -v want="$gameseed_path" -v crlf="$([ "$gameseed_mode" = crlf ] && echo 1)" '
    { sub(/\r$/, "") }
    /^\[(lf|crlf)\] / { on = (substr($0, index($0, "] ") + 2) == want); next }
    on && /^\|/ { printf "%s%s", substr($0, 2), (crlf ? "\r\n" : "\n") }' "$4" > "$gameseed_tmp"; then
    if [ "$gameseed_how" = empty ]; then
      # The check saw an empty file: it holds nothing to lose, the game hasn't started yet
      # and Steam runs one copy of it.
      mv -f "$gameseed_tmp" "$gameseed_target" && return 0
    elif ln "$gameseed_tmp" "$gameseed_target" 2>/dev/null; then
      # A hard link fails instead of replacing a file that appeared since the check.
      rm -f "$gameseed_tmp"; return 0
    fi
  fi
  rm -f "$gameseed_tmp"
  return 1
}

seed_game_files() {
  [ "$verb" = waitforexitandrun ] || return 0
  case "$app_id" in '' | 0 | *[!0-9]*) return 0 ;; esac
  gameseed_file="$np_support/gamefixes-default/$app_id.seed"
  [ -f "$gameseed_file" ] || return 0
  if [ ! -r "$gameseed_file" ] || [ "$(stat -f %z "$gameseed_file" 2>/dev/null || echo 0)" -gt 65536 ]; then
    gameseed_log "$gameseed_file is unreadable or over 64 KiB, ignored"; return 0
  fi
  gameseed_root="$WINEPREFIX/drive_c/users/steamuser"
  gameseed_root_real=$(cd -P "$gameseed_root" 2>/dev/null && pwd -P) || { gameseed_log "no steamuser profile, nothing seeded"; return 0; }
  # A steamuser that is itself a link must still land inside the prefix.
  gameseed_prefix_real=$(cd -P "$WINEPREFIX" 2>/dev/null && pwd -P) || return 0
  case "$gameseed_root_real/" in
    "$gameseed_prefix_real"/*) ;;
    *) gameseed_log "the steamuser profile leads outside the prefix, nothing seeded"; return 0 ;;
  esac
  gameseed_parse "$gameseed_file" || return 0
  gameseed_tab=$(printf '\t')
  gameseed_first=1
  gameseed_kept="" gameseed_unsafe="" gameseed_empty=""
  while IFS="$gameseed_tab" read -r gameseed_mode gameseed_path; do
    [ -n "$gameseed_path" ] || continue
    case "$(gameseed_target_state "$gameseed_root/$gameseed_path")" in
      unsafe)
        # Never written through; the other files still are.
        gameseed_log "$gameseed_path is a link, a folder or outside the profile, left alone"
        gameseed_unsafe="$gameseed_unsafe$gameseed_path
" ;;
      empty) gameseed_empty="$gameseed_empty$gameseed_path
" ;;
      kept)
        if [ "$gameseed_first" -eq 1 ]; then
          gameseed_log "the game's own $gameseed_path is there, nothing seeded"
          return 0
        fi
        gameseed_kept="$gameseed_kept$gameseed_path
" ;;
    esac
    gameseed_first=0
  done <<EOF
$gameseed_list
EOF
  # The first file is written last and only when every other file is in place, so a failed
  # write leaves it missing and the next launch tries again.
  gameseed_head="" gameseed_failed=""
  while IFS="$gameseed_tab" read -r gameseed_mode gameseed_path; do
    [ -n "$gameseed_path" ] || continue
    if [ -z "$gameseed_head" ]; then
      gameseed_head="$gameseed_mode$gameseed_tab$gameseed_path"; continue
    fi
    case "
$gameseed_kept" in
      *"
$gameseed_path
"*) gameseed_log "kept the game's own $gameseed_path"; continue ;;
    esac
    case "
$gameseed_unsafe" in
      *"
$gameseed_path
"*) gameseed_failed=$gameseed_path; continue ;;
    esac
    if gameseed_write "$gameseed_mode" "$gameseed_path" "$gameseed_root/$gameseed_path" "$gameseed_file"; then
      gameseed_log "wrote $gameseed_path"
    else
      gameseed_log "could not write $gameseed_path"; gameseed_failed=$gameseed_path
    fi
  done <<EOF
$gameseed_list
EOF
  gameseed_mode=${gameseed_head%%"$gameseed_tab"*} gameseed_path=${gameseed_head#*"$gameseed_tab"}
  case "
$gameseed_unsafe" in
    *"
$gameseed_path
"*) return 0 ;;
  esac
  if [ -n "$gameseed_failed" ]; then
    gameseed_log "left $gameseed_path out so the next launch tries again"
  elif gameseed_write "$gameseed_mode" "$gameseed_path" "$gameseed_root/$gameseed_path" "$gameseed_file"; then
    gameseed_log "wrote $gameseed_path"
  else
    gameseed_log "could not write $gameseed_path"
  fi
}

# Launch options > gamefix MSYNC > an engine with msync > the prefix's last choice > off.
resolve_msync() {
  msync_from=environment
  [ -z "$WINEMSYNC" ] || return 0
  engine_msync=0
  [ ! -e "$CX_ROOT/.notproton-msync" ] || engine_msync=1
  case "$gamefix_msync" in
    0) WINEMSYNC=0; msync_from=gamefix; return 0 ;;
    1)
      if [ "$engine_msync" -eq 1 ]; then WINEMSYNC=1; msync_from=gamefix; return 0; fi
      gamefix_log "MSYNC=1 not applied, the engine has no .notproton-msync" ;;
  esac
  if [ "$engine_msync" -eq 1 ]; then WINEMSYNC=1; msync_from=engine; return 0; fi
  if [ -r "$STEAM_COMPAT_DATA_PATH/notproton-msync" ]; then
    WINEMSYNC=$(tr -d ' \t\n' \
      < "$STEAM_COMPAT_DATA_PATH/notproton-msync" 2>/dev/null || true)
    msync_from=carried-over
  fi
  [ -n "$WINEMSYNC" ] || msync_from=default
}

# Graphics backends. The engine keeps Wine's own dxgi/d3d11/d3d10core/d3d12 in lib/wine and
# ships the alternatives under lib/notproton-backends/<name>/<arch>-windows, which a game
# gets as natives in its prefix. WineCX with d3dmetal.enabled has Apple's D3DMetal as those
# builtins instead and defaults to it. An engine without that folder bakes its DLLs into
# lib/wine, so nothing is swapped there.
backend_root="$CX_ROOT/lib/notproton-backends"
backend=""
backend_from=""
backend_overrides=""

graphics_log() {
  echo "graphics: $*" >> "$log" 2>&1 || true
}

# WineCX with a Game Porting Toolkit linked in: Apple's D3DMetal forwarders are the
# dxgi/d3d10/d3d11/d3d12 builtins of lib/wine, and Wine's own are set aside in
# notproton-backends/wine-stock, so wined3d is not there to fall back on.
d3dmetal_engine() {
  [ -f "$backend_root/d3dmetal.enabled" ]
}

# The lower-case module names of the DLLs in one backend folder, winemetal left to lib/wine.
backend_dlls() {
  for f in "$1"/*.[dD][lL][lL]; do
    [ -f "$f" ] || continue
    name=${f##*/}
    name=$(printf '%s' "${name%.*}" | tr '[:upper:]' '[:lower:]')
    case "$name" in ''|*[!a-z0-9_]*|winemetal) continue ;; esac
    printf '%s\n' "$name"
  done
}

# Every DLL some backend ships, so a copy one of them left in the prefix can be overridden.
managed_dlls() {
  {
    printf '%s\n' dxgi d3d11 d3d10core
    ! d3dmetal_engine || printf '%s\n' d3d10 d3d12
    for dir in "$backend_root"/*/"$np_win64" "$backend_root"/*/i386-windows; do
      # nvapi-shim, rockstar-shim, int2e-shim, hwgl-shim and d3d12-stub are not Direct3D backends; their
      # DLLs are handled with NVAPI, ROCKSTAR_SHIM, INT2E_SHIM, HWGL_SHIM and dxmt below.
      case "$dir" in "$backend_root"/wine-stock/*|"$backend_root"/nvapi-shim/*|"$backend_root"/rockstar-shim/*|"$backend_root"/int2e-shim/*|"$backend_root"/hwgl-shim/*|"$backend_root"/d3d12-stub/*) continue ;; esac
      [ ! -d "$dir" ] || backend_dlls "$dir"
    done
  } | sort -u
}

backend_available() {
  case "$1" in
    wined3d) ! d3dmetal_engine ;;
    d3dmetal) d3dmetal_engine ;;
    dxmt|dxvk) [ -n "$(backend_dlls "$backend_root/$1/$np_win64")" ] ;;
    *) return 1 ;;
  esac
}

# dxmt on a D3DMetal engine, with no d3d12 of DXMT's own. The builtin d3d12 is then Apple's,
# which reads a null pointer on DXMT's dxgi adapter before a game can fall back to D3D11
# (#2513), so d3d12-stub/ stands in for it: it answers D3D12CreateDevice like Windows on a
# GPU without D3D12.
dxmt_without_d3d12() {
  [ "$backend" = dxmt ] && d3dmetal_engine || return 1
  for f in "$backend_root"/dxmt/x86_64-windows/[dD]3[dD]12.[dD][lL][lL]; do
    [ ! -f "$f" ] || return 1
  done
}

backend_record() {
  record="$STEAM_COMPAT_DATA_PATH/notproton-backend"
  [ -n "$STEAM_COMPAT_DATA_PATH" ] && [ -f "$record" ] && [ ! -L "$record" ] || return 1
  recorded=$(sed -n 1p "$record" 2>/dev/null) || return 1
  case "$recorded" in
    dxmt|dxvk|wined3d|d3dmetal|dxmt-builtin) printf '%s' "$recorded" ;;
    *) return 1 ;;
  esac
}

# One little-endian unsigned word of 1, 2 or 4 bytes, inside the file only.
pe_word() {
  [ "$2" -ge 0 ] && [ $(($2 + $3)) -le "$pe_size" ] || return 1
  word=$(od -A n -t "u$3" -j "$2" -N "$3" "$1" 2>/dev/null | tr -d ' \n')
  case "$word" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$word"
}

# Count 4-byte words, all of them inside the file, space-separated.
pe_words() {
  [ "$2" -ge 0 ] && [ $(($2 + $3 * 4)) -le "$pe_size" ] || return 1
  od -A n -v -t u4 -j "$2" -N $(($3 * 4)) "$1" 2>/dev/null | tr -s ' \n' '  '
}

# The file offset of an RVA, from the section table words in pe_sections.
pe_rva_offset() {
  rva=$1
  # shellcheck disable=SC2086 # the table is a list of numbers and has to split
  set -- $pe_sections
  while [ "$#" -ge 10 ]; do
    span=$3
    [ "$5" -le "$span" ] || span=$5
    if [ "$rva" -ge "$4" ] && [ "$rva" -lt $(($4 + span)) ]; then
      [ $((rva - $4)) -lt "$5" ] || return 1
      offset=$((rva - $4 + $6))
      [ "$offset" -lt "$pe_size" ] || return 1
      printf '%s' "$offset"
      return 0
    fi
    shift 10
  done
  return 1
}

# A game whose exe imports d3d12.dll is D3D12, which needs Wine's own dxgi (vkd3d), since
# DXMT's dxgi refuses swap chains for devices it did not make. Only the static import
# table counts, and anything that does not parse as a PE detects nothing.
# Whether the game's exe imports d3d12.dll, worked out once per exe: per run, and with launch
# stamps across launches.
imports_d3d12() {
  pe_key="$1 $(stat -f '%d:%i:%z:%Fm:%Fc' "$1" 2>/dev/null)"
  if [ -n "${np_pe_result:-}" ] && [ "$pe_key" = "${np_pe_key:-}" ]; then
    return "$np_pe_result"
  fi
  pe_result=1
  if [ "${np_stamps_ready:-0}" = 1 ]; then
    stamp_key "$pe_key"
    if stamp_hit "pe-$verb" 0; then
      pe_result=0
    elif ! stamp_hit "pe-$verb" 1; then
      ! pe_imports_d3d12 "$1" || pe_result=0
      stamp_put "pe-$verb" "$pe_result"
    fi
  else
    ! pe_imports_d3d12 "$1" || pe_result=0
  fi
  np_pe_key=$pe_key
  np_pe_result=$pe_result
  return "$pe_result"
}

# $1 a PE file, $2 the module to look for (d3d12.dll by default).
pe_imports_d3d12() {
  pe=$1
  pe_want=${2:-d3d12.dll}
  [ -f "$pe" ] || return 1
  pe_size=$(stat -f %z "$pe" 2>/dev/null) || return 1
  [ "$(od -A n -t x1 -N 2 "$pe" 2>/dev/null | tr -d ' \n')" = 4d5a ] || return 1
  header=$(pe_word "$pe" 60 4) || return 1
  [ "$(od -A n -t x1 -j "$header" -N 4 "$pe" 2>/dev/null | tr -d ' \n')" = 50450000 ] || return 1
  section_count=$(pe_word "$pe" $((header + 6)) 2) || return 1
  optional_size=$(pe_word "$pe" $((header + 20)) 2) || return 1
  optional=$((header + 24))
  case "$(pe_word "$pe" "$optional" 2)" in
    267) directories=$((optional + 96)) ;;
    523) directories=$((optional + 112)) ;;
    *) return 1 ;;
  esac
  directory_count=$(pe_word "$pe" $((directories - 4)) 4) || return 1
  [ "$directory_count" -ge 2 ] && [ $((directories + 16)) -le $((optional + optional_size)) ] || return 1
  import_rva=$(pe_word "$pe" $((directories + 8)) 4) || return 1
  [ "$import_rva" -gt 0 ] && [ "$section_count" -ge 1 ] && [ "$section_count" -le 96 ] || return 1
  pe_sections=$(pe_words "$pe" $((optional + optional_size)) $((section_count * 10))) || return 1
  imports=$(pe_rva_offset "$import_rva") || return 1
  descriptors=$(((pe_size - imports) / 20))
  [ "$descriptors" -le 512 ] || descriptors=512
  [ "$descriptors" -ge 1 ] || return 1
  table=$(pe_words "$pe" "$imports" $((descriptors * 5))) || return 1
  # shellcheck disable=SC2086 # the table is a list of numbers and has to split
  set -- $table
  while [ "$#" -ge 5 ]; do
    [ "$1$4$5" != 000 ] || return 1
    if [ "$4" -gt 0 ] && name_at=$(pe_rva_offset "$4"); then
      module=$(dd if="$pe" bs=1 skip="$name_at" count=16 2>/dev/null \
        | LC_ALL=C tr '\0' '\n' | head -n 1 | LC_ALL=C tr '[:upper:]' '[:lower:]')
      [ "$module" != "$pe_want" ] || return 0
    fi
    shift 5
  done
  return 1
}

# BRIDGEPLAY_BACKEND > CX_GRAPHICS_BACKEND > gamefix BACKEND > auto-detect > dxmt, then down
# to what the engine has.
select_backend() {
  wanted=""
  backend_from=""
  if [ ! -d "$backend_root" ]; then
    backend=dxmt-builtin
    backend_from="legacy engine layout, no lib/notproton-backends"
    if [ -n "${NOTPROTON_BACKEND:-}$gamefix_backend" ]; then
      graphics_log "requested backend ${NOTPROTON_BACKEND:-$gamefix_backend} ignored, the engine bakes its graphics DLLs into lib/wine"
    fi
    return 0
  fi
  case "${NOTPROTON_BACKEND:-}" in
    '') ;;
    dxmt|dxvk|wined3d|d3dmetal)
      wanted=$NOTPROTON_BACKEND
      backend_from="BRIDGEPLAY_BACKEND in the launch options" ;;
    *) graphics_log "BRIDGEPLAY_BACKEND is not dxmt, dxvk, wined3d or d3dmetal, ignored" ;;
  esac
  # The Steam panel's Graphics menu writes CX_GRAPHICS_BACKEND.
  if [ -z "$wanted" ] && [ -n "${CX_GRAPHICS_BACKEND:-}" ]; then
    case "$(printf '%s' "$CX_GRAPHICS_BACKEND" | tr '[:upper:]' '[:lower:]')" in
      d3dmetal) wanted=d3dmetal ;;
      dxmt) wanted=dxmt ;;
      dxvk) wanted=dxvk ;;
      wined3d|opengl|wine) wanted=wined3d ;;
      *) graphics_log "CX_GRAPHICS_BACKEND is not a backend this engine maps, ignored" ;;
    esac
    [ -z "$wanted" ] || backend_from="CX_GRAPHICS_BACKEND in the launch options"
  fi
  if [ -z "$wanted" ] && [ -n "$gamefix_backend" ]; then
    wanted=$gamefix_backend
    # Names the layer, so a fallback from a Game Defaults choice reads as one in the log.
    backend_from="BACKEND in the ${gamefix_from_BACKEND:-gamefix} conf"
  fi
  # A helper has no game to inspect, so it keeps what the game last ran with.
  if [ -z "$wanted" ] && [ "$verb" != waitforexitandrun ] \
    && recorded=$(backend_record) && [ "$recorded" != dxmt-builtin ]; then
    wanted=$recorded
    backend_from="carried over from the last launch"
  fi
  # D3DMetal, when the engine has it, runs D3D11 and D3D12 alike and is the default.
  if [ -z "$wanted" ] && [ "$verb" = waitforexitandrun ] && [ -f "$1" ]; then
    if imports_d3d12 "$1"; then
      if d3dmetal_engine; then wanted=d3dmetal; else wanted=wined3d; fi
      backend_from="auto-detected, the game imports d3d12.dll"
    elif d3dmetal_engine; then
      wanted=d3dmetal
      backend_from="auto-detected, the engine has D3DMetal"
    else
      wanted=dxmt
      backend_from="auto-detected, the game does not import d3d12.dll"
    fi
  fi
  if [ -z "$wanted" ]; then
    if d3dmetal_engine; then wanted=d3dmetal; else wanted=dxmt; fi
    backend_from=default
  fi
  backend=$wanted
  # A conf Bridgeplay ships names a backend for the engines that have it (BACKEND=wined3d for
  # the ones without D3DMetal), so on another engine the next one is the plan, not a fallback.
  shipped_choice=""
  case "$backend_from" in "BACKEND in the default conf"|"BACKEND in the shipped-global conf")
    shipped_choice=${gamefix_from_BACKEND} ;;
  esac
  while ! backend_available "$backend"; do
    case "$backend" in
      d3dmetal) why="no d3dmetal.enabled marker"; next=dxmt ;;
      dxvk) why="no x86_64 DLLs in notproton-backends/dxvk"; next=dxmt ;;
      wined3d) why="D3DMetal replaces Wine's Direct3D in this engine"; next=d3dmetal ;;
      *)
        why="no x86_64 DLLs in notproton-backends/$backend"
        if d3dmetal_engine; then next=d3dmetal; else next=wined3d; fi ;;
    esac
    if [ -n "$shipped_choice" ]; then
      graphics_log "the $shipped_choice conf's BACKEND=$backend is for engines that have it, this one does not ($why), so the game runs on $next"
      backend_from="the $shipped_choice conf's BACKEND=$backend is for other engines"
      shipped_choice=""
    else
      graphics_log "$backend is not available ($why), falling back to $next"
      backend_from="$backend_from, fell back from $backend"
    fi
    backend=$next
  done
  # A game whose exe imports d3d12.dll is a D3D12 game.
  if [ "$verb" = waitforexitandrun ] && dxmt_without_d3d12 && imports_d3d12 "$1"; then
    graphics_log "dxmt has no Direct3D 12 and the game imports d3d12.dll, running it on d3dmetal instead"
    backend_from="$backend_from, moved to d3dmetal because the game imports d3d12.dll"
    backend=d3dmetal
  fi
}

# Wine through FEX has no D3DMetal and no Direct3D 12 (its DXMT is Direct3D 10 and 11). A game
# that needs either is told so once per prefix and build, in a notification beside the launch,
# and the log says it every launch. The Rosetta tool of the same CrossOver has both; for
# Bridgeplay ARM64 that is a WineCX tool. A conf's ENGINE=rosetta is told the same way.
fex_graphics_notice() {
  [ "${wine_unix##*/}" = aarch64-unix ] && [ "$verb" = waitforexitandrun ] || return 0
  if [ "$gamefix_engine" = rosetta ]; then
    graphics_log "the ${gamefix_from_ENGINE:-gamefix} conf says ENGINE=rosetta: this game is known not to run through FEX"
    fex_title="This game needs Rosetta"
    fex_body="FEX can't run it. Pick this CrossOver's Rosetta tool in Steam."
    if [ "$np_arm64_engine" = 1 ]; then
      fex_body="Bridgeplay ARM64 can't run it yet. Pick a WineCX tool in Steam."
    fi
  elif imports_d3d12 "$1"; then
    graphics_log "the game imports d3d12.dll, and Wine through FEX has no Direct3D 12 yet, so it may quit or stay black"
    fex_title="This game needs Direct3D 12"
    fex_body="FEX can't run it. Pick this CrossOver's Rosetta tool in Steam."
    if [ "$np_arm64_engine" = 1 ]; then
      fex_body="Bridgeplay ARM64 can't run it yet. Pick a WineCX tool in Steam."
    fi
  else
    case " $np_dropped " in *" CX_GRAPHICS_BACKEND=d3dmetal "*) ;; *) return 0 ;; esac
    graphics_log "D3DMetal was asked for, and Wine through FEX has none, so the engine picks the graphics"
    fex_title="D3DMetal is off on FEX"
    fex_body="To use it, pick this CrossOver's Rosetta tool in Steam."
    if [ "$np_arm64_engine" = 1 ]; then
      fex_body="To use it, pick a WineCX tool in Steam."
    fi
  fi
  fex_mark="$STEAM_COMPAT_DATA_PATH/bridgeplay-fex-noticed"
  [ -n "$STEAM_COMPAT_DATA_PATH" ] && [ "$(sed -n 1p "$fex_mark" 2>/dev/null)" != "$np_build" ] || return 0
  printf '%s\n' "$np_build" > "$fex_mark" 2>/dev/null || true
  notify_user "$fex_title" "$fex_body"
}

# WineCX without Apple's Game Porting Toolkit runs a Direct3D 12 game on Wine's own Direct3D 12,
# which few games get far on. It is told once per prefix and build where to get the toolkit;
# adding it later relinks the engine in place. CrossOver (no notproton-backends) has its own.
toolkit_graphics_notice() {
  [ "$verb" = waitforexitandrun ] && [ "${wine_unix##*/}" != aarch64-unix ] || return 0
  [ "$backend" = wined3d ] && [ -d "$backend_root" ] && ! d3dmetal_engine || return 0
  imports_d3d12 "$1" || return 0
  graphics_log "the game imports d3d12.dll and this engine has no Game Porting Toolkit, so it runs on Wine's own Direct3D 12"
  toolkit_mark="$STEAM_COMPAT_DATA_PATH/bridgeplay-toolkit-noticed"
  [ -n "$STEAM_COMPAT_DATA_PATH" ] && [ "$(sed -n 1p "$toolkit_mark" 2>/dev/null)" != "$np_build" ] || return 0
  printf '%s\n' "$np_build" > "$toolkit_mark" 2>/dev/null || true
  notify_user "This game uses DirectX 12" "Get Apple's Game Porting Toolkit, then click Rescan in Bridgeplay's Status."
}

# Returns 0 when the destination already matches or was replaced.
stage_backend_file() {
  [ -f "$1" ] && [ ! -d "$2" ] || return 1
  if [ -f "$2" ] && [ ! -L "$2" ] \
    && [ "$(stat -f %z "$1" 2>/dev/null)" = "$(stat -f %z "$2" 2>/dev/null)" ] \
    && cmp -s "$1" "$2"; then
    return 0
  fi
  staging="$2.notproton.$$"
  rm -f "$staging" 2>/dev/null || true
  if { cp -c -f "$1" "$staging" 2>/dev/null || cp -f "$1" "$staging" 2>> "$log"; } \
    && mv -f "$staging" "$2" 2>> "$log"; then
    graphics_log "staged ${1#"$CX_ROOT/"} as ${2#"$WINEPREFIX/"}"
    return 0
  fi
  rm -f "$staging" 2>/dev/null || true
  return 1
}

# True when $3 is a regular file identical to some backend's $1/$2.dll.
backend_dll_copy() {
  [ -f "$3" ] && [ ! -L "$3" ] || return 1
  # d3d12-stub counts here, so a stub the backend no longer wants goes back to Wine's d3d12.
  for theirs in "$backend_root"/*/"$1"/*.[dD][lL][lL]; do
    case "$theirs" in "$backend_root"/wine-stock/*|"$backend_root"/nvapi-shim/*|"$backend_root"/rockstar-shim/*|"$backend_root"/int2e-shim/*|"$backend_root"/hwgl-shim/*) continue ;; esac
    [ -f "$theirs" ] || continue
    base=${theirs##*/}
    [ "$(printf '%s' "${base%.*}" | tr '[:upper:]' '[:lower:]')" = "$2" ] || continue
    ! cmp -s "$theirs" "$3" || return 0
  done
  return 1
}

# A prefix copy identical to some backend's DLL was put there by a launch, so it goes
# back to Wine's own. Anything else in the prefix is left alone. $3 is a name in the folder
# the caller entered.
restore_stock_dll() {
  [ -f "$3" ] && [ ! -L "$3" ] || return 0
  # Wine's own copy, which D3DMetal moves aside. A link in lib/wine is Apple's and is
  # never copied into a prefix.
  stock="$backend_root/wine-stock/$1/$2.dll"
  [ -f "$stock" ] && [ ! -L "$stock" ] || stock="$CX_ROOT/lib/wine/$1/$2.dll"
  [ -f "$stock" ] && [ ! -L "$stock" ] || return 0
  ! cmp -s "$stock" "$3" || return 0
  backend_dll_copy "$1" "$2" "$3" || return 0
  # The file may have changed while this launch waited for the lock, so it is checked again.
  lock_prefix_folder || [ $? != 75 ] || return 1
  backend_dll_copy "$1" "$2" "$3" || return 0
  swap_put "$stock" "$3"
}

# Writes into the prefix go through these. A folder is entered with prefix_enter and its
# files are then named bare, so no path component is looked up again after its check.
#
# A DLL a launch puts in place of the player's own (system32/dxgi.dll for DXMT) has beside it:
#   NAME.bridgeplay-orig     the player's file, only ever made by renaming it there
#   NAME.bridgeplay-staged   sha256s of the copies a launch put at NAME, the only record of
#                            which copy is ours (Wine's own bytes count as ours too)
#   NAME.bridgeplay-journal  the swap in flight, written before its first step and removed
#                            after its last; swap_recover finishes or undoes it from the
#                            journal alone, and running it again changes nothing
#   .NAME.bridgeplay-new     a new file, made with an exclusive create and renamed over
#                            (.NAME.bridgeplay-new.PID in a folder that can't be locked)
#   .NAME.bridgeplay-old     a copy being taken away, checked after it was renamed there
# A link or folder at any of these names leaves them all alone. lock_prefix_folder holds a lock
# on dxgi.dll.bridgeplay-lock, so two launches never swap graphics DLLs in one folder at once.
# A folder that can't be locked at all has its dxgi.dll left alone and the other DLLs staged
# without the lock. A lock another launch still holds after the wait fails the staging.

# Enters folder $1 of the current one. The folder's inode is compared before and after, so
# a link, even one swapped in between, is refused.
prefix_enter() {
  case "$1" in ''|.|..|*/*) return 1 ;; esac
  [ -d "$1" ] && [ ! -L "$1" ] || return 1
  pe_id=$(stat -f %d:%i "$1" 2>/dev/null) || return 1
  CDPATH='' cd "$1" 2>/dev/null && [ "$(stat -f %d:%i . 2>/dev/null)" = "$pe_id" ]
}

# Enters drive_c/windows/$1 of the prefix activate_backend resolved. Run it in a subshell.
prefix_folder() {
  swap_dir=$1
  folder_lock=""
  [ -n "$stage_pfx" ] && CDPATH='' cd "$stage_pfx" 2>/dev/null && [ "$(pwd -P)" = "$stage_pfx" ] \
    && prefix_enter drive_c && prefix_enter windows && prefix_enter "$1"
}

# One launch at a time in the current folder, whichever compatdata or macOS user it comes from.
# Taken before the first write and held until the subshell in that folder ends. Status 75
# (lockf's EX_TEMPFAIL) when another launch kept it, 1 when the folder can't be locked. The
# answer is kept, so that subshell waits only once. With prefix_busy=1 this launch gave up on a
# lock already, and leaves the DLLs to the launch that has it.
lock_prefix_folder() {
  [ -z "$folder_lock" ] || return "$folder_lock"
  if [ "${prefix_busy:-0}" = 1 ]; then
    folder_lock=75
    graphics_log "$swap_dir left alone, another launch is at work in the prefix"
    return 75
  fi
  folder_lock=1
  if rockstar_shim_lock_fd 4 dxgi.dll.bridgeplay-lock; then
    folder_lock=0
    /usr/bin/lockf -s -t 30 4 || folder_lock=$?
  fi
  case "$folder_lock" in
    0) return 0 ;;
    75) graphics_log "another launch holds the lock on $swap_dir, left alone" ;;
    *) folder_lock=1; graphics_log "could not lock $swap_dir in the prefix" ;;
  esac
  return "$folder_lock"
}

# Prints ok, missing or linked for drive_c/windows/$1 of the resolved prefix.
prefix_folder_state() (
  if [ -z "$stage_pfx" ] || ! CDPATH='' cd "$stage_pfx" 2>/dev/null; then echo missing; exit 0; fi
  for part in drive_c windows "$1"; do
    if [ -L "$part" ]; then echo linked; exit 0; fi
    [ -d "$part" ] || { echo missing; exit 0; }
    prefix_enter "$part" || { echo linked; exit 0; }
  done
  echo ok
)

# True when $1 is a regular file or absent.
swap_plain() {
  [ ! -L "$1" ] && { [ ! -e "$1" ] || [ -f "$1" ]; }
}

swap_sha() {
  ss_sum=$(/usr/bin/shasum -a 256 < "$1" 2>/dev/null) && echo "${ss_sum%% *}"
}

# The sha256 lines of file $1.
swap_shas() {
  grep -E '^[0-9a-f]{64}$' "$1" 2>/dev/null || true
}

# Puts a copy of $1 at $2: a new file is made and renamed over $2, so a link is never
# written through. A regular file left at the new file's name by an interrupted launch is ours.
swap_put() {
  sp_new=".$2.bridgeplay-new"
  case "$2" in ''|*/*) return 1 ;; esac
  [ -f "$1" ] && swap_plain "$2" || return 1
  if [ -f "$2" ] && cmp -s "$1" "$2"; then return 0; fi
  lock_prefix_folder || [ $? != 75 ] || return 1
  # In a folder that can't be locked, a name of this launch's own keeps it off another
  # launch's new file.
  [ "$folder_lock" = 0 ] || sp_new="$sp_new.$$"
  # Another launch may have changed the folder during the wait.
  swap_plain "$2" && swap_plain "$sp_new" || return 1
  if [ -f "$2" ] && cmp -s "$1" "$2"; then return 0; fi
  if rm -f "$sp_new" && (umask 022; set -C; cat "$1" > "$sp_new") 2>> "$log" \
    && mv -f -h "$sp_new" "$2" 2>> "$log"; then
    graphics_log "staged ${1#"$CX_ROOT/"} as ${swap_dir:+$swap_dir/}$2"
    return 0
  fi
  rm -f "$sp_new" 2>/dev/null || true
  return 1
}

# Writes the lines after $1 to file $1, the same way.
swap_note() {
  sn_file=$1
  shift
  sn_new=".$sn_file.bridgeplay-new"
  swap_plain "$sn_file" && swap_plain "$sn_new" || return 1
  if rm -f "$sn_new" && (umask 022; set -C; printf '%s\n' "$@" > "$sn_new") 2>> "$log" \
    && mv -f -h "$sn_new" "$sn_file" 2>> "$log"; then
    return 0
  fi
  rm -f "$sn_new" 2>/dev/null || true
  return 1
}

# Prints the sha256 of $1, read once. Status 0 when that copy is ours (in the record, or
# Wine's own bytes, $2), 1 when it is the player's or there is no file, 2 when it can't be read.
swap_owned() {
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  so_sum=$(swap_sha "$1") || return 2
  echo "$so_sum"
  [ -z "$2" ] || [ "$(swap_sha "$2")" != "$so_sum" ] || return 0
  [ -f "$1.bridgeplay-staged" ] || return 1
  grep -qxF -- "$so_sum" "$1.bridgeplay-staged"
}

# Takes $1 away only when it is one of the copies the journal lists: it is first renamed to
# .$1.bridgeplay-old, so the file checked is the file removed, and anything else goes back.
swap_take() {
  st_old=".$1.bridgeplay-old"
  [ -e "$1" ] || [ -L "$1" ] || return 0
  [ ! -e "$st_old" ] && [ ! -L "$st_old" ] || return 1
  mv -n "$1" "$st_old" 2>> "$log" && [ ! -e "$1" ] && [ ! -L "$1" ] || return 1
  if st_sum=$(swap_sha "$st_old") && grep -qxF -- "$st_sum" "$1.bridgeplay-journal" 2>/dev/null; then
    rm -f "$st_old"
    return
  fi
  mv -n "$st_old" "$1" 2>> "$log" || true
  return 1
}

# Finishes or undoes the swap of $1 its journal records. An install is finished when its new
# copy is at $1 and, if it set the player's file aside, that file is in its backup; any other
# install is undone, the player's file renamed back and the record put back as it was. A
# restore always goes forward. Status 1 leaves the files as they are.
swap_recover() {
  sr_orig=$1.bridgeplay-orig sr_note=$1.bridgeplay-staged sr_log=$1.bridgeplay-journal sr_old=".$1.bridgeplay-old"
  for sr_file in "$1" "$sr_orig" "$sr_note" "$sr_log" "$sr_old" ".$1.bridgeplay-new" \
    ".$sr_note.bridgeplay-new" ".$sr_log.bridgeplay-new"; do
    if ! swap_plain "$sr_file"; then
      graphics_log "${swap_dir:+$swap_dir/}$sr_file is a link or folder, $1 left alone"
      return 1
    fi
  done
  rm -f ".$1.bridgeplay-new" ".$sr_note.bridgeplay-new" ".$sr_log.bridgeplay-new" || return 1
  # A file swap_take had set aside when the launch stopped: ours goes, any other goes back.
  if [ -f "$sr_old" ]; then
    if sr_sum=$(swap_sha "$sr_old") && grep -qxF -- "$sr_sum" "$sr_log" 2>/dev/null; then
      rm -f "$sr_old" || return 1
    elif [ ! -e "$1" ]; then
      mv -n "$sr_old" "$1" 2>> "$log" && [ ! -e "$sr_old" ] || return 1
    else
      graphics_log "${swap_dir:+$swap_dir/}$sr_old and $1 are both there, left alone"
      return 1
    fi
  fi
  [ -f "$sr_log" ] || return 0
  sr_op=$(sed -n 1p "$sr_log" 2>/dev/null)
  sr_saved=$(sed -n 's/^saved=//p' "$sr_log" 2>/dev/null)
  sr_new=$(sed -n 's/^new=//p' "$sr_log" 2>/dev/null)
  sr_prior=$(swap_shas "$sr_log")
  sr_at=""
  if [ -f "$1" ]; then sr_at=$(swap_sha "$1") || return 1; fi
  case "$sr_op:$sr_saved:$sr_new" in
    install:[01]:*[!0-9a-f]*|install:[01]:) sr_op=bad ;;
  esac
  case "$sr_op:$sr_saved" in
    install:0|install:1)
      if [ -n "$sr_at" ] && [ "$sr_at" = "$sr_new" ] && { [ "$sr_saved" = 0 ] || [ -f "$sr_orig" ]; }; then
        swap_note "$sr_note" "$sr_new" || return 1
      else
        if [ "$sr_saved" = 1 ] && [ -f "$sr_orig" ]; then
          [ ! -e "$1" ] || return 1
          mv -n "$sr_orig" "$1" 2>> "$log" && [ ! -e "$sr_orig" ] || return 1
          graphics_log "put the original ${swap_dir:+$swap_dir/}$1 back after an interrupted launch"
        fi
        if [ -n "$sr_prior" ]; then
          # shellcheck disable=SC2086 # one sha256 per word
          swap_note "$sr_note" $sr_prior || return 1
        else
          rm -f "$sr_note" || return 1
        fi
      fi ;;
    restore:1)
      if [ -f "$sr_orig" ]; then
        swap_take "$1" || return 1
        rm -f "$sr_note" && mv -n "$sr_orig" "$1" 2>> "$log" && [ ! -e "$sr_orig" ] || return 1
        graphics_log "restored the original ${swap_dir:+$swap_dir/}$1"
      else
        rm -f "$sr_note" || return 1
      fi ;;
    *)
      graphics_log "${swap_dir:+$swap_dir/}$sr_log is unreadable, $1 left alone"
      return 1 ;;
  esac
  rm -f "$sr_log"
}

# Puts a copy of $2 at $1. The player's file there is first renamed to $1.bridgeplay-orig;
# with one already there, nothing changes. $3 is Wine's own copy.
swap_install() {
  swap_recover "$1" || return 1
  si_orig=$1.bridgeplay-orig si_note=$1.bridgeplay-staged
  [ -f "$2" ] || return 1
  si_ours=0
  si_at=$(swap_owned "$1" "$3") || si_ours=$?
  [ "$si_ours" -le 1 ] || return 1
  si_saved=0
  si_prior=$(swap_shas "$si_note")
  if [ "$si_ours" = 1 ] && [ -f "$1" ]; then
    # The record names copies that are gone.
    rm -f "$si_note" || return 1
    si_prior="" si_at=""
    [ ! -e "$si_orig" ] || return 1
    si_saved=1
  fi
  si_new=$(swap_sha "$2") || return 1
  if [ "$si_saved" = 0 ] && [ "$si_at" = "$si_new" ] && [ "$si_prior" = "$si_new" ]; then
    return 0
  fi
  # The journal lists the copies this swap may take away: the record and the copy at $1.
  # shellcheck disable=SC2086 # one sha256 per word
  swap_note "$1.bridgeplay-journal" install "saved=$si_saved" "new=$si_new" $si_prior $si_at || return 1
  if [ "$si_saved" = 1 ]; then
    if mv -n "$1" "$si_orig" 2>> "$log" && [ ! -e "$1" ] && [ ! -L "$1" ]; then
      graphics_log "saved the original ${swap_dir:+$swap_dir/}$1 as $si_orig"
    else
      swap_recover "$1" || true
      return 1
    fi
  elif ! swap_take "$1"; then
    swap_recover "$1" || true
    return 1
  fi
  # shellcheck disable=SC2086 # one sha256 per word
  if swap_note "$si_note" $si_prior "$si_new" && swap_put "$2" "$1" && swap_note "$si_note" "$si_new" \
    && rm -f "$1.bridgeplay-journal"; then
    return 0
  fi
  swap_recover "$1" || true
  return 1
}

# Puts $1.bridgeplay-orig back at $1, replacing only a copy of ours. $2 is Wine's own copy.
swap_restore() {
  swap_recover "$1" || return 1
  [ -f "$1.bridgeplay-orig" ] || return 0
  sw_at=""
  if [ -e "$1" ] || [ -L "$1" ]; then
    sw_at=$(swap_owned "$1" "$2") || return 1
  fi
  # shellcheck disable=SC2086 # empty when there is no file
  swap_note "$1.bridgeplay-journal" restore saved=1 new=- $sw_at || return 1
  swap_recover "$1"
}

# True while dxgi.dll in the current folder has a backup, record or swap of ours beside it.
swap_pending() {
  for sp_file in "$1.bridgeplay-orig" "$1.bridgeplay-staged" "$1.bridgeplay-journal"; do
    [ ! -e "$sp_file" ] && [ ! -L "$sp_file" ] || return 0
  done
  return 1
}

# Stages $1 as dxgi.dll in the current folder (system32), or with $1 empty puts Wine's dxgi
# back over a copy of ours. Only DXMT sets the player's own dxgi.dll aside: for any other
# backend it stays, and status 2 says the backend uses the builtin.
stage_system_dxgi() {
  lock_prefix_folder || return 1
  sd_stock="$backend_root/wine-stock/$np_win64/dxgi.dll"
  [ -f "$sd_stock" ] && [ ! -L "$sd_stock" ] || sd_stock="$CX_ROOT/lib/wine/$np_win64/dxgi.dll"
  [ -f "$sd_stock" ] && [ ! -L "$sd_stock" ] || sd_stock=""
  if [ "$backend" = dxmt ] && [ -n "$1" ]; then
    swap_install dxgi.dll "$1" "$sd_stock"
    return
  fi
  swap_restore dxgi.dll "$sd_stock" || return 1
  sd_ours=0
  swap_owned dxgi.dll "$sd_stock" > /dev/null || sd_ours=$?
  [ "$sd_ours" -le 1 ] || return 1
  if [ "$sd_ours" = 1 ] && [ -f dxgi.dll ]; then
    # The record names copies that are gone.
    rm -f dxgi.dll.bridgeplay-staged || return 1
    [ -n "$1" ] || return 0
    cmp -s "$1" dxgi.dll && return 0
    return 2
  fi
  if [ -z "$1" ]; then
    [ "$sd_ours" = 0 ] && [ -n "$sd_stock" ] || return 0
    swap_install dxgi.dll "$sd_stock" "$sd_stock"
    return
  fi
  swap_install dxgi.dll "$1" "$sd_stock"
}

# Stages the backend's $1 DLLs into folder $2 of the prefix, or puts Wine's back, in a shell
# of its own inside that folder. Prints failed, warned, busy or builtin-dxgi for activate_backend.
stage_prefix_folder() (
  prefix_folder "$2" || { graphics_log "could not enter $2 in the prefix"; echo failed; exit 0; }
  ships=""
  case "$backend" in
    dxmt|dxvk) ships=$(backend_dlls "$backend_root/$backend/$1" | tr '\n' ' ') ;;
  esac
  [ "$1" != "$np_win64" ] || ships="$ships $d3d12_stub"
  # Locked before the first look at a DLL, so one found in place stays there for the whole pass.
  # A folder that gets none is locked only if a DLL has to go back to Wine's.
  if [ "$1" = "$np_win64" ] || [ -n "$ships" ]; then
    lock_prefix_folder || true
    # Left by a launch killed in a folder it couldn't lock.
    find . -maxdepth 1 -type f -name '.*.bridgeplay-new.*' -mmin +60 -delete 2>/dev/null || true
  fi
  for name in $managed; do
    if [ "$1:$name" = "$np_win64:dxgi" ]; then
      dxgi_src=""
      case " $ships " in *" dxgi "*) dxgi_src="$backend_root/$backend/$1/dxgi.dll" ;; esac
      dxgi_status=0
      stage_system_dxgi "$dxgi_src" || dxgi_status=$?
      case "$dxgi_status" in
        0) ;;
        2)
          # A DXVK package with DXGI can use Wine's builtin when a custom DLL is present.
          graphics_log "kept the custom system32/dxgi.dll, using builtin dxgi for $backend"
          echo builtin-dxgi warned ;;
        *)
          # Without the lock its own line says why.
          [ "$folder_lock" != 0 ] || graphics_log "could not safely update system32/dxgi.dll; check the DLL and backup"
          echo warned
          [ -z "$dxgi_src" ] || echo failed ;;
      esac
      continue
    fi
    case " $ships " in
      *" $name "*)
        src="$backend_root/$backend/$1/$name.dll"
        [ -f "$src" ] || src="$backend_root/d3d12-stub/$1/$name.dll"
        if ! swap_put "$src" "$name.dll"; then
          graphics_log "could not stage ${src#"$backend_root/"} into the prefix"
          echo failed
        fi ;;
      *)
        restore_stock_dll "$1" "$name" "$name.dll" \
          || { echo warned; graphics_log "could not restore Wine's $1/$name.dll in the prefix"; } ;;
    esac
  done
  [ "$folder_lock" != 75 ] || echo busy
)

# Copies the chosen backend's DLLs into the prefix and sets them native, and sets every
# other DLL a backend could have left there builtin.
# Every file the staging below reads or writes, and what it chose.
backend_inputs() {
  printf '%s\n' "$backend $backend_root $d3d12_stub" "$managed" "$shipped"
  ! d3dmetal_engine || echo d3dmetal
  echo "$stage_pfx system32-$system32_state syswow64-$syswow64_state"
  for name in $managed; do
    stat -f '%N %d:%i:%z:%Fm:%Fc' "$stage_pfx/drive_c/windows/system32/$name.dll" \
      "$stage_pfx/drive_c/windows/syswow64/$name.dll" "$CX_ROOT/lib/wine/$np_win64/$name.dll" \
      "$CX_ROOT/lib/wine/i386-windows/$name.dll" 2>/dev/null || echo "$name -"
  done
  for name in orig staged journal; do
    stat -f '%N %d:%i:%z:%Fm:%Fc' "$stage_pfx/drive_c/windows/system32/dxgi.dll.bridgeplay-$name" 2>/dev/null || true
  done
  [ ! -d "$backend_root" ] || find "$backend_root" \( -type f -o -type l \) -exec stat -f '%N %d:%i:%z:%Fm:%Fc' {} + 2>/dev/null | LC_ALL=C sort
}

activate_backend() {
  backend_overrides=""
  skip_backend_staging=0
  # The prefix is resolved once. Its own folder, compatdata or the library may be links: Wine
  # runs the game in the folder they lead to. Inside it a link at drive_c, windows or a DLL
  # folder could lead anywhere, so those are entered with prefix_enter and never followed.
  stage_pfx=""
  [ -z "$WINEPREFIX" ] || stage_pfx=$(CDPATH='' cd -P "$WINEPREFIX" 2>/dev/null && pwd -P) || stage_pfx=""
  system32_state=$(prefix_folder_state system32)
  syswow64_state=$(prefix_folder_state syswow64)
  if [ "$system32_state" = linked ]; then
    graphics_log "graphics DLL staging skipped: a prefix folder is a symlink"
    skip_backend_staging=1
    case "$backend" in dxmt|dxvk)
      if d3dmetal_engine; then backend=d3dmetal; else backend=wined3d; fi
      backend_from="$backend_from, fell back because a prefix folder is a symlink"
    esac
  fi
  if [ "$backend" = dxmt-builtin ]; then
    # An engine without lib/notproton-backends: undo what a DXMT launch did to dxgi.dll.
    if [ "$system32_state" = ok ] \
      && ! (prefix_folder system32 && { ! swap_pending dxgi.dll || stage_system_dxgi ""; }); then
      graphics_log "could not restore system32/dxgi.dll"
    fi
    return 0
  fi
  managed=$(managed_dlls)
  shipped=""
  case "$backend" in
    dxmt|dxvk) shipped=$({ backend_dlls "$backend_root/$backend/$np_win64"
      backend_dlls "$backend_root/$backend/i386-windows"; } | sort -u | tr '\n' ' ') ;;
  esac
  # The stub ships with dxmt here, 64-bit only: a 32-bit game keeps the builtin.
  d3d12_stub=""
  if dxmt_without_d3d12; then
    if [ -f "$backend_root/d3d12-stub/x86_64-windows/d3d12.dll" ]; then
      d3d12_stub=d3d12
      shipped="$shipped d3d12"
    else
      graphics_log "no d3d12-stub in this engine, Apple's d3d12 stays builtin under dxmt"
    fi
  fi
  staging_failed=0
  stub_left=0
  dxgi_builtin=0
  backend_warned=0
  backend_stamped=0
  if [ "$skip_backend_staging" = 0 ] && [ "${np_stamps_ready:-0}" = 1 ]; then
    stamp_key "$(backend_inputs)"
    if stamp_hit backend; then
      backend_stamped=1
      graphics_log "$backend DLLs in the prefix unchanged since the last good launch, not staged again"
    fi
  fi
  # A backend with i386 DLLs can't use a linked syswow64, decided before system32 changes.
  if [ "$skip_backend_staging:$backend_stamped:$syswow64_state" = 0:0:linked ]; then
    case "$backend" in dxmt|dxvk)
      if [ -n "$(backend_dlls "$backend_root/$backend/i386-windows")" ]; then
        graphics_log "graphics DLL staging skipped: syswow64 is a symlink"
        staging_failed=1
      fi
    esac
  fi
  for pair in "$np_win64:system32" i386-windows:syswow64; do
    [ "$skip_backend_staging:$backend_stamped:$staging_failed" = 0:0:0 ] || break
    folder=${pair##*:}
    if [ "$folder" = system32 ]; then state=$system32_state; else state=$syswow64_state; fi
    [ "$state" != missing ] || continue
    if [ "$state" = linked ]; then
      graphics_log "graphics DLL staging skipped: $folder is a symlink"
      backend_warned=1
      continue
    fi
    flags=$(stage_prefix_folder "${pair%%:*}" "$folder" | tr '\n' ' ')
    case " $flags " in *" failed "*) staging_failed=1 ;; esac
    case " $flags " in *" warned "*) backend_warned=1 ;; esac
    case " $flags " in *" builtin-dxgi "*) dxgi_builtin=1 ;; esac
    # Another launch is at work in the prefix, so nothing after this, nor the fallback, writes
    # there: putting Wine's DLLs back could take away the ones it just staged.
    case " $flags " in *" busy "*) prefix_busy=1 ;; esac
  done
  # d3d12 is managed only on a D3DMetal engine, so a stub left from before the engine's
  # D3DMetal was unlinked goes back to Wine's copy here.
  stub="$backend_root/d3d12-stub/x86_64-windows/d3d12.dll"
  if [ "$skip_backend_staging:$backend_stamped:$staging_failed:$system32_state" = 0:0:0:ok ] && ! d3dmetal_engine && [ -f "$stub" ] \
    && ! (prefix_folder system32 && { ! cmp -s "$stub" d3d12.dll || restore_stock_dll x86_64-windows d3d12 d3d12.dll; }); then
    backend_warned=1
    stub_left=1
    graphics_log "could not restore Wine's x86_64-windows/d3d12.dll in the prefix"
  fi
  if [ "$staging_failed" -eq 1 ]; then
    if d3dmetal_engine; then next=d3dmetal; else next=wined3d; fi
    graphics_log "$backend could not be staged, falling back to $next"
    backend=$next
    backend_from="$backend_from, fell back after staging failed"
    activate_backend
    return
  fi
  if [ "$skip_backend_staging:$backend_stamped:$backend_warned" = 0:0:0 ] && [ "${np_stamps_ready:-0}" = 1 ]; then
    stamp_key "$(backend_inputs)"
    stamp_put backend
  fi
  native=""
  builtin=""
  for name in $managed; do
    if [ "$name:$dxgi_builtin" = dxgi:1 ]; then
      builtin="${builtin:+$builtin,}dxgi"
      continue
    fi
    case " $shipped " in
      *" $name "*) native="${native:+$native,}$name" ;;
      *) builtin="${builtin:+$builtin,}$name" ;;
    esac
  done
  # Not managed on this engine, so without this Wine would load the stub.
  case "$stub_left:,$native,$builtin," in
    0:*|*,d3d12,*) ;;
    *) builtin="${builtin:+$builtin,}d3d12" ;;
  esac
  backend_overrides="${native:+$native=n,b}"
  [ -z "$builtin" ] || backend_overrides="${backend_overrides:+$backend_overrides;}$builtin=b"
  [ -z "$d3d12_stub" ] || graphics_log "d3d12 is d3d12-stub: dxmt has no Direct3D 12, so a game that tries it first falls back to Direct3D 11"
  # A linked Game Porting Toolkit can bring Apple's nvapi64 and nvngx (DLSS on MetalFX) into
  # lib/wine. An nvapi that answers sends some games down NVIDIA-only paths, so both stay
  # disabled unless the game's conf says NVAPI=1, and then only on D3DMetal, the only
  # backend they talk to.
  if d3dmetal_engine && [ -e "$CX_ROOT/lib/wine/x86_64-windows/nvapi64.dll" ]; then
    nv_dlls=nvapi64
    [ ! -e "$CX_ROOT/lib/wine/x86_64-windows/nvngx.dll" ] || nv_dlls="nvapi64,nvngx"
    if [ "$gamefix_nvapi" = 1 ] && [ "$backend" = d3dmetal ]; then
      # Apple's nvapi reports driver 561.09, which some games call out of date (Deadlock)
      # and hide DLSS for. nvapi-shim/ goes in front as a native nvapi64 and reports a newer
      # driver (NOTPROTON_NVAPI_DRIVER), passing everything else to Apple's nvapi.dll.
      # The shim reaches Apple's nvapi by its internal name nvapi.dll, which Wine only maps to
      # the lib/wine builtin when a builtin-marked placeholder of that name is in system32.
      if [ "$skip_backend_staging" = 0 ] && (prefix_folder system32 \
        && swap_put "$CX_ROOT/lib/wine/x86_64-windows/nvapi.dll" nvapi.dll \
        && swap_put "$backend_root/nvapi-shim/x86_64-windows/nvapi64.dll" nvapi64.dll); then
        backend_overrides="${backend_overrides:+$backend_overrides;}nvapi64=n,b"
        nv_dlls=${nv_dlls#nvapi64}
        nv_dlls=${nv_dlls#,}
      else
        graphics_log "nvapi-shim not staged, nvapi64 is Apple's own"
      fi
      [ -z "$nv_dlls" ] || backend_overrides="${backend_overrides:+$backend_overrides;}$nv_dlls=b"
      # D3DMetal reports an AMD adapter (0x1002) on its own, and games only offer DLSS on an
      # NVIDIA one. A D3DM_* value from a conf or the launch options wins.
      export D3DM_VENDOR_ID="${D3DM_VENDOR_ID:-0x10de}" D3DM_DEVICE_ID="${D3DM_DEVICE_ID:-0x2684}"
      export D3DM_DEVICE_DESCRIPTION="${D3DM_DEVICE_DESCRIPTION:-NVIDIA GeForce RTX 4090}"
      # Streamline loads an NGX core only when it is NVIDIA-signed; the engine's crypt32 and
      # wintrust answer for Apple's bridge from a signed Streamline module (ngx-signer-patch/).
      export NOTPROTON_NGX_SIGNER=1
      # wined3d (wined3d-patch/) reports this instead of its table's GeForce 8 era 31.0.13.4052,
      # which games read through d3d9 (Deadlock: driver warning, no async shader creation).
      export NOTPROTON_DRIVER_VERSION="${NOTPROTON_DRIVER_VERSION:-32.0.15.9541}"
      # DLSS frame generation wants hardware GPU scheduling; winecx's win32u reports it on
      # only for CX_ACTIVE_GRAPHICS_BACKEND=d3dmetal (CW HACK 24905). Opt-in: frank Whisky
      # #231 saw MetalFX frame interpolation on an M5 with D3DMetal 4.0b2 hang WindowServer.
      if [ "$gamefix_dlss_fg" = 1 ]; then
        export CX_ACTIVE_GRAPHICS_BACKEND=d3dmetal
        graphics_log "DLSS_FG=1: hardware GPU scheduling reported on for DLSS frame generation"
      fi
      graphics_log "NVAPI=1: $nv_dlls on, adapter $D3DM_VENDOR_ID:$D3DM_DEVICE_ID ($D3DM_DEVICE_DESCRIPTION)"
    else
      [ "$gamefix_nvapi" != 1 ] || graphics_log "NVAPI=1 not applied, $backend is not d3dmetal"
      backend_overrides="${backend_overrides:+$backend_overrides;}$nv_dlls=d"
    fi
  fi
  # Bridgeplay ARM64: DXMT's own nvngx (the DLSS switch, DXMT_ENABLE_NVEXT=1) is unsigned, so
  # Streamline loads it only when the engine's signer answers (ngx-signer-patch/arm64/).
  if [ "${np_arm64_engine:-0}" = 1 ] && [ "$backend" = dxmt ] && [ "${DXMT_ENABLE_NVEXT:-0}" = 1 ]; then
    export NOTPROTON_NGX_SIGNER=1
    graphics_log "DXMT_ENABLE_NVEXT=1: Streamline may load DXMT's nvngx"
  fi
  if [ "$backend" = d3dmetal ]; then
    if [ -n "${CX_GRAPHICS_BACKEND:-}" ] && [ "$CX_GRAPHICS_BACKEND" != d3dmetal ]; then
      graphics_log "CX_GRAPHICS_BACKEND=$CX_GRAPHICS_BACKEND replaced by d3dmetal"
    fi
    export CX_GRAPHICS_BACKEND=d3dmetal
  fi
}

# A copy some launch staged, from this engine's shim or another engine's build: every build
# carries the "rockstar-shim: " log prefix, which no other version.dll has.
rockstar_shim_copy() {
  [ -f "$2" ] && [ ! -L "$2" ] || return 1
  cmp -s "$1" "$2" || LC_ALL=C grep -qaF 'rockstar-shim: ' "$2"
}

# Puts the player's $2 back from $1. A dxgi.dll's note goes first, so it can never name the
# player's file; while one that would cannot be removed, the file stays in its backup.
rockstar_put_back() {
  case "$2" in */dxgi.dll)
    if ! rm -f "$2.bridgeplay-staged" 2>> "$log"; then
      sum=$(/usr/bin/shasum -a 256 "$1" 2>/dev/null | cut -d ' ' -f 1)
      [ -n "$sum" ] && ! grep -qxF -- "$sum" "$2.bridgeplay-staged" 2>/dev/null || return 1
    fi ;;
  esac
  mv "$1" "$2" 2>> "$log"
}

# DXVK's dxgi carries no such prefix and a player may copy the same release there by hand, so
# a dxgi.dll is ours only when its sha256 is one a launch noted beside it before staging. That
# also holds after an engine update changed dxgx.dll and on an engine without it.
rockstar_dxgi_copy() {
  [ -f "$1" ] && [ ! -L "$1" ] && [ -f "$1.bridgeplay-staged" ] && [ ! -L "$1.bridgeplay-staged" ] || return 1
  sum=$(/usr/bin/shasum -a 256 "$1" 2>/dev/null | cut -d ' ' -f 1)
  [ -n "$sum" ] && grep -qxF -- "$sum" "$1.bridgeplay-staged"
}

# Writes the sha256s after $1 to the note $1, one per line. Written aside and renamed over, so
# a link another user puts at the note's name is replaced, never written through, and a note
# another user wrote is still updated. A folder at that name fails it.
rockstar_note() {
  note=$1
  shift
  if rm -f "$note.$$" && (umask 022; set -C; printf '%s\n' "$@" > "$note.$$") \
    && { [ ! -L "$note" ] || rm -f "$note"; } && [ ! -d "$note" ] && mv -f "$note.$$" "$note"; then
    return 0
  fi
  rm -f "$note.$$" 2>/dev/null || true
  return 1
}

# Opens fd $1 on the lock file $2, created readable by every macOS user sharing the folder:
# read-write when it can be (some network volumes lock only a writable fd), else read-only.
# The exclusive create never makes a file through a link another user puts there, and a
# link is never opened. The checks make the exec certain to work, since a failed one ends
# the script. No `command exec`: after one, bash 3.2 spins forever on exit.
rockstar_shim_lock_fd() {
  [ -e "$2" ] || [ -L "$2" ] || (umask 022; set -C; : > "$2") 2>/dev/null || true
  [ -f "$2" ] && [ ! -L "$2" ] && [ -r "$2" ] || return 1
  if [ -w "$2" ]; then eval "exec $1>> \"\$2\""; else eval "exec $1< \"\$2\""; fi
}

# A launch that stages the shim holds an .inuse file in the game folder locked until it
# ends, so a launch by another macOS user sharing the folder can tell the shim is in use.
# Only lockf's EX_TEMPFAIL (75) means a holder; a file it cannot open or lock says nothing.
rockstar_shim_in_use() {
  for held in "$1"/.bridgeplay-rockstar-shim.*.inuse; do
    [ -f "$held" ] && [ ! -L "$held" ] || continue
    # The mark this launch holds itself says nothing about another one.
    [ "$held" != "${own_mark:-}" ] || continue
    rc=0
    /usr/bin/lockf -k -n -s -t 0 "$held" true 2>/dev/null || rc=$?
    [ "$rc" != 75 ] || return 0
  done
  return 1
}

# Stages, removes or restores version.dll in Social Club and the game folder, and DXVK's dxgi
# as dxgi.dll in Unreal's exe folder inside it when $dxgi_wanted is 1 (under the game folder's
# lock and in-use marks). The first lock
# is per macOS user. Several users can share the game folder, so it also gets a lock of its
# own, taken only when the folder has something of the shim's in it. A volume that cannot
# hold that lock falls back to the per-user one. Exits 3 when another launch held it.
rockstar_shim_folders() {
  (
    exec 6>> "$np_support/.rockstar-shim.lock" && /usr/bin/lockf -s -t 30 6 || exit 1
    game=${STEAM_COMPAT_INSTALL_PATH:-}
    lock="$game/.bridgeplay-rockstar-shim.lock"
    # Unreal's exe (GTA San Andreas DE's SanAndreas.exe) is not in the game folder's root.
    win64="$game/Gameface/Binaries/Win64"
    game_locked=0
    busy=0
    if [ -z "$game" ] || [ ! -d "$game" ]; then
      game=""
    elif [ "$shim_wanted" = 1 ] || [ -f "$lock" ] || [ -e "$game/version.dll.bridgeplay-orig" ] \
      || [ -L "$game/version.dll.bridgeplay-orig" ] || rockstar_shim_copy "$shim/version.dll" "$game/version.dll" \
      || [ -e "$win64/version.dll.bridgeplay-orig" ] || [ -L "$win64/version.dll.bridgeplay-orig" ] \
      || rockstar_shim_copy "$shim/version.dll" "$win64/version.dll" \
      || [ -e "$win64/dxgi.dll.bridgeplay-orig" ] || [ -L "$win64/dxgi.dll.bridgeplay-orig" ] \
      || rockstar_dxgi_copy "$win64/dxgi.dll"; then
      rc=1
      if rockstar_shim_lock_fd 7 "$lock"; then rc=0; /usr/bin/lockf -s -t 30 7 || rc=$?; fi
      if [ "$rc" = 0 ]; then
        game_locked=1
      elif [ "$rc" = 75 ]; then
        graphics_log "rockstar-shim: another launch holds the lock on $game, left alone"
        game=""
        busy=1
      else
        graphics_log "rockstar-shim: could not lock $game, only this macOS user's launches take turns there"
      fi
    else
      game=""
    fi
    [ -n "$game" ] || win64=""
    for dir in "$social_club" "$game" "$win64"; do
      [ -n "$dir" ] && [ -d "$dir" ] || continue
      for name in version.dll dxgi.dll; do
        src=$shim/version.dll
        want=$shim_wanted
        if [ "$name" = dxgi.dll ]; then
          # SanAndreas.exe imports dxgi.dll statically, so DXVK's goes beside it as dxgi.dll.
          [ "$dir" = "$win64" ] || continue
          src=$shim/dxgx.dll
          want=$dxgi_wanted
        elif [ "$dir" = "$win64" ]; then
          # The shim acts only in SocialClubHelper.exe and GTA5.exe, so the exe folder never
          # gets it: a mod loader's version.dll there keeps loading. One an earlier build
          # staged comes out.
          want=0
        fi
        target="$dir/$name"
        saved="$dir/$name.bridgeplay-orig"
        is_shim=0
        if [ "$name" = dxgi.dll ]; then
          ! rockstar_dxgi_copy "$target" || is_shim=1
          # The note names a copy that is no longer there.
          [ "$is_shim" = 1 ] || rm -f "$target.bridgeplay-staged" 2>/dev/null || true
        else
          ! rockstar_shim_copy "$src" "$target" || is_shim=1
        fi
        # A launch of an older build killed between claiming the backup name and the move
        # left it empty, with the game's own file still in place. One still claiming it now
        # made it moments ago.
        if [ -f "$saved" ] && [ ! -L "$saved" ] && [ ! -s "$saved" ] \
          && { [ -e "$target" ] || [ -L "$target" ]; } && [ "$is_shim" = 0 ] \
          && [ -n "$(find "$saved" -prune -mmin +1 2>/dev/null)" ]; then
          rm -f "$saved" 2>> "$log" && graphics_log "rockstar-shim: removed an empty $name.bridgeplay-orig from $dir"
        fi
        if [ "$want" = 1 ]; then
          moved=0
          if { [ -e "$target" ] || [ -L "$target" ]; } && [ "$is_shim" = 0 ]; then
            if [ -e "$saved" ] || [ -L "$saved" ]; then
              graphics_log "rockstar-shim: $dir has its own $name and a $name.bridgeplay-orig, both left alone"
              continue
            fi
            # One rename: a killed launch leaves the file under one name or the other, never
            # an empty backup. Without the folder's lock another user's launch could rename a
            # file over it, so then the game's own file stays.
            if { [ "$dir" != "$social_club" ] && [ "$game_locked" = 0 ]; } || ! mv "$target" "$saved" 2>> "$log"; then
              graphics_log "rockstar-shim: could not set aside the $name in $dir, left alone"
              continue
            fi
            moved=1
            graphics_log "rockstar-shim: moved the $name in $dir to $name.bridgeplay-orig"
          fi
          # DXVK's dxgi is noted before it is staged, along with the copy of ours it replaces,
          # so a launch killed at any point leaves every dxgi.dll of ours known as ours.
          old=""
          if [ "$name" = dxgi.dll ]; then
            sum=$(/usr/bin/shasum -a 256 "$src" 2>/dev/null | cut -d ' ' -f 1)
            [ "$is_shim" = 0 ] || old=$(/usr/bin/shasum -a 256 "$target" 2>/dev/null | cut -d ' ' -f 1)
            if [ -z "$sum" ] || ! rockstar_note "$target.bridgeplay-staged" "$sum" ${old:+"$old"} 2>> "$log"; then
              graphics_log "rockstar-shim: could not note the dxgi.dll to stage in $dir, left as it was"
              [ "$moved" = 0 ] || rockstar_put_back "$saved" "$target" || true
              continue
            fi
          fi
          if ! stage_backend_file "$src" "$target"; then
            graphics_log "rockstar-shim: could not stage $name into $dir"
            [ "$moved" = 0 ] || rockstar_put_back "$saved" "$target" || true
          elif [ "$dir" != "$social_club" ]; then
            # Other macOS users' launches read it too.
            chmod a+r "$target" 2>/dev/null || true
            # The copy it replaced is gone.
            [ -z "$old" ] || rockstar_note "$target.bridgeplay-staged" "$sum" 2>> "$log" || true
          fi
          continue
        fi
        # The in-use marks are in the game folder, also for the exe folder inside it.
        held_in=$dir
        [ "$dir" != "$win64" ] || held_in=$game
        if rockstar_shim_in_use "$held_in"; then
          graphics_log "rockstar-shim: another launch is using the $name in $dir, left alone"
          continue
        fi
        if [ "$is_shim" = 1 ]; then
          # The note goes only with the copy it names.
          rm -f "$target" 2>> "$log" && graphics_log "rockstar-shim: removed $name from $dir" \
            && rm -f "$target.bridgeplay-staged" 2>/dev/null || true
        fi
        if [ -e "$saved" ] || [ -L "$saved" ]; then
          if [ -e "$target" ] || [ -L "$target" ]; then
            graphics_log "rockstar-shim: $dir has a new $name, $name.bridgeplay-orig left alone"
          elif rockstar_put_back "$saved" "$target"; then
            graphics_log "rockstar-shim: put the $name in $dir back"
          fi
        fi
      done
    done
    [ "$busy" = 0 ] || exit 3
    exit 0
  )
}

# Rockstar Games Launcher and GTA V Legacy (ROCKSTAR_SHIM=1, rockstar-shim/): a version.dll
# next to SocialClubHelper.exe makes the launcher's CEF windows draw on winemac, and the one
# next to the game hands GTA5.exe DXVK's dxgi on the dxvk backend. Unreal's exe folder
# (SanAndreas.exe) gets only DXVK's dxgi as dxgi.dll, as the game imports it statically. A
# version.dll or dxgi.dll of the game's own (a mod loader) is moved to <name>.bridgeplay-orig
# first. Without the key, or on an engine without the shim, the staged copy is removed and
# that file put back, unless another launch is using the folder.
stage_rockstar_shim() {
  shim="$backend_root/rockstar-shim/x86_64-windows"
  social_club="$WINEPREFIX/drive_c/Program Files/Rockstar Games/Social Club"
  shim_wanted=0
  dxgi_wanted=0
  own_mark=""
  if [ "$gamefix_rockstar_shim" = 1 ] && [ "$verb" = waitforexitandrun ]; then
    [ ! -f "$shim/version.dll" ] || shim_wanted=1
    [ "$shim_wanted" = 0 ] || [ "$backend" != dxvk ] || [ ! -f "$shim/dxgx.dll" ] || dxgi_wanted=1
  elif [ "$gamefix_rockstar_shim" = 1 ]; then
    # Helpers (verb run) leave the game's files as they are.
    return 0
  fi
  # Held before staging, so no other launch can take the shim out between the two, and kept
  # from the game's launch, so it ends with this script. One per macOS user and prefix, so
  # two prefixes on one game each hold their own.
  if [ "$shim_wanted" = 1 ] && [ -d "${STEAM_COMPAT_INSTALL_PATH:-}" ]; then
    inuse="$STEAM_COMPAT_INSTALL_PATH/.bridgeplay-rockstar-shim.$(id -u)-$(printf '%s' "${STEAM_COMPAT_DATA_PATH:-}" | cksum | cut -d ' ' -f 1)"
    # A mark the previous launch of this prefix still holds while it shuts down sends this
    # launch to a second one.
    if { rockstar_shim_lock_fd 5 "$inuse.inuse" && /usr/bin/lockf -s -t 1 5; }; then
      own_mark="$inuse.inuse"
    elif { rockstar_shim_lock_fd 5 "$inuse-2.inuse" && /usr/bin/lockf -s -t 5 5; }; then
      own_mark="$inuse-2.inuse"
    else
      graphics_log "rockstar-shim: could not mark the game folder in use"
    fi
  fi
  # Launches that share a folder (two prefixes on one game) take turns, so one cannot undo
  # a move or a restore the other is making.
  folders=0
  rockstar_shim_folders || folders=$?
  [ "$folders" != 1 ] || graphics_log "rockstar-shim: could not take the lock, version.dll left as it is"
  if [ "$shim_wanted" = 0 ]; then
    [ "$gamefix_rockstar_shim" != 1 ] || graphics_log "rockstar-shim: not in this engine, ROCKSTAR_SHIM=1 does nothing"
    return 0
  fi
  # No shim of any build in the game folder, nothing there for other launches to leave
  # alone. A folder another launch is staging keeps the mark.
  win64=""
  [ -z "${STEAM_COMPAT_INSTALL_PATH:-}" ] || win64="$STEAM_COMPAT_INSTALL_PATH/Gameface/Binaries/Win64"
  [ "$folders" = 3 ] || rockstar_shim_copy "$shim/version.dll" "${STEAM_COMPAT_INSTALL_PATH:-}/version.dll" \
    || { [ -n "$win64" ] && rockstar_shim_copy "$shim/version.dll" "$win64/version.dll"; } \
    || { [ -n "$win64" ] && rockstar_dxgi_copy "$win64/dxgi.dll"; } || exec 5>&-
  gamefix_dlloverrides="${gamefix_dlloverrides:+$gamefix_dlloverrides;}version=n,b"
  # dxgx.dll is DXVK's dxgi under a name the backend's dxgi=b does not cover.
  if [ "$backend" = dxvk ] && [ -f "$shim/dxgx.dll" ]; then
    NOTPROTON_ROCKSTAR_DXGI="Z:$(printf '%s' "$shim/dxgx.dll" | tr / '\134')"
    export NOTPROTON_ROCKSTAR_DXGI
    graphics_log "rockstar-shim: GTA5.exe gets DXVK's dxgi"
  fi
  # An Unreal game links dxgi.dll statically: DXVK's copy beside its exe, native first. Only
  # when it is there (a user's own dxgi.dll left alone is not ours to load first).
  if [ "$dxgi_wanted" = 1 ] && [ -n "$win64" ] && rockstar_shim_copy "$shim/dxgx.dll" "$win64/dxgi.dll"; then
    gamefix_dlloverrides="${gamefix_dlloverrides:+$gamefix_dlloverrides;}dxgi=n,b"
    graphics_log "rockstar-shim: DXVK's dxgi staged beside the game exe, dxgi=n,b"
  fi
}

# Resolve a validated relative directory inside the physical game folder.
hwgl_shim_folder() {
  hwgl_real=$(cd "$1${2:+/$2}" 2>/dev/null && pwd -P) || return 1
  case "$hwgl_real/" in "$1/"*) printf '%s\n' "$hwgl_real" ;; *) return 1 ;; esac
}

# A recorded physical directory can change case, but must not be redirected by a symlink.
hwgl_shim_recorded_folder() {
  record_path="$1${2:+/$2}"
  while [ "$record_path" != "$1" ]; do
    [ ! -L "$record_path" ] || return 1
    record_path=${record_path%/*}
  done
  hwgl_shim_folder "$1" "$2"
}

# Find an alternate spelling so staging or restoration cannot shadow a user's DLL.
hwgl_shim_other_name() {
  for other in "$1"/[oO][pP][eE][nN][gG][lL]32.[dD][lL][lL]; do
    [ "$other" != "$1/opengl32.dll" ] || continue
    [ -e "$other" ] || [ -L "$other" ] || continue
    printf '%s\n' "${other##*/}"
    return 0
  done
  return 1
}

# File operations that never follow a link and never replace what is at the destination.
#   kind PATH       prints file, link, folder, other or none (lstat)
#   move FROM TO    rename(2) with RENAME_EXCL (renameatx_np): exit 3 if TO exists in any form,
#                   4 if the volume cannot (exFAT, FAT)
#   copy FROM TO    creates TO with O_EXCL|O_NOFOLLOW, mode 0644, and copies FROM into it
#   prefix FROM TO  exit 0 if FROM is a regular file whose bytes begin TO (a copy cut short)
#   replace FROM TO plain rename(2), for Bridgeplay's own record
hwgl_fs() {
  /usr/bin/perl -e '
    use Fcntl;
    my ($op, $from, $to) = @ARGV;
    if ($op eq "kind") {
      lstat($from);
      print -l _ ? "link" : -f _ ? "file" : -d _ ? "folder" : -e _ ? "other" : "none";
      exit 0;
    }
    if ($op eq "move") {
      exit 0 if syscall(488, -2, $from, -2, $to, 4) == 0;
      exit($!{EEXIST} ? 3 : $!{ENOTSUP} ? 4 : 1);
    }
    if ($op eq "copy") {
      sysopen(my $in, $from, O_RDONLY) or exit 1;
      sysopen(my $out, $to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0644) or exit($!{EEXIST} ? 3 : 1);
      chmod(0644, $out) or exit 1;
      while (1) {
        my $n = sysread($in, my $buf, 65536);
        defined $n or exit 1;
        last if $n == 0;
        (syswrite($out, $buf) // -1) == $n or exit 1;
      }
      close($out) or exit 1;
      exit 0;
    }
    if ($op eq "prefix") {
      lstat($from);
      -f _ or exit 1;
      sysopen(my $part, $from, O_RDONLY | O_NOFOLLOW) or exit 1;
      sysopen(my $whole, $to, O_RDONLY) or exit 1;
      while (1) {
        my $n = sysread($part, my $a, 65536);
        defined $n or exit 1;
        last if $n == 0;
        my $m = sysread($whole, my $b, $n);
        defined $m && $m == $n && $a eq $b or exit 1;
      }
      exit 0;
    }
    exit(rename($from, $to) ? 0 : 1) if $op eq "replace";
    exit 2;
  ' "$@"
}

# The SHA-256 of a regular file (never through a link): 1 if it is not $2, 2 if it can't be read.
hwgl_is() {
  [ "$(hwgl_fs kind "$1")" = file ] || return 1
  is_sum=$(/usr/bin/shasum -a 256 < "$1") || return 2
  [ "${is_sum%% *}" = "$2" ]
}

# Each folder's record, in the game folder, is the only account of what is Bridgeplay's there:
# line 1 is the folder, relative to the game folder; "backup <sha>" is the player's opengl32.dll
# set aside as opengl32.dll.bridgeplay-orig, "shim <sha>" the copy staged as opengl32.dll, and
# "move <from> <to> <sha>" the journal of a hwgl_swap that has not finished.
hwgl_record_load() {
  rec_backup="" rec_shim="" rec_move=""
  case "$(hwgl_fs kind "$record")" in
    none) return 0 ;;
    file) ;;
    *) return 1 ;;
  esac
  rec_backup=$(sed -n 's/^backup //p' "$record") && rec_shim=$(sed -n 's/^shim //p' "$record") \
    && rec_move=$(sed -n 's/^move //p' "$record")
}

# Replaces the record in one rename, or removes it once nothing in the folder is Bridgeplay's.
hwgl_record_save() {
  if [ -z "$rec_backup$rec_shim$rec_move" ]; then
    rm -f "$record" 2>> "$log"
    return
  fi
  record_tmp=$(mktemp "$record.XXXXXXXX") || return 1
  if { { printf '%s\n' "$rel" && { [ -z "$rec_backup" ] || printf 'backup %s\n' "$rec_backup"; } \
        && { [ -z "$rec_shim" ] || printf 'shim %s\n' "$rec_shim"; } \
        && { [ -z "$rec_move" ] || printf 'move %s\n' "$rec_move"; }; } > "$record_tmp" \
      && chmod a+r "$record_tmp" && hwgl_fs replace "$record_tmp" "$record"; } 2>> "$log"; then
    return 0
  fi
  rm -f "$record_tmp" 2>/dev/null || true
  return 1
}

# Called between the steps of a swap; the checks stop a launch there.
hwgl_swap_at() {
  :
}

# The path behind a swap's end $2 in folder $1.
hwgl_swap_path() {
  case "$2" in
    dll) printf '%s\n' "$1/opengl32.dll" ;;
    backup) printf '%s\n' "$1/opengl32.dll.bridgeplay-orig" ;;
    engine) printf '%s\n' "$hwgl_src" ;;
    none) ;;
    *) return 1 ;;
  esac
}

hwgl_swap_paths() {
  swap_x="$1/opengl32.dll.bridgeplay-swap"
  swap_from=$(hwgl_swap_path "$1" "$2") && swap_to=$(hwgl_swap_path "$1" "$3")
}

# hwgl_swap DIR FROM TO SHA moves one file in DIR: FROM is dll, backup or engine (a copy of
# $hwgl_src), TO is dll, backup or none. It writes the journal to the record, takes FROM to
# opengl32.dll.bridgeplay-swap, checks it is the regular file SHA, then renames it to TO (or
# removes it for none) and records who owns what. Every rename refuses an existing destination
# and none follows a link. Nothing is changed when anything is in the way. A launch killed at
# any step leaves the journal, and hwgl_recover finishes or undoes the move from it alone.
hwgl_swap() {
  hwgl_swap_paths "$1" "$2" "$3" || return 1
  [ -z "$rec_move" ] && [ "$(hwgl_fs kind "$swap_x")" = none ] && [ "$(hwgl_fs kind "$swap_from")" = file ] || return 1
  [ "$3" = none ] || [ "$(hwgl_fs kind "$swap_to")" = none ] || return 1
  [ "$3" != dll ] || ! hwgl_shim_other_name "$1" >/dev/null || return 1
  rec_move="$2 $3 $4"
  if ! hwgl_record_save; then
    rec_move=""
    return 1
  fi
  hwgl_swap_at journaled
  take=0
  if [ "$2" = engine ]; then
    hwgl_fs copy "$swap_from" "$swap_x" || take=$?
  else
    hwgl_fs move "$swap_from" "$swap_x" || take=$?
  fi
  [ "$take" != 4 ] || graphics_log "hwgl-shim: the volume of $1 cannot move files without replacing them, left alone"
  hwgl_swap_at taken
  hwgl_recover "$1" && [ "$swap_done" = 1 ]
}

# Puts the file at opengl32.dll.bridgeplay-swap back where the move took it from; a copy of
# the engine's shim is just dropped.
hwgl_swap_back() {
  if [ "$2" = engine ]; then
    rm -f "$swap_x" 2>> "$log" && return 0
  elif hwgl_fs move "$swap_x" "$swap_from"; then
    return 0
  fi
  graphics_log "hwgl-shim: could not put ${swap_from##*/} back in $1, kept as ${swap_x##*/}"
  return 1
}

# The swap name holds a file the move never took: the journal goes, the file stays, and the
# folder is left alone while it is there.
hwgl_swap_foreign() {
  graphics_log "hwgl-shim: ${swap_x##*/} in $1 is not Bridgeplay's, left alone"
  rec_move=""
  hwgl_record_save || true
}

# Finishes or undoes the move in the record's journal, using only the journal and what is at
# the three paths, so it can run any number of times. Without a journal the swap name must be
# free. Fails, leaving everything as it is, while a file can go neither forward nor back.
hwgl_recover() {
  swap_done=0
  swap_x="$1/opengl32.dll.bridgeplay-swap"
  x_kind=$(hwgl_fs kind "$swap_x") || return 1
  if [ -z "$rec_move" ]; then
    [ "$x_kind" = none ] && return 0
    graphics_log "hwgl-shim: ${swap_x##*/} in $1 is not Bridgeplay's, left alone"
    return 1
  fi
  # shellcheck disable=SC2086 # the journal is three words
  set -- "$1" $rec_move
  [ "$#" = 4 ] && hwgl_swap_paths "$1" "$2" "$3" || return 1
  if [ "$x_kind" = none ]; then
    # Nothing in flight: the move finished, or never took the file.
    if [ "$3" = none ]; then
      is=0
      hwgl_is "$swap_from" "$4" || is=$?
      case "$is" in 0) ;; 1) swap_done=1 ;; *) return 1 ;; esac
    else
      ! hwgl_is "$swap_to" "$4" || swap_done=1
    fi
  else
    is=0
    [ "$x_kind" = file ] && hwgl_is "$swap_x" "$4" || is=$?
    if [ "$is" != 0 ] && [ "$2" = engine ]; then
      # A copy cut short is a prefix of the shim and goes; anything else was never Bridgeplay's.
      # On an engine without that shim (switched after a killed launch) only the journal can
      # tell: it was written while the swap name was free, and the copy creates it exclusively.
      if [ "$is" != 1 ] || { hwgl_is "$swap_from" "$4" && ! hwgl_fs prefix "$swap_x" "$swap_from"; }; then
        hwgl_swap_foreign "$1"
        return 1
      fi
      rm -f "$swap_x" 2>> "$log" || return 1
    elif [ "$is" != 0 ]; then
      if [ "$is" = 1 ] && hwgl_is "$swap_from" "$4"; then
        # The file is still where the move started, so the swap name was never its.
        hwgl_swap_foreign "$1"
        return 1
      fi
      # The file taken changed before it was taken: it goes back.
      [ "$is" = 1 ] && hwgl_swap_back "$1" "$2" || return 1
    elif [ "$3" = none ]; then
      rm -f "$swap_x" 2>> "$log" || return 1
      swap_done=1
    else
      hwgl_swap_at placing
      if { [ "$3" != dll ] || ! hwgl_shim_other_name "$1" >/dev/null; } && hwgl_fs move "$swap_x" "$swap_to"; then
        swap_done=1
      else
        hwgl_swap_back "$1" "$2" || return 1
      fi
    fi
  fi
  hwgl_swap_at placed
  if [ "$swap_done" = 1 ]; then
    case "$2-$3" in
      dll-none) rec_shim="" ;;
      dll-backup) rec_backup=$4 ;;
      engine-dll) rec_shim=$4 ;;
      backup-dll) rec_backup="" ;;
    esac
  fi
  rec_move=""
  hwgl_record_save
}

# Is opengl32.dll in $1 spelled exactly so? A case-insensitive lookup also finds OpenGL32.DLL.
hwgl_shim_exact() {
  for candidate in "$1"/[oO][pP][eE][nN][gG][lL]32.[dD][lL][lL]; do
    [ "$candidate" != "$1/opengl32.dll" ] || return 0
  done
  return 1
}

# Takes Bridgeplay's copy out of $1 and puts the player's back; the record ($record, for $rel)
# goes once nothing there is Bridgeplay's, and stays while something cannot be undone yet.
hwgl_shim_unstage() {
  [ -r "$1" ] && hwgl_record_load && hwgl_recover "$1" || return 1
  if [ -n "$rec_shim" ] && hwgl_shim_exact "$1"; then
    is=0
    hwgl_is "$1/opengl32.dll" "$rec_shim" || is=$?
    case "$is" in
      0)
        hwgl_swap "$1" dll none "$rec_shim" || return 1
        graphics_log "hwgl-shim: removed opengl32.dll from $1" ;;
      1) ;;
      *) return 1 ;;
    esac
  fi
  # Whatever is at opengl32.dll now is not Bridgeplay's.
  rec_shim=""
  if [ -n "$rec_backup" ]; then
    is=0
    hwgl_is "$1/opengl32.dll.bridgeplay-orig" "$rec_backup" || is=$?
    if [ "$is" = 1 ] && [ "$(hwgl_fs kind "$1/opengl32.dll.bridgeplay-orig")" = none ]; then
      rec_backup=""
    elif [ "$is" != 0 ]; then
      graphics_log "hwgl-shim: could not verify the backup in $1, left alone"
      hwgl_record_save
      return 1
    elif hwgl_shim_other_name "$1" >/dev/null || ! hwgl_swap "$1" backup dll "$rec_backup"; then
      graphics_log "hwgl-shim: $1 has a new opengl32.dll, opengl32.dll.bridgeplay-orig left alone"
      hwgl_record_save
      return 1
    else
      graphics_log "hwgl-shim: put the opengl32.dll in $1 back"
    fi
  fi
  hwgl_record_save
}

# Run under the game-folder lock. Check all other launches and remove expired marks.
hwgl_shim_in_use() {
  active=1
  for held in "$hwgl_root"/.bridgeplay-hwgl-shim.inuse.*; do
    [ "$held" != "$hwgl_mark" ] && [ -f "$held" ] && [ ! -L "$held" ] || continue
    rc=0
    (rockstar_shim_lock_fd 4 "$held" && /usr/bin/lockf -s -t 0 4) 2>/dev/null || rc=$?
    case "$rc" in
      0) rm -f "$held" 2>/dev/null || true ;;
      75) active=0 ;;
      *) active=0; graphics_log "hwgl-shim: could not probe $held" ;;
    esac
  done
  return "$active"
}

# Runs in a subshell with the shared game-folder lock held by the caller.
hwgl_shim_prepare() {
  dir=""
  record=""
  if [ "$hwgl_wanted" = 1 ]; then
    if dir=$(hwgl_shim_folder "$hwgl_root" "$gamefix_hwgl_dir"); then
      rel=${dir#"$hwgl_root"}
      rel=${rel#/}
      [ -z "$rel" ] || [ -z "$(gamefix_reason HWGL_SHIM_DIR "$rel")" ] || return 1
      record_key=$(printf '%s' "$rel" | /usr/bin/shasum -a 256) || return 1
      record="$hwgl_root/.bridgeplay-hwgl-shim.${record_key%% *}.record"
    else
      dir=""
      graphics_log "hwgl-shim: $gamefix_hwgl_dir is not a folder inside $hwgl_root, left alone"
    fi
  fi
  in_use=0
  if hwgl_shim_in_use; then in_use=1; fi
  for old_record in "$hwgl_root"/.bridgeplay-hwgl-shim.*.record; do
    [ "$old_record" != "$record" ] && [ -f "$old_record" ] && [ ! -L "$old_record" ] || continue
    old_rel=$(sed -n 1p "$old_record") || continue
    [ -z "$old_rel" ] || [ -z "$(gamefix_reason HWGL_SHIM_DIR "$old_rel")" ] || continue
    old_dir=$(hwgl_shim_recorded_folder "$hwgl_root" "$old_rel") || continue
    if [ "$old_dir" = "$dir" ]; then
      [ -e "$record" ] || record=$old_record
    elif [ "$in_use" = 0 ]; then
      # shellcheck disable=SC2030 # the subshell keeps the old record from replacing this one
      (record=$old_record rel=$old_rel; hwgl_shim_unstage "$old_dir") || true
    fi
  done
  # shellcheck disable=SC2031 # record is this folder's, set before the loop
  [ -n "$record" ] && [ -r "$dir" ] && hwgl_record_load || return 1
  if [ "$in_use" = 1 ]; then
    [ -z "$rec_move" ] || return 1
  elif ! hwgl_recover "$dir"; then
    return 1
  fi
  target="$dir/opengl32.dll"
  saved="$target.bridgeplay-orig"
  if other_name=$(hwgl_shim_other_name "$dir"); then
    graphics_log "hwgl-shim: $dir has its own $other_name, left alone"
    return 1
  fi
  hwgl_sum=$(/usr/bin/shasum -a 256 < "$hwgl_src") || return 1
  hwgl_sum=${hwgl_sum%% *}
  target_kind=$(hwgl_fs kind "$target") || return 1
  ours=0
  if [ "$target_kind" = file ] && [ -n "$rec_shim" ]; then
    is=0
    hwgl_is "$target" "$rec_shim" || is=$?
    case "$is" in 0) ours=1 ;; 1) ;; *) return 1 ;; esac
    [ "$ours" = 0 ] || [ "$rec_shim" != "$hwgl_sum" ] || return 0
  fi
  case "$target_kind" in
    none|file) ;;
    *) graphics_log "hwgl-shim: $dir has a $target_kind at opengl32.dll, left alone"; return 1 ;;
  esac
  saved_kind=$(hwgl_fs kind "$saved") || return 1
  if [ "$saved_kind" != none ] && { [ -z "$rec_backup" ] || ! hwgl_is "$saved" "$rec_backup"; }; then
    graphics_log "hwgl-shim: $dir has an unverified opengl32.dll.bridgeplay-orig, left alone"
    return 1
  fi
  original_sum=""
  if [ "$target_kind" = file ] && [ "$ours" = 0 ]; then
    if [ "$saved_kind" != none ]; then
      graphics_log "hwgl-shim: $dir has its own opengl32.dll and an opengl32.dll.bridgeplay-orig, both left alone"
      return 1
    fi
    original_sum=$(/usr/bin/shasum -a 256 < "$target") || return 1
    original_sum=${original_sum%% *}
    # A copy of this shim that Bridgeplay did not stage is the player's: never claimed.
    [ "$original_sum" != "$hwgl_sum" ] || return 1
  fi
  if [ "$in_use" = 1 ]; then
    graphics_log "hwgl-shim: another launch is using the shim in $hwgl_root, left alone"
    return 1
  fi
  if [ "$ours" = 1 ] && ! hwgl_swap "$dir" dll none "$rec_shim"; then
    graphics_log "hwgl-shim: could not replace the older shim in $dir, left alone"
    return 1
  fi
  if [ -n "$original_sum" ] && ! hwgl_swap "$dir" dll backup "$original_sum"; then
    graphics_log "hwgl-shim: could not set aside the opengl32.dll in $dir, left alone"
    return 1
  fi
  if ! hwgl_swap "$dir" engine dll "$hwgl_sum"; then
    graphics_log "hwgl-shim: could not stage opengl32.dll into $dir"
    # The player's DLL, set aside now or by a launch that stopped, goes back.
    if [ -n "$rec_backup" ] && [ -z "$rec_move" ]; then
      hwgl_swap "$dir" backup dll "$rec_backup" || true
    fi
    return 1
  fi
  graphics_log "hwgl-shim: staged opengl32.dll into $dir"
}

stage_hwgl_shim() {
  # Helpers (verb run) leave the game's files as they are.
  [ "$verb" = waitforexitandrun ] || return 0
  hwgl_game=${STEAM_COMPAT_INSTALL_PATH:-}
  [ -n "$hwgl_game" ] && [ -d "$hwgl_game" ] || return 0
  hwgl_src="$backend_root/hwgl-shim/i386-windows/opengl32.dll"
  hwgl_wanted=0
  if [ "$gamefix_hwgl_shim" = 1 ]; then
    if [ -f "$hwgl_src" ]; then
      hwgl_wanted=1
    else
      graphics_log "hwgl-shim: not in this engine, HWGL_SHIM=1 does nothing"
    fi
  fi
  if [ -z "$gamefix_hwgl_shim$gamefix_hwgl_dir" ]; then
    set -- "$hwgl_game"/.bridgeplay-hwgl-shim.*.record
    # A launch that loads its own opengl32 is still marked in use, so another account
    # enabling the shim can't swap the DLL while this one starts.
    case ";$gamefix_dlloverrides;${WINEDLLOVERRIDES:-};" in
      *opengl32*) ;;
      *) [ -e "$1" ] || [ -L "$1" ] || return 0 ;;
    esac
  fi
  if [ ! -x /usr/bin/perl ]; then
    graphics_log "hwgl-shim: needs /usr/bin/perl to move files safely, left alone"
    return 0
  fi
  hwgl_root=$(cd "$hwgl_game" 2>/dev/null && pwd -P) || return 0
  hwgl_lock="$hwgl_root/.bridgeplay-hwgl-shim.lock"
  # Some network volumes require a writable lock descriptor for every user.
  (umask 000; set -C; : > "$hwgl_lock") 2>/dev/null || true
  if ! rockstar_shim_lock_fd 7 "$hwgl_lock" || ! /usr/bin/lockf -s -t 30 7; then
    exec 7>&-
    graphics_log "hwgl-shim: could not lock $hwgl_game, left alone"
    return 0
  fi
  if ! hwgl_mark=$(mktemp "$hwgl_root/.bridgeplay-hwgl-shim.inuse.XXXXXXXX") \
    || ! chmod a+rw "$hwgl_mark" || ! rockstar_shim_lock_fd 6 "$hwgl_mark" \
    || ! /usr/bin/lockf -s -t 0 6; then
    [ -z "$hwgl_mark" ] || rm -f "$hwgl_mark" 2>/dev/null || true
    hwgl_mark=""
    exec 6>&- 7>&-
    graphics_log "hwgl-shim: could not mark $hwgl_game in use"
    return 0
  fi
  if (hwgl_shim_prepare); then
    gamefix_dlloverrides="${gamefix_dlloverrides:+$gamefix_dlloverrides;}opengl32=n,b"
    graphics_log "hwgl-shim: opengl32.dll beside the game exe, opengl32=n,b"
  fi
  exec 7>&-
}

# Copies of int2e-shim's version.dll are recognized by the "int2e-shim: " tag.
int2e_shim_copy() {
  [ -f "$2" ] && [ ! -L "$2" ] || return 1
  { [ -f "$1" ] && cmp -s "$1" "$2"; } || LC_ALL=C grep -qaF 'int2e-shim: ' "$2"
}

# Stage int2e-shim as system32/version.dll (with version=n,b) when INT2E_SHIM=1, and
# restore Wine's stock version.dll when disabled, skipped, or missing from the engine.
stage_int2e_shim() {
  [ "$verb" = waitforexitandrun ] && [ -n "$WINEPREFIX" ] || return 0
  src="$backend_root/int2e-shim/x86_64-windows/version.dll"
  stock="$CX_ROOT/lib/wine/x86_64-windows/version.dll"
  dst="$WINEPREFIX/drive_c/windows/system32/version.dll"
  # BRIDGEPLAY_INT2E_SHIM in launch options is mapped to NOTPROTON_INT2E_SHIM earlier in the script.
  want_int2e=${NOTPROTON_INT2E_SHIM:-$gamefix_int2e_shim}

  if [ "$gamefix_rockstar_shim" = 1 ]; then
    if [ "$want_int2e" = 1 ]; then
      graphics_log "int2e-shim: skipped because ROCKSTAR_SHIM=1"
    fi
    want_int2e=0
  fi

  if [ "$want_int2e" = 1 ] && [ ! -f "$src" ]; then
    graphics_log "int2e-shim: not in this engine, skipping staging"
    want_int2e=0
  fi

  if [ "$want_int2e" = 1 ] && { [ ! -f "$stock" ] || [ -L "$stock" ]; }; then
    graphics_log "int2e-shim: cannot stage without a restorable stock version.dll"
    return 0
  fi

  if [ "$want_int2e" = 1 ]; then
    [ -d "${dst%/*}" ] || return 0
    is_safe=0
    if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
      is_safe=1
    elif int2e_shim_copy "$src" "$dst"; then
      is_safe=1
    elif [ -f "$dst" ] && [ ! -L "$dst" ]; then
      if { [ -f "$stock" ] && cmp -s "$stock" "$dst"; } \
        || [ "$(dd if="$dst" bs=1 skip=64 count=16 2>/dev/null)" = "Wine builtin DLL" ]; then
        is_safe=1
      fi
    fi
    if [ "$is_safe" != 1 ]; then
      graphics_log "int2e-shim: system32/version.dll is not Wine's builtin, left alone"
      return 0
    fi
    if stage_backend_file "$src" "$dst"; then
      gamefix_dlloverrides="${gamefix_dlloverrides:+$gamefix_dlloverrides;}version=n,b"
      graphics_log "int2e-shim: staged version.dll into system32, version=n,b"
    else
      graphics_log "int2e-shim: could not stage version.dll into system32"
    fi
  elif int2e_shim_copy "$src" "$dst"; then
    # Keep the staged shim if stock restoration fails: system32 must always hold a version.dll.
    if [ ! -f "$stock" ] || [ -L "$stock" ]; then
      graphics_log "int2e-shim: no stock version.dll in this engine, the staged copy is left in system32"
    elif stage_backend_file "$stock" "$dst"; then
      graphics_log "int2e-shim: restored stock version.dll in system32"
    else
      graphics_log "int2e-shim: could not restore stock version.dll, the staged copy is left in system32"
    fi
  fi
}

record_backend() {
  [ -n "$STEAM_COMPAT_DATA_PATH" ] || return 0
  record="$STEAM_COMPAT_DATA_PATH/notproton-backend"
  [ ! -L "$record" ] || return 0
  previous=$(backend_record) || previous=""
  if [ -n "$previous" ] && [ "$previous" != "$backend" ]; then
    graphics_log "backend switched from $previous to $backend"
  fi
  if ! { printf '%s\n%s\n' "$backend" "$backend_from" > "$record.new" \
    && mv -f "$record.new" "$record"; } 2>/dev/null; then
    rm -f "$record.new" 2>/dev/null || true
    graphics_log "could not record the backend in $record"
  fi
}

# The files (f) and folders (d) in folder $1, lowercased, one "f name" or "d name" per line.
ml_list() {
  for ml_entry in "$1"/*; do
    if [ -f "$ml_entry" ]; then printf 'f %s\n' "${ml_entry##*/}"
    elif [ -d "$ml_entry" ]; then printf 'd %s\n' "${ml_entry##*/}"
    fi
  done | tr '[:upper:]' '[:lower:]'
}

# Whether ml_list's listing in ml_names has a file (f) or folder (d) named $2, in any case.
ml_is() {
  case "$ml_names" in *"
$1 $2
"*) return 0 ;; esac
  return 1
}

# A mod loader is a proxy DLL beside the game that Wine passes over for its own builtin. A
# proxy gets n,b only beside its loader's own files, so a DLL the game ships stays as it is.
# dxgi and d3d11 belong to the backend and are never touched. Names match in any case, as
# Windows does, so WinHttp.dll and bepinex/ count on a case-sensitive volume too. One listing
# of the folder and, when a proxy is there, one glob for .asi files per folder.
mod_loader_dir() {
  ml_found=""
  ml_names="
$(ml_list "$1")
"
  for ml_name in winhttp version dinput8; do
    case " $ml_seen " in *" $ml_name "*) continue ;; esac
    if ml_is f "$ml_name.dll"; then ml_found="$ml_found $ml_name"; fi
  done
  [ -n "$ml_found" ] || return 0
  ml_asi=0
  for ml_dir in "$1" "$1"/[sS][cC][rR][iI][pP][tT][sS] "$1"/[pP][lL][uU][gG][iI][nN][sS]; do
    for ml_file in "$ml_dir"/*.[aA][sS][iI]; do
      if [ -f "$ml_file" ]; then ml_asi=1; break 2; fi
    done
  done
  ml_any=0
  for ml_name in $ml_found; do
    ml_loader=""
    case $ml_name in
      winhttp|version)
        if ml_is d bepinex; then ml_loader=BepInEx
        elif ml_is f doorstop_config.ini; then ml_loader="Unity Doorstop"
        elif ml_is d melonloader; then ml_loader=MelonLoader
        fi ;;
      dinput8)
        if ml_is f scripthookv.dll || ml_is f scripthookrdr2.dll; then ml_loader="Script Hook"; fi ;;
    esac
    [ -n "$ml_loader" ] || [ "$ml_asi" = 0 ] || ml_loader="an ASI loader"
    if [ -z "$ml_loader" ]; then
      gamefix_log "mod loader: $ml_name.dll in $1 matches no known loader, left to Wine's default"
      continue
    fi
    ml_seen="$ml_seen $ml_name" ml_any=1
    case ";$gamefix_dlloverrides;" in
      *[\;,]"$ml_name"[=,]*)
        gamefix_log "mod loader: $ml_loader in $1, $ml_name already set by DLLOVERRIDES or a shim"
        continue ;;
    esac
    ml_overrides="${ml_overrides:+$ml_overrides;}$ml_name=n,b"
    gamefix_log "mod loader: $ml_loader in $1, $ml_name=n,b"
  done
  [ "$ml_any" = 1 ] || return 0
  for ml_name in dxgi d3d11; do
    ! ml_is f "$ml_name.dll" || gamefix_log "mod loader: $ml_name.dll in $1 left to the ${backend:-engine} backend"
  done
}

# Before the conf's DLLOVERRIDES, so a conf and the launch options still win per DLL.
# BRIDGEPLAY_MOD_LOADERS=0 or MOD_LOADERS=0 in a conf turns it off.
detect_mod_loaders() {
  [ "$verb" = waitforexitandrun ] && [ -f "$1" ] || return 0
  case "$1" in */*) ;; *) return 0 ;; esac
  if [ "${NOTPROTON_MOD_LOADERS:-1}" = 0 ]; then
    gamefix_log "mod loader: detection off (MOD_LOADERS=0)"
    return 0
  fi
  ml_seen="" ml_overrides=""
  mod_loader_dir "${1%/*}"
  # A launcher in the install folder starting a game below it: the folder itself too.
  if [ -n "${STEAM_COMPAT_INSTALL_PATH:-}" ] && [ "$STEAM_COMPAT_INSTALL_PATH" != "${1%/*}" ] \
    && [ -d "$STEAM_COMPAT_INSTALL_PATH" ]; then
    mod_loader_dir "$STEAM_COMPAT_INSTALL_PATH"
  fi
  [ -z "$ml_overrides" ] || gamefix_dlloverrides="$ml_overrides${gamefix_dlloverrides:+;$gamefix_dlloverrides}"
}

# Keep wineboot's add-on defaults below explicit gamefix and launch overrides.
compose_dll_overrides() {
  composed=${np_addon_overrides:-}
  for part in "$backend_overrides" "$gamefix_dlloverrides" "${np_launch_overrides-${WINEDLLOVERRIDES:-}}"; do
    [ -n "$part" ] || continue
    composed="${composed:+$composed;}$part"
  done
  [ -z "$composed" ] || export WINEDLLOVERRIDES="$composed"
}

load_gamefixes || true

# Apply engine defaults and exclusions to the merged settings.
np_dropped=""
if [ "${wine_unix##*/}" = aarch64-unix ]; then
  if [ "${CX_GRAPHICS_BACKEND:-}" = d3dmetal ]; then
    unset -v CX_GRAPHICS_BACKEND
    np_dropped="CX_GRAPHICS_BACKEND=d3dmetal"
  fi
  for name in $(env | LC_ALL=C sed -nE 's/^(D3DM_[A-Z0-9_]*|ROSETTA_ADVERTISE_AVX)=.*/\1/p' | LC_ALL=C sort); do
    unset -v "$name"
    np_dropped="$np_dropped${np_dropped:+ }$name"
  done
  fex_from=environment
  [ -n "${FEX_X87REDUCEDPRECISION+x}" ] || fex_from=default
  export FEX_X87REDUCEDPRECISION="${FEX_X87REDUCEDPRECISION-1}"
else
  avx_from=environment
  [ -n "$ROSETTA_ADVERTISE_AVX" ] || avx_from=default
  export ROSETTA_ADVERTISE_AVX="${ROSETTA_ADVERTISE_AVX:-1}"
fi
[ -z "$np_dropped" ] || echo "ignored on arm64 Wine: $np_dropped" >> "$log" 2>&1 || true

# The in-game sidebar writes its picks to quick-settings/<app_id>.conf. Steam's own JS
# normally carries them into Steam launch options a few seconds later, but that poller only
# runs once the Compatibility or Settings page module has evaluated, so a session where the
# user never visits either page leaves the file on disk. Promote any still-pending change
# over the launch options for this run so the pick takes effect whether or not the poller
# came, and leave the file in place so another relaunch in the same situation gets the
# same value; the Steam JS poller unlinks it once it runs, and the gamefixes mirror the
# sidebar writes beside this file gives persistence after that happens. Only applied on a
# real game launch (waitforexitandrun), so the Steam helpers that also run compat_run.sh
# do not steal the pending change. The regular file check keeps a fifo or socket at this
# name from stalling the read, and symlinks at the path are refused.
consume_sidebar_quick_settings() {
  case "$app_id" in ''|0) return 0 ;; esac
  [ "${verb:-}" = waitforexitandrun ] || return 0
  qs_file="$np_support/quick-settings/$app_id.conf"
  [ -f "$qs_file" ] || return 0
  qs_mode=$(stat -f %HT "$qs_file" 2>/dev/null)
  if [ "$qs_mode" != "Regular File" ]; then
    gamefix_log "quick-settings conf $qs_file is not a regular file ($qs_mode), left in place"
    return 0
  fi
  if [ ! -r "$qs_file" ] || [ "$(stat -f %z "$qs_file" 2>/dev/null || echo 0)" -gt 4096 ]; then
    gamefix_log "quick-settings conf $qs_file is unreadable or over 4 KiB, left in place"
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    while :; do case "$line" in [[:space:]]*) line=${line#?} ;; *) break ;; esac; done
    while :; do case "$line" in *[[:space:]]) line=${line%?} ;; *) break ;; esac; done
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*}
    case "$key" in
      BRIDGEPLAY_FPS_LIMIT|BRIDGEPLAY_FPS_LIMIT_OFF|BRIDGEPLAY_PERF_OVERLAY|BRIDGEPLAY_SCALING_FILTER)
        key=${key#BRIDGEPLAY_} ;;
      *) continue ;;
    esac
    value=${line#*=}
    reason=$(gamefix_reason "$key" "$value")
    if [ -n "$reason" ]; then
      gamefix_log "quick-settings $key=$value rejected: $reason"
      continue
    fi
    # Last write wins: the sidebar's pick overrides launch options for this session.
    export "NOTPROTON_$key=$value"
    gamefix_log "applied NOTPROTON_$key=$value from the sidebar's quick-settings"
  done < "$qs_file"
}

# A failure (unlikely, but a poller rename between the check and the read could trip it)
# must never abort the launch.
consume_sidebar_quick_settings || true

# Steam gives every non-Steam shortcut a game ID ending in 0x02000000.
shortcut_game_id() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 20 ] || return 1
  high=0
  low="$1"
  if [ "${#1}" -gt 10 ]; then
    high="${1%??????????}"
    low="${1#"$high"}"
  fi
  high="${high#"${high%%[!0]*}"}"
  low="${low#"${low%%[!0]*}"}"
  [ $(( (${high:-0} % 4294967296 * 1410065408 + ${low:-0}) % 4294967296 )) = 33554432 ]
}

# Steam does not set SteamAppId or SteamGameId for helpers like the install-script
# evaluator. If they are set, SteamAPI_Init registers the helper as the running game so the
# real launch fails with AppError_16. Not applicable to non-Steam shortcuts, which come in
# as waitforexitandrun.
case "$verb" in
  waitforexitandrun)
    # Some games are poorly engineered and treat a shortcut's SteamAppID as if it were a real
    # Steam appid. Those games immediately fail Steam ownership checks rather than looking
    # inward and realizing that the actual game build that is running is a version that was
    # sold outside of Steam and that the applicable ownership checks should be performed (not
    # the Steam ones). Rockstar: do better?
    if shortcut_game_id "$SteamGameId"; then
      unset SteamAppId
    else
      [ -n "$SteamAppId" ] || export SteamAppId="$app_id"
    fi
    [ -n "$SteamGameId" ] || export SteamGameId="$app_id"
    ;;
esac

prefix_machine() {
  dll="$WINEPREFIX/drive_c/windows/system32/ntdll.dll"
  [ -f "$dll" ] || return 1
  off=$(od -A n -t u4 -j 60 -N 4 "$dll" 2>/dev/null | tr -d ' ')
  case "$off" in ''|*[!0-9]*) return 1 ;; esac
  sig=$(od -A n -t x1 -j "$off" -N 4 "$dll" 2>/dev/null | tr -d ' \n')
  [ "$sig" = 50450000 ] || return 1
  od -A n -t x2 -j "$((off + 4))" -N 2 "$dll" 2>/dev/null | tr -d ' \n'
}

tool_name() {
  case "$1" in
    aa64) printf 'FEX' ;;
    8664) printf 'Rosetta' ;;
    *) printf '32-bit' ;;
  esac
}

# CrossOver's previews are versioned by date, which reads as a release without the word.
preview_name() {
  case "$1" in
    # The date keeps its spaces and the arch its hyphen, but the dialog may only wrap
    # before the version, never inside it.
    "CrossOver 20"[0-9][0-9]" "*)
      printf 'CrossOver Preview %s' "$(printf '%s' "${1#CrossOver }" \
        | sed "s/ /$(printf '\302\240')/g; s/-/$(printf '\342\200\221')/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}

# Tool names already end in the arch, which the sentence names on its own.
running_name() {
  run_name=$1
  case "$run_name" in *" - Rosetta" | *" - FEX") run_name=${run_name% - *} ;; *" (FEX)") run_name=${run_name% (FEX)} ;; esac
  alert_text "{1}, running through {2}" "$(preview_name "$run_name")" "$2"
}

# The player's language for alerts: Bridgeplay's own language setting, else the Mac's first
# language the alerts have, else English, as the app picks its own. Asked once per launch.
alert_language() {
  [ -z "${np_alert_lang:-}" ] || return 0
  np_alert_lang=en
  for al_domain in com.bridgeplay.Bridgeplay -g; do
    al_pick=$(defaults read "$al_domain" AppleLanguages 2>/dev/null 7>&- 8>&- 9>&- |
      tr -d ' \t",()' | tr '[:upper:]_' '[:lower:]-' | while IFS= read -r al_line; do
        case "$al_line" in
          (en | en-*) echo en ;;
          (it | it-*) echo it ;;
          (ru | ru-*) echo ru ;;
          (zh-hans | zh-hans-* | zh-cn | zh-sg) echo zh-Hans ;;
          (*) continue ;;
        esac
        break
      done) || al_pick=""
    [ -z "$al_pick" ] || { np_alert_lang=$al_pick; return 0; }
  done
}

# alert_text <English> [arg...]: the text in the player's language, from the table the dylib
# writes beside this script (taken from the app's catalogue), else the English. {1} to {9}
# become the args, in one pass, so an arg is never read as a placeholder.
alert_text() {
  alert_language
  at_text=""
  at_table="${np_tool_dir:-}/bridgeplay-alerts.tsv"
  if [ "$np_alert_lang" != en ] && [ -f "$at_table" ]; then
    at_text=$(AT_LANG=$np_alert_lang AT_KEY=$1 LC_ALL=C awk -F '\t' \
      '$1 == ENVIRON["AT_LANG"] && $2 == ENVIRON["AT_KEY"] { gsub(/\\n/, "\n", $3); print $3; exit }' \
      "$at_table" 2>/dev/null 7>&- 8>&- 9>&-) || at_text=""
  fi
  [ -n "$at_text" ] || at_text=$1
  shift
  at_out=""
  while :; do
    case "$at_text" in *"{"[1-9]"}"*) ;; *) break ;; esac
    at_pre=${at_text%%"{"[1-9]"}"*}
    at_text=${at_text#"$at_pre"}
    at_n=${at_text#"{"}
    at_n=${at_n%%"}"*}
    at_text=${at_text#"{$at_n}"}
    at_arg=""
    eval "at_arg=\${$at_n-}"
    at_out=$at_out$at_pre$at_arg
  done
  printf '%s' "$at_out$at_text"
}

# Two sentences, with the space Chinese goes without.
alert_join() {
  if [ -z "$1" ] || [ -z "$2" ]; then printf '%s' "$1$2"
  elif [ "${np_alert_lang:-en}" = zh-Hans ]; then printf '%s%s' "$1" "$2"
  else printf '%s %s' "$1" "$2"; fi
}

# Steam passes "run" for helpers such as install scripts, which get no dialog.
# $1 is the title and $2 the message in English; {1} to {9} in them become $3 onwards.
show_alert() {
  [ "$verb" != run ] || return 0
  launch_step dialog
  exec 8>&- 9>&-
  sa_title=$1 sa_body=$2
  shift 2
  alert_language
  sa_title=$(alert_text "$sa_title" "$@")
  sa_body=$(alert_text "$sa_body" "$@")
  osascript - "$sa_title" "$sa_body" >/dev/null 2>&1 <<'APPLESCRIPT' || true
on run argv
  display alert (item 1 of argv) message (item 2 of argv) as critical
end run
APPLESCRIPT
}

# Bridgeplay's panel says the launch is still going until the game shows a window or this
# script ends, and what it is doing as launch_step writes it. It runs beside the launch and
# only reads a file, so it never holds the launch up. Later launches show it only when slow
# (LaunchProgress.swift). Without the app, a new prefix still gets the old notice.
launch_progress() {
  [ "$verb" = waitforexitandrun ] && [ "$app_id" != 0 ] || return 0
  launch_step_file="$STEAM_COMPAT_DATA_PATH/bridgeplay-launch-step"
  # The panel writes the time it saw the game's first window here, read when the game exits.
  rm -f "$STEAM_COMPAT_DATA_PATH/bridgeplay-first-window" 2>/dev/null || true
  launch_step "$1"
  progress_app=$(cat "$np_support/app-executable" 2>/dev/null) || progress_app=""
  # An app from before the panel would open its main window for a flag it does not know.
  if [ -x "$progress_app" ] && LC_ALL=C grep -q -a -F -- --launch-progress "$progress_app" 2>/dev/null; then
    # A child of this script, so the panel can tell when the script is gone.
    env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
      "$progress_app" --launch-progress "$STEAM_COMPAT_DATA_PATH" "$prefix_was_new" \
      "$np_support/launchers/$app_id/bridgeplay-wine.log" "$$" \
      < /dev/null > /dev/null 2>&1 6>&- 7>&- 8>&- 9>&- &
    np_panel_pid=$!
    echo "launch: progress panel started (new prefix: $prefix_was_new)" >> "$log" 2>&1 || true
  elif [ "$prefix_was_new" = 1 ]; then
    notify_user "Getting this game ready" "The first launch may take a few minutes and show a black screen."
  fi
}

launch_step() {
  [ -z "${launch_step_file:-}" ] || printf '%s\n' "$1" > "$launch_step_file" 2>/dev/null || true
}

# After a game launch that went wrong, Bridgeplay's panel says why in the Status card's words,
# with one next step (LaunchEnded.swift). The app reads the record just written and decides;
# this only skips the ends that look like a normal quit. Like the rebuild, the app is
# reparented to launchd and leaves Steam's process group, so Steam shows Play at once.
# Without the app nothing is shown. Arguments: the outcome code, the record's window value.
launch_ended() {
  [ "$verb" = waitforexitandrun ] && [ "$app_id" != 0 ] && [ -n "$STEAM_COMPAT_DATA_PATH" ] || return 0
  case "$1" in
    ok | launch_services) return 0 ;;
    # Stopped after a window, or with nothing watching: a normal quit as far as anyone knows.
    stopped_from_steam) [ -z "$2" ] || return 0 ;;
  esac
  ended_app=$(cat "$np_support/app-executable" 2>/dev/null) || ended_app=""
  # An app from before the panel would open its main window for a flag it does not know.
  [ -x "$ended_app" ] && LC_ALL=C grep -q -a -F -- --launch-ended-panel "$ended_app" 2>/dev/null || return 0
  (
    env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
      "$ended_app" --launch-ended-panel "$STEAM_COMPAT_DATA_PATH" \
      < /dev/null > /dev/null 2>&1 5>&- 6>&- 7>&- 8>&- 9>&- &
  )
  echo "launch: why-it-stopped panel started ($1)" >> "$log" 2>&1 || true
}

# Prints 1 when Low Power Mode is on, 0 when off, nothing when pmset does not say. pmset's
# "Currently in use" values are what ProcessInfo.isLowPowerModeEnabled reports, the lowPower
# field of compatibility reports (GameReport.swift). Macs with High Power Mode call it
# powermode (0 automatic, 1 low, 2 high).
low_power_mode() {
  pmset -g 2>/dev/null | awk '$1 == "lowpowermode" || $1 == "powermode" { seen = 1; if ($2 == "1") low = 1 }
    END { if (seen) print low ? 1 : 0 }'
}

# Low Power Mode lowers the GPU's clocks, and players do not tie that to a slow game. Says so
# once per Low Power Mode session for each macOS user: the mark goes when a launch finds it
# off. Runs beside the launch, and when pmset gives no answer nothing is shown or cleared.
low_power_notice() {
  [ "$verb" = waitforexitandrun ] || return 0
  (
    exec 8>&- 9>&-
    mark="$np_support/low-power-noticed"
    # Games starting together read pmset and change the mark one at a time, so a launch that
    # read "off" cannot remove a mark made after its read. No lock means no notice.
    exec 7>> "$np_support/.low-power.lock" && /usr/bin/lockf -s -t 5 7 || exit 0
    tell=""
    case "$(low_power_mode)" in
      0) rm -f "$mark" ;;
      1)
        echo "power: Low Power Mode is on" >> "$log" 2>&1 || true
        [ -e "$mark" ] || { : > "$mark" && tell=1; } || true
        ;;
    esac
    exec 7>&-
    [ -z "$tell" ] || notify_user "Low Power Mode is on" "Games run slower. Turn it off in System Settings > Battery or Energy."
  ) >/dev/null 2>&1 &
}

# Posted by the Bridgeplay app, so it carries Bridgeplay's name and icon; osascript (shown
# as Script Editor) only when the app cannot be found. Never holds up the launch. Takes what
# show_alert takes, and posts it in the player's language.
notify_user() {
  (
    exec 8>&- 9>&-
    nu_title=$1 nu_body=$2
    shift 2
    alert_language
    title="Bridgeplay"
    subtitle=$(alert_safe "$(alert_text "$nu_title" "$@")")
    body=$(alert_safe "$(alert_text "$nu_body" "$@")")
    open -n -g -b com.bridgeplay.Bridgeplay --args --notify "$title" "$subtitle" "$body" ||
      osascript -e "display notification \"$body\" with title \"$title\" subtitle \"$subtitle\""
  ) >/dev/null 2>&1 &
}

# A quote or backslash in the text would end the AppleScript string early.
alert_safe() {
  # shellcheck disable=SC1003 # the pair deletes a literal backslash, not a quote
  printf '%s' "$1" | tr -d '"\\'
}

# The log path reaches AppleScript as an argument, so a quote in it cannot end a string.
show_rebuild_failure() {
  [ "$verb" != run ] || return 0
  launch_step dialog
  exec 8>&- 9>&-
  alert_language
  answer=$(osascript - "$(alert_text "Prefix rebuild failed")" "$(alert_text "Check bridgeplay-run.log at {1}." "$log")" \
    "$(alert_text "Open Log")" "$(alert_text "OK")" <<'APPLESCRIPT'
on run argv
  set answer to display alert (item 1 of argv) message (item 2 of argv) as critical buttons {item 3 of argv, item 4 of argv} default button (item 4 of argv)
  if button returned of answer is (item 3 of argv) then return "Open Log"
  return button returned of answer
end run
APPLESCRIPT
  ) || answer=""
  [ "$answer" != "Open Log" ] || { [ -f "$log" ] && [ ! -L "$log" ] && open -t "$log" >/dev/null 2>&1; } || true
}

# Kernel anti-cheat needs a Windows driver, which Wine cannot load, so these games quit at
# start. Prints the anti-cheat's name for one of its file names, nothing otherwise.
kernel_anticheat_name() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    randgrid.sys) echo "Ricochet" ;;
    xhunter1.sys) echo "XIGNCODE3" ;;
    eaanticheat.installer.exe | eaanticheat.gameservicelauncher.exe) echo "EA Javelin" ;;
  esac
}

# The first kernel anti-cheat in a game folder, as "Name (file)". Shallow, so a large
# install does not hold up the launch.
find_kernel_anticheat() {
  [ -d "$1" ] || return 0
  find "$1" -maxdepth 3 -type f \( -iname '*.sys' -o -iname 'eaanticheat.*.exe' \) 2>/dev/null |
    while IFS= read -r ka_file; do
      ka_name=$(kernel_anticheat_name "${ka_file##*/}")
      [ -z "$ka_name" ] || { printf '%s (%s)\n' "$ka_name" "${ka_file##*/}"; break; }
    done
}

# The name of an ANTICHEAT gamefix id (docs/GAMEFIXES.md).
anticheat_label() {
  case "$1" in
    eac) echo "Easy Anti-Cheat" ;;
    battleye) echo "BattlEye" ;;
    ricochet) echo "Ricochet" ;;
    vanguard) echo "Vanguard" ;;
    ace) echo "Anti-Cheat Expert" ;;
    xigncode3) echo "XIGNCODE3" ;;
    nprotect) echo "nProtect GameGuard" ;;
    javelin) echo "EA Javelin" ;;
    denuvo) echo "Denuvo Anti-Cheat" ;;
    *) echo "an anti-cheat" ;;
  esac
}

# Seconds the anti-cheat prompt waits. Steam shows the game as running until it is answered.
kernel_anticheat_wait=90
# Other Ways to Play in the prompt opens this: cloud gaming and Remote Play, with no service linked.
anticheat_elsewhere_url="https://bridgeplay.dev/guides/anti-cheat-on-mac#alternatives"

# Asks before a launch that cannot work and that could get the account banned: a game whose
# shipped gamefix names an anti-cheat a maintainer confirmed it cannot run with, then any game
# with a kernel anti-cheat file. Only Launch Anyway goes ahead: Don't Launch, Other Ways to
# Play, no answer in time or a dialog that cannot show all exit before Wine or the prefix is
# touched.
kernel_anticheat_notice() {
  [ "$verb" = waitforexitandrun ] || return 0
  alert_language
  if [ -n "${gamefix_anticheat:-}" ]; then
    ka_label=$(anticheat_label "$gamefix_anticheat")
    ka_found="$ka_label (gamefix)"
    ka_text=$(alert_text "It uses {1}, which doesn't work on Mac. Playing online risks an account ban." "$(alert_text "$ka_label")")
    echo "anticheat: ANTICHEAT=$gamefix_anticheat in this game's gamefix, confirmed by a maintainer" >> "$log" 2>&1 || true
  else
    ka_found=$(find_kernel_anticheat "$STEAM_COMPAT_INSTALL_PATH")
    [ -n "$ka_found" ] || return 0
    ka_text=$(alert_text "Wine can't load {1}. Playing online risks an account ban." "$ka_found")
    echo "anticheat: found kernel anti-cheat $ka_found, whose driver Wine cannot load" >> "$log" 2>&1 || true
  fi
  ka_status=0
  # The dialog answers in English whatever its language, so the choices below stay as they are.
  answer=$(osascript - "$kernel_anticheat_wait" "$(alert_text "Anti-cheat can't run")" "$ka_text" \
    "$(alert_text "Other Ways to Play")" "$(alert_text "Launch Anyway")" "$(alert_text "Don't Launch")" 8>&- 9>&- 2>> "$log" <<'APPLESCRIPT'
on run argv
  set answer to display alert (item 2 of argv) message (item 3 of argv) as critical buttons {item 4 of argv, item 5 of argv, item 6 of argv} default button (item 6 of argv) giving up after ((item 1 of argv) as integer)
  if gave up of answer then return "gave up"
  if button returned of answer is (item 4 of argv) then return "Other Ways to Play"
  if button returned of answer is (item 5 of argv) then return "Launch Anyway"
  if button returned of answer is (item 6 of argv) then return "Don't Launch"
  return button returned of answer
end run
APPLESCRIPT
  ) || ka_status=$?
  case "$ka_status:$answer" in
    "0:Launch Anyway")
      echo "anticheat: the player chose Launch Anyway" >> "$log" 2>&1 || true
      return 0
      ;;
    "0:Other Ways to Play")
      ka_why="the player chose Other Ways to Play"
      open "$anticheat_elsewhere_url" >/dev/null 2>&1 8>&- 9>&- || true ;;
    "0:Don't Launch") ka_why="the player chose Don't Launch" ;;
    "0:gave up") ka_why="no answer within ${kernel_anticheat_wait}s" ;;
    0:*) ka_why="the dialog returned no choice" ;;
    *) ka_why="the dialog could not be shown (exit $ka_status)" ;;
  esac
  {
    echo "=== not launched: kernel anti-cheat, $ka_why ==="
    echo "=== exit summary: not launched, stopped before Wine started ==="
    echo "=== exit cause: blocked before launch: kernel anti-cheat $ka_found, $ka_why ==="
  } >> "$log" 2>&1 || true
  np_outcome=anticheat_blocked
  exit 0
}

# The anti-cheat or DRM a launcher is there for, from its file name or the game folder, so
# EXE never skips it. Prints nothing when the launcher only starts the game.
launcher_needed() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    start_protected_game.exe | easyanticheat*.exe) echo "Easy Anti-Cheat"; return 0 ;;
    *_be.exe | beservice*.exe | battleye*.exe) echo "BattlEye"; return 0 ;;
    eaanticheat*.exe) echo "EA Javelin"; return 0 ;;
    link2ea*.exe | eadesktop.exe | eabackgroundservice.exe | origin.exe) echo "the EA app"; return 0 ;;
    upc.exe | uplay*.exe | ubisoftconnect*.exe | ubisoftgamelauncher*.exe) echo "Ubisoft Connect"; return 0 ;;
    playgtav.exe | launcherpatcher.exe | rockstar*.exe | socialclub*.exe) echo "the Rockstar Games Launcher"; return 0 ;;
  esac
  [ -d "$2" ] || return 0
  ln_dir=$(find "$2" -maxdepth 3 -type d \( -iname easyanticheat -o -iname easyanticheat_eos \
    -o -iname battleye \) 2>/dev/null | head -n 1)
  case "$(printf '%s' "${ln_dir##*/}" | tr '[:upper:]' '[:lower:]')" in
    easyanticheat*) echo "Easy Anti-Cheat (${ln_dir##*/} folder)"; return 0 ;;
    battleye) echo "BattlEye (${ln_dir##*/} folder)"; return 0 ;;
  esac
  find_kernel_anticheat "$2"
}

# A relative path under a folder, each part matched in any case when the exact spelling is
# missing (a case-sensitive volume). Prints the file's path.
find_in_game() {
  fg_path=$1
  fg_rest=$2
  while [ -n "$fg_rest" ]; do
    fg_part=${fg_rest%%/*}
    case "$fg_rest" in */*) fg_rest=${fg_rest#*/} ;; *) fg_rest="" ;; esac
    if [ -e "$fg_path/$fg_part" ]; then fg_path="$fg_path/$fg_part"; continue; fi
    fg_want=$(printf '%s' "$fg_part" | tr '[:upper:]' '[:lower:]')
    fg_hit=""
    for fg_entry in "$fg_path"/*; do
      [ -e "$fg_entry" ] || continue
      if [ "$(printf '%s' "${fg_entry##*/}" | tr '[:upper:]' '[:lower:]')" = "$fg_want" ]; then
        fg_hit=$fg_entry
        break
      fi
    done
    [ -n "$fg_hit" ] || return 1
    fg_path=$fg_hit
  done
  [ -f "$fg_path" ] || return 1
  printf '%s' "$fg_path"
}

# Follows a file's own symlinks, at most 20, and prints the path they end at.
follow_file_links() {
  fl_path=$1
  fl_hops=0
  while [ -L "$fl_path" ]; do
    fl_hops=$((fl_hops + 1))
    [ "$fl_hops" -le 20 ] || return 1
    fl_link=$(readlink "$fl_path") || return 1
    case "$fl_link" in
      /*) fl_path=$fl_link ;;
      *) fl_path=${fl_path%/*}/$fl_link ;;
    esac
  done
  printf '%s\n' "$fl_path"
}

# EXE: start the game's own exe instead of a publisher launcher that fails under Wine. Sets
# skip_exe and skip_cwd when the launch should change; every other case starts what Steam starts.
launcher_skip() {
  skip_exe=""
  skip_cwd=""
  sk_exe=$gamefix_exe
  sk_from="the ${gamefix_from_EXE:-gamefix} conf"
  sk_name=$gamefix_exe_from
  if [ -n "${NOTPROTON_EXE+x}" ]; then
    sk_why=$(gamefix_reason EXE "$NOTPROTON_EXE")
    if [ -n "$sk_why" ]; then
      gamefix_log "BRIDGEPLAY_EXE in the launch options ignored: $sk_why"
    else
      sk_exe=$NOTPROTON_EXE
      sk_from="the launch options"
    fi
  fi
  if [ -n "${NOTPROTON_EXE_FROM+x}" ]; then
    sk_why=$(gamefix_reason EXE_FROM "$NOTPROTON_EXE_FROM")
    if [ -n "$sk_why" ]; then
      gamefix_log "BRIDGEPLAY_EXE_FROM in the launch options ignored: $sk_why"
    else
      sk_name=$NOTPROTON_EXE_FROM
    fi
  fi
  [ -n "$sk_exe" ] || return 0
  if [ "$sk_exe" = 0 ]; then
    gamefix_log "EXE=0 from $sk_from, the launcher is not skipped"
    return 0
  fi
  if [ "$verb" != waitforexitandrun ] || [ -z "$1" ]; then
    gamefix_log "EXE not applied, $verb is not the game launch"
    return 0
  fi
  sk_launched=${1##*/}
  if [ -n "$sk_name" ] && [ "$(printf '%s' "$sk_launched" | tr '[:upper:]' '[:lower:]')" != \
    "$(printf '%s' "$sk_name" | tr '[:upper:]' '[:lower:]')" ]; then
    gamefix_log "EXE=$sk_exe not applied: Steam starts $sk_launched, not $sk_name"
    return 0
  fi
  sk_root=$STEAM_COMPAT_INSTALL_PATH
  if [ -z "$sk_root" ] || [ ! -d "$sk_root" ]; then
    gamefix_log "EXE=$sk_exe not applied: no game folder"
    return 0
  fi
  if ! sk_target=$(find_in_game "$sk_root" "$sk_exe"); then
    gamefix_log "EXE=$sk_exe not applied: no such file in $sk_root, starting $sk_launched"
    return 0
  fi
  # A symlink, to the folder or to the file itself, must not lead the launch out of the game folder.
  sk_real_root=$(cd -P "$sk_root" 2>/dev/null && pwd -P) || sk_real_root=""
  sk_real_dir=""
  if sk_end=$(follow_file_links "$sk_target"); then
    sk_real_dir=$(cd -P "${sk_end%/*}" 2>/dev/null && pwd -P) || sk_real_dir=""
  fi
  case "$sk_real_dir/" in
    "$sk_real_root"/*) ;;
    *)
      gamefix_log "EXE=$sk_exe not applied: it leads outside $sk_root"
      return 0 ;;
  esac
  if [ "$sk_target" -ef "$1" ]; then
    gamefix_log "EXE=$sk_exe: Steam already starts it"
    return 0
  fi
  sk_needed=$(launcher_needed "$sk_launched" "$sk_root")
  if [ -n "$sk_needed" ]; then
    gamefix_log "EXE=$sk_exe not applied: $sk_launched is kept, the game needs it for $sk_needed"
    echo "=== launcher kept: $sk_launched starts $sk_needed, which EXE never skips ===" >> "$log" 2>&1 || true
    return 0
  fi
  skip_exe=$sk_target
  skip_cwd=${sk_target%/*}
  echo "=== launcher skipped: starting $sk_exe instead of $sk_launched (EXE from $sk_from) ===" >> "$log" 2>&1 || true
}

# The anti-cheat whose driver failed to load, from Wine's log.
exit_anticheat() {
  [ -f "$1" ] || return 0
  grep -a -E 'err:(module:import_dll|ntoskrnl:ZwLoadDriver)' "$1" 2>/dev/null |
    grep -a -o -i -E '[a-z0-9_.-]+\.sys' | while IFS= read -r ea_file; do
      ea_name=$(kernel_anticheat_name "$ea_file")
      [ -z "$ea_name" ] || { printf '%s (%s)\n' "$ea_name" "$ea_file"; break; }
    done
}

# Steam shows the game as running while this waits, and Stop kills the script's process
# group and children. A rebuild killed between its two renames leaves no pfx at all, so the
# app runs outside both: the inner subshell is reparented to launchd and the app calls
# setsid. The script only waits for the exit status the subshell leaves behind.
run_rebuild() {
  # A second launch can choose rebuild while this one is waiting for the app.
  rebuild_wait=$(mktemp -d "${TMPDIR:-/tmp}/bridgeplay-rebuild.XXXXXX") || return 1
  rebuild_exit="$rebuild_wait/status"
  rebuild_lock="$STEAM_COMPAT_DATA_PATH/.notproton-rebuild.lock"
  (
    (
      env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        NOTPROTON_REBUILD_WINDOW=1 \
        "$1" --rebuild-prefix "$STEAM_COMPAT_DATA_PATH" "${np_tool_dir##*/}" \
        "$np_build" "$np_flavor" "$2" >> "$log" 2>&1 < /dev/null
      echo "$?" > "$rebuild_wait/pending" && mv -f "$rebuild_wait/pending" "$rebuild_exit"
    ) &
  )
  waited=0
  while [ ! -f "$rebuild_exit" ]; do
    sleep 1
    waited=$((waited + 1))
    # Nothing holds the lock once the app is gone. The grace covers its startup.
    if [ "$waited" -gt 30 ] && /usr/bin/lockf -k -s -t 0 "$rebuild_lock" true 2>/dev/null; then
      sleep 2
      if [ ! -f "$rebuild_exit" ]; then
        rmdir "$rebuild_wait" 2>/dev/null || true
        return 1
      fi
    fi
  done
  read -r rebuild_status_code < "$rebuild_exit" || rebuild_status_code=1
  rm -f "$rebuild_exit"
  rmdir "$rebuild_wait" 2>/dev/null || true
  [ "$rebuild_status_code" = 0 ]
}

# $1 is the title, $2 the message. With $3, that button skips the rebuild and the launch goes on.
# With $4 set to keep-backup, the message already says the old prefix is kept.
# The old prefix always stays in Backups; only the player moves it to the Trash.
rebuild_prefix() {
  # Install-script helpers must never prompt or rebuild behind the player's back.
  [ "$verb" != run ] || { [ -n "$3" ] && return 0; exit 1; }
  [ "${np_rebuilt:-0}" != 1 ] || {
    show_rebuild_failure
    exit 1
  }
  launch_step dialog
  exec 8>&- 9>&-
  # AppleScript run from a shell has no icon of its own, so caution comes badged with a folder.
  icon=$(cat "$np_support/app-executable" 2>/dev/null) || icon=""
  icon="${icon%/Contents/MacOS/*}/Contents/Resources/Bridgeplay.icns"
  [ -f "$icon" ] || icon=""
  alert_language
  # The dialog answers in English whatever its language, so the choices below stay as they are.
  rebuild_message=$(alert_text "$2")
  if [ "${4:-}" != keep-backup ]; then
    rebuild_message="$rebuild_message

$(alert_text "The old prefix stays in Backups until you move it to the Trash.")"
  fi
  choice=$(osascript - "$(alert_text "$1")" "$rebuild_message" "$(alert_text "${3:-Cancel}")" "$icon" \
    "$(alert_text "Rebuild Prefix")" <<'APPLESCRIPT'
on run argv
  set rebuildLabel to item 5 of argv
  set choices to {item 3 of argv, rebuildLabel}
  set preferred to rebuildLabel
  if item 4 of argv is "" then
    set answer to display dialog (item 2 of argv) with title (item 1 of argv) buttons choices default button preferred cancel button (item 3 of argv) with icon caution
  else
    set answer to display dialog (item 2 of argv) with title (item 1 of argv) buttons choices default button preferred cancel button (item 3 of argv) with icon ((POSIX file (item 4 of argv)) as alias)
  end if
  if button returned of answer is rebuildLabel then return "Rebuild Prefix"
  return button returned of answer
end run
APPLESCRIPT
  ) || choice=""
  case "$choice" in
    'Rebuild Prefix') ;;
    *)
      [ -n "$3" ] || exit 1
      prepare_prefix_directory || exit 1
      return 0
      ;;
  esac
  executable=$(cat "$np_support/app-executable" 2>/dev/null) || executable=""
  if [ ! -x "$executable" ]; then
    show_alert "Couldn't find the Bridgeplay app" "Move Bridgeplay to Applications, open it and click Install."
    exit 1
  fi
  if ! run_rebuild "$executable" keep-backup; then
    # This dialog says it failed, so the page should not say it again later. A refusal
    # because another rebuild runs left that rebuild's progress, which stays.
    rebuild_status="$STEAM_COMPAT_DATA_PATH/notproton-rebuild"
    [ "$(head -n 1 "$rebuild_status" 2>/dev/null)" != failed ] || rm -f "$rebuild_status"
    show_rebuild_failure
    exit 1
  fi
  rm -f "$STEAM_COMPAT_DATA_PATH/notproton-switch" "$STEAM_COMPAT_DATA_PATH/notproton-rebuild"
  # A competing launch or rebuild may have run while the dialog was open.
  # Retake the normal launch lock and check both mismatches before touching Wine.
  if ! prepare_prefix_directory; then
    show_alert "Prefix rebuilt" "Another launch is using it. Try again when that ends."
    exit 1
  fi
  np_rebuilt=1
  note_other_build
  refuse_foreign_prefix
}

# Bridgeplay ARM64 and CrossOver are different Wines: a prefix one of them set up is rebuilt for
# the other even on the same arch, so the old one stays whole in Backups for the way back instead
# of being updated in place. had_build is note_other_build's.
engine_family_changed() {
  case "${had_build:-}" in
    '' | "$np_build") return 1 ;;
    arm64fex-*) [ "${np_arm64_engine:-0}" != 1 ] ;;
    *) [ "${np_arm64_engine:-0}" = 1 ] ;;
  esac
}

refuse_foreign_prefix() {
  case "${wine_unix##*/}" in
    aarch64-unix) want=aa64 ;;
    *) want=8664 ;;
  esac
  have=$(prefix_machine) || return 0
  if [ "$have" = "$want" ]; then
    engine_family_changed || return 0
    echo "=== prefix was set up by build $had_build, another Wine than build $np_build, rebuild the prefix in Bridgeplay ===" >> "$log" 2>&1 || true
  else
    echo "=== prefix ntdll is $have and this compatibility tool wants $want, rebuild the prefix in Bridgeplay ===" >> "$log" 2>&1 || true
  fi
  had_tool=$(tool_name "$have")
  want_tool=$(tool_name "$want")
  alert_language
  explanation=""
  [ "$have" = "$want" ] || explanation=$(alert_text "A {1} prefix must be rebuilt for {2}." "$had_tool" "$want_tool")
  # note_other_build read the build that set up the prefix.
  case "$have:$had_display" in
    aa64:?* | 8664:?*)
      explanation=$(alert_join "$(alert_text "Last used by {1}." "$(running_name "$had_display" "$had_tool")")" "$explanation")
      ;;
  esac
  rebuild_prefix "Prefix rebuild needed" "${explanation:+$explanation

}$(alert_text "Rebuild for {1}? Saves are kept." "$(running_name "$np_display" "$want_tool")")"
}

last_wine_build() {
  updated_file="$STEAM_COMPAT_DATA_PATH/pfx/.update-timestamp"
  [ -r "$updated_file" ] || return 0
  read -r updated _ < "$updated_file" || true
  # Wine ends the line with CRLF.
  updated=${updated%"$(printf '\r')"}
  case "$updated" in '' | *[!0-9]*) return 0 ;; esac
  [ "$updated" = "$(stat -f %m "$CX_ROOT/share/wine/wine.inf" 2>/dev/null)" ] && return 0
  had_build=other
  had_display="another version of CrossOver"
  for inf in "$np_support"/runners/crossover-*/CrossOver/share/wine/wine.inf; do
    [ "$(stat -f %m "$inf" 2>/dev/null)" = "$updated" ] || continue
    if [ "$had_build" != other ]; then
      had_build=other
      had_display="another version of CrossOver"
      break
    fi
    had_build=${inf#"$np_support/runners/crossover-"}
    had_build=${had_build%%/*}
    had_display=$(awk -F '\t' -v b="$had_build" '$2 == b { print $4; exit }' \
      "$np_support/tools" 2>/dev/null) || had_display=""
  done
}

# A prefix from another build of the same arch runs as is, in either direction. Its
# .update-timestamp no longer matches wine.inf, and Wine reruns wine.inf on first start,
# which replaces builtin DLLs and keeps native ones.
note_other_build() {
  record="$STEAM_COMPAT_DATA_PATH/notproton-build"
  had_build=""
  had_display=""
  if [ -r "$record" ]; then
    {
      read -r had_build || true
      read -r had_display || true
    } < "$record"
  else
    last_wine_build
  fi
  if [ -n "$had_build" ] && [ "$had_build" != "$np_build" ]; then
    # Rebuilt by refuse_foreign_prefix, never run as is.
    case "${wine_unix##*/}:$(prefix_machine)" in
      aarch64-unix:8664 | aarch64-unix:014c | x86_64-unix:aa64 | x86_64-unix:014c) return 0 ;;
    esac
    ! engine_family_changed || return 0
    echo "=== prefix was last run by build $had_build (${had_display:-unknown}), Wine updates it for $np_build ===" >> "$log" 2>&1 || true
    switch="$STEAM_COMPAT_DATA_PATH/notproton-switch"
    rm -f "$switch"
    # Only a build the game is known to have run on can be blamed for a crash after the switch.
    if [ "$(head -1 "$STEAM_COMPAT_DATA_PATH/notproton-healthy" 2>/dev/null)" = "$had_build" ]; then
      printf '%s\n%s\n0\n' "$had_build" "${had_display:-CrossOver build $had_build}" > "$switch" 2>/dev/null || true
    fi
  fi
}

# The lines Wine prints when a process dies or cannot start: what the exit summary quotes and
# what makes a session crashed.
wine_crash_pattern() {
  printf '%s' 'Unhandled (page fault|exception|illegal instruction|stack overflow)|^wine: (Call from|could not|cannot|failed)|err:module:(import_dll|LdrInitializeThunk)|err:seh:crash_without_teb|wine client error'
}

# Exit statuses that are crashes, from exit_meaning and exit_signal: Windows exception codes
# and the signals of a Mac-side crash.
crash_status() {
  case "$1" in
    3|5|9|23|29|53|66|99|116|253|132|133|134|136|138|139) return 0 ;;
  esac
  return 1
}

# Healthy is a session that ran a minute or more without a crash. Failed is a crash within the
# first minute that Steam did not stop. Anything else, a quick quit without a crash too, says
# nothing about the build. Prints the word, then the reason after a comma when it is not
# healthy. Arguments: the Wine log, seconds, 1 if Steam stopped it, the exit status.
session_health() {
  crashed=0
  grep -a -q -E "$(wine_crash_pattern)" "$1" 2>/dev/null && crashed=1
  # Through Launch Services the status is open's, not the game's.
  if [ "${NOTPROTON_LAUNCH_SERVICES:-0}" != 1 ] && crash_status "${4:-0}"; then crashed=1; fi
  if [ "$crashed" = 0 ] && [ "$2" -ge 60 ]; then
    echo healthy
  elif [ "$3" = 1 ] && [ "$crashed" = 1 ]; then
    echo "unknown, stopped from Steam after a crash"
  elif [ "$3" = 1 ]; then
    echo "unknown, stopped from Steam within a minute"
  elif [ "$crashed" = 1 ] && [ "$2" -lt 60 ]; then
    echo "failed, a crash within the first minute"
  elif [ "$crashed" = 1 ]; then
    echo "unknown, a crash after the first minute"
  else
    echo "unknown, quit within a minute"
  fi
}

set_switch_state() {
  if ! { sed -n 1,2p "$switch" && printf '%s\n' "$1"; } > "$switch.$$" \
    || ! mv -f "$switch.$$" "$switch"; then
    rm -f "$switch.$$"
  fi
}

# The switch record is old build, its name, then the healthy sessions since or "failed".
# Two healthy sessions clear it.
record_session() {
  switch="$STEAM_COMPAT_DATA_PATH/notproton-switch"
  health=$(session_health "$1" "$2" "$3" "$4")
  health_why=""
  case "$health" in *", "*) health_why=", ${health#*, }"; health=${health%%, *} ;; esac
  echo "=== session health: $health after $2s$health_why ===" >> "$log" 2>&1 || true
  case "$health" in
    healthy)
      printf '%s\n' "$np_build" > "$STEAM_COMPAT_DATA_PATH/notproton-healthy" 2>/dev/null || true
      [ -f "$switch" ] || return 0
      count=$(sed -n 3p "$switch")
      case "$count" in
        0) set_switch_state 1 ;;
        *) rm -f "$switch" ;;
      esac
      ;;
    failed)
      [ -f "$switch" ] || return 0
      set_switch_state failed
      ;;
  esac
}

# Wine exits with the low byte of the Windows exit code, so 0xc0000005 arrives as 5 and
# 0xc0000135 as 53. A game can also exit with that number itself, so the summary says
# "likely". Codes not listed stay raw.
exit_meaning() {
  case "$1" in
    1) echo "a generic failure, from the game or from Wine starting it" ;;
    3) echo "abort() in the C runtime or a breakpoint, usually after the game's own error message" ;;
    5) echo "0xc0000005, an access violation: the game crashed" ;;
    9) echo "0xc0000409, the game stopped itself on a fatal error (fail fast or stack buffer overrun)" ;;
    23) echo "0xc0000417, an invalid parameter to the C runtime" ;;
    29) echo "0xc000001d, an illegal instruction, often a CPU feature the Mac does not have" ;;
    53) echo "0xc0000135, a DLL the game needs was not found" ;;
    66) echo "0xc0000142, a DLL failed to initialize" ;;
    99) echo "0xe06d7363, a C++ exception nothing caught" ;;
    116) echo "0xc0000374, heap corruption" ;;
    253) echo "0xc00000fd, a stack overflow" ;;
    255) echo "exit code -1, a failure the game reported itself" ;;
  esac
}

# The launcher is a shell, so a Wine process killed by signal N ends with 128+N. Wine
# handles the signals Windows code raises, so these come from the Mac side.
exit_signal() {
  case "$1" in
    129) echo "SIGHUP" ;;
    130) echo "SIGINT" ;;
    132) echo "SIGILL, an illegal instruction in Mac-side code" ;;
    133) echo "SIGTRAP, a trap in Mac-side code such as Wine, D3DMetal or a macOS framework" ;;
    134) echo "SIGABRT, an abort in Mac-side code such as Wine, D3DMetal or a macOS framework" ;;
    136) echo "SIGFPE, an arithmetic error in Mac-side code" ;;
    137) echo "SIGKILL, killed by macOS or another process; running out of memory is a common cause" ;;
    138) echo "SIGBUS, a crash in Mac-side code such as Wine, D3DMetal or MoltenVK" ;;
    139) echo "SIGSEGV, a crash in Mac-side code such as Wine, D3DMetal or MoltenVK" ;;
    143) echo "SIGTERM, asked to quit from outside Steam" ;;
  esac
}

# Wine's crash lines, the first three. iconv drops invalid bytes, so the run log stays UTF-8
# for the app, and keeps a home folder with an accented name whole for the report's redaction
# to match.
exit_crash_lines() {
  [ -f "$1" ] || return 0
  grep -a -E -m 3 "$(wine_crash_pattern)" \
    "$1" 2>/dev/null | LC_ALL=C tr -d '\0-\10\13-\37\177' | LC_ALL=C cut -b 1-300 | iconv -c -f UTF-8 -t UTF-8 2>/dev/null || true
}

# The outcome record's code, then who stopped the game (steam, game or unknown): the exit
# summary's account as fixed words (docs/DEVELOPING.md). Same arguments as exit_summary.
exit_outcome() {
  if [ "$3" = 1 ]; then echo "stopped_from_steam steam"; return 0; fi
  if [ "${NOTPROTON_LAUNCH_SERVICES:-0}" = 1 ]; then echo "launch_services unknown"; return 0; fi
  if [ -n "$(exit_anticheat "$4")" ]; then echo "anticheat_driver game"; return 0; fi
  case "$1" in
    129) echo "sighup unknown" ;;
    130) echo "sigint unknown" ;;
    132) echo "sigill game" ;;
    133) echo "sigtrap game" ;;
    134) echo "sigabrt game" ;;
    136) echo "sigfpe game" ;;
    137) echo "sigkill unknown" ;;
    138) echo "sigbus game" ;;
    139) echo "sigsegv game" ;;
    143) echo "sigterm unknown" ;;
    3) echo "abort game" ;;
    5) echo "access_violation game" ;;
    9) echo "fail_fast game" ;;
    23) echo "invalid_parameter game" ;;
    29) echo "illegal_instruction game" ;;
    53) echo "dll_not_found game" ;;
    66) echo "dll_init_failed game" ;;
    99) echo "cpp_exception game" ;;
    116) echo "heap_corruption game" ;;
    253) echo "stack_overflow game" ;;
    *)
      eo_crashed=0
      grep -a -q -E "$(wine_crash_pattern)" "$4" 2>/dev/null && eo_crashed=1
      if [ "$1" = 0 ] && [ "$2" -ge 60 ]; then echo "ok game"
      elif [ "$eo_crashed" = 1 ]; then echo "crashed game"
      elif [ "$1" = 0 ]; then echo "quit_early game"
      elif [ "$1" = 1 ]; then echo "generic_failure game"
      elif [ "$1" = 255 ]; then echo "game_error game"
      else echo "exit_code game"
      fi ;;
  esac
}

# How the game ended, in one line, plus Wine's crash lines. GameSession.swift reads these
# into play reports. Arguments: exit status, seconds, 1 if Steam stopped it, the Wine log.
exit_summary() {
  if [ "$2" -ge 120 ]; then es_took="$(($2 / 60)) min"; else es_took="${2}s"; fi
  es_signal=$(exit_signal "$1")
  es_meaning=$(exit_meaning "$1")
  if [ "$3" = 1 ]; then
    es_how="stopped from Steam"
  elif [ "${NOTPROTON_LAUNCH_SERVICES:-0}" = 1 ]; then
    es_how="started through Launch Services, so the status is open's and not the game's"
  elif [ -n "$es_signal" ]; then
    es_how="Wine was likely killed by $es_signal"
  elif [ "$1" = 0 ] && [ "$2" -lt 60 ]; then
    es_how="the game quit by itself within a minute without an error code, usually after its own error message"
  elif [ "$1" = 0 ]; then
    es_how="the game quit normally"
  elif [ -n "$es_meaning" ]; then
    es_how="the game quit by itself (likely $es_meaning)"
  else
    es_how="the game quit by itself"
  fi
  printf '=== exit summary: exit status %s after %s, %s ===\n' "$1" "$es_took" "$es_how"
  es_anticheat=$(exit_anticheat "$4")
  [ -z "$es_anticheat" ] || printf '=== exit cause: kernel anti-cheat %s could not load its Windows driver, which Wine cannot run, so the game will not start ===\n' "$es_anticheat"
  exit_crash_lines "$4" | while IFS= read -r es_line; do
    printf '=== exit cause: %s ===\n' "$es_line"
  done
  # winedbg's "has encountered a serious problem" dialog holds the game open until closed.
  if grep -a -q -E 'starting debugger|exe=winedbg' "$4" 2>/dev/null; then
    echo "=== exit note: Wine started its crash handler, whose error dialog can sit behind the game ==="
  fi
}

# Milliseconds since 1970 at which the launch panel saw the game's first window, from the file
# it writes in compatdata $1 (LaunchProgress.swift).
first_window_ms() {
  fw_ms=$(sed -n 1p "$1/bridgeplay-first-window" 2>/dev/null) || return 1
  case "$fw_ms" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$fw_ms"
}

# The same for the first Metal drawable, from the overlay shim's line in the Wine log $1. A
# call that got no drawable is not a frame.
first_frame_ms() {
  ff_ms=$(grep -a -m 1 -o 'overlay_shim hook_next_drawable: .* drawable=yes t=[0-9]*' "$1" 2>/dev/null | sed 's/.* t=//')
  case "$ff_ms" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$ff_ms"
}

# Succeeds while process $1 runs; a zombie has ended.
process_running() {
  pr_stat=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
  case "$pr_stat" in ''|Z*) return 1 ;; esac
}

# The game's times since its start, which was $1 in milliseconds since 1970; it exited at $2.
# Sets np_window to the whole seconds to its first window: empty when the launch panel was
# still watching when the game exited ($4 is 1) and saw none, - when nothing watched (no app,
# or the panel's time limit). $3 is the Wine log.
launch_times() {
  np_seconds $(($2 - np_t0))
  echo "time: game exited at ${np_sec}s"
  np_window=-
  if lt_ms=$(first_window_ms "$STEAM_COMPAT_DATA_PATH"); then
    [ "$lt_ms" -ge "$1" ] || lt_ms=$1
    np_window=$(((lt_ms - $1) / 1000))
    np_seconds $((lt_ms - $1))
    echo "time: first window ${np_sec}s after the game started"
  elif [ "${4:-0}" = 1 ]; then
    np_window=""
    echo "time: no first window noted"
  else
    echo "time: first window not measured, the launch panel was not watching"
  fi
  if lt_ms=$(first_frame_ms "$3"); then
    [ "$lt_ms" -ge "$1" ] || lt_ms=$1
    np_seconds $((lt_ms - $1))
    echo "time: first frame ${np_sec}s after the game started"
  fi
}

# Asked once per switch, at the next launch after the crash.
offer_switch_rebuild() {
  switch="$STEAM_COMPAT_DATA_PATH/notproton-switch"
  [ "$(sed -n 3p "$switch" 2>/dev/null)" = failed ] || return 0
  [ "$verb" != run ] || return 0
  old_display=$(sed -n 2p "$switch")
  case "${wine_unix##*/}" in
    aarch64-unix) now_arch=aa64 ;;
    *) now_arch=8664 ;;
  esac
  rm -f "$switch"
  echo "=== last session crashed after switching from $old_display, offering a rebuild ===" >> "$log" 2>&1 || true
  alert_language
  rebuild_prefix "Prefix rebuild may help" \
    "$(alert_text "The last launch failed.")

$(alert_text "Rebuild for {1}? Saves are kept." "$(running_name "$np_display" "$(tool_name "$now_arch")")")" \
    "Launch Anyway"
}

claim_prefix() {
  [ -r "$STEAM_COMPAT_DATA_PATH/notproton-build" ] \
    || echo "=== prefix claimed by build $np_build ===" >> "$log" 2>&1 || true
  printf '%s\n%s\n' "$np_build" "$np_display" > "$STEAM_COMPAT_DATA_PATH/notproton-build" 2>/dev/null \
    || echo "=== could not record build $np_build in the prefix ===" >> "$log" 2>&1 || true
}
# Wine prefixes are only tested on APFS (and HFS+). Every run logs the file system so a
# report from an exFAT or network library says so; a new prefix there also tells the player.
volume_type() {
  path=$(CDPATH='' cd -P "$1" 2>/dev/null && pwd -P) || return 1
  device=$(stat -f %Sd "$path" 2>/dev/null) || device=""
  # Network shares have no /dev entry. Match the deepest enclosing mount instead.
  mount | prefix_path="$path/" awk -v disk="/dev/$device" '
    match($0, / \([^()]*\)$/) {
      point = substr($0, 1, RSTART - 1)
      sub(/^.* on \//, "/", point)
      fs = substr($0, RSTART + 2)
      sub(/[,)].*/, "", fs)
      if ($1 == disk) { result = fs " " point; exit }
      if (index(ENVIRON["prefix_path"], point "/") == 1 && length(point) > longest) {
        longest = length(point)
        result = fs " " point
      }
    }
    END { if (result != "") print result }'
}

note_prefix_volume() {
  vol=$(volume_type "$STEAM_COMPAT_DATA_PATH") || vol=""
  fs=${vol%% *}
  echo "volume: compatdata on ${fs:-unknown} (${vol#* })" >> "$log" 2>&1 || true
  case "$fs" in apfs|hfs|"") return 0 ;; esac
  echo "=== compatdata is on $fs, not APFS: Wine prefixes are only tested on APFS, games may hang or fail to start ===" \
    >> "$log" 2>&1 || true
  [ "$prefix_was_new" = 1 ] || return 0
  notify_user "Steam library isn't APFS" "Games on {1} may freeze. Move this one to an APFS library." "$fs"
}

# Without C:\windows\system32 Wine stops at "could not load kernel32.dll" and the game quits
# with no window. exFAT and FAT have no symbolic links, so dosdevices/c: cannot exist there.
# A prefix with only some DLLs (see missing_core_dll) quits with "Library ... not found".
# Offers to rebuild a broken prefix and sets broken_rebuilt=1 once it is rebuilt; ends the
# launch otherwise. A second broken check after a rebuild shows the rebuild failure and exits.
refuse_broken_prefix() {
  broken_rebuilt=0
  missing=$(missing_core_dll "$WINEPREFIX/dosdevices/c:/windows") || return 0
  printf '=== the prefix has no C:\\windows\\%s, Wine did not finish building it ===\n' "$missing" \
    >> "$log" 2>&1 || true
  [ "$verb" != run ] || exit 1
  if [ "${np_rebuilt:-0}" = 1 ]; then
    show_rebuild_failure
    exit 1
  fi
  vol=$(volume_type "$STEAM_COMPAT_DATA_PATH") || vol=""
  fs=${vol%% *}
  case "$fs" in exfat|msdos|ntfs)
    show_alert "This library can't hold the prefix" "{1} has no symbolic links. Move the game to an APFS library." "$fs"
    exit 1
  esac
  # Wine reports a full disk only as error=112 on each file it could not copy.
  free_kb=$(df -Pk "$STEAM_COMPAT_DATA_PATH" 2>/dev/null | awk 'NR == 2 { print $4 }')
  if [ -n "$free_kb" ] && [ "$free_kb" -lt 2097152 ]; then
    show_alert "Not enough disk space" "Free about 2 GB on this library's drive, then rebuild in Bridgeplay."
    exit 1
  fi
  # set_up_prefix_contents runs reg import, which can leave wineserver holding the prefix
  # while Bridgeplay tries to claim it for the rebuild.
  if [ -n "$WINESERVER" ]; then
    np_boot_fp=""
    without_lock_fds "$WINESERVER" -k >> "$log" 2>&1 || true
    without_lock_fds "$WINESERVER" -w >> "$log" 2>&1 || true
  fi
  # The rebuild skips system.reg, which may contain game data.
  rebuild_prefix "Prefix setup failed" "The game can't start. Rebuild it now? The old prefix is backed up." "" keep-backup
  broken_rebuilt=1
}

# Steam keeps a game's prefix in the library that holds the game, so a game moved to another
# library starts over with an empty one: saves and launcher sign-ins kept only in the old
# prefix seem lost. Names the old one when a new prefix is about to be built.
steam_libraries() {
  for vdf in "$client_root/steamapps/libraryfolders.vdf" "$client_root/config/libraryfolders.vdf"; do
    [ -f "$vdf" ] || continue
    sed -nE 's/^[[:space:]]*"path"[[:space:]]*"(.*)"[[:space:]]*$/\1/p' "$vdf" | sed 's/\\\\/\\/g'
    return 0
  done
}

note_other_prefixes() {
  [ "$prefix_was_new" = 1 ] && [ "$app_id" != 0 ] || return 0
  here=$(cd -P -- "$STEAM_COMPAT_DATA_PATH" 2>/dev/null && pwd) || return 0
  old_prefix=""
  while IFS= read -r library; do
    [ -n "$library" ] || continue
    other="$library/steamapps/compatdata/$app_id"
    [ -f "$other/pfx/system.reg" ] || continue
    there=$(cd -P -- "$other" 2>/dev/null && pwd) || continue
    [ "$there" != "$here" ] || continue
    echo "=== an older prefix for this game is in another library: $other ===" >> "$log" 2>&1 || true
    [ -n "$old_prefix" ] || old_prefix=$other
  done <<EOF_LIBRARIES
$(steam_libraries)
EOF_LIBRARIES
  [ -n "$old_prefix" ] || return 0
  notify_user "New prefix for this game" "The old one is still in {1}, with any saves or sign-ins only it had." "$old_prefix"
}

# Steam cloud related
merge_user_dir() {
  src=$1
  dst=$2
  failed=
  set -- ""
  while [ "$#" -gt 0 ]; do
    rest=$1
    shift
    src_dir="$src$rest"
    dst_dir="$dst$rest"
    if [ ! -r "$src_dir" ] || [ ! -x "$src_dir" ]; then failed=1; continue; fi
    if [ -L "$dst_dir" ]; then failed=1; continue; fi
    probe=$dst_dir
    through=
    while [ -n "$probe" ] && [ "$probe" != "$dst" ]; do
      if [ -L "$probe" ]; then through=1; break; fi
      probe=${probe%/*}
    done
    if [ -n "$through" ]; then
      echo "=== $rest is held by a link, merge refused ===" >> "$log" 2>&1 || true
      failed=1
      continue
    fi
    if [ -e "$dst_dir" ] && [ ! -d "$dst_dir" ]; then
      failed=1
      continue
    fi
    if ! mkdir -p "$dst_dir" 2>/dev/null; then failed=1; continue; fi
    # A launch that was killed can leave its copy, which takes the space this one needs.
    for save_stage in "$dst_dir"/.bridgeplay-save.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]; do
      [ -f "$save_stage" ] && [ ! -L "$save_stage" ] || continue
      unlock_file "$save_stage"
      rm -f "$save_stage" || true
    done
    for entry in "$src_dir"/* "$src_dir"/.[!.]* "$src_dir"/..?*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      name=${entry##*/}
      if [ -d "$entry" ] && [ ! -L "$entry" ]; then
        set -- "$@" "$rest/$name"
        continue
      fi
      landing="$dst_dir/$name"
      if [ -e "$landing" ] || [ -L "$landing" ]; then
        if [ -L "$entry" ] && [ -L "$landing" ] \
          && [ "$(readlink "$entry")" = "$(readlink "$landing")" ]; then continue; fi
        if [ -f "$entry" ] && [ ! -L "$entry" ] && [ -f "$landing" ] \
          && [ ! -L "$landing" ] && cmp -s "$entry" "$landing"; then continue; fi
        echo "=== conflicting profile file: $landing ===" >> "$log" 2>&1 || true
        failed=1
        continue
      fi
      if [ -L "$entry" ]; then
        if ! cp -Ppn "$entry" "$landing" 2>/dev/null; then
          failed=1
        fi
      else
        save_stage=$(mktemp "$dst_dir/.bridgeplay-save.XXXXXX") || { failed=1; continue; }
        if stage_save "$entry" "$save_stage" && publish_save "$save_stage" "$landing" 2>> "$log"; then
          protect_save "$landing"
        else
          rm -f "$save_stage"
          failed=1
        fi
      fi
    done
  done
  [ -z "$failed" ]
}

# cp -p also copies Finder's Locked flag and any access list. Either can stop the copy from
# being moved into place or deleted, so they come off here and protect_save puts them back.
# cp can fail on a file's times or attributes after copying all of it, so cmp decides.
stage_save() {
  # The new folder's access list can deny writing to the file mktemp made, but not making one.
  unlock_file "$2"
  rm -f "$2" || true
  cp -p "$1" "$2" 2>/dev/null || true
  save_flags=$(stat -f %Sf "$2" 2>/dev/null) || save_flags=
  # chmod -E can't read the word ls puts on an inherited entry.
  # shellcheck disable=SC2012 # find can't print an access list
  save_access=$(ls -lde "$2" 2>/dev/null | sed -n 's/^ *[0-9][0-9]*: //p' | sed 's/ inherited / /')
  unlock_file "$2"
  chmod u+rw "$2" 2>/dev/null || true
  cmp -s "$1" "$2"
}

unlock_file() {
  chflags nouchg,nouappnd "$1" 2>/dev/null || true
  chmod -N "$1" 2>/dev/null || true
}

protect_save() {
  # shellcheck disable=SC2216 # chmod -E reads the list from stdin
  [ -z "$save_access" ] || printf '%s\n' "$save_access" | chmod -E "$1" 2>> "$log" || true
  for flag in uchg uappnd; do
    case ",$save_flags," in
      *",$flag,"*) chflags "$flag" "$1" 2>> "$log" || true ;;
    esac
  done
}

# exFAT and some network shares have no hard links, which place_seed_entry needs for a file.
publish_save() {
  place_seed_entry "$1" "$2" && return
  [ ! -e "$2" ] && [ ! -L "$2" ] && mv -n "$1" "$2" && [ ! -e "$1" ] || return 1
  [ -d "$2" ] || return 0
  # A folder appeared at $2 and took the copy inside it.
  rm -f "$2/${1##*/}"
  return 1
}

# Steam Cloud stuff
migrate_user_paths() {
  profile=$1
  migration_failed=0
  for pair in \
    "Local Settings/Application Data|AppData/Local|../AppData/Local" \
    "Application Data|AppData/Roaming|./AppData/Roaming" \
    "My Documents|Documents|./Documents"; do
    old_rel=${pair%%|*}
    rest=${pair#*|}
    new_rel=${rest%%|*}
    link=${rest#*|}
    old="$profile/$old_rel"
    new="$profile/$new_rel"
    case "$(readlink "$new" 2>/dev/null || true)" in
      *"drive_c/users/steamuser/$old_rel") rm -f "$new" 2>/dev/null || true ;;
    esac
    if [ -L "$new" ]; then
      echo "=== $new_rel is a link, rebuild the prefix for cloud saves ===" \
        >> "$log" 2>&1 || true
      migration_failed=1
      continue
    fi
    held=
    for rel in "$old_rel" "$new_rel"; do
      probe=$rel
      while [ "$probe" != "${probe%/*}" ]; do
        probe=${probe%/*}
        if [ -L "$profile/$probe" ]; then held=$probe; break; fi
      done
      if [ -n "$held" ]; then break; fi
    done
    if [ -n "$held" ]; then
      echo "=== $held is a link, rebuild the prefix for cloud saves ===" \
        >> "$log" 2>&1 || true
      migration_failed=1
      continue
    fi
    if [ -e "$old" ] && [ ! -L "$old" ]; then
      if ! merge_user_dir "$old" "$new"; then
        echo "=== $old_rel did not merge into $new_rel, left in place ===" \
          >> "$log" 2>&1 || true
        migration_failed=1
        continue
      fi
      backup="$old BACKUP"
      backup_number=2
      while [ -e "$backup" ] || [ -L "$backup" ]; do
        backup="$old BACKUP $backup_number"
        backup_number=$((backup_number + 1))
      done
      if ! mv "$old" "$backup" 2>> "$log"; then
        echo "=== $old_rel could not be moved aside, cloud saves stay split ===" \
          >> "$log" 2>&1 || true
        migration_failed=1
        continue
      fi
    fi
    if [ ! -e "$old" ] && [ ! -L "$old" ]; then
      mkdir -p "${old%/*}" 2>/dev/null || true
      ln -s "$link" "$old" 2>/dev/null \
        || echo "=== $old_rel could not be aliased onto $new_rel ===" >> "$log" 2>&1 \
        || true
    elif [ -L "$old" ] && [ "$(readlink "$old")" != "$link" ]; then
      rm -f "$old" 2>/dev/null || true
      ln -s "$link" "$old" 2>/dev/null \
        || echo "=== $old_rel could not be aliased onto $new_rel ===" >> "$log" 2>&1 \
        || true
    fi
  done
  [ "$migration_failed" -eq 0 ]
}

lay_out_proton_profile() {
  users="${1:-$WINEPREFIX}/drive_c/users"
  if [ -d "$users/crossover" ] && [ ! -L "$users/crossover" ]; then
    echo "=== prefix predates the steamuser layout, rebuild it for cloud saves ===" \
      >> "$log" 2>&1 || true
    return 0
  fi
  profile="$users/steamuser"
  if [ -L "$profile" ]; then
    echo "=== the profile is a link, rebuild the prefix for cloud saves ===" \
      >> "$log" 2>&1 || true
    return 0
  fi
  mkdir -p "$profile" 2>/dev/null || return 0
  for folder in Documents Desktop Downloads Music Pictures Videos Templates \
      AppData/Local AppData/Roaming; do
    mkdir -p "$profile/$folder" 2>/dev/null || true
  done
  migrate_user_paths "$profile" || return 1
  if [ -L "$users/crossover" ] && [ ! -e "$users/crossover" ]; then
    rm -f "$users/crossover" 2>/dev/null || true
  fi
  if [ ! -e "$users/crossover" ] \
    && ln -s steamuser "$users/crossover" 2>/dev/null; then
    echo "=== pointed crossover at steamuser ===" >> "$log" 2>&1 || true
  fi
  fold_wine_profile
}

# Stock Wine (the WineHQ engine) names the profile after the Mac user, where CrossOver's
# lineage uses crossover. Same rule as set_home_dir in Wine's ntdll/unix/loader.c.
wine_profile_name() {
  case "$np_build" in winehq-*) ;; *) return 1 ;; esac
  wine_user=${USER:-}
  [ -n "$wine_user" ] || wine_user=$(id -un 2>/dev/null) || return 1
  wine_user=${wine_user##*/}
  wine_user=${wine_user##*\\}
  case "$(printf '%s' "$wine_user" | tr '[:upper:]' '[:lower:]')" in
    ''|.|..|steamuser|crossover|public) return 1 ;;
  esac
  printf '%s' "$wine_user"
}

present() { [ -e "$1" ] || [ -L "$1" ]; }

# The name in $1 that $2 matches ignoring case, else $2. A case-sensitive volume keeps
# "Saves" and "saves" apart, but Wine reads them as one.
fold_landing() {
  # Listed from inside, so only "./<name>" lines are names; a newline in one cannot pass
  # for another name once checked on disk.
  matches=$(cd -P -- "$1" 2>/dev/null && find . -mindepth 1 -maxdepth 1 | want=$2 awk '
    substr($0, 1, 2) == "./" && tolower(substr($0, 3)) == tolower(ENVIRON["want"]) {
      print substr($0, 3)
    }') || matches=""
  while IFS= read -r found; do
    if [ -n "$found" ] && present "$1/$found"; then
      printf '%s' "$1/$found"
      return 0
    fi
  done <<EOF_MATCHES
$matches
EOF_MATCHES
  printf '%s' "$1/$2"
}

# Renames $1 to the free name $2. mv puts it inside a folder that appeared at $2 since the
# check, so the inode says where it went, and a move that nested goes back. Each move is
# noted first, relative to users so a moved library still matches, and the next launch puts
# back one that a killed launch left nested. No move starts while one is unresolved.
fold_move() {
  ! present "$fold_record" || return 1
  # The note is one path per line, so a name with a line break stays put.
  case "${1#"$users"/}${2#"$users"/}" in *'
'*)
    echo "=== ${1#"$users"/} has a line break in its name, rename it to move it into steamuser ===" \
      >> "$log" 2>&1 || true
    return 1 ;;
  esac
  moving=$(stat -f %i "$1" 2>/dev/null) || return 1
  printf '%s\n%s\n%s\n' "$moving" "${1#"$users"/}" "${2#"$users"/}" > "$fold_record" || return 1
  mv -n "$1" "$2" 2>> "$log" || return 1
  fold_unnest
}

# Puts back the move noted by fold_move if it went inside a folder at its target's name.
# Returns 0 only for a move that landed. The note goes only once the file is found where it
# landed or where it started; while it is anywhere else the note stays and launches stop.
fold_unnest() {
  present "$fold_record" || return 0
  fold_moved="" fold_source="" fold_target=""
  if [ -f "$fold_record" ] && [ ! -L "$fold_record" ]; then
    { IFS= read -r fold_moved && IFS= read -r fold_source && IFS= read -r fold_target; } \
      < "$fold_record" || true
  fi
  case "/$fold_source/:/$fold_target/" in
    *//*|*/../*|*/./*) fold_moved="" ;;
  esac
  case "$fold_moved" in ''|*[!0-9]*)
    # Only a note, never a file a game wrote: dropping it leaves every save where it is.
    echo "=== dropped an unreadable note of a move into steamuser ===" >> "$log" 2>&1 || true
    rm -f "$fold_record" 2>/dev/null || true
    return 1 ;;
  esac
  fold_source="$users/$fold_source"
  fold_target="$users/$fold_target"
  if [ "$(stat -f %i "$fold_target" 2>/dev/null)" = "$fold_moved" ] && ! present "$fold_source"; then
    rm -f "$fold_record"
    return 0
  fi
  fold_nested="$fold_target/${fold_source##*/}"
  if [ "$(stat -f %i "$fold_nested" 2>/dev/null)" = "$fold_moved" ] && ! present "$fold_source"; then
    # A killed launch may have left the source's folder gone.
    mkdir -p "${fold_source%/*}" 2>/dev/null || true
    mv -n "$fold_nested" "$fold_source" 2>> "$log" || true
    if [ "$(stat -f %i "$fold_source" 2>/dev/null)" = "$fold_moved" ]; then
      echo "=== put back ${fold_source#"$users"/}, which went inside a folder at its name ===" \
        >> "$log" 2>&1 || true
    fi
  fi
  # A move put back, or one that never happened, did not land.
  if [ "$(stat -f %i "$fold_source" 2>/dev/null)" = "$fold_moved" ]; then
    rm -f "$fold_record"
  else
    echo "=== ${fold_source#"$users"/} is not where its move left it; put it back, then delete $fold_record ===" \
      >> "$log" 2>&1 || true
  fi
  return 1
}

fold_inside_profile() {
  fold_resolved=$(cd -P -- "$1" 2>/dev/null && pwd) || return 1
  fold_profile=$(cd -P -- "$profile" 2>/dev/null && pwd) || return 1
  case "$fold_resolved/" in "$fold_profile"/?*) return 0 ;; esac
  return 1
}

# Moves what is in $1 into $2. Renames only, so a launch killed partway leaves every file
# whole on one side or the other. A file that differs from the one already in $2 is kept
# beside it as "<name> BACKUP" and printed. Fails if anything could not move.
fold_user_dir() (
  status=0
  # Unreadable, the folder would look empty and be dropped from the live profile.
  [ -r "$1" ] && [ -x "$1" ] || exit 1
  for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    present "$entry" || continue
    landing="$2/${entry##*/}"
    if [ "$fold_case" = 1 ] && ! present "$landing"; then
      landing=$(fold_landing "$2" "${entry##*/}")
    fi
    if ! present "$landing"; then
      fold_move "$entry" "$landing" || status=1
      continue
    fi
    # Wine's links out to the Mac's home folders: what is behind them stays there.
    [ ! -L "$entry" ] || continue
    # A link inside steamuser (My Documents to Documents) is merged through, as
    # migrate_user_paths does; one that leads out of the profile is not.
    if [ -d "$entry" ] && [ -d "$landing" ] && { [ ! -L "$landing" ] || fold_inside_profile "$landing"; }; then
      if fold_user_dir "$entry" "$landing"; then
        rmdir "$entry" 2>/dev/null || true
      else
        status=1
      fi
      continue
    fi
    # The live name, then "<name> BACKUP", "<name> BACKUP 2"...: a copy already there is
    # dropped, otherwise the first free name takes it.
    parked=$landing
    parked_number=1
    while present "$parked"; do
      if [ -f "$entry" ] && [ -f "$parked" ] && [ ! -L "$parked" ] && cmp -s "$entry" "$parked"; then
        rm -f "$entry" || status=1
        continue 2
      fi
      parked="$landing BACKUP"
      [ "$parked_number" -eq 1 ] || parked="$parked $parked_number"
      parked_number=$((parked_number + 1))
    done
    if fold_move "$entry" "$parked"; then
      printf '%s\n' "$parked"
    else
      status=1
    fi
  done
  exit "$status"
)

# Steam Cloud syncs users/steamuser, so a profile under the Mac user's name splits a game's
# saves from its cloud saves (#2618). Folds it into steamuser and links the name there.
fold_wine_profile() {
  wine_user=$(wine_profile_name) || return 0
  fold_record="$users/.notproton-fold-moving"
  fold_unnest || true
  if present "$fold_record"; then
    echo "=== an earlier move into steamuser could not be put back ===" >> "$log" 2>&1 || true
    return 1
  fi
  own="$users/$wine_user"
  if [ -L "$own" ]; then
    [ "$(readlink "$own")" = steamuser ] \
      || echo "=== users/$wine_user is a link elsewhere, cloud saves may be split ===" >> "$log" 2>&1 \
      || true
    return 0
  fi
  [ ! "$own" -ef "$profile" ] || return 0
  if [ -e "$own" ]; then
    if [ ! -d "$own" ]; then
      echo "=== users/$wine_user is not a folder, cloud saves may be split ===" >> "$log" 2>&1 || true
      return 0
    fi
    fold_case=1
    [ ! "$users/STEAMUSER" -ef "$profile" ] || fold_case=0
    leftover=""
    if fold_parked=$(fold_user_dir "$own" "$profile"); then
      find "$own" -depth -type d -empty -delete 2>/dev/null || true
      # Only Wine's links out to the Mac's home folders may be left.
      if present "$own"; then
        leftover=$(find "$own" ! -type d ! -type l 2>&1) || leftover=unreadable
      fi
    else
      leftover=unmoved
    fi
    if [ -n "$fold_parked" ]; then
      printf '%s\n' "$fold_parked" | sed 's/^/=== kept both copies, this one as: /; s/$/ ===/' \
        >> "$log" 2>&1 || true
    fi
    if [ -n "$leftover" ]; then
      echo "=== users/$wine_user did not all move into steamuser, left in place ===" \
        >> "$log" 2>&1 || true
      return 1
    fi
    fold_homes=""
    if present "$own"; then
      # What a game saved through these is in the Mac's home folders, and stays there.
      fold_homes=$(find "$own" -type l 2>/dev/null) || fold_homes=""
      printf '%s\n' "$fold_homes" | while IFS= read -r home_link; do
        [ -n "$home_link" ] || continue
        echo "=== ${home_link#"$users"/} led to $(readlink "$home_link"), whose files stay there ===" \
          >> "$log" 2>&1 || true
      done
      # Kept as a pointer to the Mac's home folders the links lead to.
      aside="$own BACKUP"
      aside_number=2
      while present "$aside"; do
        aside="$own BACKUP $aside_number"
        aside_number=$((aside_number + 1))
      done
      mv -n "$own" "$aside" 2>> "$log" || return 1
    fi
    echo "=== moved users/$wine_user into steamuser, where Steam Cloud syncs ===" >> "$log" 2>&1 || true
    fold_note=""
    [ -z "$fold_parked" ] \
      || fold_note=$(alert_text "Conflicting copies have BACKUP in their names.")
    [ -z "$fold_homes" ] \
      || fold_note=$(alert_join "$fold_note" "$(alert_text "Files in your Mac's home folders stay put.")")
    [ -z "$fold_note" ] || notify_user "Saves moved for Steam Cloud" "$fold_note"
  fi
  ln -s steamuser "$own" 2>/dev/null \
    || echo "=== could not point users/$wine_user at steamuser ===" >> "$log" 2>&1 || true
}

controller_ids() {
  printf '%s\n' "$1" | tr ',' '\n' | tr 'A-F' 'a-f' \
    | sed -n 's/^[[:space:]]*0x\([0-9a-f]\{4\}\)\/0x\([0-9a-f]\{4\}\)[[:space:]]*$/\1\/\2/p' \
    | sort -u
}

ids_without() {
  printf '%s\n' "$2" -- "$1" \
    | awk '$0 == "--" { s = 1; next } !s { b[$0]; next } $0 != "" && !($0 in b)'
}

hidraw_lines() {
  printf '%s\n' "$2" | while read -r id; do
    [ -n "$id" ] || continue
    if [ "$1" = add ]; then
      printf '%s\r\n' "[HKEY_LOCAL_MACHINE\\System\\CurrentControlSet\\Services\\WineBus\\Devices\\$id]" \
        '"Hidraw"=dword:00000000' ''
    else
      printf '%s\r\n' "[HKEY_LOCAL_MACHINE\\System\\CurrentControlSet\\Services\\WineBus\\Devices\\$id]" \
        '"Hidraw"=-' ''
    fi
  done
}

# Older versions kept these records beside the prefix. The first launch after an update moves
# them in, and into backups made before it, or what Bridgeplay set back then could never be
# taken out again.
adopt_prefix_record() {
  old_record="$STEAM_COMPAT_DATA_PATH/${1##*/}"
  [ -n "$STEAM_COMPAT_DATA_PATH" ] && [ -f "$old_record" ] && [ ! -L "$old_record" ] || return 0
  for backup in "$STEAM_COMPAT_DATA_PATH"/pfx.previous*; do
    [ -d "$backup" ] && [ ! -L "$backup" ] || continue
    [ -L "$backup/${1##*/}" ] || cp -n "$old_record" "$backup/${1##*/}" 2>/dev/null || true
  done
  if [ -e "$1" ] || [ -L "$1" ]; then rm -f "$old_record"; else mv -n "$old_record" "$1"; fi || true
}

write_owned_controllers() {
  if printf '%s\n' "$1" | sed '/^$/d' | sort -u > "$controllers_file.new" \
    && mv -f "$controllers_file.new" "$controllers_file"; then
    return 0
  fi
  rm -f "$controllers_file.new"
  return 1
}

# Proton hides the controllers that Steam Input handles from the Wine process. CrossOver
# still reads a few directly (DualSense, DualShock 4, Switch 1 Pro Controller and Joy-Cons),
# so Hidraw=0 hides those too. The Switch controllers get Hidraw=0 even when Steam Input
# is off, to avoid silently breaking controller support in most games.
plan_hidden_controllers() {
  controllers_file="$WINEPREFIX/notproton-hidden-controllers"
  adopt_prefix_record "$controllers_file"
  controllers_add=""
  controllers_remove=""
  controllers_wanted=""
  [ -n "$WINEPREFIX" ] && [ ! -L "$controllers_file" ] && [ ! -L "$controllers_file.new" ] || return 1
  owned=""
  [ ! -f "$controllers_file" ] || owned=$(sed -n '/^[0-9a-f]\{4\}\/[0-9a-f]\{4\}$/p' "$controllers_file")
  # A value-only removal leaves the device key in place. It can be hidden again later.
  hidraw_entries=""
  [ ! -f "$WINEPREFIX/system.reg" ] || hidraw_entries=$(tr '[:upper:]' '[:lower:]' < "$WINEPREFIX/system.reg" \
    | awk '/^\[/ {
        id = ""
        if (sub(/^\[system\\\\controlset001\\\\services\\\\winebus\\\\devices\\\\/, "")) {
          sub(/\].*$/, "")
          if ($0 ~ /^[0-9a-f]{4}\/[0-9a-f]{4}$/) id = $0
        }
        next
      }
      id && /^"hidraw"=/ { print id, ($0 == "\"hidraw\"=dword:00000000" ? "zero" : "custom") }')
  in_registry=$(printf '%s\n' "$hidraw_entries" | cut -d ' ' -f 1)
  owned=$(ids_without "$owned" "$(printf '%s\n' "$hidraw_entries" | sed -n 's/ custom$//p')")
  if [ "$NOTPROTON_RAW_CONTROLLERS" != "1" ]; then
    controllers_wanted=$(ids_without "$(controller_ids "$SDL_GAMECONTROLLER_IGNORE_DEVICES")" \
      "$(controller_ids "$SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT")")
    controllers_wanted=$(printf '%s\n' "$controllers_wanted" 057e/2006 057e/2007 057e/2009 | sed '/^$/d' | sort -u)
    # Steam sends install scripts no ignore list. Keep the game's hidden controllers instead of clearing them.
    if [ "$verb" = run ]; then
      controllers_wanted=$(printf '%s\n' "$controllers_wanted" "$owned" | sed '/^$/d' | sort -u)
    fi
    controllers_wanted=$(ids_without "$controllers_wanted" "$(ids_without "$in_registry" "$owned")")
  fi
  controllers_add=$(ids_without "$controllers_wanted" "$in_registry")
  controllers_remove=$(ids_without "$owned" "$controllers_wanted")
  controllers_remove=$(printf '%s\n' "$hidraw_entries" "$controllers_remove" \
    | awk '$2 == "zero" { zero[$1] } NF == 1 && ($1 in zero)')
  write_owned_controllers "$owned
$controllers_wanted"
}

# Sets Wine's DisableHidraw for games with BRIDGEPLAY_DISABLE_HIDRAW=1 (the panel's "Fix a pad
# that shows up twice"). When it's off, the value is removed only if Bridgeplay set it.
plan_disable_hidraw() {
  hidraw_file="$WINEPREFIX/notproton-disable-hidraw"
  adopt_prefix_record "$hidraw_file"
  hidraw_value=""
  [ -n "$WINEPREFIX" ] && [ ! -L "$hidraw_file" ] || return 1
  hidraw_set=""
  [ ! -f "$WINEPREFIX/system.reg" ] || hidraw_set=$(tr '[:upper:]' '[:lower:]' < "$WINEPREFIX/system.reg" \
    | awk '/^\[/ { s = index($0, "[system\\\\controlset001\\\\services\\\\winebus]") == 1; next }
      s && /^"disablehidraw"=/ { print ($0 == "\"disablehidraw\"=dword:00000001" ? "1" : "custom"); exit }')
  if [ "$hidraw_set" = custom ] && [ "$NOTPROTON_DISABLE_HIDRAW" != "1" ]; then
    rm -f "$hidraw_file"
    return
  fi
  if [ "$NOTPROTON_DISABLE_HIDRAW" = "1" ]; then
    [ "$hidraw_set" = 1 ] || hidraw_value='"DisableHidraw"=dword:00000001'
  elif [ -f "$hidraw_file" ] && [ -n "$hidraw_set" ]; then
    hidraw_value='"DisableHidraw"=-'
  fi
}

winebus_lines() {
  [ -n "$hidraw_value" ] || return 0
  printf '%s\r\n' '[HKEY_LOCAL_MACHINE\System\CurrentControlSet\Services\WineBus]' "$hidraw_value" ''
}

# High Resolution doubles LogPixels and turning it off halves it
plan_logpixels() {
  dpi_value=""
  new_dpi=""
  read -r retina_was dpi <<EOF
$({ [ ! -f "$WINEPREFIX/user.reg" ] || tr '[:upper:]' '[:lower:]' < "$WINEPREFIX/user.reg"; } | awk '
  /^\[/ { s = 0
    if (index($0, "[software\\\\wine\\\\mac driver]") == 1) s = 1
    else if (index($0, "[control panel\\\\desktop]") == 1) s = 2
    next }
  s == 1 && $0 ~ /^"retinamode"="[yt1]/ { r = 1 }
  s == 2 && $0 ~ /^"logpixels"=dword:[0-9a-f]+$/ && length($0) <= 26 { d = substr($0, 19) }
  END { print r + 0, d }')
EOF
  [ -n "$dpi" ] || [ ! -f "$WINEPREFIX/system.reg" ] || dpi=$(tr '[:upper:]' '[:lower:]' < "$WINEPREFIX/system.reg" \
    | awk '/^\[/ { s = index($0, "[system\\\\controlset001\\\\hardware profiles\\\\current\\\\software\\\\fonts]") == 1; next }
      s && $0 ~ /^"logpixels"=dword:[0-9a-f]+$/ && length($0) <= 26 { print substr($0, 19); exit }')
  dpi=$((0x${dpi:-0}))
  [ "$dpi" -gt 0 ] || dpi=96
  if [ "$NOTPROTON_RETINA" = "1" ]; then
    [ "$retina_was" = 1 ] && [ "$dpi" -ge 110 ] || [ "$dpi" -gt 2147483647 ] || new_dpi=$((dpi * 2))
  elif [ "$retina_was" = 1 ]; then
    new_dpi=$((dpi / 2))
    [ "$new_dpi" -ge 96 ] || new_dpi=96
  fi
  [ -z "$new_dpi" ] || [ "$new_dpi" -eq "$dpi" ] || dpi_value=$(printf '"LogPixels"=dword:%08x' "$new_dpi")
}

video_lines() {
  [ "$verb" = waitforexitandrun ] || return 0
  printf '%s\r\n' '[HKEY_CURRENT_USER\Software\Wine\Mac Driver]' "$retina_line" ''
  [ -n "$dpi_value" ] || return 0
  printf '%s\r\n' '[HKEY_CURRENT_USER\Control Panel\Desktop]' "$dpi_value" ''
}

import_prefix_settings() {
  if [ "$NOTPROTON_RETINA" = "1" ]; then
    retina_line='"RetinaMode"="y"'
  else
    retina_line='"RetinaMode"=-'
  fi
  dpi_value=""
  controllers_planned=0
  if plan_hidden_controllers 2>/dev/null; then
    controllers_planned=1
  else
    controllers_add=""
    controllers_remove=""
    echo "=== could not track the hidden controllers, leaving them as they are ===" >> "$log" 2>&1 || true
  fi
  hidraw_planned=0
  if plan_disable_hidraw 2>/dev/null; then
    hidraw_planned=1
    if [ "$NOTPROTON_DISABLE_HIDRAW" = "1" ] && [ -n "$hidraw_value" ]; then
      : > "$hidraw_file" 2>/dev/null || hidraw_value=""
    fi
  else
    hidraw_value=""
    echo "=== could not track DisableHidraw, leaving it as it is ===" >> "$log" 2>&1 || true
  fi
  # Steam sends install scripts no launch options, so they keep the game's video settings.
  if [ "$verb" = waitforexitandrun ]; then
    plan_logpixels 2>/dev/null || dpi_value=""
  fi
  settings_file=$(mktemp "$WINEPREFIX/drive_c/notproton-settings.XXXXXX" 2>/dev/null) \
    || settings_file=""
  if [ -z "$settings_file" ] || ! { printf '%s\r\n' \
      'Windows Registry Editor Version 5.00' '' \
      '[HKEY_LOCAL_MACHINE\Software\Microsoft\Windows NT\CurrentVersion\AeDebug]' '"Auto"="0"' '' \
      '[HKEY_LOCAL_MACHINE\Software\Wow6432Node\Microsoft\Windows NT\CurrentVersion\AeDebug]' '"Auto"="0"' '' \
      '[HKEY_CURRENT_USER\Software\Wine\WineDbg]' '"ShowCrashDialog"=dword:00000000' '' \
      && video_lines && printf '%s\r\n' \
      '[HKEY_LOCAL_MACHINE\Software\Classes\steam]' '"URL Protocol"=""' '' \
      '[HKEY_LOCAL_MACHINE\Software\NVIDIA Corporation\Global\NGXCore]' \
      '"FullPath"="C:\\Windows\\System32"' '' \
      '[HKEY_LOCAL_MACHINE\Software\Classes\steam\shell\open\command]' \
      '@="\"C:\\Program Files (x86)\\Steam\\steam.exe\" \"%1\""' '' \
      && hidraw_lines add "$controllers_add" && hidraw_lines remove "$controllers_remove" \
      && winebus_lines; } \
      > "$settings_file" 2>/dev/null; then
    [ -z "$settings_file" ] || rm -f "$settings_file"
    echo "=== could not write the prefix settings, launching without them ===" >> "$log" 2>&1 || true
    # the bridge staging still needs a built prefix
    without_lock_fds ${np_boot_client:+"$np_boot_client"} "$WINELOADER" wineboot --init >> "$log" 2>&1 || true
    return 0
  fi
  without_lock_fds ${np_boot_client:+"$np_boot_client"} "$WINELOADER" reg import "C:\\${settings_file##*/}" >> "$log" 2>&1 \
    && import_status=0 || import_status=$?
  rm -f "$settings_file"
  if [ "$import_status" -eq 0 ] && [ "$hidraw_planned" -eq 1 ] && [ "$NOTPROTON_DISABLE_HIDRAW" != "1" ]; then
    rm -f "$hidraw_file"
  fi
  if [ "$import_status" -eq 0 ] && [ -n "$controllers_add$controllers_remove$hidraw_value$dpi_value" ]; then
    # Wine only reads these keys when it starts, so restart Wine to apply them.
    np_boot_fp=""
    without_lock_fds "$WINESERVER" -k >> "$log" 2>&1 || true
    without_lock_fds "$WINESERVER" -w >> "$log" 2>&1 || true
  fi
  if [ "$import_status" -eq 0 ] && [ "$hidraw_planned" -eq 1 ] && [ "$NOTPROTON_DISABLE_HIDRAW" = "1" ]; then
    echo "controllers: hidraw disabled (BRIDGEPLAY_DISABLE_HIDRAW=1)" >> "$log" 2>&1 || true
  fi
  if [ "$import_status" -eq 0 ] && [ -n "$dpi_value" ]; then
    echo "video: LogPixels=$new_dpi" >> "$log" 2>&1 || true
  fi
  if [ "$import_status" -eq 0 ] && [ "$controllers_planned" -eq 1 ]; then
    write_owned_controllers "$controllers_wanted" 2>/dev/null || true
    if [ "$NOTPROTON_RAW_CONTROLLERS" = "1" ]; then
      echo "controllers: games read them directly (BRIDGEPLAY_RAW_CONTROLLERS=1)" >> "$log" 2>&1 || true
    elif [ -n "$controllers_wanted" ]; then
      echo "controllers: $(printf '%s\n' "$controllers_wanted" | grep -c .) kept off hidraw" \
        >> "$log" 2>&1 || true
    fi
  fi
  [ "$import_status" -eq 0 ] \
    || echo "=== prefix settings import exited status=$import_status ===" >> "$log" 2>&1 || true
}

# The one check of whether this engine runs Direct3D 12. Bridgeplay ARM64 has no D3DMetal and
# its DXMT is 10 and 11 only; a build that ships a d3d12.dll in a backend folder runs D3D12.
engine_lacks_d3d12() {
  [ "$np_arm64_engine" = 1 ] && ! d3dmetal_engine || return 1
  for f in "$backend_root"/*/"$np_win64"/[dD]3[dD]12.[dD][lL][lL]; do
    case "$f" in "$backend_root"/d3d12-stub/*) continue ;; esac
    [ ! -f "$f" ] || return 1
  done
}

# A backend the launch options force (BRIDGEPLAY_BACKEND, else the Steam panel's
# CX_GRAPHICS_BACKEND), when this engine has it.
forced_backend_here() {
  case "${NOTPROTON_BACKEND:-}" in
    dxmt|dxvk|wined3d|d3dmetal) fb_forced=$NOTPROTON_BACKEND ;;
    *)
      case "$(printf '%s' "${CX_GRAPHICS_BACKEND:-}" | tr '[:upper:]' '[:lower:]')" in
        dxmt) fb_forced=dxmt ;;
        dxvk) fb_forced=dxvk ;;
        wined3d|opengl|wine) fb_forced=wined3d ;;
        *) return 1 ;;
      esac ;;
  esac
  backend_available "$fb_forced"
}

# The WineCX tool a launch goes to: the first one in the app's tool list (the current release
# comes first) that is not opt-in and has its run script and runner. Prints its name.
fallback_tool() {
  ft_tab=$(printf '\t')
  [ -n "$np_tool_dir" ] && [ -f "$np_support/tools" ] || return 1
  while IFS=$ft_tab read -r ft_name ft_build ft_flavor _ ft_optin || [ -n "$ft_name" ]; do
    case "$ft_name" in ''|*[!A-Za-z0-9._-]*|.*) continue ;; esac
    case "$ft_build" in winecx-*) ;; *) continue ;; esac
    case "$ft_build" in *[!A-Za-z0-9.-]*) continue ;; esac
    [ "$ft_flavor" = rosetta ] && [ -z "$ft_optin" ] || continue
    [ -x "${np_tool_dir%/*}/$ft_name/run" ] || continue
    [ -d "$np_support/runners/crossover-$ft_build/CrossOver/lib/wine/x86_64-unix" ] || continue
    printf '%s' "$ft_name"
    return 0
  done < "$np_support/tools"
  return 1
}

# Bridgeplay ARM64 hands a launch it can't run to the WineCX tool before anything touches the
# prefix, so no ARM64 prefix is made for it: a conf's ENGINE=rosetta, kernel anti-cheat, and a
# game that imports d3d12.dll, unless the launch options force a backend this engine has. The
# WineCX run script gets the verb, the arguments and the environment this one started with.
# A bounded scan can miss the actual DX12 exe. Only a new game launch can clear that choice.
# Otherwise helpers prefer ARM64 for mixed installs and recheck for DX12-only updates.
install_dir_imports_d3d12() (
  [ -d "${STEAM_COMPAT_INSTALL_PATH:-}" ] || return 1
  CDPATH='' cd "$STEAM_COMPAT_INSTALL_PATH" || return 1
  find . -maxdepth 4 -type f -iname '*.exe' 2>/dev/null \
    | grep -Eiv '/(_?commonredist|redist|directx|dotnet|vcredist|installers?|support)/|unins|setup|crash' \
    | head -n 16 \
    | {
      fb_dx12=0
      while IFS= read -r fb_pe; do
        if pe_imports_d3d12 "$fb_pe"; then
          [ "$verb" = run ] || exit 0
          fb_dx12=1
        elif [ "$verb" = run ] && pe_imports_d3d12 "$fb_pe" d3d11.dll; then
          exit 1
        fi
      done
      [ "$fb_dx12" = 1 ]
    }
)

arm64_fallback() {
  [ "$np_arm64_engine" = 1 ] && [ -n "$STEAM_COMPAT_DATA_PATH" ] || return 0
  case "$verb" in run|waitforexitandrun) ;; *) return 0 ;; esac
  fb_mark="$STEAM_COMPAT_DATA_PATH/bridgeplay-arm64-fallback"
  fb_last=$(sed -n 1p "$fb_mark" 2>/dev/null) || fb_last=""
  fb_code="" fb_why=""
  if [ "$gamefix_engine" = rosetta ]; then
    fb_code=engine fb_why="the ${gamefix_from_ENGINE:-gamefix} conf says ENGINE=rosetta"
  elif [ -n "$gamefix_anticheat" ]; then
    fb_code=anticheat fb_why="ANTICHEAT=$gamefix_anticheat in the ${gamefix_from_ANTICHEAT:-gamefix} conf"
  elif fb_found=$(find_kernel_anticheat "$STEAM_COMPAT_INSTALL_PATH") && [ -n "$fb_found" ]; then
    fb_code=anticheat fb_why="kernel anti-cheat $fb_found"
  elif ! engine_lacks_d3d12 || forced_backend_here; then
    :
  elif [ "$verb" = waitforexitandrun ]; then
    # The exe EXE (a conf or the launch options) starts in place of Steam's, worked out
    # quietly: launcher_skip logs it again when the launch goes on.
    fb_log=$log
    log=/dev/null
    launcher_skip "$1" || true
    log=$fb_log
    fb_exe=${skip_exe:-$1}
    if [ -f "$fb_exe" ] && imports_d3d12 "$fb_exe"; then
      fb_code=d3d12 fb_why="the game imports d3d12.dll and this engine has no Direct3D 12"
    # An exe importing neither Direct3D is a launcher (The Last of Us Part I starts
    # launcher.exe), so the game's own exes decide; one importing d3d11.dll is the game.
    elif ! pe_imports_d3d12 "$fb_exe" d3d11.dll && install_dir_imports_d3d12; then
      fb_code=d3d12 fb_why="the game starts through a launcher, and an exe of the game imports d3d12.dll"
    fi
  elif [ "$fb_last" = d3d12 ]; then
    fb_code=d3d12 fb_why="the game's last launch imports d3d12.dll and this engine has no Direct3D 12"
  elif install_dir_imports_d3d12; then
    fb_code=d3d12 fb_why="an exe of the game imports d3d12.dll and this engine has no Direct3D 12"
  fi
  if [ "$verb" = waitforexitandrun ]; then
    printf '%s\n' "${fb_code:-arm64}" > "$fb_mark" 2>/dev/null || true
  fi
  [ -n "$fb_code" ] || return 0
  if ! fb_tool=$(fallback_tool); then
    echo "fallback: $fb_why, but no WineCX tool is set up to run it" >> "$log" 2>&1 || true
    show_alert "Install WineCX to play" "This game needs WineCX. Set it up in Bridgeplay, then launch the game again."
    np_outcome=engine_missing
    exit 1
  fi
  echo "fallback: $fb_why, handing the launch to $fb_tool" >> "$log" 2>&1 || true
  if [ "$verb" = waitforexitandrun ] && [ "$fb_last" != "$fb_code" ]; then
    case "$fb_code" in
      d3d12) notify_user "This game runs on WineCX" "Games that use DirectX 12 still need WineCX." ;;
      anticheat) notify_user "This game runs on WineCX" "This game's anti-cheat doesn't run on ARM64." ;;
      *) notify_user "This game runs on WineCX" "It doesn't run on the ARM64 engine yet." ;;
    esac
  fi
  trap - EXIT
  # shellcheck disable=SC2016 # the inner shell expands them
  exec /usr/bin/env -i /bin/sh -c 'eval "$1"; shift; exec "$@"' bridgeplay-fallback "$np_entry_env" \
    "${np_tool_dir%/*}/$fb_tool/run" "$verb" "$@"
}

mark "engine check"
arm64_fallback "$@"

mark "runner check"
if [ -z "$np_build" ] || [ ! -d "$CX_ROOT/lib/wine" ]; then
  echo "=== build ${np_build:-(none recorded)} behind this compatibility tool is not set up, set it up in Bridgeplay ===" >> "$log" 2>&1 || true
  show_alert "CrossOver is not set up" "Set it up for {1} in Bridgeplay, or pick another tool in Steam." "$(alert_safe "$np_display")"
  np_outcome=engine_missing
  exit 1
fi
echo "runner: build $np_build ($np_display) at $CX_ROOT" >> "$log" 2>&1 || true

# Whether the engine's loader starts at all: wine --version stops before any prefix or server.
engine_loader_runs() {
  without_lock_fds "$WINELOADER" --version >> "$log" 2>&1 < /dev/null
}

# Succeeds when macOS is older than $1.$2.
macos_before() {
  /usr/bin/sw_vers -productVersion 2>/dev/null \
    | awk -F . -v major="$1" -v minor="$2" '{ found = 1; old = ($1 + 0 < major || ($1 + 0 == major && $2 + 0 < minor)) }
      END { exit !(found && old) }'
}

# Intel Wine needs Rosetta 2; without it every Wine call fails with "Bad CPU type" and the
# prefix check misreports it as a broken prefix. macOS updates can drop Rosetta.
mark "rosetta check"
case "$(/usr/bin/file -b "$WINESERVER" 2>/dev/null)" in
  *arm64*)
    # ARM64 Wine needs what macOS 26.5 added (CrossOver falls back to Rosetta before it).
    if [ "${wine_unix##*/}" = aarch64-unix ] && macos_before 26 5 && ! engine_loader_runs; then
      echo "=== Wine through FEX did not start: it needs macOS 26.5 or later ===" >> "$log" 2>&1 || true
      fex_body="Update macOS, or pick the Rosetta tool for {1} in Steam."
      if [ "$np_arm64_engine" = 1 ]; then
        fex_body="Update macOS, or pick a WineCX tool in Steam."
      fi
      show_alert "This tool needs macOS 26.5" "$fex_body" "$(alert_safe "$(preview_name "${np_display% - FEX}")")"
      np_outcome=engine_unsupported
      exit 1
    fi
    ;;
  *)
    # Probing a Mac tool can fail where the engine still runs (macOS 28's game test mode keeps
    # Rosetta for games only), so the engine's own loader decides.
    if ! /usr/bin/arch -x86_64 /usr/bin/true 2>/dev/null; then
      if engine_loader_runs; then
        echo "=== arch -x86_64 failed, but the engine's loader runs, so Rosetta is there for it ===" >> "$log" 2>&1 || true
      else
        echo "=== Rosetta 2 is not installed, Wine cannot run: softwareupdate --install-rosetta --agree-to-license ===" >> "$log" 2>&1 || true
        show_alert "Rosetta 2 is not installed" "Run in Terminal, then relaunch: softwareupdate --install-rosetta --agree-to-license"
        np_outcome=rosetta_missing
        exit 1
      fi
    fi
    ;;
esac

# Each CrossOver build needs its own template.
# FEX builds need two, one for FEX/arm64 Wine and one for Rosetta/AMD64 Wine
runner_id=""
[ -z "$np_build" ] || runner_id="crossover-$np_build-${wine_unix##*/}"

in_template_env() {
  prefix="$1"
  shift
  without_lock_fds \
    env -i HOME="$HOME" USER="${USER:-}" LOGNAME="${LOGNAME:-}" TMPDIR="${TMPDIR:-/tmp}" \
    LANG="${LANG:-}" LC_ALL="${LC_ALL:-}" \
    PATH="$CX_ROOT/bin:/usr/bin:/bin:/usr/sbin:/sbin" CX_ROOT="$CX_ROOT" CX_HOME="$CX_HOME" \
    WINEDLLPATH="$CX_ROOT/lib/wine/x86_64-windows:$wine_unix" \
    ${np_addon_overrides:+WINEDLLOVERRIDES="$np_addon_overrides"} \
    WINELOADER="$WINELOADER" WINESERVER="$WINESERVER" WINEPREFIX="$prefix" "$@"
}

seed_scratch=""
seed_building=0
seed_merging=0
# shellcheck disable=SC2329 # the traps in seed_prefix_from_template invoke this
abandon_seed() {
  # A signal, as Steam's Stop sends: the exit status it carries is not a failure.
  np_signalled=1
  if [ -n "$seed_scratch" ]; then
    if [ "$seed_building" -eq 1 ]; then
      in_template_env "$seed_scratch" "$WINESERVER" -k >/dev/null 2>&1 || true
      in_template_env "$seed_scratch" "$WINESERVER" -w >/dev/null 2>&1 || exit "$1"
    fi
    # Half moved into the prefix: finish now, or keep the rest for the next launch to finish.
    if [ "$seed_merging" -eq 0 ] || { unnest_seed_entry && merge_seed_tree move; }; then
      rm -rf "$seed_scratch" 2>/dev/null || true
    fi
  fi
  exit "$1"
}

prefix_server_dir() {
  [ -n "${1:-$WINEPREFIX}" ] || return 1
  ids=$(stat -f '%d-%i' "${1:-$WINEPREFIX}" 2>/dev/null) || return 1
  [ -n "$ids" ] || return 1
  # Callers lsof and kill -9 whatever is open under this path: refuse a link or a folder
  # another macOS user planted in the shared /tmp.
  for owned in "/tmp/.wine-$(id -u)" \
    "/tmp/.wine-$(id -u)/server-$(printf '%x-%x' "${ids%-*}" "${ids#*-}")"; do
    [ ! -L "$owned" ] || return 1
    [ ! -e "$owned" ] || [ "$(stat -f %u "$owned" 2>/dev/null)" = "$(id -u)" ] || return 1
  done
  printf '%s' "$owned"
}

# A leftover named after a live pid is another launch's, unless the pid is ours: macOS gave
# a dead launch's pid to this one, and this launch has not made its own folder yet.
seed_owner_alive() {
  [ "$1" != "$$" ] && kill -0 "$1" 2>/dev/null
}

sweep_dead_seeds() {
  for leftover in "$@"; do
    [ -d "$leftover" ] && [ ! -L "$leftover" ] || continue
    case "${leftover##*.}" in ''|0|*[!0-9]*) continue ;; esac
    [ "$(stat -f %u "$leftover" 2>/dev/null)" = "$(id -u)" ] || continue
    seed_owner_alive "${leftover##*.}" && continue
    stale_server=$(prefix_server_dir "$leftover") || continue
    if [ -d "$stale_server" ]; then
      stale_users=$(lsof -t +D "$stale_server" 2>&1 || true)
      [ -z "$stale_users" ] || continue
    fi
    rm -rf "$leftover" 2>/dev/null || true
  done
}

same_volume() {
  one=$(stat -f %d "$1" 2>/dev/null) || return 1
  two=$(stat -f %d "$2" 2>/dev/null) || return 1
  [ "$one" = "$two" ]
}

# On non-APFS file systems, a full copy is made rather than a clone.
volume_clones() {
  device=$(stat -f %Sd "$1" 2>/dev/null) || return 1
  mount | grep -q "^/dev/$device on .* (apfs[,)]"
}

# Prints the first of a few core DLLs missing under a Windows folder, as system32\name.dll.
# wineboot copies the DLLs one by one: on a full disk (error=112) or after a crash it still
# writes the registry and the early DLLs, and later ones such as user32.dll are missing
# (#4025, #3927). The 32-bit side is checked when the prefix has one.
missing_core_dll() (
  for side in system32 syswow64; do
    [ "$side" = system32 ] || [ -d "$1/$side" ] || continue
    for name in kernel32 mspatcha ucrtbase user32 version win32u ws2_32; do
      [ -f "$1/$side/$name.dll" ] || { printf '%s\\%s.dll' "$side" "$name"; return 0; }
    done
  done
  return 1
)

# Built in a temporary folder and renamed when the build finishes, so a broken template is never used
build_prefix_template() {
  sweep_dead_seeds "$template_dir"/pfx.building.*
  seed_scratch="$template_dir/pfx.building.$$"
  mkdir "$seed_scratch" || return 1
  echo "=== building the prefix template for $runner_id ===" >> "$log" 2>&1 || true
  # The Steam user folders have to exist before wineboot runs, or wineboot will make its own
  # and cloud saves end up in the wrong place.
  lay_out_proton_profile "$seed_scratch" || return 1
  seed_building=1
  in_template_env "$seed_scratch" "$WINELOADER" wineboot --init >> "$log" 2>&1 &
  initialized=0
  wait $! || initialized=$?
  in_template_env "$seed_scratch" "$WINESERVER" -w >> "$log" 2>&1 &
  if ! wait $!; then
    echo "=== template server did not finish, leaving its staging folder intact ===" >> "$log" 2>&1 || true
    seed_scratch=""
    seed_building=0
    return 1
  fi
  seed_building=0
  if [ "$initialized" -ne 0 ] || [ ! -s "$seed_scratch/system.reg" ] \
    || [ ! -s "$seed_scratch/user.reg" ] || [ ! -s "$seed_scratch/userdef.reg" ] \
    || missing_core_dll "$seed_scratch/drive_c/windows" >/dev/null; then
    echo "=== wineboot did not finish the template, this game gets its own prefix ===" \
      >> "$log" 2>&1 || true
    rm -rf "$seed_scratch" 2>/dev/null || true
    seed_scratch=""
    return 1
  fi
  if [ ! -e "$template_dir/pfx" ] && [ ! -L "$template_dir/pfx" ]; then
    mv "$seed_scratch" "$template_dir/pfx" 2>/dev/null || true
  fi
  rm -rf "$seed_scratch" 2>/dev/null || true
  seed_scratch=""
  [ -f "$template_dir/pfx/system.reg" ]
}

# Puts back a staged folder that mv put inside a folder that appeared at its name since the
# check. Each folder move is noted first, so this also works after a launch killed mid-move.
unnest_seed_entry() {
  placing="$seed_scratch/.notproton-seed-placing"
  [ -s "$placing" ] || return 0
  # Cut short while it was noted, so the move never started.
  { read -r staged && read -r source && read -r target; } < "$placing" || { : > "$placing"; return 0; }
  case "$source:$target" in "$seed_scratch"/*:"$WINEPREFIX"/*) ;; *) return 1 ;; esac
  nested="$target/${source##*/}"
  if [ "$(stat -f %i "$target" 2>/dev/null)" != "$staged" ] \
    && [ "$(stat -f %i "$nested" 2>/dev/null)" = "$staged" ]; then
    mv -n "$nested" "$source" && [ ! -e "$nested" ] || return 1
  fi
  : > "$placing"
}

# Puts one staged entry at a free name in the prefix, never over something that appeared
# there since the check: link(2) and symlink(2) refuse an existing name, and a folder that
# appeared takes ours inside it, which goes back to staging.
place_seed_entry() {
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    staged=$(stat -f %i "$1") || return 1
    printf '%s\n%s\n%s\n' "$staged" "$1" "$2" > "$seed_scratch/.notproton-seed-placing" || return 1
    mv -n "$1" "$2" || return 1
    if [ "$(stat -f %i "$2" 2>/dev/null)" = "$staged" ]; then
      : > "$seed_scratch/.notproton-seed-placing"
      return 0
    fi
    unnest_seed_entry
    return 1
  elif [ -L "$1" ]; then
    link=$(readlink "$1") || return 1
    ln -sh "$link" "$2" || return 1
    if [ -L "$2" ] && [ "$(readlink "$2")" = "$link" ]; then
      rm -f "$1"
      return
    fi
    # ln made it inside a folder that appeared at $2, named after the link's target.
    nested="$2/${link##*/}"
    [ ! -L "$nested" ] || [ "$(readlink "$nested")" != "$link" ] || rm -f "$nested"
    return 1
  else
    ln -h "$1" "$2" || return 1
    if [ ! -L "$2" ] && [ "$1" -ef "$2" ]; then
      rm -f "$1"
      return
    fi
    [ ! "$1" -ef "$2/${1##*/}" ] || rm -f "$2/${1##*/}"
    return 1
  fi
}

# Moves the cloned template into the prefix, one rename per entry. It only descends into
# folders the prefix already has (the Steam profile and dosdevices), so most of the tree
# moves at once. "check" moves nothing and fails where "move" would. system.reg goes in
# last: until it does, the prefix is not seeded.
merge_seed_tree() (
  mode=$1
  same_volume "$seed_scratch" "$WINEPREFIX" || return 1
  set -- ""
  while [ "$#" -gt 0 ]; do
    relative=$1
    shift
    source_dir="$seed_scratch$relative"
    target_dir="$WINEPREFIX$relative"
    [ -d "$target_dir" ] && [ ! -L "$target_dir" ] || return 1
    [ -r "$source_dir" ] && [ -x "$source_dir" ] || return 1
    for source in "$source_dir"/* "$source_dir"/.[!.]* "$source_dir"/..?*; do
      [ -e "$source" ] || [ -L "$source" ] || continue
      name=${source##*/}
      if [ -z "$relative" ]; then
        case "$name" in
          system.reg|.update-timestamp|.notproton-seed-*) continue ;;
        esac
      fi
      target="$target_dir/$name"
      if [ ! -e "$target" ] && [ ! -L "$target" ]; then
        [ -w "$target_dir" ] || return 1
        [ "$mode" = check ] || place_seed_entry "$source" "$target" || return 1
      elif [ -d "$source" ] && [ ! -L "$source" ]; then
        [ -d "$target" ] && [ ! -L "$target" ] || return 1
        set -- "$@" "$relative/$name"
      else
        case "$relative/$name" in
          /drive_c/users/steamuser/*) continue ;;
        esac
        # Linked in by a launch killed before it removed the staged name.
        [ ! -L "$source" ] && [ "$source" -ef "$target" ] && continue
        [ -L "$source" ] && [ -L "$target" ] \
          && [ "$(readlink "$source")" = "$(readlink "$target")" ] || return 1
      fi
    done
  done
  for name in system.reg .update-timestamp; do
    source="$seed_scratch/$name"
    target="$WINEPREFIX/$name"
    if [ -f "$source" ] && [ ! -L "$source" ] && [ "$source" -ef "$target" ]; then
      [ "$mode" = check ] || rm -f "$source" || return 1
    elif [ -f "$source" ] && [ ! -L "$source" ]; then
      [ ! -e "$target" ] && [ ! -L "$target" ] && [ -w "$WINEPREFIX" ] || return 1
      [ "$mode" = check ] || place_seed_entry "$source" "$target" || return 1
    elif [ -e "$source" ] || [ -L "$source" ]; then
      return 1
    fi
  done
  [ "$mode" = check ] || { [ -f "$WINEPREFIX/system.reg" ] && [ ! -L "$WINEPREFIX/system.reg" ]; }
)

copy_template_into_prefix() {
  seed_scratch="$STEAM_COMPAT_DATA_PATH/pfx.seeding.$$"
  if ! mkdir "$seed_scratch" 2>/dev/null; then
    echo "=== prefix staging folder is occupied, skipping the template ===" >> "$log" 2>&1 || true
    seed_scratch=""
    return 0
  fi
  if same_volume "$template_dir" "$STEAM_COMPAT_DATA_PATH" && volume_clones "$template_dir"; then
    how="cloned this prefix from the $runner_id template"
    cp -c -R "$template_dir/pfx/." "$seed_scratch" 2>/dev/null && copied=0 || copied=$?
  else
    how="copied this prefix from the $runner_id template, not a clone"
    cp -R "$template_dir/pfx/." "$seed_scratch" 2>/dev/null && copied=0 || copied=$?
  fi
  # Files go in as hard links. Without them (exFAT, some network shares), back off before
  # anything moves or is recorded for a later launch to finish; staging is on the prefix's
  # volume. The target lets a later launch finish a merge this one could not, into this
  # prefix only. It is the inode alone: an external drive can come back with another
  # device number.
  if [ "$copied" -eq 0 ] \
    && ! ln "$seed_scratch/system.reg" "$seed_scratch/.notproton-seed-link" 2>/dev/null; then
    echo "=== this volume has no hard links, wine builds this prefix itself ===" >> "$log" 2>&1 || true
  elif [ "$copied" -eq 0 ] && prefix_is_bare \
    && stat -f %i "$WINEPREFIX" > "$seed_scratch/.notproton-seed-target" 2>/dev/null \
    && merge_seed_tree check; then
    seed_merging=1
    if merge_seed_tree move; then
      echo "=== $how ===" >> "$log" 2>&1 || true
    else
      echo "=== could not finish seeding from the template, wine completes this prefix ===" \
        >> "$log" 2>&1 || true
    fi
    seed_merging=0
  else
    echo "=== could not seed from the template, wine builds this prefix itself ===" \
      >> "$log" 2>&1 || true
  fi
  rm -rf "$seed_scratch" 2>/dev/null || true
  seed_scratch=""
}

# A launch killed while it moved the template in left the rest in its staging folder.
finish_dead_seeds() {
  dropping=""
  for leftover in "$STEAM_COMPAT_DATA_PATH"/pfx.seeding.*; do
    [ -d "$leftover" ] && [ ! -L "$leftover" ] || continue
    case "${leftover##*.}" in ''|0|*[!0-9]*) continue ;; esac
    [ "$(stat -f %u "$leftover" 2>/dev/null)" = "$(id -u)" ] || continue
    seed_owner_alive "${leftover##*.}" && continue
    if [ ! -f "$leftover/.notproton-seed-target" ]; then
      why="it stopped before it moved anything in"
    elif [ "$(cat "$leftover/.notproton-seed-target" 2>/dev/null)" \
      != "$(stat -f %i "$WINEPREFIX" 2>/dev/null)" ]; then
      why="it was for a prefix that has been replaced since"
    elif ! same_volume "$leftover" "$WINEPREFIX"; then
      why="it is not on the prefix's volume"
    else
      seed_scratch=$leftover
      if unnest_seed_entry && merge_seed_tree check && merge_seed_tree move; then
        echo "=== finished seeding this prefix, which an earlier launch left half done ===" \
          >> "$log" 2>&1 || true
        why=""
      else
        why="it could not be finished, wine completes this prefix"
      fi
      seed_scratch=""
    fi
    [ -z "$why" ] || dropping="$dropping${leftover##*/}|$why
"
  done
  sweep_dead_seeds "$STEAM_COMPAT_DATA_PATH"/pfx.seeding.*
  printf '%s' "$dropping" | while IFS='|' read -r name why; do
    [ ! -e "$STEAM_COMPAT_DATA_PATH/$name" ] || continue
    echo "=== dropped $name, an earlier launch's unfinished seed: $why ===" >> "$log" 2>&1 || true
  done
}

prefix_is_bare() (
  own_profile=$(wine_profile_name) || own_profile=""
  set -- ""
  while [ "$#" -gt 0 ]; do
    relative=$1
    shift
    directory="$WINEPREFIX$relative"
    [ -d "$directory" ] && [ ! -L "$directory" ] \
      && [ -r "$directory" ] && [ -x "$directory" ] || return 1
    for node in "$directory"/* "$directory"/.[!.]* "$directory"/..?*; do
      [ -e "$node" ] || [ -L "$node" ] || continue
      part="$relative/${node##*/}"
      if [ -L "$node" ]; then
        if [ "$part" = /dosdevices/s: ] && [ "$(readlink "$node")" = "$(game_drive_record)" ]; then
          continue
        fi
        case "$part:$(readlink "$node")" in
          /dosdevices/c::../drive_c|/dosdevices/z::/|/drive_c/users/crossover:steamuser|\
          "/drive_c/users/$own_profile:steamuser"|\
          '/drive_c/users/steamuser/My Documents:./Documents'|\
          '/drive_c/users/steamuser/Application Data:./AppData/Roaming'|\
          '/drive_c/users/steamuser/Local Settings/Application Data:../AppData/Local') continue ;;
          *) return 1 ;;
        esac
      fi
      case "$part" in
        /drive_c|/drive_c/users|/drive_c/users/steamuser|/dosdevices)
          [ -d "$node" ] || return 1 ;;
        /drive_c/users/steamuser/*)
          [ -d "$node" ] || [ -f "$node" ] || return 1 ;;
        *) return 1 ;;
      esac
      if [ -d "$node" ]; then set -- "$@" "$part"; fi
    done
  done
)

template_identity() (
  stat -f '%d:%i:%c' "$CX_ROOT" || return 1
  /usr/bin/shasum -a 256 < "$np_tool_dir/run" || return 1
  cd "$CX_ROOT" || return 1
  set -- "$WINELOADER" "$WINESERVER" share/wine/wine.inf
  for file in lib/wine/*-windows/ntdll.dll lib/wine/*-windows/lsteamclient.dll \
    lib/wine/*-unix/lsteamclient.so; do
    [ ! -f "$file" ] || set -- "$@" "$file"
  done
  /usr/bin/shasum -a 256 "$@"
)

# Each game's prefix is copied from one template (per runner) instead of running wineboot.
# On APFS the copy is a clone, so it takes almost no space.
seed_prefix_from_template() {
  finish_dead_seeds
  [ -n "$runner_id" ] || return 0
  if ! prefix_is_bare; then
    [ -f "$WINEPREFIX/system.reg" ] \
      || echo "=== prefix is not empty or a standalone Steam profile, skipping the template ===" \
        >> "$log" 2>&1 || true
    return 0
  fi
  # Since a user can have more than one Steam library and libraries can be on different drives,
  # the template is stored alongside the Steam library to support APFS cloning.
  template_cache="$(dirname "$STEAM_COMPAT_DATA_PATH")/notproton-template"
  template_lock="$(dirname "$STEAM_COMPAT_DATA_PATH")/.notproton-template.lock"
  [ ! -L "$template_cache" ] && [ ! -L "$template_lock" ] || return 0
  [ ! -e "$template_lock" ] || [ -f "$template_lock" ] || return 0
  if ! { : >> "$template_lock"; } 2>/dev/null; then
    echo "=== prefix template cache is not writable, skipping the template ===" >> "$log" 2>&1 || true
    return 0
  fi
  exec 9>> "$template_lock"
  if ! /usr/bin/lockf -s -t 0 9; then
    exec 9>&-
    echo "=== prefix templates are busy, wine builds this prefix itself ===" >> "$log" 2>&1 || true
    return 0
  fi
  template_dir="$template_cache/$runner_id"
  if [ -L "$template_cache" ] || [ -L "$template_dir" ] \
    || ! mkdir -p "$template_dir"; then exec 9>&-; return 0; fi
  if ! identity=$(template_identity); then exec 9>&-; return 0; fi
  trap 'abandon_seed 143' TERM
  trap 'abandon_seed 130' INT
  trap 'abandon_seed 129' HUP
  if [ -L "$template_dir/pfx" ] || [ -L "$template_dir/ready" ] \
    || { [ -e "$template_dir/pfx" ] && [ ! -d "$template_dir/pfx" ]; } \
    || { [ -e "$template_dir/ready" ] && [ ! -f "$template_dir/ready" ]; }; then
    exec 9>&-
    trap - TERM INT HUP
    return 0
  fi
  # A template built before missing_core_dll was checked can lack DLLs: build it again.
  if [ ! -s "$template_dir/pfx/system.reg" ] \
    || [ "$(cat "$template_dir/ready" 2>/dev/null)" != "$identity" ] \
    || missing_core_dll "$template_dir/pfx/drive_c/windows" >/dev/null; then
    if ! rm -f "$template_dir/ready" || ! rm -rf "$template_dir/pfx"; then
      echo "=== could not invalidate the old prefix template, skipping it ===" >> "$log" 2>&1 || true
      exec 9>&-
      trap - TERM INT HUP
      return 0
    fi
    if build_prefix_template; then
      if ! printf '%s\n' "$identity" > "$template_dir/ready"; then
        rm -f "$template_dir/ready" 2>/dev/null || true
      fi
    fi
  fi
  if [ "$(cat "$template_dir/ready" 2>/dev/null)" = "$identity" ] \
    && [ -s "$template_dir/pfx/system.reg" ]; then
    copy_template_into_prefix
  fi
  exec 9>&-
  trap - TERM INT HUP
}

prepare_prefix_directory() {
  mkdir -p "$STEAM_COMPAT_DATA_PATH" || return 1
  prefix_lock="$STEAM_COMPAT_DATA_PATH/.notproton-prefix.lock"
  [ ! -L "$prefix_lock" ] && { [ ! -e "$prefix_lock" ] || [ -f "$prefix_lock" ]; } || return 1
  exec 8>> "$prefix_lock"
  if ! /usr/bin/lockf -s -t 0 8; then
    echo "=== another launch is preparing this prefix ===" >> "$log" 2>&1 || true
    /usr/sbin/lsof -- "$prefix_lock" >> "$log" 2>&1 || true
    return 1
  fi
  swap_marker="$STEAM_COMPAT_DATA_PATH/notproton-prefix-swap"
  if [ -e "$swap_marker" ] || [ -L "$swap_marker" ]; then
    parked=$(cat "$swap_marker" 2>/dev/null) || parked=""
    if [ -n "$parked" ]; then
      parked="$STEAM_COMPAT_DATA_PATH/$parked"
    else
      # The marker can't be read, so any backup may be the prefix that was moved aside.
      for parked in "$STEAM_COMPAT_DATA_PATH"/pfx.previous*; do
        if [ -d "$parked" ] || [ -L "$parked" ]; then break; fi
        parked="$swap_marker.none"
      done
    fi
    # The player may have deleted that backup since. Then there is nothing left to restore.
    if [ ! -f "$WINEPREFIX/user.reg" ] && { [ -e "$parked" ] || [ -L "$parked" ]; }; then
      echo "=== interrupted prefix swap: $swap_marker ===" >> "$log" 2>&1 || true
      show_alert "Prefix recovery required" "Open Backups in Bridgeplay and choose Restore for this game."
      exit 1
    fi
    rm -f "$swap_marker" 2>/dev/null || true
  fi
  for interrupted in "$STEAM_COMPAT_DATA_PATH"/pfx.replaced.*; do
    [ -e "$interrupted" ] || [ -L "$interrupted" ] || continue
    echo "=== interrupted prefix replacement needs recovery: $interrupted ===" >> "$log" 2>&1 || true
    show_alert "Prefix recovery required" "This prefix may hold saves, so don't delete it. See its bridgeplay-run.log."
    exit 1
  done
  mkdir -p "$WINEPREFIX"
}

game_drive_record() {
  record="$STEAM_COMPAT_DATA_PATH/notproton-game-drive"
  [ -f "$record" ] && [ ! -L "$record" ] && cat "$record" 2>/dev/null
}

record_game_drive() {
  record="$STEAM_COMPAT_DATA_PATH/notproton-game-drive"
  [ "$(game_drive_record)" != "$1" ] && [ ! -L "$record" ] || return 0
  { printf '%s\n' "$1" > "$record.new" && mv -f "$record.new" "$record"; } 2>/dev/null \
    || rm -f "$record.new" 2>/dev/null || true
}

restart_for_drive() {
  # Wine only picks up a new drive when it starts.
  np_boot_fp=""
  without_lock_fds "$WINESERVER" -k >> "$log" 2>&1 || true
  without_lock_fds "$WINESERVER" -w >> "$log" 2>&1 || true
}

unmap_game_drive() {
  [ -L "$drive" ] && [ "$(readlink "$drive")" = "$(game_drive_record)" ] || return 0
  rm -f "$drive" || return 0
  rm -f "$STEAM_COMPAT_DATA_PATH/notproton-game-drive" 2>/dev/null || true
  echo "=== removed drive S:, the game is not in a Steam library ===" >> "$log" 2>&1 || true
  restart_for_drive
}

# Like Proton, the game's Steam library gets drive S: so the game does not run from Z:.
map_game_drive() {
  drive="$WINEPREFIX/dosdevices/s:"
  [ -d "$WINEPREFIX/dosdevices" ] && [ ! -L "$WINEPREFIX/dosdevices" ] || return 0
  library=""
  listed=""
  set -f
  old_ifs=$IFS
  IFS=:
  for path in $STEAM_COMPAT_LIBRARY_PATHS; do
    path=${path%/}
    [ -n "$path" ] || continue
    listed=1
    case "$STEAM_COMPAT_INSTALL_PATH/" in
      "$path"/*) if [ "${#path}" -gt "${#library}" ]; then library=$path; fi ;;
    esac
  done
  IFS=$old_ifs
  set +f
  # Steam sometimes passes no libraries on a quick relaunch. That says nothing about where
  # the game is, so S: stays as it is.
  if [ -z "$listed" ]; then
    echo "=== Steam passed no library paths, drive S: left as it is ===" >> "$log" 2>&1 || true
    return 0
  fi
  if [ -z "$library" ]; then
    unmap_game_drive
    return 0
  fi
  target=$library
  if real=$(cd -P -- "$library" 2>/dev/null && pwd) && [ "${real##*/}" = steamapps ]; then
    parent=${real%/*}
    if [ -n "$parent" ] && [ -w "$parent" ] \
      && [ "$(stat -f %d "$real")" = "$(stat -f %d "$parent")" ]; then
      target=$parent
    fi
  fi
  if [ -L "$drive" ]; then
    current=$(readlink "$drive") || return 0
    if [ "$current" = "$target" ]; then
      record_game_drive "$target"
      return 0
    fi
    if [ "$current" != "$(game_drive_record)" ]; then
      echo "=== drive S: already points to $current, left in place ===" >> "$log" 2>&1 || true
      return 0
    fi
    rm -f "$drive" || return 0
  elif [ -e "$drive" ]; then
    echo "=== drive S: is not a link, left in place ===" >> "$log" 2>&1 || true
    return 0
  fi
  if ln -s "$target" "$drive" 2>> "$log"; then
    record_game_drive "$target"
    echo "=== mapped drive S: to $target ===" >> "$log" 2>&1 || true
    restart_for_drive
  else
    echo "=== could not map drive S: to $target ===" >> "$log" 2>&1 || true
  fi
}

# Implementation of Proton's create_fonts_symlinks().
link_fonts() {
  [ -f "$WINEPREFIX/system.reg" ] || return 0
  fonts_dir="$WINEPREFIX/drive_c/windows/Fonts"
  mkdir -p "$fonts_dir" 2>> "$log" || return 0
  # A folder's times change with any entry added, removed or renamed in it.
  if [ "${np_stamps_ready:-0}" = 1 ]; then
    stamp_key "$(fonts_inputs)"
    if stamp_hit fonts; then
      echo "fonts: unchanged since the last good launch, links kept" >> "$log" 2>&1 || true
      return 0
    fi
  fi
  # Windows finds a font by name in any case, so on a case-sensitive volume a font that
  # Winetricks installed as Arial.TTF keeps the arial.ttf link out, and drops one made before.
  # -L -type f: fonts and links that reach one; a dangling link holds no name.
  fonts_present=$(find -L "$fonts_dir" -mindepth 1 -maxdepth 1 -type f 2>/dev/null | sed 's|.*/||' | tr '[:upper:]' '[:lower:]')
  fonts_twice=$(printf '%s\n' "$fonts_present" | sort | uniq -d)
  for dir in "$np_support/fonts" "$CX_ROOT/share/wine/fonts"; do
    for src in "$dir"/*.ttf "$dir"/*.ttc; do
      [ -f "$src" ] || continue
      name=$(basename "$src")
      case "$app_id:$name" in
        1313860:arial.ttf|1506830:arial.ttf) src="$dir/alt/$name" ;;
      esac
      dst="$fonts_dir/$name"
      if [ -L "$dst" ]; then
        # Another font of this name in any case keeps the link out: beside a working link it
        # shows as the name twice, beside a dangling one (not counted) as the name at all.
        if [ -e "$dst" ]; then fonts_other=$fonts_twice; else fonts_other=$fonts_present; fi
        rm -f "$dst" || continue
        if [ -z "$fonts_other" ] \
          || ! printf '%s\n' "$fonts_other" | grep -qxF "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"; then
          ln -s "$src" "$dst" 2>> "$log" || true
        fi
      elif [ ! -e "$dst" ] \
        && ! printf '%s\n' "$fonts_present" | grep -qxF "$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"; then
        ln -s "$src" "$dst" 2>> "$log" || true
      fi
    done
  done
  if [ "${np_stamps_ready:-0}" = 1 ]; then
    stamp_key "$(fonts_inputs)"
    stamp_put fonts
  fi
}

fonts_inputs() {
  printf '%s\n' "$app_id"
  stat -f '%N %d:%i:%Fm:%Fc' "$fonts_dir" "$np_support/fonts" "$np_support/fonts/alt" \
    "$CX_ROOT/share/wine/fonts" "$CX_ROOT/share/wine/fonts/alt" 2>/dev/null
}

# Lays out the profile, drives, settings and fonts of the prefix the launch will use.
set_up_prefix_contents() {
  mark "profile layout"
  if ! lay_out_proton_profile; then
    show_alert "Saved-game folders need attention" "Some files may have moved. Check this prefix's bridgeplay-run.log before retrying."
    exit 1
  fi
  [ "$verb" != waitforexitandrun ] || echo "video: RetinaMode=${NOTPROTON_RETINA:-0}" >> "$log" 2>&1 || true
  mark "game drive"
  map_game_drive
  mark "prefix settings"
  warm_session_begin
  import_prefix_settings
  mark "fonts"
  link_fonts
  # A prefix that Wine built just now only has dosdevices from this point on.
  mark "game drive"
  map_game_drive
}

# Wine loads its own VC++ runtime over Microsoft's, which breaks some games
native_vc_runtime() {
  for name in concrt140 msvcp140 msvcp140_1 msvcp140_2 msvcp140_atomic_wait msvcp140_codecvt_ids \
    vcamp140 vccorlib140 vcomp140 vcruntime140 vcruntime140_1; do
    dll="$WINEPREFIX/drive_c/windows/system32/$name.dll"
    [ -f "$dll" ] || continue
    if [ "$(dd if="$dll" bs=1 skip=64 count=16 2>/dev/null)" != "Wine builtin DLL" ]; then
      printf '%s=n,b;' "$name"
    fi
  done
}

# Launch stamps. A step whose inputs (file identities, the engine, the prefix, this script) match
# what the last launch recorded is skipped. A last launch that did not end well, no outcome on
# record, or BRIDGEPLAY_FULL_LAUNCH=1 runs every step in full; full steps record again.
np_uid=$(id -u)
np_full_launch=0
[ "${NOTPROTON_FULL_LAUNCH:-0}" != 1 ] || np_full_launch=1
np_stamps=0
np_stamps_ready=0
np_stamp_text=""
np_stamp_base=""
stamp_file=""

# The prefix (dev:ino) and the engine files (dev:ino:size:mtime), from one stat. Engine files
# go by size and mtime: each launch links ntdll.so into the game's bundle, which changes its ctime.
launch_ids() {
  np_prefix_id=""
  np_engine_ids=""
  ids=$(stat -f '%d:%i %z:%Fm' "$WINEPREFIX" "$WINESERVER" "$WINELOADER" "$wine_unix/ntdll.so" 2>/dev/null) || true
  np_prefix_id=${ids%%' '*}
  case "$ids" in *"
"*) np_engine_ids=${ids#*"
"} ;; esac
  np_server_ids=${np_engine_ids%%"
"*}
}

stamps_load() {
  [ -n "$STEAM_COMPAT_DATA_PATH" ] && [ -n "$WINEPREFIX" ] || return 0
  stamp_file="$STEAM_COMPAT_DATA_PATH/bridgeplay-launch-stamps"
  launch_ids
  script_sum=$(cksum < "$0" 2>/dev/null) || script_sum=""
  np_stamp_base="$np_uid $np_build ${wine_unix##*/} $CX_ROOT
$script_sum
$np_prefix_id
$np_engine_ids"
  np_stamps_ready=1
  stamps_why=""
  last_code=""
  if [ -f "$STEAM_COMPAT_DATA_PATH/bridgeplay-last-launch" ]; then
    while IFS= read -r line; do
      case "$line" in code=*) last_code=${line#code=}; break ;; esac
    done < "$STEAM_COMPAT_DATA_PATH/bridgeplay-last-launch" 2>/dev/null || true
  fi
  if [ "$np_full_launch" = 1 ]; then
    stamps_why="BRIDGEPLAY_FULL_LAUNCH=1"
  elif [ "${np_rebuilt:-0}" = 1 ]; then
    stamps_why="the prefix was rebuilt"
  else
    case "$last_code" in
      ok|quit_early|stopped_from_steam) ;;
      '') stamps_why="no last launch on record" ;;
      *) stamps_why="the last launch ended $last_code" ;;
    esac
  fi
  if [ -z "$stamps_why" ] && own_note "$stamp_file"; then
    np_stamp_text=""
    while IFS= read -r line; do
      np_stamp_text="$np_stamp_text$line
"
    done < "$stamp_file" 2>/dev/null || true
    np_stamps=1
  fi
  if [ "$np_stamps" = 1 ]; then
    echo "launch stamps: steps whose inputs match the last launch are skipped" >> "$log" 2>&1 || true
  else
    echo "launch stamps: every step runs in full (${stamps_why:-nothing recorded yet})" >> "$log" 2>&1 || true
  fi
}

# Sets stamp_new to the checksum of this launch's base and $1.
stamp_key() {
  stamp_new=$(printf '%s\n%s' "$np_stamp_base" "$1" | cksum) || stamp_new=""
  case "$stamp_new" in *' '*) stamp_new="${stamp_new%% *}:${stamp_new#* }" ;; *) stamp_new="" ;; esac
}

# Succeeds when the stamp named $1 holds stamp_new, plus $2 when given.
stamp_hit() {
  [ "$np_stamps" = 1 ] && [ "${np_rebuilt:-0}" != 1 ] && [ -n "$stamp_new" ] || return 1
  case "
$np_stamp_text" in
    *"
$1 $stamp_new${2:+ $2}
"*) return 0 ;;
  esac
  return 1
}

# Records stamp_new (and $2) under the name $1; with no stamp_new it drops the name.
stamp_put() {
  [ "$np_stamps_ready" = 1 ] && [ -n "$stamp_file" ] || return 0
  kept_text=""
  while IFS= read -r line; do
    case "$line" in ''|"$1 "*) ;; *) kept_text="$kept_text$line
" ;; esac
  done <<STAMPS
$np_stamp_text
STAMPS
  [ -z "$stamp_new" ] || kept_text="$kept_text$1 $stamp_new${2:+ $2}
"
  np_stamp_text=$kept_text
  rm -f "$stamp_file.$$" 2>/dev/null || true
  if ! { (set -C; printf '%s' "$np_stamp_text" > "$stamp_file.$$") && mv -f "$stamp_file.$$" "$stamp_file"; } 2>/dev/null; then
    rm -f "$stamp_file.$$" 2>/dev/null || true
  fi
}

# After a helper that failed, the game runs every step in full.
stamps_clear() {
  np_stamps=0
  np_stamp_text=""
  [ -z "$stamp_file" ] || rm -f "$stamp_file" 2>/dev/null || true
}

# The warm Wine session. Steam runs the install-script helper ("run") just before the game, and
# each booted Wine: the game's first step killed the helper's session and booted another. Now
# the first Wine program of a launch starts the server with -p, so it outlives its last program
# by np_warm_seconds, and a helper that ends well leaves bridgeplay-warm-server. The game reuses
# that session when the note is under np_warm_reuse seconds old and names this user, engine,
# wineserver, prefix, WINEMSYNC and boot environment, and its server is still the one running;
# anything else kills it as before.
#
# Wine's system processes (services, winedevice with winebus, explorer) take the environment of
# the session's first program. So the helper boots its session with the game's: the variables
# boot_env_awk lists, as the game last had them (bridgeplay-boot-env), and the reuse needs the
# game's to be the same now. The helper's own program keeps the helper's environment.
np_warm=0
np_warm_seconds=30
np_warm_reuse=10
np_boot_fp=""
np_boot_sock=""
np_boot_client=""
np_mirror_file=""
case "$verb" in run|waitforexitandrun) [ "$np_full_launch" = 1 ] || np_warm=1 ;; esac

# The boot environment: every variable of these families as "R NAME=value", R being + for one a
# helper may copy (not the engine's paths, the SDL mappings built from files or DYLD_, and no
# backslash or newline in the value, which come out escaped) and - for the rest. With
# unset=<record>, the names a helper has that the record lacks.
boot_env_awk='
function boot(k) { return k ~ /^(SDL_|WINE|CX_|ROSETTA_|FEX_|DYLD_|D3DM_|DXMT_|DXVK_|VKD3D_|MVK_|MTL_|STAGING_|LC_)/ || k == "LANG" || k == "TZ" }
function kept(k) { return k ~ /^(WINEPREFIX|WINELOADER|WINESERVER|WINEDLLPATH|WINEMSYNC|CX_ROOT|CX_HOME|CX_APPLEGPTK_LIBD3DSHARED_PATH|SDL_GAMECONTROLLERCONFIG|SDL_GAMECONTROLLERCONFIG_FILE|SDL_JOYSTICK_IOUSBXINPUT)$/ || k ~ /^DYLD_/ }
BEGIN {
  if (unset != "") {
    while ((getline l < unset) > 0) { n = l; sub(/=.*/, "", n); have[n] = 1 }
    for (k in ENVIRON) if (boot(k) && !kept(k) && !(k in have)) print k
    exit
  }
  for (k in ENVIRON) if (boot(k)) {
    v = ENVIRON[k]; copy = !kept(k) && v !~ /[\\\n]/
    gsub(/\\/, "\\\\", v); gsub(/\n/, "\\n", v)
    print (copy ? "+ " : "- ") k "=" v
  }
}'

# Runs "$@" with the boot environment of the game's last launch in place of the helper's.
# It closes the lock fds itself: callers must not put lock redirections on it (without_lock_fds).
boot_mirror() {
  if [ -z "$np_mirror_file" ]; then "$@" 5>&- 6>&- 7>&- 8>&- 9>&-; return; fi
  while IFS= read -r line; do
    case "${line%%=*}" in ''|*[!A-Za-z0-9_]*|[0-9]*|SDL_JOYSTICK_IOUSBXINPUT) continue ;; esac
    set -- "$line" "$@"
  done < "$np_mirror_file"
  # shellcheck disable=SC2013 # one variable name per line, which has no spaces
  for name in $(/usr/bin/awk -v unset="$np_mirror_file" "$boot_env_awk"); do
    set -- -u "$name" "$@"
  done
  /usr/bin/env "$@" 5>&- 6>&- 7>&- 8>&- 9>&-
}

# The session's first Wine program boots its system processes, so only it gets boot_mirror:
# warm_session_begin sets np_boot_client=boot_client and the first use clears it.
# shellcheck disable=SC2329 # run through $np_boot_client
boot_client() {
  np_boot_client=""
  boot_mirror "$@"
}

# The environment this launch's session boots with: np_my_fp (its checksum), np_env_copy (the
# lines a helper may copy) and np_env_lens ("len=NAME length" lines, to name what differs).
boot_env_scan() {
  listed=$(boot_mirror /usr/bin/awk "$boot_env_awk" | LC_ALL=C sort) || listed=""
  all=""
  np_env_copy=""
  np_env_lens=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    entry=${line#? }
    all="$all$entry
"
    [ "${line%% *}" != + ] || np_env_copy="$np_env_copy$entry
"
    np_env_lens="${np_env_lens}len=${entry%%=*} ${#entry}
"
  done <<LISTED
$listed
LISTED
  np_my_fp=$(printf '%s' "$all" | cksum) || np_my_fp=""
  np_my_fp="${np_my_fp%% *}:${np_my_fp#* }"
}

# A note this user wrote, not a link, up to 64 KiB.
own_note() {
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  note_stat=$(stat -f '%u %z' "$1" 2>/dev/null) || return 1
  [ "${note_stat%% *}" = "$np_uid" ] && [ "${note_stat#* }" -le 65536 ]
}

warm_identity() {
  printf 'version=1\nuid=%s\nbuild=%s\narch=%s\nserver=%s\nprefix=%s\nmsync=%s\nenv=%s\n' \
    "$np_uid" "$np_build" "${wine_unix##*/}" "$np_server_ids" "$np_prefix_id" "$WINEMSYNC" "$np_my_fp"
}

# Where Wine keeps this prefix's server: /tmp/.wine-<uid>/server-<dev>-<inode>, in hex.
warm_server_dir() {
  printf '/tmp/.wine-%s/server-%x-%x' "$np_uid" "${np_prefix_id%%:*}" "${np_prefix_id#*:}"
}

# The running server: its socket, which each new server makes afresh. The folders and socket are
# this user's and no links, as for prefix_server_dir.
warm_server_id() {
  case "$np_prefix_id" in *[!0-9:]*|''|:*|*:) return 1 ;; esac
  server_dir=$(warm_server_dir) || return 1
  server_ids=$(stat -f '%Sp %u %d:%i:%B' "${server_dir%/*}" "$server_dir" "$server_dir/socket" 2>/dev/null) \
    || return 1
  # shellcheck disable=SC2086 # three lines of three words without spaces
  set -- $server_ids
  [ "$#" = 9 ] && [ "$2" = "$np_uid" ] && [ "$5" = "$np_uid" ] && [ "$8" = "$np_uid" ] || return 1
  # The first letter of each mode: two folders, then a socket.
  [ "${1%"${1#?}"}${4%"${4#?}"}${7%"${7#?}"}" = dds ] || return 1
  printf '%s' "$9"
}

# The game writes the boot environment its own session would get, for the next helper to copy.
boot_env_record() {
  record="$STEAM_COMPAT_DATA_PATH/bridgeplay-boot-env"
  was=""
  if [ -f "$record" ]; then
    while IFS= read -r line; do
      was="$was$line
"
    done < "$record" 2>/dev/null || true
  fi
  [ "$was" != "$np_env_copy" ] || return 0
  rm -f "$record.$$" 2>/dev/null || true
  { (umask 077; set -C; printf '%s' "$np_env_copy" > "$record.$$") && mv -f "$record.$$" "$record"; } 2>/dev/null \
    || rm -f "$record.$$" 2>/dev/null || true
}

# Decides at the launch's first kill whether the session the helper left up is reused.
warm_session_decide() {
  np_boot_fp=""
  np_mirror_file=""
  note="$STEAM_COMPAT_DATA_PATH/bridgeplay-warm-server"
  if [ "$np_warm" != 1 ]; then
    rm -f "$note" 2>/dev/null || true
    return 1
  fi
  if [ "$verb" != waitforexitandrun ] && own_note "$STEAM_COMPAT_DATA_PATH/bridgeplay-boot-env"; then
    np_mirror_file="$STEAM_COMPAT_DATA_PATH/bridgeplay-boot-env"
  fi
  boot_env_scan
  [ "$verb" != waitforexitandrun ] || boot_env_record
  own_note "$note" || { rm -f "$note" 2>/dev/null || true; return 1; }
  left=""
  left_lens=""
  ended=""
  sock=""
  while IFS= read -r line; do
    case "$line" in
      ended=*) ended=${line#ended=} ;;
      sock=*) sock=${line#sock=} ;;
      len=*) left_lens="$left_lens$line
" ;;
      *) left="$left$line
" ;;
    esac
  done < "$note" 2>/dev/null || true
  rm -f "$note" 2>/dev/null || true
  case "$ended" in ''|*[!0-9]*) return 1 ;; esac
  np_now_ms
  age=$((np_ms / 1000 - ended))
  why=""
  if [ "$age" -lt 0 ] || [ "$age" -gt "$np_warm_reuse" ]; then
    why="it is ${age}s old"
  elif [ "$left" != "$(warm_identity)
" ]; then
    why="the engine, prefix, WINEMSYNC or boot environment differs"
    differs=$(printf '%s%s' "$left_lens" "$np_env_lens" | LC_ALL=C sort | uniq -u | sed 's/^len=//;s/ .*//' \
      | LC_ALL=C sort -u | tr '\n' ' ') || differs=""
    [ -z "$differs" ] || why="$why (${differs% })"
  elif [ -z "$sock" ] || [ "$sock" != "$(warm_server_id)" ]; then
    why="its Wine server is gone or was replaced"
  fi
  if [ -n "$why" ]; then
    echo "warm start: not reusing the helper's Wine session, $why" >> "$log" 2>&1 || true
    return 1
  fi
  np_boot_fp=$np_my_fp
  np_boot_sock=$sock
  echo "warm start: reusing the Wine session the helper left ${age}s ago" >> "$log" 2>&1 || true
}

# Before the launch's first Wine program: starts the server with -p unless one is up. Its first
# program, run through boot_client, then boots Wine's system processes.
warm_session_begin() {
  np_boot_client=""
  [ "$np_warm" = 1 ] || return 0
  rc=0
  boot_mirror "$WINESERVER" -p"$np_warm_seconds" < /dev/null >> "$log" 2>&1 || rc=$?
  case "$rc" in
    0)
      np_boot_fp=$np_my_fp
      np_boot_sock=$(warm_server_id) || np_boot_sock=""
      np_boot_client=boot_client
      echo "warm start: Wine server started, it stays up ${np_warm_seconds}s after its last program" >> "$log" 2>&1 || true ;;
    2)
      [ -n "$np_boot_fp" ] \
        || echo "warm start: a Wine server this launch did not start is up, it is not left for the game" >> "$log" 2>&1 || true ;;
    *)
      np_boot_fp=""
      echo "warm start: the Wine server did not start (status $rc), Wine starts its own" >> "$log" 2>&1 || true ;;
  esac
}

# A helper that ended well leaves its session to the game; any other end kills one it started.
warm_session_end() {
  note="$STEAM_COMPAT_DATA_PATH/bridgeplay-warm-server"
  [ -n "$np_boot_fp" ] || return 0
  if [ "$1" = 0 ] && [ "$np_boot_fp" = "$np_my_fp" ] && [ -n "$np_boot_sock" ] \
    && [ "$np_boot_sock" = "$(warm_server_id)" ]; then
    np_now_ms
    rm -f "$note.$$" 2>/dev/null || true
    if { (umask 077; set -C; { warm_identity; printf '%ssock=%s\nended=%s\n' "$np_env_lens" "$np_boot_sock" \
      "$((np_ms / 1000))"; } > "$note.$$") && mv -f "$note.$$" "$note"; } 2>/dev/null; then
      echo "warm start: Wine session left up for the game" >> "$log" 2>&1 || true
      return 0
    fi
    rm -f "$note.$$" 2>/dev/null || true
  fi
  without_lock_fds "$WINESERVER" -k >> "$log" 2>&1 || true
}

if [ -n "$STEAM_COMPAT_DATA_PATH" ]; then
  mark "anti-cheat check"
  kernel_anticheat_notice
  export WINEPREFIX="$STEAM_COMPAT_DATA_PATH/pfx"
  mark "prefix lock"
  prepare_prefix_directory
  resolve_msync
  export WINEMSYNC="${WINEMSYNC:-0}"
  printf '%s' "$WINEMSYNC" \
    > "$STEAM_COMPAT_DATA_PATH/notproton-msync" 2>/dev/null || true
  mark "prefix build check"
  note_other_build
  mark "prefix arch check"
  refuse_foreign_prefix
  prefix_was_new=0
  [ -f "$WINEPREFIX/system.reg" ] || prefix_was_new=1
  claim_prefix
  find_client_root "$STEAM_COMPAT_CLIENT_INSTALL_PATH"
  note_prefix_volume
  note_other_prefixes
  mark "prefix switch check"
  offer_switch_rebuild
  echo "sync: WINEMSYNC=$WINEMSYNC from $msync_from" >> "$log" 2>&1 || true
  if [ "${wine_unix##*/}" = aarch64-unix ]; then
    echo "fex: FEX_X87REDUCEDPRECISION=$FEX_X87REDUCEDPRECISION from $fex_from" >> "$log" 2>&1 || true
  else
    echo "avx: ROSETTA_ADVERTISE_AVX=$ROSETTA_ADVERTISE_AVX from $avx_from" >> "$log" 2>&1 || true
  fi
  stamps_load
  warm_session_decide || without_lock_fds "$WINESERVER" -k >> "$log" 2>&1 || true
  if [ "$prefix_was_new" = 1 ]; then launch_progress setup; else launch_progress prepare; fi
  mark "prefix seed"
  seed_prefix_from_template
  set_up_prefix_contents
  mark "prefix check"
  refuse_broken_prefix
  if [ "${broken_rebuilt:-0}" = 1 ]; then
    launch_step prepare
    set_up_prefix_contents
    mark "prefix check"
    refuse_broken_prefix
  fi
fi
low_power_notice
launch_step prepare

# EXE replaces the launcher Steam starts with the game's own exe, before anything reads it.
launcher_skip "$1" || true
if [ -n "$skip_exe" ]; then
  shift
  set -- "$skip_exe" "$@"
fi

mark "graphics backend"
select_backend "$1"
activate_backend || true
record_backend || true
stage_rockstar_shim || true
stage_hwgl_shim || true
stage_int2e_shim || true
detect_mod_loaders "$1" || true
fex_graphics_notice "$1" || true
toolkit_graphics_notice "$1" || true
# An engine without lib/notproton-backends (CrossOver) picks its graphics itself, from
# CX_GRAPHICS_BACKEND, so the log names that choice, not the dxmt-builtin placeholder.
if [ "$backend" = dxmt-builtin ]; then
  engine_backend=$(printf '%s' "${CX_GRAPHICS_BACKEND:-}" | tr '[:upper:]' '[:lower:]')
  case "$engine_backend" in
    d3dmetal|dxmt|dxvk|wined3d) graphics_log "backend=$engine_backend (CX_GRAPHICS_BACKEND, applied by the engine)" ;;
    *) graphics_log "backend=engine-default (the engine picks its own graphics, CX_GRAPHICS_BACKEND is not set)" ;;
  esac
else
  graphics_log "backend=$backend ($backend_from)"
fi
compose_dll_overrides
[ -z "$backend_overrides" ] || graphics_log "backend overrides $backend_overrides"

bridge_src="$np_support/bridge"
prefix_steam="$WINEPREFIX/drive_c/Program Files (x86)/Steam"
verify_runner() {
  if [ ! -d "$bridge_src/wine/$np_build" ]; then
    echo "=== no patched ntdll for build $np_build in the bridge, set it up in Bridgeplay ===" >> "$log" 2>&1 || true
    return
  fi
  runner_warned=0
  if [ "${np_stamps_ready:-0}" = 1 ]; then
    stamp_key "$(runner_inputs)"
    if stamp_hit runner; then
      echo "runner check: unchanged since the last good launch" >> "$log" 2>&1 || true
      return
    fi
  fi
  for arch in x86_64-windows i386-windows aarch64-windows; do
    staged="$bridge_src/wine/$np_build/$arch/ntdll.dll"
    live="$CX_ROOT/lib/wine/$arch/ntdll.dll"
    [ -f "$staged" ] || continue
    if [ ! -f "$live" ]; then
      runner_warned=1
      echo "=== runner has no $arch ntdll, set up the runner in Bridgeplay ===" >> "$log" 2>&1 || true
    elif ! cmp -s "$staged" "$live"; then
      runner_warned=1
      echo "=== runner $arch ntdll is not the patched copy, set up the runner in Bridgeplay ===" >> "$log" 2>&1 || true
    fi
  done
  for arch in i386-windows x86_64-windows "${wine_unix##*/}"; do
    case "$arch" in
      *-unix) name="lsteamclient.so" ;;
      *) name="lsteamclient.dll" ;;
    esac
    [ -f "$CX_ROOT/lib/wine/$arch/$name" ] && continue
    runner_warned=1
    echo "=== runner is missing $arch/$name, set up the runner in Bridgeplay ===" >> "$log" 2>&1 || true
  done
  [ "$runner_warned" = 1 ] || [ "${np_stamps_ready:-0}" != 1 ] || stamp_put runner
}

runner_inputs() {
  for arch in x86_64-windows i386-windows aarch64-windows; do
    stat -f '%N %d:%i:%z:%Fm:%Fc' "$bridge_src/wine/$np_build/$arch/ntdll.dll" \
      "$CX_ROOT/lib/wine/$arch/ntdll.dll" 2>/dev/null || echo "$arch ntdll missing"
  done
  stat -f '%N %d:%i:%z:%Fm:%Fc' "$CX_ROOT/lib/wine/i386-windows/lsteamclient.dll" \
    "$CX_ROOT/lib/wine/x86_64-windows/lsteamclient.dll" "$wine_unix/lsteamclient.so" 2>/dev/null \
    || echo "lsteamclient missing"
}
install_lsteamclient_trigger() {
  src="$bridge_src/i386-windows/lsteamclient.dll"
  dst="$WINEPREFIX/drive_c/windows/syswow64/lsteamclient.dll"
  [ -f "$src" ] && [ -d "$WINEPREFIX/drive_c/windows/syswow64" ] || return 0
  cmp -s "$src" "$dst" && return 0
  if place_bridge_file i386-windows/lsteamclient.dll "$dst"; then
    echo "=== installed syswow64 lsteamclient trigger ===" >> "$log" 2>&1 || true
  else
    echo "=== could not copy i386-windows/lsteamclient.dll to $dst ===" >> "$log" 2>&1 || true
    return 1
  fi
}

# A builtin Wine only finds through a placeholder in the prefix, and prefixes made
# before the runner carried it have none. DXMT's dxgi imports winemetal, so without
# it every D3D11 game fails to start in such a prefix.
install_runner_builtins() {
  for pair in "$np_win64:system32" i386-windows:syswow64; do
    arch=${pair%%:*}
    dir="$WINEPREFIX/drive_c/windows/${pair##*:}"
    [ -d "$dir" ] || continue
    name=winemetal.dll
    src="$CX_ROOT/lib/wine/$arch/$name"
    [ -f "$src" ] || continue
    cmp -s "$src" "$dir/$name" && continue
    if cp -f "$src" "$dir/$name"; then
      echo "=== installed $arch/$name into the prefix ===" >> "$log" 2>&1 || true
    else
      echo "=== could not install $arch/$name into the prefix ===" >> "$log" 2>&1 || true
    fi
  done
}

# A fix to match Proton
install_legacy_steam_dll() {
  src="$bridge_src/legacycompat/Steam.dll"
  dst="$WINEPREFIX/drive_c/windows/syswow64/Steam.dll"
  [ -f "$src" ] && [ -d "$WINEPREFIX/drive_c/windows/syswow64" ] || return 0
  cmp -s "$src" "$dst" && return 0
  if place_bridge_file legacycompat/Steam.dll "$dst"; then
    echo "=== installed legacy Steam.dll ===" >> "$log" 2>&1 || true
  else
    echo "=== could not copy legacycompat/Steam.dll to $dst ===" >> "$log" 2>&1 || true
  fi
}

# Steam runs a Windows game's installscript.vdf by invoking the standalone
# evaluator through the compat tool, the same way the linux client does, but
# the binaries are missing on macOS, so...
install_legacycompat() {
  src="$bridge_src/legacycompat"
  dst="$STEAM_COMPAT_CLIENT_INSTALL_PATH/legacycompat"
  [ -d "$src" ] && [ -n "$STEAM_COMPAT_CLIENT_INSTALL_PATH" ] || return 0
  mkdir -p "$dst" || return 0
  for f in "$src"/*; do
    [ -f "$f" ] || continue
    b=$(basename "$f")
    cmp -s "$f" "$dst/$b" && continue
    if cp -c -f "$f" "$dst/$b" 2>> "$log"; then
      echo "=== installed legacycompat/$b ===" >> "$log" 2>&1 || true
    else
      echo "=== could not copy legacycompat/$b to $dst/$b ===" >> "$log" 2>&1 || true
    fi
  done
}

# Steam on Linux symlinks this for every compat tool launch. Is needed for some legacy games.
link_legacy_steam_dll() {
  src="$STEAM_COMPAT_CLIENT_INSTALL_PATH/legacycompat/Steam.dll"
  [ -n "$STEAM_COMPAT_INSTALL_PATH" ] && [ -f "$src" ] || return 0
  dst="$(dirname "$STEAM_COMPAT_INSTALL_PATH")/Steam.dll"
  [ -L "$dst" ] || [ ! -e "$dst" ] || return 0
  [ "$(readlink "$dst" 2>/dev/null)" = "$src" ] && return 0
  if ln -sfn "$src" "$dst" 2>> "$log"; then
    chflags -h hidden "$dst" 2>/dev/null || true
    echo "=== linked legacy Steam.dll at $dst ===" >> "$log" 2>&1 || true
  else
    echo "=== could not link legacy Steam.dll at $dst ===" >> "$log" 2>&1 || true
  fi
}

bridge_files="steamclient64.dll steamclient.dll tier0_s64.dll vstdlib_s64.dll tier0_s.dll vstdlib_s.dll"
bridge_files="$bridge_files lsteamclient.dll lsteamclient.so steam.exe"
# A clone cannot cross drives, so a prefix on another drive clones from a copy of the
# bridge kept beside that drive's templates.
bridge_origin() {
  origin="$bridge_src/$1"
  [ -n "$bridge_cache" ] || return 0
  cached="$bridge_cache/$1"
  for d in "${bridge_cache%/*}" "$bridge_cache" "${cached%/*}"; do
    [ ! -L "$d" ] || return 0
  done
  mkdir -p "${cached%/*}" 2>/dev/null || return 0
  if ! cmp -s "$origin" "$cached"; then
    if ! { cp -p "$origin" "$cached.$$" && mv -f "$cached.$$" "$cached"; } 2>/dev/null; then
      rm -f "$cached.$$"
      return 0
    fi
  fi
  origin="$cached"
}
place_bridge_file() {
  bridge_origin "$1"
  cp -c -fp "$origin" "$2" 2>/dev/null || cp -fp "$bridge_src/$1" "$2" 2>> "$log"
}
bridge_inputs() {
  printf '%s\n' "$bridge_cache"
  for f in $bridge_files; do
    src="$bridge_src/$f"
    [ "$f" != lsteamclient.so ] || src="$bridge_src/${wine_unix##*/}/$f"
    stat -f '%N %d:%i:%z:%Fm:%Fc' "$src" "$prefix_steam/$f" 2>/dev/null || echo "$f missing"
  done
}
if [ -d "$bridge_src" ] && [ -n "$WINEPREFIX" ]; then
  mark "bridge staging"
  mkdir -p "$prefix_steam"
  bridge_cache=""
  if [ -n "$STEAM_COMPAT_DATA_PATH" ] && ! same_volume "$bridge_src" "$STEAM_COMPAT_DATA_PATH" \
    && volume_clones "$STEAM_COMPAT_DATA_PATH"; then
    bridge_cache="$(dirname "$STEAM_COMPAT_DATA_PATH")/notproton-template/bridge"
  fi
  bridge_matches=1
  bridge_stamped=0
  if [ "${np_stamps_ready:-0}" = 1 ]; then
    stamp_key "$(bridge_inputs)"
    ! stamp_hit bridge || bridge_stamped=1
  fi
  for f in $bridge_files; do
    [ "$bridge_stamped" = 0 ] || break
    src="$bridge_src/$f"
    if [ "$f" = lsteamclient.so ]; then
      src="$bridge_src/${wine_unix##*/}/$f"
    fi
    if ! cmp -s "$src" "$prefix_steam/$f"; then
      bridge_matches=0
      break
    fi
  done
  if [ "$bridge_stamped" = 1 ]; then
    echo "=== bridge already staged (unchanged since the last good launch) ===" >> "$log" 2>&1 || true
  elif [ "$bridge_matches" -eq 1 ]; then
    echo "=== bridge already staged ===" >> "$log" 2>&1 || true
  else
    unstaged=0
    for f in $bridge_files; do
      rel="$f"
      if [ "$f" = lsteamclient.so ]; then
        rel="${wine_unix##*/}/$f"
      fi
      src="$bridge_src/$rel"
      if [ ! -f "$src" ]; then
        echo "=== bridge missing $f ===" >> "$log" 2>&1 || true
        continue
      fi
      cmp -s "$src" "$prefix_steam/$f" && continue
      if ! place_bridge_file "$rel" "$prefix_steam/$f"; then
        echo "=== could not copy $rel to $prefix_steam/$f ===" >> "$log" 2>&1 || true
        unstaged=1
      fi
    done
    if [ "$unstaged" -eq 1 ]; then
      show_alert "Couldn't copy Steam files" "See this prefix's bridgeplay-run.log."
      exit 1
    fi
  fi
  if [ "$bridge_stamped" = 0 ] && [ "${np_stamps_ready:-0}" = 1 ]; then
    stamp_key "$(bridge_inputs)"
    stamp_put bridge
  fi
  verify_runner
  if ! install_lsteamclient_trigger; then
    show_alert "Couldn't copy Steam files" "See this prefix's bridgeplay-run.log."
    exit 1
  fi
  install_legacy_steam_dll
  install_runner_builtins
  export WINEDLLPATH="$prefix_steam:$WINEDLLPATH"
  # If the same DLL appears twice in WINEDLLOVERRIDES, the last entry wins.
  vc_overrides=$(native_vc_runtime)
  export WINEDLLOVERRIDES="${vc_overrides}${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}steamclient=n;steamclient64=n;lsteamclient=b"
  native_client="$STEAM_COMPAT_CLIENT_INSTALL_PATH"
  if [ -z "$native_client" ]; then
    native_client="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS"
    export STEAM_COMPAT_CLIENT_INSTALL_PATH="$native_client"
  fi
  install_legacycompat
  link_legacy_steam_dll
  echo "=== bridge staged into $prefix_steam ===" >> "$log" 2>&1 || true
  echo "WINEDLLPATH=$WINEDLLPATH" >> "$log" 2>&1 || true
  echo "WINEDLLOVERRIDES=$WINEDLLOVERRIDES" >> "$log" 2>&1 || true
  echo "STEAM_COMPAT_CLIENT_INSTALL_PATH=$STEAM_COMPAT_CLIENT_INSTALL_PATH" >> "$log" 2>&1 || true
fi

export WINEDEBUG="${WINEDEBUG:-err+all,fixme-all}"
exec 8>&-
# Helpers report their own status. A game launch can still stop while its launcher bundle is
# built, so it keeps the abort report until the game starts.
[ "$verb" = waitforexitandrun ] || trap - EXIT
mark "launcher bundle"
printf 'launch_args=%s\n' "$launch_args" >> "$log" 2>&1 || true
printf '=== launching (%s): %s %s ===\n' "$verb" "$WINELOADER" "$*" >> "$log" 2>&1 || true

target="$1"
# A game can arrive as a URL with no install path to match, so the verb has to decide the route.
case "$verb" in
  waitforexitandrun) foreground=1 ;;
  *) foreground=0 ;;
esac

shim_exe="C:\\Program Files (x86)\\Steam\\steam.exe"

if [ "$foreground" = 0 ]; then
  status=0  # set -e would exit before the status is read
  case "$verb" in
    # runinprefix is the one verb the Linux client keeps on the raw loader.
    runinprefix)
      echo "=== running helper on raw loader: $* ===" >> "$log" 2>&1 || true
      "$WINELOADER" "$@" >> "$log" 2>&1 || status=$?
      ;;
    *)
      # A helper target can be a URL, which steam.exe resolves.
      echo "=== running helper through the shim: $* ===" >> "$log" 2>&1 || true
      "$WINELOADER" "$shim_exe" "$@" >> "$log" 2>&1 || status=$?
      ;;
  esac
  [ "${np_warm:-0}" != 1 ] || warm_session_end "$status"
  [ "$status" = 0 ] || [ "${np_stamps_ready:-0}" != 1 ] || stamps_clear
  echo "=== helper exited status=$status ===" >> "$log" 2>&1 || true
  exit $status
fi

# Fixes CrossOver window focus issues
steam_root="$(dirname "$(dirname "$(dirname "$STEAM_COMPAT_DATA_PATH")")")"
manifest="$steam_root/steamapps/appmanifest_$app_id.acf"
find_client_root "$STEAM_COMPAT_CLIENT_INSTALL_PATH"
# Icon stuff
read_app_meta
game_name="$meta_name"
if [ -z "$game_name" ] && [ -f "$manifest" ]; then
  game_name=$(sed -n 's/.*"name"[[:space:]]*"\(.*\)".*/\1/p' "$manifest" | head -1)
fi
[ -z "$game_name" ] && game_name=$(basename "$STEAM_COMPAT_INSTALL_PATH")
[ -z "$game_name" ] && game_name="Steam Game"
# shellcheck disable=SC1003 # the pair deletes a literal backslash, not a quote
bundle_name=$(printf '%s' "$game_name" | tr -d '/:"`$\\')
bundle_name=${bundle_name#"${bundle_name%%[!.]*}"}
[ -n "$bundle_name" ] || bundle_name="Steam Game"
game_name_xml=$(printf '%s' "$game_name" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
loader_root="$np_support/launchers/$app_id"
mkdir -p "$loader_root"
loader_app="$loader_root/$bundle_name.app"
find "$loader_root" -maxdepth 1 -name '.build.*' -mmin +60 -exec rm -rf {} + 2>/dev/null || true
loader_work=$(mktemp -d "$loader_root/.build.XXXXXX")
loader_stage="$loader_work/new/$bundle_name.app"
loader_contents="$loader_stage/Contents"
loader_macos="$loader_contents/MacOS"
loader_res="$loader_contents/Resources"
mkdir -p "$loader_macos" "$loader_res"

icon_fetch_bg=1
icon_arg=""
icon_root="$loader_root"
if resolve_icon && cp -f "$icon_cache" "$loader_res/game.icns"; then
  icon_arg="  <key>CFBundleIconFile</key><string>game</string>"
fi
[ -n "$icon_arg" ] || echo "no icon resolved, launching without one" >> "$log" 2>&1 || true

uielement_arg=""
if [ "${NOTPROTON_HIDE_LAUNCHER_TILE:-0}" = "1" ]; then
  uielement_arg="  <key>LSUIElement</key><true/>"
  echo "launcher tile hidden by BRIDGEPLAY_HIDE_LAUNCHER_TILE" >> "$log" 2>&1 || true
fi
# macOS turns Game Mode on for a games-category app in full screen; LSSupportsGameMode=false opts out.
gamemode_arg=""
if [ "${NOTPROTON_GAME_MODE:-1}" = "0" ]; then
  gamemode_arg="  <key>LSSupportsGameMode</key><false/>"
  echo "Game Mode off by BRIDGEPLAY_GAME_MODE=0" >> "$log" 2>&1 || true
fi
cat > "$loader_contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$game_name_xml</string>
  <key>CFBundleDisplayName</key><string>$game_name_xml</string>
  <key>CFBundleIdentifier</key><string>com.notproton.launcher.$app_id</string>
  <key>CFBundleExecutable</key><string>launcher</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSMicrophoneUsageDescription</key><string>This game would like to access your microphone.</string>
  <key>NSCameraUsageDescription</key><string>This game would like to access your camera.</string>
  <key>NSLocalNetworkUsageDescription</key><string>This game would like to access devices on your local network.</string>
$uielement_arg
$gamemode_arg
$icon_arg
</dict>
</plist>
PLIST

# Launch stamps: a bundle the last good launch installed, with every input the same and its files
# untouched, is used as it is. Its Info.plist and icon are compared with the ones made above.
bundle_stamp="$loader_root/.bridgeplay-bundle-stamp"
bundle_engine_loader=$WINELOADER
bundle_inputs() {
  printf '%s\n' "$np_stamp_base" "$loader_app" "$app_id ${SteamGameId:-}" "$np_support" "$bundle_engine_loader"
  ls -a "$wine_unix" "${wine_unix%/*}" 2>/dev/null || true
  stat -f '%N %d:%i:%z:%Fm' "$bundle_engine_loader" "$wine_unix/ntdll.so" "${wine_unix%/*/*/*}/share/wine" 2>/dev/null || true
  [ ! -d "$loader_app" ] || find "$loader_app" -exec stat -f '%N %d:%i:%z:%Fm:%Lp' {} + 2>/dev/null | LC_ALL=C sort || true
}
bundle_reusable() {
  [ "${np_stamps:-0}" = 1 ] && own_note "$bundle_stamp" || return 1
  [ -d "$loader_app" ] && [ ! -L "$loader_app" ] || return 1
  for b in "$loader_root"/*.app "$loader_root"/.[!.]*.app; do
    [ -e "$b" ] || [ -L "$b" ] || continue
    [ "$b" = "$loader_app" ] || return 1
  done
  saved=$(cat "$bundle_stamp" 2>/dev/null) || return 1
  stamp_key "$(bundle_inputs)"
  [ -n "$stamp_new" ] && [ "$(printf '%s\n' "$saved" | sed -n 's/^key=//p')" = "$stamp_new" ] || return 1
  bundle_loader=$(printf '%s\n' "$saved" | sed -n 's/^loader=//p')
  bundle_hosts=$(printf '%s\n' "$saved" | sed -n 's/^hosts=//p')
  bundle_registered=$(printf '%s\n' "$saved" | sed -n 's/^registered=//p')
  case "$bundle_hosts" in 0|1) ;; *) return 1 ;; esac
  [ "$bundle_loader" = "$loader_app/Contents/MacOS/wine" ] || [ "$bundle_loader" = "$bundle_engine_loader" ] || return 1
  [ -x "$loader_app/Contents/MacOS/wine" ] && [ -x "$loader_app/Contents/MacOS/launcher" ] || return 1
  [ "$bundle_hosts" = 0 ] || [ "$loader_app/Contents/MacOS/ntdll.so" -ef "$wine_unix/ntdll.so" ] || return 1
  cmp -s "$loader_contents/Info.plist" "$loader_app/Contents/Info.plist" || return 1
  if [ -f "$loader_res/game.icns" ]; then
    cmp -s "$loader_res/game.icns" "$loader_app/Contents/Resources/game.icns" || return 1
  else
    [ ! -e "$loader_app/Contents/Resources/game.icns" ] || return 1
  fi
}
bundle_record() {
  stamp_key "$(bundle_inputs)"
  rm -f "$bundle_stamp.$$" 2>/dev/null || true
  [ -n "$stamp_new" ] || return 0
  { (umask 077; set -C; printf 'key=%s\nloader=%s\nhosts=%s\nregistered=%s\n' "$stamp_new" "$WINELOADER" \
      "$loader_hosts_ntdll" "$1" > "$bundle_stamp.$$") && mv -f "$bundle_stamp.$$" "$bundle_stamp"; } 2>/dev/null \
    || rm -f "$bundle_stamp.$$" 2>/dev/null || true
}
bundle_fast=0
bundle_registered=0
[ "${np_stamps_ready:-0}" != 1 ] || ! bundle_reusable || bundle_fast=1
[ "$bundle_fast" = 1 ] || rm -f "$bundle_stamp" 2>/dev/null || true

# macOS Game Mode reads the Info.plist of the bundle holding a process's executable. Wine starts
# every child process from "<folder of ntdll.so>/wine", so the bundle gets its own APFS clone of
# the loader and a hard link of ntdll.so (dyld matches the unix libraries' @rpath/ntdll.so to it
# by inode), plus the folders ntdll looks for next to itself and two levels up. A hard-linked
# loader shared its inode with the engine's and with ntdll's winetemp links, so the path macOS
# saw was whichever name was used last.
stage_loader() {
  loader_hosts_ntdll=0
  for f in "$wine_unix"/*; do
    [ -e "$f" ] || continue
    base=${f##*/}
    case "$base" in
      wine|wine.app) continue ;;
    esac
    ln -sfn "$f" "$loader_macos/$base"
  done
  wine_root=${wine_unix%/*/*/*}
  if [ "$WINELOADER" = "$wine_unix/wine" ] && [ -f "$wine_unix/ntdll.so" ] && [ -d "$wine_root/share/wine" ] &&
     ln "$wine_unix/ntdll.so" "$loader_macos/.ntdll.so" 2>/dev/null &&
     { cp -c "$WINELOADER" "$loader_macos/wine" 2>/dev/null || cp -p "$WINELOADER" "$loader_macos/wine"; } &&
     mv -f "$loader_macos/.ntdll.so" "$loader_macos/ntdll.so"; then
    for d in "${wine_unix%/*}"/*-unix "${wine_unix%/*}"/*-windows; do
      [ ! -d "$d" ] || ln -sfn "$d" "$loader_macos/${d##*/}"
    done
    ln -sfn "$wine_root/share" "$loader_stage/share"
    ln -sfn "$wine_root/bin" "$loader_stage/bin"
    loader_hosts_ntdll=1
    # aned (the Neural Engine daemon behind MetalFX upscaling) refuses to compile models for a
    # process whose code identity is a file path, which an unsigned loader has. The bundle's own
    # copy is signed ad hoc under the bundle's identifier; ad hoc signatures are deterministic, so
    # the bundle still compares unchanged. A signed loader keeps its signature and entitlements.
    if ! /usr/bin/codesign -d "$loader_macos/wine" >/dev/null 2>&1; then
      /usr/bin/codesign -s - -f -i "com.notproton.launcher.$app_id" "$loader_macos/wine" >/dev/null 2>&1 ||
        echo "loader could not be signed, MetalFX upscaling may fail" >> "$log" 2>&1 || true
    fi
  else
    rm -f "$loader_macos/.ntdll.so" "$loader_macos/wine"
    ln "$WINELOADER" "$loader_macos/wine" 2>/dev/null || cp "$WINELOADER" "$loader_macos/wine"
  fi
}
[ "$bundle_fast" = 1 ] || stage_loader
original_loader=$WINELOADER
if [ -x "$loader_macos/wine" ]; then
  WINELOADER="$loader_app/Contents/MacOS/wine"
  # A loader with com.apple.developer.* entitlements (CrossOver 27's, backed by a
  # provisioning profile in its own wine.app) is killed when run from the game's bundle,
  # so it runs where it is.
  if /usr/bin/codesign -d --entitlements - "$loader_macos/wine" 2>/dev/null | grep -q 'com\.apple\.developer\.'; then
    WINELOADER=$original_loader
    loader_hosts_ntdll=0
    echo "loader needs its own wine.app; running the engine's own loader" >> "$log" 2>&1 || true
  elif [ "$loader_hosts_ntdll" = 1 ]; then
    echo "loader and ntdll staged in bundle for game mode" >> "$log" 2>&1 || true
  else
    echo "loader staged in bundle for game mode" >> "$log" 2>&1 || true
  fi
elif [ "$bundle_fast" = 1 ]; then
  WINELOADER=$bundle_loader
  loader_hosts_ntdll=$bundle_hosts
  echo "loader in the bundle unchanged since the last good launch" >> "$log" 2>&1 || true
else
  echo "loader staging failed, game mode unavailable" >> "$log" 2>&1 || true
fi

# Spotlight and the Games app start the bundle with no arguments: Steam launches the game then.
bare_game_id=$app_id
! shortcut_game_id "$SteamGameId" || bare_game_id=$SteamGameId
bare_start="exit 1"
case "$bare_game_id" in ''|0|*[!0-9]*) ;; *) bare_start="exec /usr/bin/open steam://rungameid/$bare_game_id" ;; esac
cat > "$loader_macos/launcher" <<LAUNCHER
#!/bin/sh
[ "\$#" -gt 0 ] || ${bare_start:-exit 1}
export WINELOADER="$WINELOADER"
wine_log="$loader_root/bridgeplay-wine.log"
exec > "\$wine_log" 2>&1
shim="$np_support/overlay-shim.dylib"
# Off as np-native's is_off reads it: unset, 0, off, false or no, in any case
wants() { case "\$1" in ''|0|[Oo][Ff][Ff]|[Ff][Aa][Ll][Ss][Ee]|[Nn][Oo]) return 1 ;; esac; }
if [ -n "\$STEAM_DYLD_INSERT_LIBRARIES" ]; then
  if [ -f "\$shim" ]; then
    export DYLD_INSERT_LIBRARIES="\$shim:\$STEAM_DYLD_INSERT_LIBRARIES"
    export NOTPROTON_OVERLAY_SHIM="\$shim"
  else
    export DYLD_INSERT_LIBRARIES="\$STEAM_DYLD_INSERT_LIBRARIES"
  fi
elif [ -f "\$shim" ] && { wants "\$NOTPROTON_FRAMEGEN" || wants "\$NOTPROTON_PERF_OVERLAY" ||
  { wants "\$NOTPROTON_FPS_LIMIT" && [ "\$NOTPROTON_FPS_LIMIT_OFF" != 1 ]; } || wants "\$NOTPROTON_SCALING_FILTER" ||
  wants "\$NOTPROTON_BENCH" || [ "\$NOTPROTON_SUSTAINED" = 1 ]; }; then
  # Frame generation, the performance overlay, the frame rate limit, the scaling filter,
  # frame-time capture and Cool and steady live in the shim, so it loads without the Steam overlay too.
  export DYLD_INSERT_LIBRARIES="\$shim"
  export NOTPROTON_OVERLAY_SHIM="\$shim"
fi
[ -n "\$NOTPROTON_GAME_CWD" ] && cd "\$NOTPROTON_GAME_CWD"
"$WINELOADER" "\$@"
exit \$?
LAUNCHER
chmod +x "$loader_macos/launcher"

bundle_listing() {
  (cd "$1" && find . | LC_ALL=C sort | while IFS= read -r p; do
    if [ -L "$p" ]; then
      printf 'l %s %s\n' "$p" "$(readlink "$p")"
    elif [ -d "$p" ]; then
      printf 'd %s\n' "$p"
    else
      printf 'f %s %s %s\n' "$p" "$(stat -f %Lp "$p")" "$(cksum < "$p")"
    fi
  done)
}
install_bundle() (
  if [ "${bundle_fast:-0}" = 1 ]; then
    rm -rf "$loader_work" || true
    echo "launcher bundle unchanged since the last good launch" >> "$log" 2>&1 || true
    exit 0
  fi
  exec 7>> "$loader_root/.lock"
  /usr/bin/lockf -s -t 30 7 || exit 1
  same=""
  for b in "$loader_root"/*.app; do
    # The same ntdll.so file too: an engine reinstalled with equal bytes has new inodes, and a
    # bundle still linked to the old one would load two ntdlls.
    if [ "$b" = "$loader_app" ] && [ -d "$b" ] && [ ! -L "$b" ] &&
       [ "$(bundle_listing "$b")" = "$(bundle_listing "$loader_stage")" ] &&
       { [ ! -e "$loader_stage/Contents/MacOS/ntdll.so" ] ||
         [ "$b/Contents/MacOS/ntdll.so" -ef "$loader_stage/Contents/MacOS/ntdll.so" ]; }; then
      same=1
    fi
  done
  if [ -n "$same" ]; then
    for b in "$loader_root"/*.app "$loader_root"/.[!.]*.app; do
      if [ "$b" != "$loader_app" ]; then rm -rf "$b" || true; fi
    done
    echo "launcher bundle unchanged" >> "$log" 2>&1 || true
  else
    stage_identity=$(stat -f '%d:%i' "$loader_stage") || exit 1
    loader_backup=$(mktemp -d "$loader_root/.backup.XXXXXX") || exit 1
    finish_bundle() {
      result=$?
      trap - EXIT
      trap '' HUP INT TERM
      installed_identity=$(stat -f '%d:%i' "$loader_app" 2>/dev/null) || installed_identity=""
      if [ "$installed_identity" != "$stage_identity" ]; then
        for saved in "$loader_backup"/* "$loader_backup"/.[!.]*; do
          [ -e "$saved" ] || [ -L "$saved" ] || continue
          mv "$saved" "$loader_root/${saved##*/}" || result=1
        done
        rmdir "$loader_backup" 2>/dev/null || result=1
      else
        rm -rf "$loader_backup" || true
      fi
      rm -rf "$loader_work" || true
      exit "$result"
    }
    trap 'finish_bundle' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for b in "$loader_root"/*.app "$loader_root"/.[!.]*.app "$loader_app"; do
      if [ -e "$b" ] || [ -L "$b" ]; then
        mv "$b" "$loader_backup/${b##*/}" || exit 1
      fi
    done
    mv "$loader_stage" "$loader_app" || exit 1
    echo "launcher bundle updated" >> "$log" 2>&1 || true
    finish_bundle
  fi
  rm -rf "$loader_work" || true
)
install_bundle
[ "$bundle_fast" = 1 ] || [ "${np_stamps_ready:-0}" != 1 ] || bundle_record 0

# CrossOver's ntdll (CW HACK 22144) starts each process from a hard link to the loader in
# winetemp-<inode>-<size>-<mtime s>-<mtime ns>/<exe>, outside the bundle, when WINEDLLPATH is
# set. When it can't write that folder it starts the loader itself, so the folder for the
# bundle's own loader is made read-only and empty.
block_loader_links() {
  bl_tmp=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) && [ -n "$bl_tmp" ] || return 0
  bl_stamp=$(stat -f '%i-%z-%m' "$1" 2>/dev/null) && bl_ns=$(stat -f '%.9Fm' "$1" 2>/dev/null) || return 0
  bl_ns=$(printf '%s' "${bl_ns##*.}" | sed 's/^0*//')
  bl_dir="${bl_tmp%/}/winetemp-$bl_stamp-${bl_ns:-0}"
  [ ! -L "$bl_dir" ] || return 0
  if [ -d "$bl_dir" ]; then
    # shellcheck disable=SC2115 # bl_dir always starts with the winetemp- prefix, never empty
    chmod 700 "$bl_dir" && rm -f "$bl_dir"/* "$bl_dir"/.[!.]* 2>/dev/null
  fi
  if mkdir -p "$bl_dir" && chmod 500 "$bl_dir"; then
    echo "loader links blocked in $bl_dir" >> "$log" 2>&1 || true
  fi
}
if [ "$loader_hosts_ntdll" = 1 ] && [ "$WINELOADER" = "$loader_app/Contents/MacOS/wine" ]; then
  block_loader_links "$WINELOADER"
fi

kill_wine_prefix() {
  "$WINESERVER" -k >> "$log" 2>&1 || true
  "$WINESERVER" -w >> "$log" 2>&1 || true
  if command -v lsof >/dev/null 2>&1 && server_dir=$(prefix_server_dir); then
    if [ -d "$server_dir" ]; then
      survivors=$(lsof -t +D "$server_dir" 2>/dev/null | sort -u)
      if [ -n "$survivors" ]; then
        echo "=== sweeping prefix stragglers: $survivors ===" >> "$log" 2>&1 || true
        # shellcheck disable=SC2086 # survivors is a list of pids and has to split
        kill -9 $survivors 2>/dev/null || true
      fi
    fi
  fi
}

# Steam's "Exit Game" and the client shutting the game down both send a
# termination signal to this run script, this handles it
np_terminated=0
open_pid=""
# shellcheck disable=SC2329 # the trap below invokes this
terminate() {
  np_terminated=1
  np_signalled=1
  echo "=== termination signal received, killing wine prefix ===" >> "$log" 2>&1 || true
  kill_wine_prefix
  discord_presence_stop
  [ -n "$open_pid" ] && kill "$open_pid" 2>/dev/null || true
}
trap terminate TERM INT HUP

# EXE starts the game in its own folder, as its launcher would.
game_cwd=${skip_cwd:-$(pwd)}
seed_game_files
fill_display_args
if [ -n "$gamefix_args" ]; then
  # shellcheck disable=SC2086 # ARGS tokens hold no spaces or glob characters and have to split
  set -- "$@" $gamefix_args
  echo "gamefix: game arguments are now: $*" >> "$log" 2>&1 || true
fi
if [ -n "$STEAM_DYLD_INSERT_LIBRARIES" ]; then
  echo "=== overlay injected from $STEAM_DYLD_INSERT_LIBRARIES ===" >> "$log" 2>&1 || true
else
  echo "=== client staged no overlay renderer, overlay disabled ===" >> "$log" 2>&1 || true
fi
set -- --args "$shim_exe" "$@"
for name in $(env | LC_ALL=C sed -nE 's/^(CX_APPLEGPTK_LIBD3DSHARED_PATH|SDL_GAMECONTROLLERCONFIG(_FILE)?|SDL_JOYSTICK_MFI|SDL_JOYSTICK_IOUSBXINPUT|WINE_LARGE_ADDRESS_AWARE|WINE_CPU_TOPOLOGY|CX_FWD_COMPAT_GL_CTX|Steam[A-Za-z0-9]*|(CX_GRAPHICS|D3DM_|DXMT_|DXVK_|FEX_|MVK_|VKD3D_|STAGING_|MTL_|ROSETTA_)[A-Z0-9_]*|NOTPROTON_FRAMEGEN(_[A-Z]+)?|NOTPROTON_PERF_OVERLAY|NOTPROTON_BENCH|NOTPROTON_FPS_LIMIT(_OFF)?|NOTPROTON_SCALING_FILTER|NOTPROTON_SUSTAINED|NOTPROTON_COMMAND_Q|NOTPROTON_QUICK_SETTINGS|NOTPROTON_NGX_SIGNER|NOTPROTON_NVAPI_DRIVER|NOTPROTON_DRIVER_VERSION|NOTPROTON_STDOUT_NULL|NOTPROTON_VSYNC|NOTPROTON_HIDE_WINE_EXPORTS|NOTPROTON_ROCKSTAR_DXGI|CX_ACTIVE_GRAPHICS_BACKEND)=.*/\1/p'); do
  eval "value=\$$name"
  # shellcheck disable=SC2154 # eval assigns value on the line above
  set -- --env "$name=$value" "$@"
done

# WineCX media cache warmed by RunnerSetup. Keep other GStreamer installations out of it.
case "$np_build" in
  winecx-11.17|winecx-11.23)
    if [ -z "${NOTPROTON_ENV_GST_REGISTRY_1_0+x}${NOTPROTON_ENV_GST_REGISTRY+x}" ]; then
      set -- --env "GST_REGISTRY_1_0=$HOME/Library/Caches/bridgeplay/$np_build-gst.bin" "$@"
    fi ;;
esac

# Anything this script does not know by name. A launch option NOTPROTON_ENV_FOO=bar gives
# the game FOO=bar, which is the only per-game way to set one, and Wine and the graphics
# layers take far more than the prefixes above.
np_env_passed=$(env | LC_ALL=C sed -nE 's/^NOTPROTON_ENV_([A-Za-z_][A-Za-z0-9_]*)=.*/\1/p' \
  | LC_ALL=C sort)
for name in $np_env_passed; do
  case "$name" in
    (DYLD_* | PATH | HOME | CX_ROOT | CX_HOME | STEAM_COMPAT_* | STEAM_DYLD_INSERT_LIBRARIES | \
     WINEPREFIX | WINELOADER | WINESERVER | WINEDLLPATH | WINEDLLOVERRIDES | WINEMSYNC | NOTPROTON_* | \
     BRIDGEPLAY_*)
      echo "=== NOTPROTON_ENV_$name would replace a setting this launch sets itself, ignored ===" \
        >> "$log" 2>&1 || true
      continue ;;
  esac
  eval "value=\$NOTPROTON_ENV_$name"
  set -- --env "$name=$value" "$@"
  echo "=== NOTPROTON_ENV_$name sets $name ===" >> "$log" 2>&1 || true
done
set -- \
  --env CX_ROOT="$CX_ROOT" \
  --env CX_HOME="$CX_HOME" \
  --env WINESERVER="$WINESERVER" \
  --env WINEDLLPATH="$WINEDLLPATH" \
  --env WINEDLLOVERRIDES="$WINEDLLOVERRIDES" \
  --env WINEMSYNC="$WINEMSYNC" \
  --env WINEPREFIX="$WINEPREFIX" \
  --env WINEDEBUG="$WINEDEBUG" \
  --env PATH="$PATH" \
  --env STEAM_COMPAT_DATA_PATH="$STEAM_COMPAT_DATA_PATH" \
  --env STEAM_COMPAT_INSTALL_PATH="$STEAM_COMPAT_INSTALL_PATH" \
  --env STEAM_COMPAT_CLIENT_INSTALL_PATH="$STEAM_COMPAT_CLIENT_INSTALL_PATH" \
  --env STEAM_COMPAT_APP_ID="$STEAM_COMPAT_APP_ID" \
  --env STEAM_DYLD_INSERT_LIBRARIES="$STEAM_DYLD_INSERT_LIBRARIES" \
  --env NOTPROTON_GAME_CWD="$game_cwd" "$@"
lsregister="/System/Library/Frameworks/CoreServices.framework/Versions/A"
lsregister="$lsregister/Frameworks/LaunchServices.framework/Support/lsregister"
if [ "$bundle_fast" = 1 ] && [ "$bundle_registered" = 1 ]; then
  echo "launcher bundle registered with Launch Services by the last good launch" >> "$log" 2>&1 || true
elif [ -x "$lsregister" ] && "$lsregister" -f "$loader_app" >> "$log" 2>&1; then
  [ "${np_stamps_ready:-0}" != 1 ] || bundle_record 1
fi
# Shortcuts made before Bridgeplay filed them with games get the category on the next launch.
for shortcut in "$HOME"/Applications/*.app; do
  grep -qx "open steam://run/$app_id" "$shortcut/Contents/MacOS/run.sh" 2>/dev/null || continue
  grep -q LSApplicationCategoryType "$shortcut/Contents/Info.plist" 2>/dev/null && continue
  [ ! -x "$iconmaker" ] || "$iconmaker" --games-category "$app_id" >> "$log" 2>&1 || true
  break
done
[ "$np_terminated" = 0 ] || exit 0
stage_discord_presence || true
mark "game start"
np_started=$np_ms
launch_step start
if [ "${NOTPROTON_LAUNCH_SERVICES:-0}" = "1" ]; then
  [ "$np_terminated" = 0 ] || exit 0
  open -n -W -a "$loader_app" "$@" >> "$log" 2>&1 5>&- 6>&- &
else
  # A bundle started by `open` is its own TCC responsible process, so every game
  # needed a separate Input Monitoring grant before controllers worked. Started
  # from here it stays attributed to Steam, which already holds that grant, and
  # macOS still takes the Dock name and icon from the enclosing bundle. env -i
  # with the same --env list keeps the environment `open` would have given it.
  count=$#
  i=0
  mode=vars
  while [ "$i" -lt "$count" ]; do
    arg=$1
    shift
    i=$((i + 1))
    case "$mode:$arg" in
      vars:--env)
        set -- "$@" "$1"
        shift
        i=$((i + 1))
        ;;
      vars:--args)
        mode=args
        set -- "$@" "$loader_app/Contents/MacOS/launcher"
        ;;
      args:*) set -- "$@" "$arg" ;;
    esac
  done
  echo "launching bundle directly so input permission stays with Steam" >> "$log" 2>&1 || true
  [ "$np_terminated" = 0 ] || exit 0
  env -i HOME="$HOME" USER="$USER" LOGNAME="$LOGNAME" SHELL="$SHELL" TMPDIR="$TMPDIR" \
    __CF_USER_TEXT_ENCODING="$__CF_USER_TEXT_ENCODING" "$@" >> "$log" 2>&1 5>&- 6>&- &
fi
open_pid=$!
trap 'hwgl_shim_release; discord_presence_stop' EXIT
# Stop can arrive between spawning the launcher and saving its PID.
[ "$np_terminated" = 0 ] || kill "$open_pid" 2>/dev/null || true
/usr/bin/caffeinate -d -i -w "$open_pid" >> "$log" 2>&1 5>&- 6>&- &
status=0
wait "$open_pid" || status=$?
# Before the step file tells it to quit: a panel still up saw no window.
np_watched=0
[ -z "${np_panel_pid:-}" ] || ! process_running "$np_panel_pid" || np_watched=1
launch_step ended
np_now_ms
np_ended=$np_ms
np_ran=$(((np_ended - np_started) / 1000))
echo "=== game exited status=$status, killing wine prefix ===" >> "$log" 2>&1 || true
kill_wine_prefix
discord_presence_stop
wine_log="$loader_root/bridgeplay-wine.log"
[ -z "$STEAM_COMPAT_DATA_PATH" ] \
  || record_session "$wine_log" "$np_ran" "$np_terminated" "$status"
# After the teardown, so reading a long Wine log never holds the prefix up.
exit_summary "$status" "$np_ran" "$np_terminated" "$wine_log" >> "$log" 2>&1 || true
np_window=-
launch_times "$np_started" "$np_ended" "$wine_log" "$np_watched" >> "$log" 2>&1 || true
outcome=$(exit_outcome "$status" "$np_ran" "$np_terminated" "$wine_log") || outcome="exit_code unknown"
write_last_launch "${outcome%% *}" "$status" "$np_ran" "${outcome#* }" "$np_window"
launch_ended "${outcome%% *}" "$np_window"
echo "=== wine prefix killed, session ending ===" >> "$log" 2>&1 || true
exit $status
