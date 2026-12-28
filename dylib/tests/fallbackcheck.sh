#!/bin/sh
# fallbackcheck: Bridgeplay ARM64 hands a launch it can't run to the WineCX tool (arm64_fallback
# in compat_run.sh): a game importing d3d12.dll, kernel anti-cheat and a conf's ENGINE=rosetta go
# to WineCX's run script with the same verb, arguments and environment, before any prefix work.
# The script runs for real up to that point, in a fake home with stand-ins for open, osascript
# and defaults; a line added after the handoff stops a launch that stays on ARM64.
set -e
SRC="${1:-$(dirname "$0")/../feats/compat_run.sh}"
[ -f "$SRC" ] || { echo "==> fallbackcheck: $SRC not present, skipped"; exit 0; }

# a failed mktemp must not leave work at the current folder, which the trap deletes
work=$(mktemp -d "${TMPDIR:-/tmp}/np-fallbackcheck.XXXXXX") && work=$(cd "$work" && pwd -P) || exit 1
trap 'rm -rf "$work"' EXIT

fails=0
ok() { printf '  ok    %s\n' "$1"; }
bad() { printf '  FAIL  %s\n         want [%s]\n         got  [%s]\n' "$1" "$2" "$3"; fails=$((fails + 1)); }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "*$2*" "$3" ;; esac; }
lacks() { case "$3" in *"$2"*) bad "$1" "no $2" "$3" ;; *) ok "$1" ;; esac; }

home="$work/home"
support="$home/Library/Application Support/bridgeplay"
tools="$work/compatibilitytools.d"
arm="$tools/bridgeplay-proton-silicon"
cx="$tools/bridgeplay-proton-winecx-11.17"
old="$tools/bridgeplay-proton-winecx"
candidate="$tools/bridgeplay-proton-winecx-11.23"
shims="$work/bin"
mkdir -p "$support" "$shims" "$arm" "$cx" "$old" "$candidate"

# The run script with the line that ends a launch which stays on ARM64, and without the /tmp
# repair, which would touch this Mac's own Wine folder.
stub_run() {
	awk '
		$0 == "heal_wine_tmp /tmp" { next }
		{ print }
		$0 == "arm64_fallback \"$@\"" {
			print "compose_dll_overrides; echo \"overrides=$WINEDLLOVERRIDES\" >> \"$log\""
			print "echo \"=== stayed on ARM64 ===\" >> \"$log\"; exit 0"; found = 1
		}
		END { exit !found }' "$SRC" > "$1/run" || { echo "FAIL: the arm64_fallback call was not found in $SRC"; exit 1; }
	chmod +x "$1/run"
	printf '%s\n' "$2" > "$1/build"
	printf '%s\n' "$3" > "$1/flavor"
}
stub_run "$arm" arm64fex-12.0 fex
engine="$support/runners/crossover-arm64fex-12.0/CrossOver"
mkdir -p "$engine/lib/wine/aarch64-unix/wine.app/Contents/MacOS" "$engine/bin" \
	"$engine/lib/notproton-backends/dxmt/aarch64-windows" "$engine/lib/notproton-backends/dxmt/i386-windows"
printf '#!/bin/sh\nexit 1\n' > "$engine/lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine"
cp "$engine/lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine" "$engine/bin/wineserver-arm64"
chmod +x "$engine/lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine" "$engine/bin/wineserver-arm64"
: > "$engine/lib/notproton-backends/dxmt/aarch64-windows/d3d11.dll"

