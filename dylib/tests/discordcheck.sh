#!/bin/sh
# shellcheck disable=SC2016 # the fake helper and fake loader are quoted sh programs
# shellcheck disable=SC2329 # socket stubs are called by the functions under test
set -e
SRC="${1:-$(dirname "$0")/../feats/compat_run.sh}"
[ -f "$SRC" ] || { echo "==> discordcheck: $SRC not present, skipped"; exit 0; }

funcs=""
for fn in discord_presence_stop discord_ipc_has_socket discord_ipc_socket stage_discord_presence; do
	part=$(sed -n "/^$fn() {\$/,/^}\$/p" "$SRC")
	[ -n "$part" ] || { echo "FAIL: $fn not found in $SRC"; exit 1; }
	funcs="$funcs
$part"
done
eval "$funcs"
discord_presence_pid=""
discord_presence_bridge_pid=""

work=$(mktemp -d /tmp/dpc-run-XXXXXX)
trap 'rm -rf "$work"' EXIT

fails=0
ok() { printf '  ok    %s\n' "$1"; }
bad() { printf '  FAIL  %s\n         %s\n' "$1" "$2"; fails=$((fails + 1)); }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want [$2] got [$3]"; fi; }
has() {
	case "$(cat "$2" 2>/dev/null)" in
		*"$3"*) ok "$1" ;;
		*) bad "$1" "missing [$3] in $2: $(cat "$2" 2>/dev/null)" ;;
	esac
}
lacks() {
	case "$(cat "$2" 2>/dev/null)" in
		*"$3"*) bad "$1" "unexpected [$3] in $2" ;;
		*) ok "$1" ;;
	esac
}
wait_has() {
	i=0
	while [ "$i" -lt 60 ]; do
		case "$(cat "$2" 2>/dev/null)" in
			*"$3"*) return 0 ;;
		esac
		sleep 0.05
		i=$((i + 1))
	done
	return 1
}

case_dir=""
new_case() {
	case_dir="$work/$1"
	mkdir -p "$case_dir/support" "$case_dir/tmp"
	: > "$case_dir/helper.log"
	: > "$case_dir/wine.log"
	: > "$case_dir/run.log"
	np_support="$case_dir/support"
	log="$case_dir/run.log"
	TMPDIR="$case_dir/tmp"
	FAKE_HELPER_LOG="$case_dir/helper.log"
	FAKE_WINE_LOG="$case_dir/wine.log"
	game_name="Test Game"
	app_id=1234
	verb=waitforexitandrun
	np_terminated=0
	unset NOTPROTON_DISCORD_PRESENCE FAKE_PORT FAKE_TOKEN FAKE_REGISTER_FAIL FAKE_BRIDGE_SLEEP
	unset FAKE_DAEMON_SLEEP FAKE_DAEMON_PID FAKE_DAEMON_DONE
	discord_presence_pid=""
	discord_presence_bridge_pid=""

	cat > "$np_support/discord-presence" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_HELPER_LOG"
case "$*" in
  *--daemon*)
    if [ "${FAKE_DAEMON_SLEEP:-0}" = 1 ]; then
      echo "$$" > "$FAKE_DAEMON_PID"
      sleep 5
      : > "$FAKE_DAEMON_DONE"
    fi
    exit 0 ;;
  *register*)
    if [ "${FAKE_REGISTER_FAIL:-0}" = 1 ]; then echo "register test failure" >&2; exit 1; fi
    printf '%s %s\n' "${FAKE_PORT:-46123}" "${FAKE_TOKEN-0123456789abcdef0123456789abcdef}"
    exit 0 ;;
esac
exit 0
EOF
	chmod +x "$np_support/discord-presence"
	printf 'exe' > "$np_support/discord-bridge.exe"
	cat > "$case_dir/wine" <<'EOF'
#!/bin/sh
printf 'wine %s token=%s\n' "$*" "${BRIDGEPLAY_DISCORD_TOKEN:-}" >> "$FAKE_WINE_LOG"
if [ "${FAKE_BRIDGE_SLEEP:-0}" = 1 ]; then exec sleep 30; fi
exit 0
EOF
	chmod +x "$case_dir/wine"
	WINELOADER="$case_dir/wine"
	export np_support log TMPDIR FAKE_HELPER_LOG FAKE_WINE_LOG game_name app_id verb np_terminated WINELOADER
}

make_socket() {
	/usr/bin/python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$1"
}

# Foreground game launch registers with the daemon and starts the bridge in the prefix.
new_case ok
make_socket "$TMPDIR/discord-ipc-0"
stage_discord_presence
is "registers the run script pid" "$$" "$discord_presence_pid"
has "logs the relay port" "$log" "=== discord: relay port 46123 ==="
if wait_has "starts the daemon" "$case_dir/helper.log" "--daemon"; then ok "starts the daemon"; else bad "starts the daemon" "missing --daemon"; fi
has "registers app id and game name" "$case_dir/helper.log" "register --pid $$ --appid 1234 --name Test Game"
if wait_has "starts the bridge with the relay port" "$case_dir/wine.log" "discord-bridge.exe 46123 token=0123456789abcdef0123456789abcdef"; then
	ok "starts the bridge with the relay port and token"