# A WineCX tool's run script that records how it was started, then exits 7.
recorder() {
	mkdir -p "$1" "$support/runners/crossover-$2/CrossOver/lib/wine/x86_64-unix"
	cat > "$1/run" <<'EOF'
#!/bin/sh
dir=$(cd "$(dirname "$0")" && pwd)
{ printf '%s\n' "$0"; for a in "$@"; do printf '%s\n' "$a"; done; } > "$dir/args"
/usr/bin/env -0 > "$dir/env"
echo called >> "$dir/calls"
exit 7
EOF
	chmod +x "$1/run"
	printf '%s\n' "$2" > "$1/build"
}
recorder "$cx" winecx-11.17
recorder "$old" winecx-11.15
recorder "$candidate" winecx-11.23
tab=$(printf '\t')
tool_list() {
	{
		printf 'bridgeplay-proton-winecx-11.23%swinecx-11.23%srosetta%sWineCX 11.23%sopt-in\n' "$tab" "$tab" "$tab" "$tab"
		[ "$1" = none ] || printf 'bridgeplay-proton-winecx-11.17%swinecx-11.17%srosetta%sWineCX 11.17 (msync, D3DMetal)\n' "$tab" "$tab" "$tab"
		[ "$1" = none ] || printf 'bridgeplay-proton-winecx%swinecx-11.15%srosetta%sWineCX 11.15 (msync, D3DMetal)\n' "$tab" "$tab" "$tab"
		printf 'bridgeplay-proton-silicon%sarm64fex-12.0%sfex%sBridgeplay ARM64 (FEX)%sopt-in\n' "$tab" "$tab" "$tab" "$tab"
	} > "$support/tools"
}
tool_list

# Stand-ins: notifications and alerts are recorded, the language is English.
printf '#!/bin/sh\nprintf "%%s\\n" "$@" >> "%s/opened"\n' "$work" > "$shims/open"
printf '#!/bin/sh\ncat > /dev/null\nprintf "%%s\\n" "$@" >> "%s/alerted"\n' "$work" > "$shims/osascript"
printf '#!/bin/sh\nexit 1\n' > "$shims/defaults"
chmod +x "$shims/open" "$shims/osascript" "$shims/defaults"

le() {
	v=$1 n=$2 bytes=""
	while [ "$n" -gt 0 ]; do
		bytes="$bytes$(printf '\\%03o' $((v & 255)))"
		v=$((v >> 8)) n=$((n - 1))
	done
	printf '%s' "$bytes"
}
put() {
	# shellcheck disable=SC2059 # the escapes are the bytes to write
	printf "$3" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}
# A PE32+ exe that imports KERNEL32.dll and, with d3d12, D3D12.dll (gamefixescheck's fixture).
pe_fixture() {
	mkdir -p "$(dirname "$1")"
	dd if=/dev/zero of="$1" bs=1024 count=1 2>/dev/null
	put "$1" 0 'MZ'
	put "$1" 60 "$(le 64 4)"
	put "$1" 64 'PE\000\000'
	put "$1" 68 "$(le 34404 2)"
	put "$1" 70 "$(le 1 2)"
	put "$1" 84 "$(le 240 2)"
	put "$1" 88 "$(le 523 2)"
	put "$1" 196 "$(le 16 4)"
	put "$1" 208 "$(le 4096 4)"
	put "$1" 212 "$(le 60 4)"
	put "$1" 328 '.rdata'
	put "$1" 336 "$(le 512 4)"
	put "$1" 340 "$(le 4096 4)"
	put "$1" 344 "$(le 512 4)"
	put "$1" 348 "$(le 512 4)"
	put "$1" 524 "$(le 4352 4)"
	put "$1" 528 "$(le 4480 4)"
	put "$1" 768 'KERNEL32.dll\000'
	put "$1" 784 'D3D12.dll\000'
	# d3d11 names D3D11.dll in the same slot.
	[ "$2" != d3d11 ] || put "$1" 784 'D3D11.dll\000'
	if [ "$2" = d3d12 ] || [ "$2" = d3d11 ]; then
		put "$1" 544 "$(le 4368 4)"
		put "$1" 548 "$(le 4488 4)"
	fi
}

# Keep shell metacharacters literal in the environment round trip.
# shellcheck disable=SC2016
odd='a "b" $c `d` \e
second line'
case_vars=""
# Runs a program in the launch's environment: what Steam starts the run script with.
case_env() {
	# shellcheck disable=SC2086 # case_vars is a list of NAME=value words
	env -i HOME="$home" PATH="$shims:/usr/bin:/bin:/usr/sbin:/sbin" \
		STEAM_COMPAT_DATA_PATH="$compat" STEAM_COMPAT_INSTALL_PATH="$game" STEAM_COMPAT_APP_ID=4242 \
		SteamAppId=4242 ODD_VALUE="$odd" $case_vars "$@"
}
new_game() {
	n=$((${n:-0} + 1))
	compat="$work/steamapps/compatdata/4242.$n"
	game="$work/steamapps/common/Game $n"
	mkdir -p "$compat" "$game"
	pe_fixture "$game/game.exe" "$1"
	rm -rf "$support/gamefixes-default"
}
launch() { # launch <verb> [args...]: one launch through the ARM64 tool; sets rc
	for t in "$cx" "$old" "$candidate"; do rm -f "$t/calls" "$t/args" "$t/env"; done
	rm -f "$work/opened" "$work/alerted"
	rc=0
	case_env "$arm/run" "$@" > "$work/out" 2>&1 || rc=$?
}
log() { cat "$compat/bridgeplay-run.log" 2>/dev/null || true; }
called() { cat "$1/calls" 2>/dev/null || true; }
# notify_user posts from the background.
noticed() {
	tries=0
	while [ ! -s "$work/opened" ] && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
	cat "$work/opened" 2>/dev/null || true
}
quiet() { sleep 1; cat "$work/opened" 2>/dev/null || true; }
envlines() { tr '\n\0' '\001\n' < "$1" | grep -v -E '^(PWD|OLDPWD|SHLVL|_)=' | LC_ALL=C sort; }
same_env() {
	case_env /usr/bin/env -0 > "$work/expected-env"
	if [ -f "$cx/env" ] && [ "$(envlines "$work/expected-env")" = "$(envlines "$cx/env")" ]; then
		ok "$1"
	else
		bad "$1" "$(envlines "$work/expected-env" | tr '\n' ' ')" "$( [ -f "$cx/env" ] && envlines "$cx/env" | tr '\n' ' ')"
	fi
}
no_prefix() { is "$1" no "$([ -e "$compat/pfx" ] && echo yes || echo no)"; }

echo "== a Direct3D 12 game goes to WineCX"
new_game d3d12
case_vars="CX_GRAPHICS_BACKEND=d3dmetal D3DM_ENABLE_METALFX=1 ROSETTA_ADVERTISE_AVX=0 BRIDGEPLAY_RETINA=1 WINEDLLOVERRIDES=dinput8=n,b"
launch waitforexitandrun "$game/game.exe" -dx12 "two words"
is "the current WineCX tool's run script runs once" called "$(called "$cx")"
is "its exit status is the launch's" 7 "$rc"
is "with the same verb and arguments" "$cx/run
waitforexitandrun
$game/game.exe
-dx12
two words" "$(cat "$cx/args" 2>/dev/null)"
same_env "with the environment Steam started the launch with"
is "the older WineCX tool is not used" "" "$(called "$old")"
is "nor the opt-in candidate" "" "$(called "$candidate")"
has "the run log says why and where" "fallback: the game imports d3d12.dll and this engine has no Direct3D 12, handing the launch to bridgeplay-proton-winecx-11.17" "$(log)"
lacks "the ARM64 launch does not go on" "stayed on ARM64" "$(log)"
lacks "nor record an outcome of its own" "stopped during" "$(log)"
is "nor leave a last launch" no "$([ -e "$compat/bridgeplay-last-launch" ] && echo yes || echo no)"
no_prefix "no ARM64 prefix is made"
is "the decision is kept for Steam's helpers" d3d12 "$(cat "$compat/bridgeplay-arm64-fallback" 2>/dev/null)"
has "the player is told once" "This game runs on WineCX
Games that use DirectX 12 still need WineCX." "$(noticed)"
launch waitforexitandrun "$game/game.exe"
is "the next launch goes too" called "$(called "$cx")"
is "without telling again" "" "$(quiet)"
case_vars=""