else
	bad "starts the bridge with the relay port and token" "missing bridge launch in wine.log"
fi
discord_presence_stop
has "unregisters on stop" "$case_dir/helper.log" "unregister --pid $$"
is "clears the registration" "" "$discord_presence_pid"

# Helper functions only run for the game launch itself.
new_case helper
make_socket "$TMPDIR/discord-ipc-0"
verb=run
stage_discord_presence
is "ignores helper verbs" "" "$discord_presence_pid"
lacks "helper verb does not start the daemon" "$case_dir/helper.log" "--daemon"

# BRIDGEPLAY_DISCORD_PRESENCE=0 / DISCORD_PRESENCE=0 turn it off.
new_case off
make_socket "$TMPDIR/discord-ipc-0"
NOTPROTON_DISCORD_PRESENCE=0
export NOTPROTON_DISCORD_PRESENCE
stage_discord_presence
has "logs the opt-out" "$log" "discord: off by"
is "opt-out registers nothing" "" "$discord_presence_pid"
lacks "opt-out starts no bridge" "$case_dir/wine.log" "discord-bridge"

# Without a Discord socket nothing is started.
new_case nosocket
discord_ipc_has_socket() {
	printf '%s\n' "$1" >> "$case_dir/checked"
	return 1
}
stage_discord_presence
has "logs no Discord socket" "$log" "discord: no Discord IPC socket"
is "no socket registers nothing" "" "$discord_presence_pid"
eval "$funcs"

# A missing helper or bridge is skipped without touching the launch.
new_case nohelper
make_socket "$TMPDIR/discord-ipc-0"
rm -f "$np_support/discord-presence"
stage_discord_presence
has "logs a missing helper" "$log" "discord: helper missing"
new_case nobridge
make_socket "$TMPDIR/discord-ipc-0"
rm -f "$np_support/discord-bridge.exe"
stage_discord_presence
has "logs a missing bridge" "$log" "discord: bridge missing"

# A failed registration does not fail the launch.
new_case regfail
make_socket "$TMPDIR/discord-ipc-0"
FAKE_REGISTER_FAIL=1
export FAKE_REGISTER_FAIL
stage_discord_presence
has "logs a failed registration" "$log" "discord: register failed"
is "failed registration leaves no pid" "" "$discord_presence_pid"
lacks "failed registration starts no bridge" "$case_dir/wine.log" "discord-bridge"

# The daemon starts in the background, so the launch is not held up.
new_case background
make_socket "$TMPDIR/discord-ipc-0"
FAKE_DAEMON_SLEEP=1 FAKE_DAEMON_PID="$case_dir/daemon.pid" FAKE_DAEMON_DONE="$case_dir/daemon.done"
export FAKE_DAEMON_SLEEP FAKE_DAEMON_PID FAKE_DAEMON_DONE
stage_discord_presence
if [ ! -e "$case_dir/daemon.done" ]; then
	ok "daemon starts in the background"
else
	bad "daemon starts in the background" "stage waited for the daemon"
fi
i=0
while [ "$i" -lt 40 ] && [ ! -f "$case_dir/daemon.pid" ]; do
	sleep 0.05
	i=$((i + 1))
done
if [ -f "$case_dir/daemon.pid" ]; then
	kill "$(cat "$case_dir/daemon.pid")" 2>/dev/null || true
fi

# A registration without a token is refused.
new_case notoken
make_socket "$TMPDIR/discord-ipc-0"
FAKE_TOKEN=""
export FAKE_TOKEN
stage_discord_presence
has "logs a registration without a token" "$log" "discord: register failed"
is "a tokenless registration leaves no pid" "" "$discord_presence_pid"

# Stop kills the bridge process.
new_case stop
make_socket "$TMPDIR/discord-ipc-0"
FAKE_BRIDGE_SLEEP=1
export FAKE_BRIDGE_SLEEP
stage_discord_presence
bridge_pid=$discord_presence_bridge_pid
wait_has "bridge started" "$case_dir/wine.log" "discord-bridge.exe 46123" || true
if [ -n "$bridge_pid" ] && kill -0 "$bridge_pid" 2>/dev/null; then
	discord_presence_stop
	i=0
	while [ "$i" -lt 40 ] && kill -0 "$bridge_pid" 2>/dev/null; do
		sleep 0.05
		i=$((i + 1))
	done
	if kill -0 "$bridge_pid" 2>/dev/null; then
		bad "stop kills the bridge" "process $bridge_pid still runs"
	else
		ok "stop kills the bridge"
	fi
else
	bad "stop kills the bridge" "bridge process did not start"
fi