echo "== Steam's helpers follow the game's last launch"
launch run "$work/legacycompat/iscriptevaluator.exe" 'legacycompat\evaluatorscript_4242.vdf'
is "a helper goes to WineCX" called "$(called "$cx")"
is "with its verb and arguments" "$cx/run
run
$work/legacycompat/iscriptevaluator.exe
legacycompat\\evaluatorscript_4242.vdf" "$(cat "$cx/args" 2>/dev/null)"
same_env "and its environment"
no_prefix "a helper makes no ARM64 prefix either"
new_game d3d12
launch run "$work/legacycompat/iscriptevaluator.exe"
is "a helper of a D3D12 game with no launch yet goes to WineCX" called "$(called "$cx")"
has "because the game's exe imports d3d12.dll" "fallback: an exe of the game imports d3d12.dll" "$(log)"
no_prefix "and makes no ARM64 prefix"
new_game plain
launch run "$work/legacycompat/iscriptevaluator.exe"
is "a helper of a plain game with no launch yet stays on ARM64" "" "$(called "$cx")"
has "and goes on" "=== stayed on ARM64 ===" "$(log)"
new_game plain
pe_fixture "$game/_CommonRedist/DirectX/dxsetup.exe" d3d12
launch run "$work/legacycompat/iscriptevaluator.exe"
is "a redistributable importing d3d12.dll decides nothing" "" "$(called "$cx")"
new_game d3d12
mkdir -p "$work/Support"
mv "$game" "$work/Support/Game"
game="$work/Support/Game"
launch run "$work/helper.exe"
is "a Support volume does not hide game imports" called "$(called "$cx")"
new_game d3d11
launch waitforexitandrun "$game/game.exe"
pe_fixture "$game/game.exe" d3d12
launch run "$work/helper.exe"
is "a game update overrides the old ARM64 marker" called "$(called "$cx")"

echo "== a launcher of a D3D12 game goes to WineCX"
new_game plain
pe_fixture "$game/bin/game-dx12.exe" d3d12
launch waitforexitandrun "$game/game.exe"
is "a launcher importing no Direct3D, beside the game's D3D12 exe" called "$(called "$cx")"
has "logged" "fallback: the game starts through a launcher, and an exe of the game imports d3d12.dll" "$(log)"
is "the decision is kept" d3d12 "$(cat "$compat/bridgeplay-arm64-fallback" 2>/dev/null)"
no_prefix "no ARM64 prefix"
new_game d3d11
pe_fixture "$game/game-dx12.exe" d3d12
launch run "$work/helper.exe"
is "a mixed install can set up on ARM64 before first launch" 0 "$rc"
launch waitforexitandrun "$game/game.exe"
is "a D3D11 exe beside a D3D12 one stays on ARM64" "" "$(called "$cx")"
has "and goes on" "=== stayed on ARM64 ===" "$(log)"
launch run "$work/helper.exe"
is "its helper follows the D3D11 launch" 0 "$rc"
launch waitforexitandrun "$game/game-dx12.exe"
launch run "$work/helper.exe"
is "a mixed install remembers an explicit D3D12 launch" called "$(called "$cx")"
new_game d3d11
deep="$game/one/two/three/four/game.exe"
pe_fixture "$deep" d3d12
launch waitforexitandrun "$deep"
is "a direct launch sees DX12 beyond the scan depth" called "$(called "$cx")"
launch run "$work/helper.exe"
is "a shallow DX11 sibling cannot override the deep DX12 launch" called "$(called "$cx")"
launch waitforexitandrun "$game/game.exe"
launch run "$work/helper.exe"
is "a new direct DX11 launch clears the old WineCX choice" 0 "$rc"

new_game plain
mkdir -p "$support/gamefixes-default"
printf 'DLLOVERRIDES=mscoree=n;mshtml=b\n' > "$support/gamefixes-default/4242.conf"
case_vars="WINEDLLOVERRIDES=mshtml=n"
launch waitforexitandrun "$game/game.exe"
has "gamefix overrides beat missing add-on defaults and launch options win last" \
	"overrides=mscoree=;mshtml=;mscoree=n;mshtml=b;mshtml=n" "$(log)"
case_vars=""

echo "== kernel anti-cheat and ENGINE=rosetta go to WineCX"
new_game plain
: > "$game/Randgrid.sys"
launch waitforexitandrun "$game/game.exe"
is "a game with a kernel anti-cheat driver" called "$(called "$cx")"
has "logged" "fallback: kernel anti-cheat Ricochet (Randgrid.sys), handing the launch to bridgeplay-proton-winecx-11.17" "$(log)"
is "the anti-cheat prompt is left to WineCX" "" "$(cat "$work/alerted" 2>/dev/null)"
has "the player is told why" "This game's anti-cheat doesn't run on ARM64." "$(noticed)"
no_prefix "no ARM64 prefix"
new_game plain
mkdir -p "$support/gamefixes-default"
printf 'ANTICHEAT=eac\n' > "$support/gamefixes-default/4242.conf"
launch waitforexitandrun "$game/game.exe"
is "a game whose conf names an anti-cheat" called "$(called "$cx")"
has "logged" "fallback: ANTICHEAT=eac in the default conf" "$(log)"
new_game plain
mkdir -p "$support/gamefixes-default"
printf 'ENGINE=rosetta\n' > "$support/gamefixes-default/4242.conf"
launch waitforexitandrun "$game/game.exe"
is "a game whose conf says ENGINE=rosetta" called "$(called "$cx")"
has "logged" "fallback: the default conf says ENGINE=rosetta" "$(log)"
has "the player is told" "It doesn't run on the ARM64 engine yet." "$(noticed)"
launch run "$work/helper.exe"
is "its helpers go too" called "$(called "$cx")"

echo "== a launcher with a delay-loaded DX12 game"
new_game plain
pe_fixture "$game/Polaris.exe" d3d11
mkdir -p "$support/gamefixes-default"
cp "$(dirname "$SRC")/../../gamefixes/1778820.conf" "$support/gamefixes-default/4242.conf"
launch run "$work/helper.exe"
is "Tekken 8 setup uses WineCX before the first launch" called "$(called "$cx")"
launch waitforexitandrun "$game/game.exe"
is "Tekken 8 stays on WineCX despite its normal D3D11 import" called "$(called "$cx")"
no_prefix "no ARM64 prefix is created for Tekken 8"

echo "== games ARM64 can run stay"
new_game plain
launch waitforexitandrun "$game/game.exe"
is "a Direct3D 11 game stays on ARM64" "" "$(called "$cx")"
has "and goes on" "=== stayed on ARM64 ===" "$(log)"
lacks "with no fallback line" "fallback:" "$(log)"
is "and no notification" "" "$(quiet)"
new_game d3d12
launch waitforexitandrun "$game/game.exe"
pe_fixture "$game/game.exe" plain
launch waitforexitandrun "$game/game.exe"
is "a game that no longer imports d3d12.dll stays" "" "$(called "$cx")"
launch run "$work/helper.exe"
is "and its helpers stay with it" 0 "$rc"
new_game d3d12
case_vars="BRIDGEPLAY_BACKEND=dxmt"
launch waitforexitandrun "$game/game.exe"
is "BRIDGEPLAY_BACKEND=dxmt keeps a D3D12 game on ARM64" "" "$(called "$cx")"
case_vars="CX_GRAPHICS_BACKEND=wined3d"
launch waitforexitandrun "$game/game.exe"
is "so does the Steam panel's wined3d" "" "$(called "$cx")"
case_vars="BRIDGEPLAY_BACKEND=d3dmetal"
launch waitforexitandrun "$game/game.exe"
is "BRIDGEPLAY_BACKEND=d3dmetal, which ARM64 lacks, goes to WineCX" called "$(called "$cx")"
case_vars="BRIDGEPLAY_BACKEND=dxvk"
launch waitforexitandrun "$game/game.exe"
is "so does dxvk" called "$(called "$cx")"
case_vars=""
: > "$engine/lib/notproton-backends/dxmt/aarch64-windows/d3d12.dll"
launch waitforexitandrun "$game/game.exe"
is "an ARM64 engine with a d3d12.dll runs D3D12 games itself" "" "$(called "$cx")"
rm -f "$engine/lib/notproton-backends/dxmt/aarch64-windows/d3d12.dll"