# Socket lookup searches the same environment directories as the helper, then /tmp.
new_case dirs
unset XDG_RUNTIME_DIR TMP TEMP
discord_ipc_has_socket() {
	printf '%s\n' "$1" >> "$case_dir/checked"
	[ "$1" = "$dir" ]
}
for name in XDG_RUNTIME_DIR TMP TEMP; do
	case "$name" in
		XDG_RUNTIME_DIR) dir="$case_dir/xdg" ;;
		TMP) dir="$case_dir/tmpenv" ;;
		TEMP) dir="$case_dir/temp" ;;
	esac
	: > "$case_dir/checked"
	eval "$name=\$dir; export $name"
	if discord_ipc_socket && [ "$(tail -1 "$case_dir/checked")" = "$dir" ]; then
		ok "socket lookup checks $name"
	else
		bad "socket lookup checks $name" "checked $(paste -sd, "$case_dir/checked" 2>/dev/null)"
	fi
	unset "$name"
done
eval "$funcs"

new_case tmpfallback
unset XDG_RUNTIME_DIR TMP TEMP
discord_ipc_has_socket() {
	printf '%s\n' "$1" >> "$case_dir/checked"
	return 1
}
discord_ipc_socket || true
if grep -qx /tmp "$case_dir/checked"; then
	ok "socket lookup falls through to /tmp when environment dirs have none"
else
	bad "socket lookup falls through to /tmp when environment dirs have none" "checked $(paste -sd, "$case_dir/checked" 2>/dev/null)"
fi

eval "$funcs"

# With no environment directories, getconf's directory is trimmed and then /tmp is tried.
new_case getconf
unset XDG_RUNTIME_DIR TMPDIR TMP TEMP
mkdir -p "$case_dir/bin" "$case_dir/tempdir"
cat > "$case_dir/bin/getconf" <<'EOF'
#!/bin/sh
printf 'called\n' >> "$FAKE_GETCONF_LOG"
printf '%s/\n' "$FAKE_GETCONF_DIR"
EOF
chmod +x "$case_dir/bin/getconf"
export FAKE_GETCONF_LOG="$case_dir/getconf.calls" FAKE_GETCONF_DIR="$case_dir/tempdir"
saved_path=$PATH
PATH="$case_dir/bin:$PATH"
discord_ipc_has_socket() {
	printf '%s\n' "$1" >> "$case_dir/checked"
	return 1
}
discord_ipc_socket || true
is "a getconf-only lookup checks the trimmed getconf dir then /tmp" "$case_dir/tempdir
/tmp" "$(cat "$case_dir/checked" 2>/dev/null)"

# A set environment directory skips getconf entirely.
new_case envgetconf
unset XDG_RUNTIME_DIR TMP TEMP
mkdir -p "$case_dir/bin" "$case_dir/tempdir"
cat > "$case_dir/bin/getconf" <<'EOF'
#!/bin/sh
printf 'called\n' >> "$FAKE_GETCONF_LOG"
printf '%s/\n' "$FAKE_GETCONF_DIR"
EOF
chmod +x "$case_dir/bin/getconf"
export FAKE_GETCONF_LOG="$case_dir/getconf.calls" FAKE_GETCONF_DIR="$case_dir/tempdir"
PATH="$case_dir/bin:$PATH"
discord_ipc_has_socket() {
	printf '%s\n' "$1" >> "$case_dir/checked"
	return 1
}
discord_ipc_socket || true
is "a set environment dir skips getconf" "" "$(cat "$case_dir/getconf.calls" 2>/dev/null)"
is "and then checks /tmp" "$TMPDIR
/tmp" "$(cat "$case_dir/checked" 2>/dev/null)"
PATH=$saved_path
eval "$funcs"

# The run script wires the functions into launch and cleanup.
for fn in report_early_exit terminate; do
	part=$(sed -n "/^$fn() {\$/,/^}\$/p" "$SRC")
	case "$part" in
		*discord_presence_stop*) ok "$fn stops Discord presence" ;;
		*) bad "$fn stops Discord presence" "discord_presence_stop not called" ;;
	esac
done
if grep -qF 'stage_discord_presence || true' "$SRC"; then
	ok "foreground launch stages Discord presence"
else
	bad "foreground launch stages Discord presence" "call missing"
fi
if grep -qF "trap 'hwgl_shim_release; discord_presence_stop' EXIT" "$SRC"; then
	ok "post-launch exit trap stops Discord presence"
else
	bad "post-launch exit trap stops Discord presence" "trap missing"
fi
exit_section=$(sed -n '/^echo "=== game exited status=/,/^exit \$status$/p' "$SRC")
case "$exit_section" in
	*discord_presence_stop*) ok "normal game exit stops Discord presence" ;;
	*) bad "normal game exit stops Discord presence" "discord_presence_stop not called after the game exits" ;;
esac

if [ "$fails" -ne 0 ]; then
	echo "==> discordcheck: $fails failure(s)"
	exit 1
fi
echo "==> discordcheck: run script checks passed"