echo "== EXE starts another exe than Steam's"
new_game d3d12
pe_fixture "$game/game-dx11.exe" d3d11
case_vars="BRIDGEPLAY_EXE=missing.exe"
launch waitforexitandrun "$game/game.exe"
is "a rejected EXE keeps Steam's DX12 choice" called "$(called "$cx")"
case_vars="BRIDGEPLAY_EXE=game-dx11.exe"
launch waitforexitandrun "$game/game.exe"
is "choosing DX11 instead of Steam's DX12 exe stays on ARM64" 0 "$rc"
is "the DX11 choice replaces the DX12 marker" arm64 "$(cat "$compat/bridgeplay-arm64-fallback")"
case_vars=""
launch run "$work/helper.exe"
is "helpers follow the DX11 override" 0 "$rc"
new_game plain
pe_fixture "$game/bin/real.exe" d3d12
mkdir -p "$support/gamefixes-default"
printf 'EXE=bin/real.exe\n' > "$support/gamefixes-default/4242.conf"
launch waitforexitandrun "$game/game.exe" -x
is "the exe EXE names decides" called "$(called "$cx")"
is "WineCX still gets Steam's arguments" "$cx/run
waitforexitandrun
$game/game.exe
-x" "$(cat "$cx/args" 2>/dev/null)"

echo "== no WineCX tool"
new_game d3d12
tool_list none
launch waitforexitandrun "$game/game.exe"
is "the launch stops" 1 "$rc"
is "no tool runs" "" "$(called "$cx")$(called "$candidate")"
is "the player is told what to do" "-
Install WineCX to play
This game needs WineCX. Set it up in Bridgeplay, then launch the game again." \
	"$(cat "$work/alerted" 2>/dev/null)"
has "logged" "fallback: the game imports d3d12.dll and this engine has no Direct3D 12, but no WineCX tool is set up to run it" "$(log)"
has "the last launch says the engine is missing" "code=engine_missing" "$(cat "$compat/bridgeplay-last-launch" 2>/dev/null)"
no_prefix "no ARM64 prefix"
tool_list
rm "$cx/run"
launch waitforexitandrun "$game/game.exe"
is "a listed tool without its run script is passed over" called "$(called "$old")"
recorder "$cx" winecx-11.17

echo "== only Bridgeplay ARM64 hands launches on"
winecx_test="$tools/bridgeplay-proton-winecx-test"
mkdir -p "$winecx_test" "$support/runners/crossover-winecx-test/CrossOver/lib/wine/x86_64-unix"
stub_run "$winecx_test" winecx-test rosetta
new_game d3d12
rc=0
case_env "$winecx_test/run" waitforexitandrun "$game/game.exe" > "$work/out" 2>&1 || rc=$?
is "a WineCX tool runs a D3D12 game itself" "" "$(called "$cx")"
has "and goes on" "=== stayed on ARM64 ===" "$(log)"

echo "== order"
# The handoff comes before the anti-cheat prompt and anything that touches the prefix.
at() { grep -n "$1" "$SRC" | head -1 | cut -d: -f1; }
fallback_at=$(at '^arm64_fallback "\$@"$')
for marker in '^mark "runner check"$' '^  kernel_anticheat_notice$' '^  export WINEPREFIX=' '^  prepare_prefix_directory$'; do
	where=$(at "$marker")
	if [ -n "$fallback_at" ] && [ -n "$where" ] && [ "$fallback_at" -lt "$where" ]; then
		ok "the handoff runs before $marker"
	else
		bad "the handoff runs before $marker" "< ${where:-missing}" "${fallback_at:-missing}"
	fi
done
# Match the script source, including the literal variable name.
# shellcheck disable=SC2016
entry_at=$(at '^case "\$verb" in run|waitforexitandrun) np_entry_env=')
first_export=$(at 'export NOTPROTON_')
if [ -n "$entry_at" ] && [ -n "$first_export" ] && [ "$entry_at" -lt "$first_export" ]; then
	ok "the environment is kept before the script changes it"
else
	bad "the environment is kept before the script changes it" "< ${first_export:-missing}" "${entry_at:-missing}"
fi

[ "$fails" -eq 0 ] || { echo "==> fallbackcheck: $fails failed"; exit 1; }
echo "==> fallbackcheck: Bridgeplay ARM64 hands D3D12, anti-cheat and ENGINE=rosetta games to WineCX"
