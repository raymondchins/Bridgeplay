#!/bin/sh
# shellcheck disable=SC2016 # the sh -ec programs expand their own variables
set -e
SRC="${1:-$(dirname "$0")/../feats/compat_run.sh}"
[ -f "$SRC" ] || { echo "==> gamefixescheck: $SRC not present, skipped"; exit 0; }
# shellcheck disable=SC1091 # linted on its own
. "$(dirname "$0")/parts.sh"

functions=""
for name in gamefix_log valid_dll_overrides gamefix_reason gamefix_read gamefix_apply_env \
	load_gamefixes consume_sidebar_quick_settings resolve_msync graphics_log d3dmetal_engine backend_dlls managed_dlls backend_available dxmt_without_d3d12 \
	backend_record pe_word pe_words pe_rva_offset pe_imports_d3d12 imports_d3d12 select_backend stage_backend_file backend_dll_copy restore_stock_dll \
	prefix_enter prefix_folder lock_prefix_folder prefix_folder_state swap_plain swap_sha swap_shas swap_put swap_move swap_note swap_owned swap_take swap_recover \
	swap_install swap_restore swap_pending stage_system_dxgi stage_prefix_folder \
	backend_inputs activate_backend record_backend rockstar_shim_copy rockstar_put_back rockstar_dxgi_copy rockstar_note rockstar_shim_lock_fd rockstar_shim_in_use rockstar_shim_folders stage_rockstar_shim hwgl_shim_release hwgl_shim_folder hwgl_shim_recorded_folder hwgl_shim_other_name hwgl_fs hwgl_is hwgl_record_load hwgl_record_save hwgl_swap_at hwgl_swap_path hwgl_swap_paths hwgl_swap hwgl_swap_back hwgl_swap_foreign hwgl_recover hwgl_shim_exact hwgl_shim_unstage hwgl_shim_in_use hwgl_shim_prepare stage_hwgl_shim int2e_shim_copy stage_int2e_shim compose_dll_overrides; do
	body=$(sed -n -e "/^$name() {\$/,/^}\$/p" -e "/^$name() (\$/,/^)\$/p" "$SRC")
	[ -n "$body" ] || { echo "FAIL: $name not found in $SRC"; exit 1; }
	functions="$functions
$body"
done
# For tests that wrap hwgl_fs and still call it.
real_fs=$(printf '%s\n' "$functions" | sed -n '/^hwgl_fs() {$/,/^}$/p' | sed '1s/^hwgl_fs/real_hwgl_fs/')
public_names=$(sed -n '/^for np_name in $(env /,/^done$/p' "$SRC")
[ -n "$public_names" ] || { echo "FAIL: the BRIDGEPLAY_ to NOTPROTON_ loop not found"; exit 1; }
bridge_line=$(grep 'export WINEDLLOVERRIDES=' "$SRC" | grep 'lsteamclient=b' | sed 's/^[[:space:]]*//')
[ -n "$bridge_line" ] || { echo "FAIL: the bridge WINEDLLOVERRIDES line not found"; exit 1; }
forward=$(sed -n '/^for name in $(env /,/^done$/p' "$SRC")
[ -n "$forward" ] || { echo "FAIL: the launcher environment loop not found"; exit 1; }
launcher_body=$(sed -n '/^cat > "\$loader_macos\/launcher" <<LAUNCHER$/,/^LAUNCHER$/p' "$SRC")
[ -n "$launcher_body" ] || { echo "FAIL: the launcher heredoc not found"; exit 1; }
append_args=$(sed -n '/^if \[ -n "\$gamefix_args" \]; then$/,/^fi$/p' "$SRC")
[ -n "$append_args" ] || { echo "FAIL: the ARGS append not found"; exit 1; }

work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT

fails=0
ok() { printf '  ok    %s\n' "$1"; }
bad() { printf '  FAIL  %s\n         want [%s]\n         got  [%s]\n' "$1" "$2" "$3"; fails=$((fails + 1)); }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has() { if grep -qF -- "$2" "$3"; then ok "$1"; else bad "$1" "a line with $2" "$(cat "$3")"; fi; }
lacks() { if grep -qF -- "$2" "$3"; then bad "$1" "no line with $2" "$(cat "$3")"; else ok "$1"; fi; }

# A fresh compatdata, support folder and engine per case. LAYOUT is a list of
# backend/arch/name.dll files, "legacy" for no notproton-backends folder.
case_dir=""
new_case() {
	case_dir=$(mktemp -d "$work/case.XXXXXX")
	mkdir -p "$case_dir/support/gamefixes-default" "$case_dir/support/gamefixes" \
		"$case_dir/data/pfx/drive_c/windows/system32" "$case_dir/data/pfx/drive_c/windows/syswow64" \
		"$case_dir/game"
	for arch in x86_64-windows i386-windows; do
		mkdir -p "$case_dir/engine/lib/wine/$arch"
		for dll in dxgi d3d10 d3d11 d3d10core d3d12 d3d9; do
			printf 'stock %s %s\n' "$arch" "$dll" > "$case_dir/engine/lib/wine/$arch/$dll.dll"
		done
	done
	: > "$case_dir/log"
	printf 'MZ plain d3d11 game\n' > "$case_dir/game/game.exe"
}
engine() {
	for file in "$@"; do
		case "$file" in
			d3dmetal.enabled) mkdir -p "$case_dir/engine/lib/notproton-backends"
				: > "$case_dir/engine/lib/notproton-backends/d3dmetal.enabled" ;;
			# WinecxD3DMetal.link: Wine's four set aside, Apple's forwarders linked in their place.
			d3dmetal-linked)
				stock="$case_dir/engine/lib/notproton-backends/wine-stock/x86_64-windows"
				mkdir -p "$stock" "$case_dir/gptk"
				: > "$case_dir/engine/lib/notproton-backends/d3dmetal.enabled"
				for dll in dxgi d3d10 d3d11 d3d12; do
					mv "$case_dir/engine/lib/wine/x86_64-windows/$dll.dll" "$stock/$dll.dll"
					printf 'apple %s\n' "$dll" > "$case_dir/gptk/$dll.dll"
					ln -s "$case_dir/gptk/$dll.dll" "$case_dir/engine/lib/wine/x86_64-windows/$dll.dll"
				done
				printf 'apple nvapi64\n' > "$case_dir/gptk/nvapi64.dll"
				ln -s "$case_dir/gptk/nvapi64.dll" "$case_dir/engine/lib/wine/x86_64-windows/nvapi64.dll"
				ln -s "$case_dir/gptk/nvapi64.dll" "$case_dir/engine/lib/wine/x86_64-windows/nvapi.dll"
				printf 'apple nvngx-on-metalfx\n' > "$case_dir/gptk/nvngx-on-metalfx.dll"
				ln -s "$case_dir/gptk/nvngx-on-metalfx.dll" "$case_dir/engine/lib/wine/x86_64-windows/nvngx.dll" ;;
			# The reverse: Wine's four back in lib/wine, the marker gone.
			d3dmetal-unlinked)
				stock="$case_dir/engine/lib/notproton-backends/wine-stock/x86_64-windows"
				rm "$case_dir/engine/lib/notproton-backends/d3dmetal.enabled"
				for dll in dxgi d3d10 d3d11 d3d12; do
					rm "$case_dir/engine/lib/wine/x86_64-windows/$dll.dll"
					mv "$stock/$dll.dll" "$case_dir/engine/lib/wine/x86_64-windows/$dll.dll"
				done
				rmdir "$stock" "${stock%/*}" ;;
			msync) : > "$case_dir/engine/.notproton-msync" ;;
			empty) mkdir -p "$case_dir/engine/lib/notproton-backends" ;;
			*) mkdir -p "$case_dir/engine/lib/notproton-backends/${file%/*}"
				printf 'backend %s\n' "$file" > "$case_dir/engine/lib/notproton-backends/$file" ;;
		esac
	done
}
full_engine() {
	engine dxmt/x86_64-windows/dxgi.dll dxmt/x86_64-windows/d3d11.dll \
		dxmt/x86_64-windows/d3d10core.dll dxmt/x86_64-windows/winemetal.dll \
		dxvk/x86_64-windows/d3d11.dll dxvk/x86_64-windows/d3d10core.dll \
		dxvk/i386-windows/d3d11.dll dxvk/i386-windows/d3d10core.dll
}
stub=d3d12-stub/x86_64-windows/d3d12.dll
default_conf() { printf '%s\n' "$@" > "$case_dir/support/gamefixes-default/4242.conf"; }
user_conf() { printf '%s\n' "$@" > "$case_dir/support/gamefixes/4242.conf"; }
sys() { cat "$case_dir/data/pfx/drive_c/windows/$1/$2.dll" 2>/dev/null || echo missing; }

# Runs the script's sequence: conf, msync, backend, overrides, bridge trio. ENV holds the
# launch options. Prints KEY=value lines for the outcome.
launch() {
	verb=$1
	target=$2
	shift 2
	env -i PATH="$PATH" HOME="$HOME" "$@" \
		functions="$functions" bridge_line="$bridge_line" public_names="$public_names" \
		app_id="${fixture_app_id:-4242}" verb="$verb" log="$case_dir/log" \
		np_support="$case_dir/support" CX_ROOT="$case_dir/engine" np_win64="${fixture_win64:-x86_64-windows}" \
		STEAM_COMPAT_DATA_PATH="${fixture_compat:-$case_dir/data}" WINEPREFIX="${fixture_prefix:-$case_dir/data/pfx}" \
		sh -ec '
			eval "$public_names"
			eval "$functions"
			gamefix_keys="" gamefix_backend="" gamefix_dlloverrides="" gamefix_msync="" gamefix_nvapi="" gamefix_dlss_fg="" gamefix_args="" gamefix_rockstar_shim="" gamefix_hwgl_shim="" gamefix_hwgl_dir="" gamefix_anticheat="" gamefix_engine="" gamefix_int2e_shim=""
			backend_root="$CX_ROOT/lib/notproton-backends"
			load_gamefixes || true
			consume_sidebar_quick_settings || true
			resolve_msync
			export WINEMSYNC="${WINEMSYNC:-0}"
			select_backend "$1"
			if [ "${FIXTURE_OCCUPIED_TEMP:-0}" = 1 ]; then
				mkdir "$WINEPREFIX/drive_c/windows/system32/dxgi.dll.notproton.$$"
			fi
			if [ "${FIXTURE_BACKEND_STAMP:-0}" = 1 ]; then
				np_stamps_ready=1
				stamp_key() { backend_key=$1; }
				stamp_hit() { [ "$(cat "$STEAM_COMPAT_DATA_PATH/$1.stamp" 2>/dev/null)" = "$backend_key" ]; }
				stamp_put() { printf "%s\n" "$backend_key" > "$STEAM_COMPAT_DATA_PATH/$1.stamp"; }
			fi
			activate_backend || true
			record_backend || true
			stage_rockstar_shim || true
			trap hwgl_shim_release EXIT
			stage_hwgl_shim || true
			if [ -n "${hwgl_hold:-}" ]; then
				touch "$hwgl_hold"
				while [ -e "$hwgl_hold" ]; do sleep 0.1; done
			fi
			stage_int2e_shim || true
			graphics_log "backend=$backend ($backend_from)"
			compose_dll_overrides
			eval "$bridge_line"
			for v in backend WINEDLLOVERRIDES WINEMSYNC msync_from NOTPROTON_RETINA NOTPROTON_FRAMEGEN \
				NOTPROTON_FRAMEGEN_QUALITY NOTPROTON_FRAMEGEN_UI NOTPROTON_FRAMEGEN_FALLBACK NOTPROTON_FRAMEGEN_ENGINE NOTPROTON_PERF_OVERLAY NOTPROTON_FPS_LIMIT NOTPROTON_FPS_LIMIT_OFF NOTPROTON_SCALING_FILTER NOTPROTON_SUSTAINED CX_GRAPHICS_BACKEND \
				DXVK_HUD VKD3D_CONFIG WINEDEBUG MTL_HUD_ENABLED D3DM_VENDOR_ID D3DM_DEVICE_ID D3DM_DEVICE_DESCRIPTION NOTPROTON_NGX_SIGNER NOTPROTON_DRIVER_VERSION CX_ACTIVE_GRAPHICS_BACKEND NOTPROTON_VSYNC NOTPROTON_GAME_MODE NOTPROTON_HIDE_WINE_EXPORTS NOTPROTON_ROCKSTAR_DXGI CX_FWD_COMPAT_GL_CTX gamefix_args gamefix_anticheat ANTICHEAT gamefix_engine ENGINE PATH DYLD_INSERT_LIBRARIES; do
				eval "printf \"%s=%s\\n\" \$v \"\${$v-<unset>}\""
			done
		' launch "$target" > "$case_dir/out" 2>&1 || bad "the launch sequence ran to the end" "exit 0" "exit $? $(tail -1 "$case_dir/out")"
}
got() { sed -n "s/^$1=//p" "$case_dir/out"; }
trio="steamclient=n;steamclient64=n;lsteamclient=b"

# Minimal PE images: one .rdata section at RVA 0x1000 (file 0x200) holding the import
# descriptors, KERNEL32.dll at file 0x300 and the string D3D12.dll at file 0x310. "import"
# lists D3D12.dll as a second descriptor, "string" only carries the string.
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
pe_fixture() {
	dd if=/dev/zero of="$1" bs=1024 count=1 2>/dev/null
	put "$1" 0 'MZ'
	put "$1" 60 "$(le 64 4)"
	put "$1" 64 'PE\000\000'
	put "$1" 68 "$(le 34404 2)"
	put "$1" 70 "$(le 1 2)"
	if [ "$2" = 64 ]; then osize=240 magic=523 dirs=200; else osize=224 magic=267 dirs=184; fi
	put "$1" 84 "$(le "$osize" 2)"
	put "$1" 88 "$(le "$magic" 2)"
	put "$1" $((dirs - 4)) "$(le 16 4)"
	put "$1" $((dirs + 8)) "$(le 4096 4)"
	put "$1" $((dirs + 12)) "$(le 60 4)"
	sec=$((88 + osize))
	put "$1" "$sec" '.rdata'
	put "$1" $((sec + 8)) "$(le 512 4)"
	put "$1" $((sec + 12)) "$(le 4096 4)"
	put "$1" $((sec + 16)) "$(le 512 4)"
	put "$1" $((sec + 20)) "$(le 512 4)"
	put "$1" 524 "$(le 4352 4)"
	put "$1" 528 "$(le 4480 4)"
	put "$1" 768 'KERNEL32.dll\000'
	put "$1" 784 'D3D12.dll\000'
	if [ "$3" = import ]; then
		put "$1" 544 "$(le 4368 4)"
		put "$1" 548 "$(le 4488 4)"
	fi
}

if part "parser: allow-list and rejections"; then
new_case
full_engine
default_conf '# shipped fix' '' '  DXVK_HUD=fps  ' "VKD3D_CONFIG=dxr$(printf '\r')" \
	'WINEDEBUG=-all' 'PATH=/evil' 'DYLD_INSERT_LIBRARIES=/evil.dylib' 'lower=1' 'no equals sign' \
	"DXMT_A=\$(touch $case_dir/pwned)" 'DXMT_B=`touch pwned`' 'DXMT_C="quoted"' "DXMT_D='single'" \
	'BACKEND=vulkan' 'MSYNC=2' 'RETINA=yes' 'DLLOVERRIDES=dxgi=native' 'DLLOVERRIDES=;=n' \
	'DXMT_=1' 'MTL_HUD_ENABLED=1' 'FRAMEGEN=4' 'FRAMEGEN_QUALITY=ultra' 'FRAMEGEN_UI=2' \
	'FRAMEGEN_FALLBACK=yes' 'FRAMEGEN_ENGINE=fsr' 'FRAMEGEN_OTHER=1' 'CX_FWD_COMPAT_GL_CTX=1' 'PERF_OVERLAY=full'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a padded value is trimmed" "fps" "$(got DXVK_HUD)"
is "a CRLF line ends cleanly" "dxr" "$(got VKD3D_CONFIG)"
is "WINEDEBUG is allowed" "-all" "$(got WINEDEBUG)"
is "MTL_HUD_ENABLED is allowed" "1" "$(got MTL_HUD_ENABLED)"
is "CX_FWD_COMPAT_GL_CTX is allowed" "1" "$(got CX_FWD_COMPAT_GL_CTX)"
is "PATH is not on the allow-list" "0" "$(grep -c '^PATH=/evil' "$case_dir/out" || true)"
has "PATH is logged as rejected" "line 6 rejected PATH: not on the allow-list" "$case_dir/log"
is "DYLD_INSERT_LIBRARIES is not on the allow-list" "<unset>" "$(got DYLD_INSERT_LIBRARIES)"
has "DYLD_INSERT_LIBRARIES is rejected" "rejected DYLD_INSERT_LIBRARIES: not on the allow-list" "$case_dir/log"
has "a lower-case key is rejected" "line 8 rejected: not KEY=VALUE" "$case_dir/log"
has "a line without = is rejected" "line 9 rejected: not KEY=VALUE" "$case_dir/log"
has "\$( is rejected" "rejected DXMT_A: a backtick" "$case_dir/log"
is "and never runs" "no" "$([ -e "$case_dir/pwned" ] && echo yes || echo no)"
has "a backtick is rejected" "rejected DXMT_B: a backtick" "$case_dir/log"
has "double quotes are rejected" "rejected DXMT_C: a backtick" "$case_dir/log"
has "single quotes are rejected" "rejected DXMT_D: a backtick" "$case_dir/log"
has "an unknown backend is rejected" "rejected BACKEND: not dxmt, dxvk, wined3d or d3dmetal" "$case_dir/log"
has "MSYNC must be 0 or 1" "rejected MSYNC: not 0 or 1" "$case_dir/log"
has "RETINA must be 0 or 1" "rejected RETINA: not 0 or 1" "$case_dir/log"
has "a bad override order is rejected" "line 17 rejected DLLOVERRIDES: not Wine override syntax" "$case_dir/log"
has "an override without a name is rejected" "line 18 rejected DLLOVERRIDES: not Wine override syntax" "$case_dir/log"
has "a bare prefix is not a variable" "rejected DXMT_: not on the allow-list" "$case_dir/log"
has "FRAMEGEN must be a mode" "rejected FRAMEGEN: not 0, 1, 2, 3 or adaptive" "$case_dir/log"
has "FRAMEGEN_QUALITY must be a quality" "rejected FRAMEGEN_QUALITY: not performance, balanced or quality" "$case_dir/log"
has "FRAMEGEN_UI must be 0 or 1" "rejected FRAMEGEN_UI: not 0 or 1" "$case_dir/log"
has "FRAMEGEN_FALLBACK must be 0 or 1" "rejected FRAMEGEN_FALLBACK: not 0 or 1" "$case_dir/log"
has "FRAMEGEN_ENGINE must be an engine" "rejected FRAMEGEN_ENGINE: not own or metalfx" "$case_dir/log"
has "an unknown FRAMEGEN_ key is not on the allow-list" "rejected FRAMEGEN_OTHER: not on the allow-list" "$case_dir/log"
is "a rejected FRAMEGEN leaves frame generation unset" "<unset>" "$(got NOTPROTON_FRAMEGEN)"
has "PERF_OVERLAY must be a level" "rejected PERF_OVERLAY: not 0, fps, summary or detailed" "$case_dir/log"
is "a rejected PERF_OVERLAY leaves the overlay unset" "<unset>" "$(got NOTPROTON_PERF_OVERLAY)"
has "applied values are logged" "applied DXVK_HUD=fps from the default conf" "$case_dir/log"
fi

if part "parser: ANTICHEAT"; then
new_case
full_engine
default_conf 'ANTICHEAT=eac'
launch waitforexitandrun "$case_dir/game/game.exe"
is "ANTICHEAT is read" "eac" "$(got gamefix_anticheat)"
is "ANTICHEAT is not exported" "<unset>" "$(got ANTICHEAT)"
has "ANTICHEAT is logged" "ANTICHEAT=eac from the default conf" "$case_dir/log"
new_case
full_engine
default_conf 'ANTICHEAT=vac' 'ANTICHEAT=EAC'
launch waitforexitandrun "$case_dir/game/game.exe"
is "an unknown anti-cheat id is not read" "" "$(got gamefix_anticheat)"
has "an unknown anti-cheat id is rejected" "line 1 rejected ANTICHEAT: not eac, battleye" "$case_dir/log"
has "ids are lower case" "line 2 rejected ANTICHEAT: not eac, battleye" "$case_dir/log"
fi

if part "parser: ENGINE"; then
new_case
full_engine
default_conf 'ENGINE=rosetta'
launch waitforexitandrun "$case_dir/game/game.exe"
is "ENGINE is read" "rosetta" "$(got gamefix_engine)"
is "ENGINE is not exported" "<unset>" "$(got ENGINE)"
has "ENGINE is logged" "ENGINE=rosetta from the default conf" "$case_dir/log"
user_conf 'ENGINE=arm64'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a user conf's ENGINE=arm64 wins over a shipped rosetta" "arm64" "$(got gamefix_engine)"
user_conf 'ENGINE=fex' 'ENGINE=Rosetta'
: > "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe"
is "an unknown engine is not read" "rosetta" "$(got gamefix_engine)"
has "an unknown engine is rejected" "line 1 rejected ENGINE: not arm64 or rosetta" "$case_dir/log"
has "engine names are lower case" "line 2 rejected ENGINE: not arm64 or rosetta" "$case_dir/log"
fi

if part "Bridgeplay ARM64: ARM64X backend DLLs go to system32"; then
new_case
mkdir -p "$case_dir/engine/lib/wine/aarch64-windows"
for dll in dxgi d3d10 d3d11 d3d10core d3d12 d3d9; do
	printf 'stock aarch64-windows %s\n' "$dll" > "$case_dir/engine/lib/wine/aarch64-windows/$dll.dll"
done
engine dxmt/aarch64-windows/dxgi.dll dxmt/aarch64-windows/d3d11.dll dxmt/aarch64-windows/d3d10core.dll \
	dxmt/aarch64-windows/winemetal.dll dxmt/i386-windows/d3d11.dll dxmt/i386-windows/d3d10core.dll \
	dxmt/i386-windows/dxgi.dll
fixture_win64=aarch64-windows
launch waitforexitandrun "$case_dir/game/game.exe"
is "a D3D11 game runs on dxmt" "dxmt" "$(got backend)"
is "as natives" "d3d10core,d3d11,dxgi=n,b;$trio" "$(got WINEDLLOVERRIDES)"
is "the ARM64X dxgi is in system32" "backend dxmt/aarch64-windows/dxgi.dll" "$(sys system32 dxgi)"
is "and d3d11" "backend dxmt/aarch64-windows/d3d11.dll" "$(sys system32 d3d11)"
is "the 32-bit d3d11 is in syswow64" "backend dxmt/i386-windows/d3d11.dll" "$(sys syswow64 d3d11)"
is "winemetal is left to lib/wine" "missing" "$(sys system32 winemetal)"
is "no DLSS switch, no NGX signer" "<unset>" "$(got NOTPROTON_NGX_SIGNER)"
launch waitforexitandrun "$case_dir/game/game.exe" np_arm64_engine=1 DXMT_ENABLE_NVEXT=1
is "the DLSS switch lets Streamline load DXMT's nvngx" "1" "$(got NOTPROTON_NGX_SIGNER)"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=wined3d
is "wined3d puts Wine's arm64 d3d11 back" "stock aarch64-windows d3d11" "$(sys system32 d3d11)"
is "and Wine's arm64 dxgi" "stock aarch64-windows dxgi" "$(sys system32 dxgi)"
is "and Wine's i386 d3d11 in syswow64" "stock i386-windows d3d11" "$(sys syswow64 d3d11)"
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe"
is "a D3D12 game falls to wined3d, there is no D3DMetal" "wined3d" "$(got backend)"
unset fixture_win64
fi

if part "precedence: launch options > user conf > default conf > auto > default"; then
new_case
full_engine
default_conf 'DXVK_HUD=1' 'BACKEND=dxmt' 'WINEDEBUG=+loaddll' 'DLLOVERRIDES=xinput1_3=n,b;dinput8=n,b'
user_conf 'DXVK_HUD=fps' 'BACKEND=dxvk' 'DLLOVERRIDES=dinput8=b'
launch waitforexitandrun "$case_dir/game/game.exe" WINEDEBUG=-all
is "user conf beats default conf" "fps" "$(got DXVK_HUD)"
is "launch options beat both confs" "-all" "$(got WINEDEBUG)"
has "the kept launch option is logged" "WINEDEBUG kept from the launch options, the default conf value is not applied" "$case_dir/log"
has "the user conf replacing a key is logged" "user conf line 1 replaces the earlier DXVK_HUD" "$case_dir/log"
is "user conf BACKEND beats default conf BACKEND" "dxvk" "$(got backend)"
is "the later file wins DLLOVERRIDES whole" \
	"d3d10core,d3d11=n,b;dxgi=b;dinput8=b;$trio" "$(got WINEDLLOVERRIDES)"
new_case
full_engine
user_conf 'BACKEND=dxvk' 'DLLOVERRIDES=dinput8=n,b;dxgi=n'
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_BACKEND=wined3d WINEDLLOVERRIDES='dinput8=b'
is "BRIDGEPLAY_BACKEND beats the conf" "wined3d" "$(got backend)"
is "overrides run backend, conf, launch options, then the Steam trio" \
	"d3d10core,d3d11,dxgi=b;dinput8=n,b;dxgi=n;dinput8=b;$trio" "$(got WINEDLLOVERRIDES)"
new_case
full_engine
default_conf 'BACKEND=dxvk'
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe"
is "a conf BACKEND beats auto-detection" "dxvk" "$(got backend)"
new_case
full_engine
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_BACKEND=metal
is "an invalid BRIDGEPLAY_BACKEND falls through to auto" "dxmt" "$(got backend)"
has "and is logged" "BRIDGEPLAY_BACKEND is not dxmt, dxvk, wined3d or d3dmetal, ignored" "$case_dir/log"
fi

if part "auto-detect reads the import table"; then
new_case
full_engine
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe"
is "a PE32+ game importing D3D12.dll gets wined3d" "wined3d" "$(got backend)"
has "the reason is logged" "auto-detected, the game imports d3d12.dll" "$case_dir/log"
pe_fixture "$case_dir/game/game.exe" 32 import
launch waitforexitandrun "$case_dir/game/game.exe"
is "so does a PE32 game" "wined3d" "$(got backend)"
pe_fixture "$case_dir/game/game.exe" 64 string
launch waitforexitandrun "$case_dir/game/game.exe"
is "the string d3d12.dll in .rdata alone does not count" "dxmt" "$(got backend)"
pe_fixture "$case_dir/game/game.exe" 32 string
launch waitforexitandrun "$case_dir/game/game.exe"
is "nor in a PE32 game" "dxmt" "$(got backend)"
pe_fixture "$case_dir/game/game.exe" 64 import
dd if="$case_dir/game/game.exe" of="$case_dir/game/cut.exe" bs=600 count=1 2>/dev/null
launch waitforexitandrun "$case_dir/game/cut.exe"
is "an import name cut off by a short file detects nothing" "dxmt" "$(got backend)"
dd if="$case_dir/game/game.exe" of="$case_dir/game/cut.exe" bs=100 count=1 2>/dev/null
launch waitforexitandrun "$case_dir/game/cut.exe"
is "a header cut off detects nothing" "dxmt" "$(got backend)"
put "$case_dir/game/game.exe" 60 "$(le 4000000000 4)"
launch waitforexitandrun "$case_dir/game/game.exe"
is "a PE header offset past the end detects nothing" "dxmt" "$(got backend)"
printf 'MZ\0\0kernel32.dll\0D3D12.DLL\0' > "$case_dir/game/game.exe"
launch waitforexitandrun "$case_dir/game/game.exe"
is "an MZ file that is no PE detects nothing" "dxmt" "$(got backend)"
pe_fixture "$case_dir/game/game.exe" 64 string
pe_fixture "$case_dir/game/Engine.dll" 64 import
launch waitforexitandrun "$case_dir/game/game.exe"
is "a DLL beside the game does not count" "dxmt" "$(got backend)"
new_case
full_engine
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "NOTPROTON_BACKEND beats auto-detection" "dxmt" "$(got backend)"
new_case
full_engine
launch waitforexitandrun 'steam://rungameid/4242'
is "a target that is no file gets the default" "dxmt" "$(got backend)"
has "logged as default" "backend=dxmt (default)" "$case_dir/log"
new_case
full_engine
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe"
launch run "$case_dir/game/iscriptevaluator.exe"
is "a helper keeps the backend the game last ran with" "wined3d" "$(got backend)"
fi

if part "the Steam panel's CX_GRAPHICS_BACKEND"; then
new_case
full_engine
engine d3dmetal.enabled
user_conf 'BACKEND=dxmt'
for pair in D3DMetal:d3dmetal dxmt:dxmt DXVK:dxvk wined3d:d3dmetal OpenGL:d3dmetal wine:d3dmetal; do
	launch waitforexitandrun "$case_dir/game/game.exe" CX_GRAPHICS_BACKEND="${pair%%:*}"
	is "CX_GRAPHICS_BACKEND=${pair%%:*} beats the conf as ${pair#*:}" "${pair#*:}" "$(got backend)"
done
launch waitforexitandrun "$case_dir/game/game.exe" CX_GRAPHICS_BACKEND=D3DMetal
is "d3dmetal still exports the lower-case name" "d3dmetal" "$(got CX_GRAPHICS_BACKEND)"
launch waitforexitandrun "$case_dir/game/game.exe" CX_GRAPHICS_BACKEND=vulkan
is "an unknown value falls through to the conf" "dxmt" "$(got backend)"
has "and is logged" "CX_GRAPHICS_BACKEND is not a backend this engine maps, ignored" "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe" CX_GRAPHICS_BACKEND=
is "an empty value falls through to the conf" "dxmt" "$(got backend)"
launch waitforexitandrun "$case_dir/game/game.exe" CX_GRAPHICS_BACKEND=dxvk NOTPROTON_BACKEND=dxmt
is "NOTPROTON_BACKEND beats CX_GRAPHICS_BACKEND" "dxmt" "$(got backend)"
new_case
full_engine
for pair in wined3d:wined3d OpenGL:wined3d wine:wined3d; do
	launch waitforexitandrun "$case_dir/game/game.exe" CX_GRAPHICS_BACKEND="${pair%%:*}"
	is "without D3DMetal CX_GRAPHICS_BACKEND=${pair%%:*} is ${pair#*:}" "${pair#*:}" "$(got backend)"
done
fi

if part "fallback when the engine lacks a backend"; then
new_case
engine dxmt/x86_64-windows/dxgi.dll dxmt/x86_64-windows/d3d11.dll dxmt/x86_64-windows/d3d10core.dll
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxvk
is "dxvk falls back to dxmt" "dxmt" "$(got backend)"
has "with the reason" "dxvk is not available (no x86_64 DLLs in notproton-backends/dxvk), falling back to dxmt" "$case_dir/log"
new_case
engine empty
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxvk
is "dxvk falls through dxmt to wined3d" "wined3d" "$(got backend)"
new_case
engine dxvk/x86_64-windows/d3d11.dll
launch waitforexitandrun "$case_dir/game/game.exe"
is "the dxmt default falls back to wined3d" "wined3d" "$(got backend)"
new_case
full_engine
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=d3dmetal
is "d3dmetal without the marker falls back to dxmt" "dxmt" "$(got backend)"
is "and leaves CX_GRAPHICS_BACKEND alone" "<unset>" "$(got CX_GRAPHICS_BACKEND)"
new_case
full_engine
engine d3dmetal.enabled
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=d3dmetal
is "d3dmetal with the marker" "d3dmetal" "$(got backend)"
is "selects D3DMetal in the engine" "d3dmetal" "$(got CX_GRAPHICS_BACKEND)"
is "and keeps every D3D DLL builtin, d3d10 and d3d12 too" "d3d10,d3d10core,d3d11,d3d12,dxgi=b;$trio" "$(got WINEDLLOVERRIDES)"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=d3dmetal CX_GRAPHICS_BACKEND=dxmt
is "NOTPROTON_BACKEND=d3dmetal sets CX_GRAPHICS_BACKEND over the panel's" "d3dmetal" "$(got CX_GRAPHICS_BACKEND)"
has "and says so" "CX_GRAPHICS_BACKEND=dxmt replaced by d3dmetal" "$case_dir/log"
fi

if part "WineCX with D3DMetal linked as the builtin"; then
new_case
full_engine
engine d3dmetal-linked "$stub"
launch waitforexitandrun 'steam://rungameid/4242'
is "the default is d3dmetal" "d3dmetal" "$(got backend)"
has "logged as default" "backend=d3dmetal (default)" "$case_dir/log"
is "every D3D DLL is builtin, Apple's nvapi64 and nvngx disabled" "d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
is "CX_GRAPHICS_BACKEND is exported" "d3dmetal" "$(got CX_GRAPHICS_BACKEND)"
launch waitforexitandrun "$case_dir/game/game.exe"
is "a D3D11 game auto-detects d3dmetal" "d3dmetal" "$(got backend)"
has "with the reason" "auto-detected, the engine has D3DMetal" "$case_dir/log"
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe"
is "a D3D12 game auto-detects d3dmetal, not wined3d" "d3dmetal" "$(got backend)"
has "with the reason" "backend=d3dmetal (auto-detected, the game imports d3d12.dll)" "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=wined3d
is "an explicit wined3d runs d3dmetal" "d3dmetal" "$(got backend)"
has "and says why" "wined3d is not available (D3DMetal replaces Wine's Direct3D in this engine), falling back to d3dmetal" "$case_dir/log"
user_conf 'BACKEND=wined3d'
: > "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe"
is "so does a conf BACKEND=wined3d" "d3dmetal" "$(got backend)"
has "a player's own conf choice is a fallback" "wined3d is not available (D3DMetal replaces Wine's Direct3D in this engine), falling back to d3dmetal" "$case_dir/log"
user_conf ''
default_conf 'BACKEND=wined3d'
: > "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe"
is "a shipped conf's BACKEND=wined3d runs d3dmetal here too" "d3dmetal" "$(got backend)"
lacks "but is not called a fallback" "falling back" "$case_dir/log"
lacks "in the backend line either" "fell back" "$case_dir/log"
has "the log says the conf is for other engines" "the default conf's BACKEND=wined3d is for engines that have it, this one does not (D3DMetal replaces Wine's Direct3D in this engine), so the game runs on d3dmetal" "$case_dir/log"
has "and so does the backend line" "backend=d3dmetal (the default conf's BACKEND=wined3d is for other engines)" "$case_dir/log"
default_conf ''
user_conf 'BACKEND=dxmt'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a game importing d3d12.dll with a conf BACKEND=dxmt runs d3dmetal" "d3dmetal" "$(got backend)"
has "and says why" "dxmt has no Direct3D 12 and the game imports d3d12.dll, running it on d3dmetal instead" "$case_dir/log"
has "with the reason in the backend line" ", moved to d3dmetal because the game imports d3d12.dll)" "$case_dir/log"
is "every D3D DLL is builtin for it" "d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "so does BRIDGEPLAY_BACKEND=dxmt" "d3dmetal" "$(got backend)"
launch waitforexitandrun "$case_dir/game/game.exe" CX_GRAPHICS_BACKEND=dxmt
is "and the Graphics menu's dxmt" "d3dmetal" "$(got backend)"
user_conf ''
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxvk
is "dxvk keeps a game importing d3d12.dll" "dxvk" "$(got backend)"
launch run "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "a helper is not moved, it has no game to inspect" "dxmt" "$(got backend)"
printf 'MZ plain d3d11 game\n' > "$case_dir/game/game.exe"
user_conf 'BACKEND=dxmt'
: > "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe"
is "dxmt still works per game" "dxmt" "$(got backend)"
is "as natives with d3d12-stub, Apple's d3d10 builtin" "d3d10core,d3d11,d3d12,dxgi=n,b;d3d10=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
is "the stub is d3d12 in system32" "backend d3d12-stub/x86_64-windows/d3d12.dll" "$(sys system32 d3d12)"
is "but not in syswow64" "missing" "$(sys syswow64 d3d12)"
has "and the log says why" "d3d12 is d3d12-stub: dxmt has no Direct3D 12, so a game that tries it first falls back to Direct3D 11" "$case_dir/log"
lacks "without moving the game" "running it on d3dmetal instead" "$case_dir/log"
is "dxmt dxgi is in system32" "backend dxmt/x86_64-windows/dxgi.dll" "$(sys system32 dxgi)"
is "and CX_GRAPHICS_BACKEND is left alone" "<unset>" "$(got CX_GRAPHICS_BACKEND)"
user_conf 'BACKEND=dxvk'
launch waitforexitandrun "$case_dir/game/game.exe"
is "dxvk still works per game" "d3d10core,d3d11=n,b;d3d10,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
is "the stale dxmt dxgi goes back to Wine's set-aside copy, never Apple's" "stock x86_64-windows dxgi" "$(sys system32 dxgi)"
is "and the stale stub to Wine's d3d12" "stock x86_64-windows d3d12" "$(sys system32 d3d12)"
user_conf ''
launch waitforexitandrun "$case_dir/game/game.exe"
is "back on d3dmetal, dxvk's d3d11 goes back to Wine's copy" "stock x86_64-windows d3d11" "$(sys system32 d3d11)"
is "and nothing of Apple's is copied into the prefix" "0" "$(grep -rl '^apple ' "$case_dir/data/pfx" | wc -l | tr -d ' ')"
user_conf 'NVAPI=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a conf NVAPI=1 turns Apple's nvapi64 and nvngx (DLSS) on" "d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=b;$trio" "$(got WINEDLLOVERRIDES)"
is "and D3DMetal reports an NVIDIA adapter" "0x10de 0x2684 NVIDIA GeForce RTX 4090" \
	"$(got D3DM_VENDOR_ID) $(got D3DM_DEVICE_ID) $(got D3DM_DEVICE_DESCRIPTION)"
user_conf 'NVAPI=1' 'D3DM_DEVICE_ID=0x2704'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a conf's D3DM_DEVICE_ID wins over the default" "0x10de 0x2704" "$(got D3DM_VENDOR_ID) $(got D3DM_DEVICE_ID)"
is "NVAPI=1 lets Streamline load Apple's NGX bridge" "1" "$(got NOTPROTON_NGX_SIGNER)"
is "and wined3d reports a current NVIDIA driver" "32.0.15.9541" "$(got NOTPROTON_DRIVER_VERSION)"
is "and leaves hardware scheduling alone" "<unset>" "$(got CX_ACTIVE_GRAPHICS_BACKEND)"
user_conf 'NVAPI=1' 'DLSS_FG=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "DLSS_FG=1 reports hardware scheduling for DLSS frame generation" "d3dmetal" "$(got CX_ACTIVE_GRAPHICS_BACKEND)"
user_conf 'VSYNC=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "VSYNC=1 asks the overlay shim to keep the layer on display sync" "1" "$(got NOTPROTON_VSYNC)"
user_conf 'BRIDGEPLAY_GAME_MODE=0'
launch waitforexitandrun "$case_dir/game/game.exe"
is "BRIDGEPLAY_GAME_MODE=0 opts the launcher out of macOS Game Mode" "0" "$(got NOTPROTON_GAME_MODE)"
user_conf 'HIDE_WINE_EXPORTS=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "HIDE_WINE_EXPORTS=1 hides ntdll's wine_* exports from GetProcAddress" "1" "$(got NOTPROTON_HIDE_WINE_EXPORTS)"
user_conf 'NVAPI=1' 'BACKEND=dxmt'
launch waitforexitandrun "$case_dir/game/game.exe"
is "but not for dxmt" "d3d10core,d3d11,d3d12,dxgi=n,b;d3d10=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
is "nor its adapter" "<unset>" "$(got D3DM_VENDOR_ID)"
has "and says so" "NVAPI=1 not applied, dxmt is not d3dmetal" "$case_dir/log"
user_conf 'NVAPI=yes'
launch waitforexitandrun "$case_dir/game/game.exe"
has "NVAPI must be 0 or 1" "rejected NVAPI: not 0 or 1" "$case_dir/log"
new_case
engine d3dmetal-linked nvapi-shim/x86_64-windows/nvapi64.dll
user_conf 'NVAPI=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "with the nvapi shim, nvapi64 is native in front of Apple's" "d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64=n,b;nvngx=b;$trio" "$(got WINEDLLOVERRIDES)"
is "and the shim is staged into system32" "backend nvapi-shim/x86_64-windows/nvapi64.dll" "$(sys system32 nvapi64)"
is "beside Apple's nvapi as the nvapi.dll placeholder it loads" "apple nvapi64" "$(sys system32 nvapi)"
user_conf 'NVAPI=0'
launch waitforexitandrun "$case_dir/game/game.exe"
is "NVAPI=0 disables it again" "d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
# Report an NVIDIA GPU in Steam Properties: BRIDGEPLAY_NVAPI in the launch options wins per game.
nv_off="d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=d;$trio"
nv_on="d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64=n,b;nvngx=b;$trio"
user_conf 'NVAPI=1'
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_NVAPI=0
is "the launch option BRIDGEPLAY_NVAPI=0 wins over a conf NVAPI=1" "$nv_off" "$(got WINEDLLOVERRIDES)"
is "and D3DMetal keeps Apple's adapter" "<unset> <unset>" "$(got D3DM_VENDOR_ID) $(got NOTPROTON_NGX_SIGNER)"
has "and the log names the launch options" "NVAPI=0 from the launch options" "$case_dir/log"
user_conf 'NVAPI=0'
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_NVAPI=1
is "BRIDGEPLAY_NVAPI=1 wins over a conf NVAPI=0" "$nv_on" "$(got WINEDLLOVERRIDES)"
is "and reports the NVIDIA adapter" "0x10de 0x2684" "$(got D3DM_VENDOR_ID) $(got D3DM_DEVICE_ID)"
user_conf 'NVAPI=1'
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_NVAPI=0 BRIDGEPLAY_NVAPI=1
is "NOTPROTON_NVAPI wins when both spellings are set" "$nv_off" "$(got WINEDLLOVERRIDES)"
: > "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_NVAPI=yes
is "a launch option that is not 0 or 1 leaves the conf's NVAPI" "$nv_on" "$(got WINEDLLOVERRIDES)"
has "and says so" "BRIDGEPLAY_NVAPI in the launch options ignored: not 0 or 1" "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_NVAPI=
is "an empty launch option leaves the conf's NVAPI" "$nv_on" "$(got WINEDLLOVERRIDES)"
user_conf 'BRIDGEPLAY_NVAPI=0'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a conf takes the BRIDGEPLAY_NVAPI name" "$nv_off" "$(got WINEDLLOVERRIDES)"
# The shipped Diablo IV conf over the shipped NVAPI=1 for every game.
d4_conf="$(dirname "$SRC")/../../gamefixes/2344520.conf"
if [ -f "$d4_conf" ]; then
	user_conf ''
	cp "$(dirname "$SRC")/../../gamefixes/default.conf" "$case_dir/support/gamefixes-default/default.conf"
	cp "$d4_conf" "$case_dir/support/gamefixes-default/4242.conf"
	launch waitforexitandrun "$case_dir/game/game.exe"
	is "gamefixes/2344520.conf turns nvapi off over the shipped default" "d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
	is "gamefixes/2344520.conf keeps Apple's adapter" "<unset>" "$(got D3DM_VENDOR_ID)"
	rm -f "$case_dir/support/gamefixes-default/default.conf" "$case_dir/support/gamefixes-default/4242.conf"
fi
new_case
engine d3dmetal-linked empty
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "a missing dxmt falls back to d3dmetal, not wined3d" "d3dmetal" "$(got backend)"
new_case
full_engine
engine d3dmetal-linked
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "an engine without d3d12-stub keeps Apple's d3d12 under dxmt" "d3d10core,d3d11,dxgi=n,b;d3d10,d3d12=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
has "and says so" "no d3d12-stub in this engine, Apple's d3d12 stays builtin under dxmt" "$case_dir/log"
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "but still runs a game importing d3d12.dll on d3dmetal" "d3dmetal" "$(got backend)"
new_case
full_engine
engine d3dmetal-linked "$stub"
chmod 000 "$case_dir/engine/lib/notproton-backends/$stub"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
chmod 644 "$case_dir/engine/lib/notproton-backends/$stub"
is "a stub that cannot be staged falls back to d3dmetal, not Apple's d3d12 under dxmt" "d3dmetal" "$(got backend)"
has "with the reason" "could not stage d3d12-stub/x86_64-windows/d3d12.dll into the prefix" "$case_dir/log"
is "and every D3D DLL builtin" "d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
new_case
full_engine
engine d3dmetal-linked "$stub"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "before D3DMetal is unlinked the stub is staged" "backend d3d12-stub/x86_64-windows/d3d12.dll" "$(sys system32 d3d12)"
engine d3dmetal-unlinked
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "after it is unlinked dxmt is as on any engine without D3DMetal" "d3d10core,d3d11,dxgi=n,b;$trio" "$(got WINEDLLOVERRIDES)"
is "and the stale stub goes back to Wine's d3d12" "stock x86_64-windows d3d12" "$(sys system32 d3d12)"
new_case
full_engine
engine d3dmetal-linked "$stub" dxmt/x86_64-windows/d3d12.dll
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "a dxmt that ships its own d3d12 keeps a game importing d3d12.dll" "dxmt" "$(got backend)"
is "with its d3d12 native" "d3d10core,d3d11,d3d12,dxgi=n,b;d3d10=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
is "and in system32, not the stub" "backend dxmt/x86_64-windows/d3d12.dll" "$(sys system32 d3d12)"
lacks "and no stub is named" "d3d12-stub" "$case_dir/log"
new_case
full_engine
engine "$stub"
pe_fixture "$case_dir/game/game.exe" 64 import
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
is "without D3DMetal a forced dxmt keeps a game importing d3d12.dll" "dxmt" "$(got backend)"
is "and leaves d3d12 alone, stub or not" "d3d10core,d3d11,dxgi=n,b;$trio" "$(got WINEDLLOVERRIDES)"
is "nothing is staged as d3d12" "missing" "$(sys system32 d3d12)"
new_case
full_engine
engine d3dmetal-linked
chmod 500 "$case_dir/data/pfx/drive_c/windows/system32"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxmt
chmod 700 "$case_dir/data/pfx/drive_c/windows/system32"
is "a backend that cannot be staged falls back to d3dmetal" "d3dmetal" "$(got backend)"
has "with the reason" "dxmt could not be staged, falling back to d3dmetal" "$case_dir/log"
fi

if part "legacy layout"; then
new_case
user_conf 'BACKEND=dxvk' 'DLLOVERRIDES=dinput8=n,b'
cp "$case_dir/engine/lib/wine/x86_64-windows/dxgi.dll" "$case_dir/data/pfx/drive_c/windows/system32/dxgi.dll"
launch waitforexitandrun "$case_dir/game/game.exe"
is "the backend is the baked-in one" "dxmt-builtin" "$(got backend)"
is "only the conf and the trio reach the overrides" "dinput8=n,b;$trio" "$(got WINEDLLOVERRIDES)"
is "nothing is copied" "stock x86_64-windows dxgi" "$(sys system32 dxgi)"
has "the ignored request is logged" "requested backend dxvk ignored" "$case_dir/log"
is "the state file records it" "dxmt-builtin" "$(sed -n 1p "$case_dir/data/notproton-backend")"
fi

if part "activation and switching"; then
new_case
full_engine
launch waitforexitandrun "$case_dir/game/game.exe"
is "dxmt sets what it ships native" "d3d10core,d3d11,dxgi=n,b;$trio" "$(got WINEDLLOVERRIDES)"
is "dxmt dxgi is in system32" "backend dxmt/x86_64-windows/dxgi.dll" "$(sys system32 dxgi)"
is "winemetal stays with Wine" "missing" "$(sys system32 winemetal)"
is "dxmt has no i386, syswow64 is untouched" "missing" "$(sys syswow64 dxgi)"
is "the state file records dxmt" "dxmt" "$(sed -n 1p "$case_dir/data/notproton-backend")"
: > "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe"
lacks "a second launch copies nothing" "staged" "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=dxvk
is "dxvk sets only d3d11 and d3d10core native, dxgi stays Wine's" \
	"d3d10core,d3d11=n,b;dxgi=b;$trio" "$(got WINEDLLOVERRIDES)"
is "the stale dxmt dxgi goes back to Wine's" "stock x86_64-windows dxgi" "$(sys system32 dxgi)"
is "dxvk d3d11 replaces dxmt's" "backend dxvk/x86_64-windows/d3d11.dll" "$(sys system32 d3d11)"
is "dxvk i386 lands in syswow64" "backend dxvk/i386-windows/d3d11.dll" "$(sys syswow64 d3d11)"
has "the switch is logged" "backend switched from dxmt to dxvk" "$case_dir/log"
launch waitforexitandrun "$case_dir/game/game.exe"
is "back on dxmt, the stale i386 dxvk d3d11 goes back to Wine's" "stock i386-windows d3d11" "$(sys syswow64 d3d11)"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=wined3d
is "wined3d keeps every backend DLL builtin" "d3d10core,d3d11,dxgi=b;$trio" "$(got WINEDLLOVERRIDES)"
is "and puts Wine's dxgi back" "stock x86_64-windows dxgi" "$(sys system32 dxgi)"
is "and Wine's d3d11" "stock x86_64-windows d3d11" "$(sys system32 d3d11)"
printf 'user reshade\n' > "$case_dir/data/pfx/drive_c/windows/system32/dxgi.dll"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_BACKEND=wined3d
is "a DLL the user put there is left alone" "user reshade" "$(sys system32 dxgi)"
new_case
full_engine
chmod 500 "$case_dir/data/pfx/drive_c/windows/system32"
launch waitforexitandrun "$case_dir/game/game.exe"
chmod 700 "$case_dir/data/pfx/drive_c/windows/system32"
is "a backend that cannot be staged falls back to wined3d" "wined3d" "$(got backend)"
has "with the reason" "dxmt could not be staged, falling back to wined3d" "$case_dir/log"
fi

if part "msync"; then
new_case
full_engine
launch waitforexitandrun "$case_dir/game/game.exe"
is "the free engine keeps msync off" "0 default" "$(got WINEMSYNC) $(got msync_from)"
new_case
full_engine
engine msync
launch waitforexitandrun "$case_dir/game/game.exe"
is "an engine with msync turns it on" "1 engine" "$(got WINEMSYNC) $(got msync_from)"
printf 0 > "$case_dir/data/notproton-msync"
launch waitforexitandrun "$case_dir/game/game.exe"
is "over an older carried-over 0" "1 engine" "$(got WINEMSYNC) $(got msync_from)"
user_conf 'MSYNC=0'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a conf MSYNC=0 turns it off" "0 gamefix" "$(got WINEMSYNC) $(got msync_from)"
launch waitforexitandrun "$case_dir/game/game.exe" WINEMSYNC=1
is "launch options beat the conf" "1 environment" "$(got WINEMSYNC) $(got msync_from)"
new_case
full_engine
user_conf 'MSYNC=1'
printf 1 > "$case_dir/data/notproton-msync"
launch waitforexitandrun "$case_dir/game/game.exe"
is "without the marker a conf MSYNC=1 keeps the carried-over value" "1 carried-over" "$(got WINEMSYNC) $(got msync_from)"
has "and says why" "MSYNC=1 not applied, the engine has no .notproton-msync" "$case_dir/log"
fi

if part "ARGS"; then
new_case
full_engine
default_conf 'ARGS=-dx12'
user_conf 'ARGS=-dx11  -windowed +exec=autoexec.cfg'
launch waitforexitandrun "$case_dir/game/game.exe"
is "the user conf ARGS wins" "-dx11  -windowed +exec=autoexec.cfg" "$(got gamefix_args)"
launch run "$case_dir/game/iscriptevaluator.exe"
is "helpers get no ARGS" "" "$(got gamefix_args)"
has "and the log says so" "ARGS not applied, run is not the game launch" "$case_dir/log"
for bad_args in '-dx11 ;reboot' '-a *' '-a $HOME' '-a|b' '-a&' '-a>b' '-a\b' '-a?'; do
	new_case
	full_engine
	user_conf "ARGS=$bad_args"
	launch waitforexitandrun "$case_dir/game/game.exe"
	is "ARGS=$bad_args is rejected" "" "$(got gamefix_args)"
	has "and logged" "rejected ARGS: an argument with characters outside" "$case_dir/log"
done
out=$(gamefix_args='-dx11  -windowed +exec=autoexec.cfg' log=/dev/null append_args="$append_args" \
	sh -ec 'eval "$append_args"; printf "[%s]" "$@"' sh /g/game.exe -novid 'two words')
is "ARGS come after the launch options' own arguments, split on spaces" \
	"[/g/game.exe][-novid][two words][-dx11][-windowed][+exec=autoexec.cfg]" "$out"
out=$(gamefix_args='' log=/dev/null append_args="$append_args" \
	sh -ec 'eval "$append_args"; printf "[%s]" "$@"' sh /g/game.exe -novid)
is "no ARGS leaves the command line alone" "[/g/game.exe][-novid]" "$out"
fi

if part "EXE: skip a launcher that fails"; then
skip_functions=""
for name in gamefix_log valid_dll_overrides gamefix_reason gamefix_read gamefix_apply_env load_gamefixes \
	kernel_anticheat_name find_kernel_anticheat launcher_needed find_in_game follow_file_links launcher_skip; do
	body=$(sed -n "/^$name() {\$/,/^}\$/p" "$SRC")
	[ -n "$body" ] || { echo "FAIL: $name not found in $SRC"; exit 1; }
	skip_functions="$skip_functions
$body"
done
skip_hook=$(sed -n '/^launcher_skip "\$1" || true$/,/^fi$/p' "$SRC")
[ -n "$skip_hook" ] || { echo "FAIL: the launcher_skip call not found"; exit 1; }
is "the game starts in the skipped-to exe's folder" "1" \
	"$(grep -c '^game_cwd=\${skip_cwd:-\$(pwd)}$' "$SRC")"

# Runs the conf read and the EXE hook on VERB TARGET [ENV...]; prints the command line as
# [arg] words, then cwd= and EXE=.
skip_launch() {
	verb=$1
	target=$2
	shift 2
	env -i PATH="$PATH" HOME="$HOME" "$@" \
		skip_functions="$skip_functions" skip_hook="$skip_hook" public_names="$public_names" \
		app_id=4242 verb="$verb" log="$case_dir/log" np_support="$case_dir/support" \
		STEAM_COMPAT_INSTALL_PATH="$case_dir/game" \
		sh -ec '
			eval "$public_names"
			eval "$skip_functions"
			gamefix_keys="" gamefix_args="" gamefix_exe="" gamefix_exe_from=""
			load_gamefixes || true
			eval "$skip_hook"
			printf "[%s]" "$@"; echo
			echo "cwd=$skip_cwd"
			echo "EXE=${EXE-<unset>}"
		' launch "$target" -steamarg > "$case_dir/out" 2>&1 || bad "the EXE sequence ran to the end" "exit 0" "exit $? $(tail -1 "$case_dir/out")"
}
cmdline() { sed -n 1p "$case_dir/out"; }
skip_case() {
	new_case
	mkdir -p "$case_dir/game/Launcher"
	printf 'MZ launcher\n' > "$case_dir/game/Launcher/dowser.exe"
	printf 'MZ game\n' > "$case_dir/game/Cities2.exe"
}

cs2_conf="$(dirname "$SRC")/../../gamefixes/949230.conf"
if [ -f "$cs2_conf" ]; then
	skip_case
	cp "$cs2_conf" "$case_dir/support/gamefixes-default/4242.conf"
	skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
	is "gamefixes/949230.conf starts Cities2.exe instead of the Paradox launcher, arguments kept" \
		"[$case_dir/game/Cities2.exe][-steamarg]" "$(cmdline)"
	is "in the game's folder" "$case_dir/game" "$(got cwd)"
	has "and the run log says what was skipped" \
		"=== launcher skipped: starting Cities2.exe instead of dowser.exe (EXE from the default conf) ===" "$case_dir/log"
	is "EXE is not exported to the game" "<unset>" "$(got EXE)"
fi

skip_case
default_conf 'EXE_FROM=dowser.exe' 'EXE=Cities2.exe'
printf 'MZ editor\n' > "$case_dir/game/Editor.exe"
skip_launch waitforexitandrun "$case_dir/game/Editor.exe"
is "another launch option of the game is left alone" "[$case_dir/game/Editor.exe][-steamarg]" "$(cmdline)"
has "and logged" "EXE=Cities2.exe not applied: Steam starts Editor.exe, not dowser.exe" "$case_dir/log"
is "and keeps Steam's folder" "" "$(got cwd)"

skip_case
default_conf 'EXE_FROM=DOWSER.EXE' 'EXE=Cities2.exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
is "EXE_FROM matches in any case" "[$case_dir/game/Cities2.exe][-steamarg]" "$(cmdline)"

skip_case
rm "$case_dir/game/Cities2.exe"
default_conf 'EXE=Cities2.exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
is "a missing exe starts the launcher" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
has "and says so" "EXE=Cities2.exe not applied: no such file in $case_dir/game, starting dowser.exe" "$case_dir/log"

skip_case
mkdir -p "$case_dir/game/Bin/X64"
printf 'MZ game\n' > "$case_dir/game/Bin/X64/My Game (DX11).EXE"
default_conf 'EXE=bin/x64/my game (dx11).exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
# A case-insensitive volume finds the conf's spelling as it is; a case-sensitive one walks the folders.
lc() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
is "the path matches in any case, spaces and parentheses included" \
	"$(lc "[$case_dir/game/Bin/X64/My Game (DX11).EXE][-steamarg]")" "$(lc "$(cmdline)")"
is "and the game starts in that exe's folder" "$(lc "$case_dir/game/Bin/X64")" "$(lc "$(got cwd)")"

skip_case
default_conf 'EXE=Cities2.exe'
user_conf 'EXE=0'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
is "a user conf EXE=0 keeps the launcher" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
has "and logs it" "EXE=0 from the user conf, the launcher is not skipped" "$case_dir/log"

skip_case
default_conf 'EXE=Cities2.exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe" BRIDGEPLAY_EXE=0
is "BRIDGEPLAY_EXE=0 in the launch options keeps the launcher" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
has "and logs it" "EXE=0 from the launch options, the launcher is not skipped" "$case_dir/log"

skip_case
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe" BRIDGEPLAY_EXE=Cities2.exe BRIDGEPLAY_EXE_FROM=dowser.exe
is "BRIDGEPLAY_EXE in the launch options skips without a conf" "[$case_dir/game/Cities2.exe][-steamarg]" "$(cmdline)"
has "and names where it came from" "(EXE from the launch options)" "$case_dir/log"

skip_case
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe" BRIDGEPLAY_EXE=../outside.exe
is "an invalid BRIDGEPLAY_EXE is ignored" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
has "and logged" "BRIDGEPLAY_EXE in the launch options ignored: not a path inside the game folder" "$case_dir/log"

skip_case
default_conf 'EXE=Cities2.exe'
skip_launch run "$case_dir/game/Launcher/dowser.exe"
is "helpers are left alone" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
has "and the log says so" "EXE not applied, run is not the game launch" "$case_dir/log"

skip_case
default_conf 'EXE=Cities2.exe'
skip_launch waitforexitandrun "$case_dir/game/Cities2.exe"
is "a launch of the exe itself is unchanged" "[$case_dir/game/Cities2.exe][-steamarg]" "$(cmdline)"
is "and keeps Steam's folder" "" "$(got cwd)"
has "and logged" "EXE=Cities2.exe: Steam already starts it" "$case_dir/log"

skip_case
outside=$(mktemp -d "$work/outside.XXXXXX")
printf 'MZ elsewhere\n' > "$outside/evil.exe"
ln -s "$outside" "$case_dir/game/link"
default_conf 'EXE=link/evil.exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
is "a symlink out of the game folder is not followed" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
has "and logged" "EXE=link/evil.exe not applied: it leads outside $case_dir/game" "$case_dir/log"

skip_case
outside=$(mktemp -d "$work/outside.XXXXXX")
printf 'MZ elsewhere\n' > "$outside/evil.exe"
ln -s "$outside/evil.exe" "$case_dir/game/far.exe"
ln -s far.exe "$case_dir/game/near.exe"
default_conf 'EXE=near.exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
is "an exe that links out of the game folder is not followed" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
has "and logged" "EXE=near.exe not applied: it leads outside $case_dir/game" "$case_dir/log"

skip_case
ln -s Cities2.exe "$case_dir/game/alias.exe"
default_conf 'EXE=alias.exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
is "an exe that links inside the game folder is started" "[$case_dir/game/alias.exe][-steamarg]" "$(cmdline)"

skip_case
ln -s loop2.exe "$case_dir/game/loop1.exe"
ln -s loop1.exe "$case_dir/game/loop2.exe"
default_conf 'EXE=loop1.exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
is "a symlink loop is not followed" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"

for bad_exe in '/abs/game.exe' '../game.exe' 'a/../game.exe' './game.exe' 'a//game.exe' 'a\b.exe' \
	'game.bat' 'game.exe/' 'g*.exe' 'g;x.exe' 'g$x.exe'; do
	skip_case
	user_conf "EXE=$bad_exe"
	skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
	is "EXE=$bad_exe is rejected" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
	has "and logged" "rejected EXE:" "$case_dir/log"
done
for bad_from in 'Launcher/dowser.exe' 'dowser' '.exe' 'd*.exe'; do
	skip_case
	user_conf "EXE_FROM=$bad_from"
	skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
	has "EXE_FROM=$bad_from is rejected" "rejected EXE_FROM:" "$case_dir/log"
done

# Anti-cheat and DRM launchers are never skipped, by name or by what the game folder holds.
for kept in start_protected_game.exe EasyAntiCheat_launcher.exe Game_BE.exe Link2EA.exe upc.exe PlayGTAV.exe; do
	skip_case
	printf 'MZ launcher\n' > "$case_dir/game/$kept"
	default_conf 'EXE=Cities2.exe'
	skip_launch waitforexitandrun "$case_dir/game/$kept"
	is "$kept is never skipped" "[$case_dir/game/$kept][-steamarg]" "$(cmdline)"
	has "and the run log says why" "=== launcher kept: $kept starts" "$case_dir/log"
done
for folder in EasyAntiCheat BattlEye; do
	skip_case
	mkdir -p "$case_dir/game/$folder"
	default_conf 'EXE=Cities2.exe'
	skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
	is "a game with a $folder folder keeps its launcher" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
	has "and logged" "the game needs it for" "$case_dir/log"
done
skip_case
mkdir -p "$case_dir/game/bin"
: > "$case_dir/game/bin/randgrid.sys"
default_conf 'EXE=Cities2.exe'
skip_launch waitforexitandrun "$case_dir/game/Launcher/dowser.exe"
is "a kernel anti-cheat in the game folder keeps the launcher" "[$case_dir/game/Launcher/dowser.exe][-steamarg]" "$(cmdline)"
has "and names it" "the game needs it for Ricochet (randgrid.sys)" "$case_dir/log"

new_case
# system_profiler -json SPDisplaysDataType: a scaled 4K ultrawide as the main display, the
# built-in panel second; "nomain" has no main display.
fakebin="$work/fakebin"
mkdir -p "$fakebin"
cat > "$fakebin/system_profiler" <<'PROFILER'
#!/bin/sh
[ "$1 $2" = "-json SPDisplaysDataType" ] || exit 1
[ "$FAKE_DISPLAYS" = none ] && { printf '{ "SPDisplaysDataType" : [ ] }\n'; exit 0; }
main='"spdisplays_main" : "spdisplays_yes",'
[ "$FAKE_DISPLAYS" = nomain ] && main=''
cat <<JSON
{
  "SPDisplaysDataType" : [
    {
      "_name" : "Apple M4 Max",
      "spdisplays_ndrvs" : [
        {
          "_name" : "Color LCD",
          "_spdisplays_pixels" : "3024 x 1964",
          "_spdisplays_resolution" : "1512 x 982 @ 120.00Hz",
          "spdisplays_display_type" : "spdisplays_built-in-liquid-retina-xdr"
        },
        {
          "_name" : "Ultrawide",
          "_spdisplays_pixels" : "7680 x 3240",
          "_spdisplays_resolution" : "3840 x 1620 @ 120.00Hz",
          $main
          "spdisplays_online" : "spdisplays_yes"
        }
      ]
    }
  ]
}
JSON
PROFILER
chmod +x "$fakebin/system_profiler"
display_functions=$(sed -n '/^main_display_size() {$/,/^}$/p;/^fill_display_args() {$/,/^}$/p' "$SRC")
fill() {
	: > "$work/fill.log"
	env -i PATH="$fakebin:$PATH" log="$work/fill.log" display_functions="$display_functions" "$@" \
		sh -ec 'eval "$display_functions"; fill_display_args; printf "%s" "$gamefix_args"'
}
is "@DISPLAY_WIDTH@ and @DISPLAY_HEIGHT@ are the main display's size in points" \
	"-xres 3840 -yres 1620 -win" "$(fill gamefix_args='-xres @DISPLAY_WIDTH@ -yres @DISPLAY_HEIGHT@ -win')"
has "and logged" "main display is 3840x1620, ARGS are -xres 3840 -yres 1620 -win" "$work/fill.log"
is "and in pixels in Retina mode" "-w=7680 -h=3240" \
	"$(fill NOTPROTON_RETINA=1 gamefix_args='-w=@DISPLAY_WIDTH@ -h=@DISPLAY_HEIGHT@')"
is "ARGS without them are left alone" "-dx11 me@host" "$(fill FAKE_DISPLAYS=none gamefix_args='-dx11 me@host')"
for displays in none nomain; do
	is "with no main display ($displays) ARGS are dropped" "" \
		"$(fill FAKE_DISPLAYS=$displays gamefix_args='-xres @DISPLAY_WIDTH@ -yres @DISPLAY_HEIGHT@')"
	has "and logged" "ARGS dropped, the main display's size is unknown" "$work/fill.log"
done
user_conf 'ARGS=-xres @DISPLAY_WIDTH@ -yres @DISPLAY_HEIGHT@'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a conf accepts the placeholders" "-xres @DISPLAY_WIDTH@ -yres @DISPLAY_HEIGHT@" "$(got gamefix_args)"
fill_call=$(grep -n '^fill_display_args$' "$SRC" | cut -d: -f1)
append_line=$(grep -n '^if \[ -n "\$gamefix_args" \]; then$' "$SRC" | cut -d: -f1)
is "the run script fills them in just before it appends ARGS" "$((append_line - 1))" "${fill_call:-none}"
fi

if part "RETINA"; then
new_case
full_engine
user_conf 'RETINA=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "RETINA maps to NOTPROTON_RETINA" "1" "$(got NOTPROTON_RETINA)"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_RETINA=0
is "the High Resolution launch option wins" "0" "$(got NOTPROTON_RETINA)"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_RETINA=0
is "the pre-3.0 spelling still wins over the conf" "0" "$(got NOTPROTON_RETINA)"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_RETINA=0 BRIDGEPLAY_RETINA=1
is "NOTPROTON_ wins when both spellings are set" "0" "$(got NOTPROTON_RETINA)"
new_case
full_engine
user_conf 'BRIDGEPLAY_RETINA=1' 'BRIDGEPLAY_FRAMEGEN=2' 'BRIDGEPLAY_BACKEND=dxvk' 'BRIDGEPLAY_HIDE_WINE_EXPORTS=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a conf key takes the BRIDGEPLAY_ name" "1" "$(got NOTPROTON_RETINA)"
is "and so does FRAMEGEN" "2" "$(got NOTPROTON_FRAMEGEN)"
is "and so does HIDE_WINE_EXPORTS" "1" "$(got NOTPROTON_HIDE_WINE_EXPORTS)"
has "BACKEND does not, it names no variable" "rejected BRIDGEPLAY_BACKEND: not on the allow-list" "$case_dir/log"
fi

if part "FRAMEGEN"; then
new_case
full_engine
user_conf 'FRAMEGEN=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "FRAMEGEN maps to NOTPROTON_FRAMEGEN" "1" "$(got NOTPROTON_FRAMEGEN)"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_FRAMEGEN=0
is "the frame generation launch option wins" "0" "$(got NOTPROTON_FRAMEGEN)"
for mode in 0 2 3 adaptive; do
	new_case
	full_engine
	user_conf "FRAMEGEN=$mode"
	launch waitforexitandrun "$case_dir/game/game.exe"
	is "FRAMEGEN=$mode is accepted" "$mode" "$(got NOTPROTON_FRAMEGEN)"
done
new_case
full_engine
default_conf 'FRAMEGEN_QUALITY=performance' 'FRAMEGEN_UI=1' 'FRAMEGEN_FALLBACK=1' 'FRAMEGEN_ENGINE=own'
user_conf 'FRAMEGEN=2' 'FRAMEGEN_QUALITY=quality' 'FRAMEGEN_UI=0' 'FRAMEGEN_FALLBACK=0' 'FRAMEGEN_ENGINE=metalfx'
launch waitforexitandrun "$case_dir/game/game.exe"
is "FRAMEGEN_QUALITY maps to NOTPROTON_FRAMEGEN_QUALITY, user over default" "quality" "$(got NOTPROTON_FRAMEGEN_QUALITY)"
is "FRAMEGEN_UI maps to NOTPROTON_FRAMEGEN_UI" "0" "$(got NOTPROTON_FRAMEGEN_UI)"
is "FRAMEGEN_FALLBACK maps to NOTPROTON_FRAMEGEN_FALLBACK" "0" "$(got NOTPROTON_FRAMEGEN_FALLBACK)"
is "FRAMEGEN_ENGINE maps to NOTPROTON_FRAMEGEN_ENGINE" "metalfx" "$(got NOTPROTON_FRAMEGEN_ENGINE)"
launch waitforexitandrun "$case_dir/game/game.exe" NOTPROTON_FRAMEGEN_QUALITY=balanced NOTPROTON_FRAMEGEN_UI=1 \
	NOTPROTON_FRAMEGEN_FALLBACK=1 NOTPROTON_FRAMEGEN_ENGINE=own
is "the quality launch option wins" "balanced" "$(got NOTPROTON_FRAMEGEN_QUALITY)"
is "the Protect UI launch option wins" "1" "$(got NOTPROTON_FRAMEGEN_UI)"
is "the fallback launch option wins" "1" "$(got NOTPROTON_FRAMEGEN_FALLBACK)"
is "the engine launch option wins" "own" "$(got NOTPROTON_FRAMEGEN_ENGINE)"
new_case
full_engine
launch waitforexitandrun "$case_dir/game/game.exe"
is "no conf leaves the quality to the shim" "<unset>" "$(got NOTPROTON_FRAMEGEN_QUALITY)"
is "no conf leaves the performance overlay off" "<unset>" "$(got NOTPROTON_PERF_OVERLAY)"
fi

if part "SCALING_FILTER"; then
for value in 0 linear nearest integer; do
	new_case
	full_engine
	user_conf "SCALING_FILTER=$value"
	launch waitforexitandrun "$case_dir/game/game.exe"
	is "SCALING_FILTER=$value maps to NOTPROTON_SCALING_FILTER" "$value" "$(got NOTPROTON_SCALING_FILTER)"
done
for bad in fsr nis Nearest pixel 1; do
	new_case
	full_engine
	user_conf "SCALING_FILTER=$bad"
	launch waitforexitandrun "$case_dir/game/game.exe"
	has "SCALING_FILTER=$bad is refused" "rejected SCALING_FILTER: not 0, linear, nearest or integer" "$case_dir/log"
	is "a refused SCALING_FILTER=$bad leaves it unset" "<unset>" "$(got NOTPROTON_SCALING_FILTER)"
done
new_case
full_engine
printf 'SCALING_FILTER=nearest\n' > "$case_dir/support/gamefixes/default.conf"
user_conf 'BRIDGEPLAY_SCALING_FILTER=integer'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a per-game filter wins over Game Defaults, BRIDGEPLAY_ name and all" "integer" "$(got NOTPROTON_SCALING_FILTER)"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_SCALING_FILTER=0
is "a launch option sets the filter back over the confs" "0" "$(got NOTPROTON_SCALING_FILTER)"
new_case
full_engine
launch waitforexitandrun "$case_dir/game/game.exe"
is "no conf leaves the filter alone" "<unset>" "$(got NOTPROTON_SCALING_FILTER)"
fi

if part "FPS_LIMIT"; then
for value in 0 display half 10 30 60 144 360; do
	new_case
	full_engine
	user_conf "FPS_LIMIT=$value"
	launch waitforexitandrun "$case_dir/game/game.exe"
	is "FPS_LIMIT=$value maps to NOTPROTON_FPS_LIMIT" "$value" "$(got NOTPROTON_FPS_LIMIT)"
done
new_case
full_engine
printf 'FPS_LIMIT=half\n' > "$case_dir/support/gamefixes/default.conf"
user_conf 'BRIDGEPLAY_FPS_LIMIT=40'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a per-game limit wins over Game Defaults, BRIDGEPLAY_ name and all" "40" "$(got NOTPROTON_FPS_LIMIT)"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_FPS_LIMIT=30
is "the limit launch option wins over both confs" "30" "$(got NOTPROTON_FPS_LIMIT)"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_FPS_LIMIT=0
is "a launch option turns the limit off over the confs" "0" "$(got NOTPROTON_FPS_LIMIT)"
new_case
full_engine
launch waitforexitandrun "$case_dir/game/game.exe"
is "no conf leaves no limit" "<unset>" "$(got NOTPROTON_FPS_LIMIT)"
for bad in 5 9 361 400 1000 max 30fps -30; do
	new_case
	full_engine
	user_conf "FPS_LIMIT=$bad"
	launch waitforexitandrun "$case_dir/game/game.exe"
	has "FPS_LIMIT=$bad is refused" "rejected FPS_LIMIT: not 0, display, half or 10 to 360" "$case_dir/log"
	is "a refused FPS_LIMIT=$bad leaves no limit" "<unset>" "$(got NOTPROTON_FPS_LIMIT)"
done
fi
if part "SUSTAINED"; then
new_case
full_engine
user_conf 'SUSTAINED=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "SUSTAINED=1 maps to NOTPROTON_SUSTAINED" "1" "$(got NOTPROTON_SUSTAINED)"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_SUSTAINED=0
is "a launch option turns Cool and steady off over the confs" "0" "$(got NOTPROTON_SUSTAINED)"
new_case
full_engine
printf 'SUSTAINED=1\n' > "$case_dir/support/gamefixes/default.conf"
user_conf 'BRIDGEPLAY_SUSTAINED=0'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a per-game SUSTAINED wins over Game Defaults, BRIDGEPLAY_ name and all" "0" "$(got NOTPROTON_SUSTAINED)"
new_case
full_engine
launch waitforexitandrun "$case_dir/game/game.exe"
is "no conf leaves Cool and steady off" "<unset>" "$(got NOTPROTON_SUSTAINED)"
for bad in 2 on yes; do
	new_case
	full_engine
	user_conf "SUSTAINED=$bad"
	launch waitforexitandrun "$case_dir/game/game.exe"
	has "SUSTAINED=$bad is refused" "rejected SUSTAINED: not 0 or 1" "$case_dir/log"
	is "a refused SUSTAINED=$bad leaves it off" "<unset>" "$(got NOTPROTON_SUSTAINED)"
done
fi
if part "quick-settings promoted over launch options"; then
# The in-game sidebar's pending change wins over launch options for the current run. The
# file is left in place for the next relaunch (the Steam JS poller unlinks it when it runs),
# so a user who never opens Steam Properties still gets the pick on the following launches.
new_case
full_engine
mkdir -p "$case_dir/support/quick-settings"
printf 'BRIDGEPLAY_FPS_LIMIT=90\nBRIDGEPLAY_PERF_OVERLAY=summary\nBRIDGEPLAY_SCALING_FILTER=nearest\n' \
	> "$case_dir/support/quick-settings/4242.conf"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_FPS_LIMIT=30 BRIDGEPLAY_PERF_OVERLAY=fps
is "the sidebar's limit wins over the launch options" "90" "$(got NOTPROTON_FPS_LIMIT)"
is "the sidebar's overlay wins over the launch options" "summary" "$(got NOTPROTON_PERF_OVERLAY)"
is "the sidebar's filter is applied even without a launch option" "nearest" "$(got NOTPROTON_SCALING_FILTER)"
if [ -f "$case_dir/support/quick-settings/4242.conf" ]; then
	ok "the pending file stays for the next relaunch"
else
	bad "the pending file stays for the next relaunch" "still there" "removed"
fi
# The second relaunch reads the same pending file and still wins over launch options.
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_FPS_LIMIT=30
is "the second relaunch still gets 90" "90" "$(got NOTPROTON_FPS_LIMIT)"
# compat_run.sh runs for helpers too (e.g. runinprefix); those must not consume or apply
# the sidebar's pending change, since the game process is not starting.
launch runinprefix "$case_dir/game/game.exe" BRIDGEPLAY_FPS_LIMIT=30
is "a non-launch verb keeps launch options" "30" "$(got NOTPROTON_FPS_LIMIT)"

# A pending change that fails gamefix_reason is rejected with a logged line.
new_case
full_engine
mkdir -p "$case_dir/support/quick-settings"
printf 'BRIDGEPLAY_FPS_LIMIT=9\nBRIDGEPLAY_BACKEND=dxmt\n' > "$case_dir/support/quick-settings/4242.conf"
launch waitforexitandrun "$case_dir/game/game.exe"
is "a refused limit sets nothing" "<unset>" "$(got NOTPROTON_FPS_LIMIT)"
has "a refused limit is logged" "quick-settings FPS_LIMIT=9 rejected" "$case_dir/log"
# A key not on the sidebar's allow-list is silently ignored — the quick-settings consumer
# never touches BACKEND, which belongs to Game Defaults.
if grep -q "applied NOTPROTON_BACKEND=.* from the sidebar" "$case_dir/log"; then
	bad "a non-sidebar key in quick-settings is not promoted" "no promotion" "found one"
else
	ok "a non-sidebar key in quick-settings is not promoted"
fi

# A symlink to a valid regular file is still refused by the consumer: the regular-file check
# runs against the link's own type, so the consumer never follows a planted pointer.
new_case
full_engine
mkdir -p "$case_dir/support/quick-settings"
printf 'BRIDGEPLAY_FPS_LIMIT=75\n' > "$case_dir/elsewhere.conf"
ln -s "$case_dir/elsewhere.conf" "$case_dir/support/quick-settings/4242.conf"
launch waitforexitandrun "$case_dir/game/game.exe"
is "a symlinked pending file does not promote anything" "<unset>" "$(got NOTPROTON_FPS_LIMIT)"
has "a symlinked pending file is logged as not regular" "not a regular file" "$case_dir/log"
fi

if part "FPS_LIMIT_OFF"; then
for value in 0 1; do
	new_case
	full_engine
	user_conf "FPS_LIMIT=45
FPS_LIMIT_OFF=$value"
	launch waitforexitandrun "$case_dir/game/game.exe"
	is "FPS_LIMIT_OFF=$value maps to NOTPROTON_FPS_LIMIT_OFF" "$value" "$(got NOTPROTON_FPS_LIMIT_OFF)"
	is "and FPS_LIMIT=45 is kept beside it" "45" "$(got NOTPROTON_FPS_LIMIT)"
done
new_case
full_engine
printf 'FPS_LIMIT=40\nBRIDGEPLAY_FPS_LIMIT_OFF=1\n' > "$case_dir/support/gamefixes/default.conf"
launch waitforexitandrun "$case_dir/game/game.exe"
is "Game Defaults can switch the limit off, BRIDGEPLAY_ name and all" "1" "$(got NOTPROTON_FPS_LIMIT_OFF)"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_FPS_LIMIT_OFF=0
is "a launch option switches it back on over the confs" "0" "$(got NOTPROTON_FPS_LIMIT_OFF)"
for bad in 2 yes on -1; do
	new_case
	full_engine
	user_conf "FPS_LIMIT_OFF=$bad"
	launch waitforexitandrun "$case_dir/game/game.exe"
	has "FPS_LIMIT_OFF=$bad is refused" "rejected FPS_LIMIT_OFF: not 0 or 1" "$case_dir/log"
	is "a refused FPS_LIMIT_OFF=$bad sets nothing" "<unset>" "$(got NOTPROTON_FPS_LIMIT_OFF)"
done
fi

if part "PERF_OVERLAY"; then
for level in 0 fps summary detailed; do
	new_case
	full_engine
	user_conf "PERF_OVERLAY=$level"
	launch waitforexitandrun "$case_dir/game/game.exe"
	is "PERF_OVERLAY=$level maps to NOTPROTON_PERF_OVERLAY" "$level" "$(got NOTPROTON_PERF_OVERLAY)"
done
new_case
full_engine
printf 'PERF_OVERLAY=summary\n' > "$case_dir/support/gamefixes/default.conf"
user_conf 'BRIDGEPLAY_PERF_OVERLAY=detailed'
launch waitforexitandrun "$case_dir/game/game.exe"
is "the per-game conf wins over Game Defaults, BRIDGEPLAY_ name and all" "detailed" "$(got NOTPROTON_PERF_OVERLAY)"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_PERF_OVERLAY=fps
is "the launch option wins over both confs" "fps" "$(got NOTPROTON_PERF_OVERLAY)"
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_PERF_OVERLAY=0
is "a launch option turns it off over the confs" "0" "$(got NOTPROTON_PERF_OVERLAY)"

# The stub reports NOTPROTON_OVERLAY_SHIM, set beside DYLD_INSERT_LIBRARIES, since SIP strips DYLD_* from /bin/sh.
# Without SIP (GitHub runners) dyld does load the shim into /bin/sh, so it is a real, empty arm64e dylib.
fi
if part "the launcher loads the shim for frame generation and the performance overlay unless they are off"; then
mkdir -p "$work/launcher/Contents/MacOS" "$work/launcher/home/Library/Application Support/bridgeplay"
clang -dynamiclib -arch arm64e -arch arm64 -arch x86_64 -x c /dev/null \
	-o "$work/launcher/home/Library/Application Support/bridgeplay/overlay-shim.dylib"
printf '#!/bin/sh\nprintf "%%s" "${NOTPROTON_OVERLAY_SHIM:-none}"\n' > "$work/launcher/wine"
chmod +x "$work/launcher/wine"
env -i PATH="$PATH" HOME="$work/launcher/home" WINELOADER="$work/launcher/wine" loader_root="$work/launcher" \
	np_support="$work/launcher/home/Library/Application Support/bridgeplay" \
	loader_macos="$work/launcher/Contents/MacOS" body="$launcher_body" sh -ec 'eval "$body"'
chmod +x "$work/launcher/Contents/MacOS/launcher"
for spec in '-:none' '0:none' 'off:none' '1:shim' '2:shim' '3:shim' 'adaptive:shim'; do
	fg=${spec%%:*} want=${spec#*:}
	if [ "$fg" = - ]; then
		env -i PATH="$PATH" "$work/launcher/Contents/MacOS/launcher" game.exe >/dev/null 2>&1 || true
	else
		env -i PATH="$PATH" NOTPROTON_FRAMEGEN="$fg" "$work/launcher/Contents/MacOS/launcher" game.exe >/dev/null 2>&1 || true
	fi
	got_dyld=$(cat "$work/launcher/bridgeplay-wine.log")
	case "$got_dyld" in *overlay-shim.dylib) got_dyld=shim ;; esac
	is "NOTPROTON_FRAMEGEN=${fg#-} without the Steam overlay: $want" "$want" "$got_dyld"
done
for spec in '0:none' 'off:none' 'OFF:none' 'false:none' 'No:none' 'fps:shim' 'summary:shim' 'detailed:shim'; do
	po=${spec%%:*} want=${spec#*:}
	env -i PATH="$PATH" NOTPROTON_PERF_OVERLAY="$po" "$work/launcher/Contents/MacOS/launcher" game.exe >/dev/null 2>&1 || true
	got_dyld=$(cat "$work/launcher/bridgeplay-wine.log")
	case "$got_dyld" in *overlay-shim.dylib) got_dyld=shim ;; esac
	is "NOTPROTON_PERF_OVERLAY=$po without the Steam overlay: $want" "$want" "$got_dyld"
done
for spec in '0:none' 'off:none' 'display:shim' 'half:shim' '30:shim'; do
	fl=${spec%%:*} want=${spec#*:}
	env -i PATH="$PATH" NOTPROTON_FPS_LIMIT="$fl" "$work/launcher/Contents/MacOS/launcher" game.exe >/dev/null 2>&1 || true
	got_dyld=$(cat "$work/launcher/bridgeplay-wine.log")
	case "$got_dyld" in *overlay-shim.dylib) got_dyld=shim ;; esac
	is "NOTPROTON_FPS_LIMIT=$fl without the Steam overlay: $want" "$want" "$got_dyld"
done
for spec in '1:none' '0:shim'; do
	off=${spec%%:*} want=${spec#*:}
	env -i PATH="$PATH" NOTPROTON_FPS_LIMIT=45 NOTPROTON_FPS_LIMIT_OFF="$off" "$work/launcher/Contents/MacOS/launcher" game.exe >/dev/null 2>&1 || true
	got_dyld=$(cat "$work/launcher/bridgeplay-wine.log")
	case "$got_dyld" in *overlay-shim.dylib) got_dyld=shim ;; esac
	is "a limit of 45 with NOTPROTON_FPS_LIMIT_OFF=$off without the Steam overlay: $want" "$want" "$got_dyld"
done
for spec in '0:none' 'off:none' 'linear:shim' 'nearest:shim' 'integer:shim'; do
	sfv=${spec%%:*} want=${spec#*:}
	env -i PATH="$PATH" NOTPROTON_SCALING_FILTER="$sfv" "$work/launcher/Contents/MacOS/launcher" game.exe >/dev/null 2>&1 || true
	got_dyld=$(cat "$work/launcher/bridgeplay-wine.log")
	case "$got_dyld" in *overlay-shim.dylib) got_dyld=shim ;; esac
	is "NOTPROTON_SCALING_FILTER=$sfv without the Steam overlay: $want" "$want" "$got_dyld"
done
for spec in '0:none' 'yes:none' '1:shim'; do
	sus=${spec%%:*} want=${spec#*:}
	env -i PATH="$PATH" NOTPROTON_SUSTAINED="$sus" "$work/launcher/Contents/MacOS/launcher" game.exe >/dev/null 2>&1 || true
	got_dyld=$(cat "$work/launcher/bridgeplay-wine.log")
	case "$got_dyld" in *overlay-shim.dylib) got_dyld=shim ;; esac
	is "NOTPROTON_SUSTAINED=$sus without the Steam overlay: $want" "$want" "$got_dyld"
done
fi

if part "the launcher receives the allow-listed variables"; then
set --
out=$(env -i PATH="$PATH" forward="$forward" VKD3D_CONFIG=dxr MVK_CONFIG_LOG_LEVEL=1 \
	STAGING_SHARED_MEMORY=1 WINE_CPU_TOPOLOGY=4:0,1,2,3 WINE_LARGE_ADDRESS_AWARE=1 CX_FWD_COMPAT_GL_CTX=1 \
	DXVK_HUD=fps NOTPROTON_FRAMEGEN=1 NOTPROTON_FRAMEGEN_QUALITY=quality NOTPROTON_FRAMEGEN_UI=0 \
	NOTPROTON_FRAMEGEN_FALLBACK=0 NOTPROTON_FRAMEGEN_ENGINE=metalfx NOTPROTON_FRAMEGENX=1 NOTPROTON_PERF_OVERLAY=summary NOTPROTON_FPS_LIMIT=30 NOTPROTON_FPS_LIMIT_OFF=1 NOTPROTON_SCALING_FILTER=nearest NOTPROTON_SUSTAINED=1 NOTPROTON_UNRELATED=1 sh -c 'set --; eval "$forward"; printf "%s\n" "$@"' | grep -v '^--env$' | LC_ALL=C sort | tr '\n' ' ')
is "VKD3D_, MVK_, STAGING_, WINE_ topology and CX_FWD_COMPAT_GL_CTX variables are forwarded" \
	"CX_FWD_COMPAT_GL_CTX=1 DXVK_HUD=fps MVK_CONFIG_LOG_LEVEL=1 NOTPROTON_FPS_LIMIT=30 NOTPROTON_FPS_LIMIT_OFF=1 NOTPROTON_FRAMEGEN=1 NOTPROTON_FRAMEGEN_ENGINE=metalfx NOTPROTON_FRAMEGEN_FALLBACK=0 NOTPROTON_FRAMEGEN_QUALITY=quality NOTPROTON_FRAMEGEN_UI=0 NOTPROTON_PERF_OVERLAY=summary NOTPROTON_SCALING_FILTER=nearest NOTPROTON_SUSTAINED=1 STAGING_SHARED_MEMORY=1 VKD3D_CONFIG=dxr WINE_CPU_TOPOLOGY=4:0,1,2,3 WINE_LARGE_ADDRESS_AWARE=1 " "$out"
fi

if part "the wineserver directory self-heal"; then
heal=$(sed -n '/^heal_wine_tmp() {$/,/^}$/p' "$SRC")
[ -n "$heal" ] || { echo "FAIL: heal_wine_tmp not found in $SRC"; exit 1; }
first_wine=$(grep -nE '"\$WINE(LOADER|SERVER)" (-[kw]|wineboot|reg|"\$)' "$SRC" | head -1 | cut -d: -f1)
called=$(grep -n '^heal_wine_tmp /tmp$' "$SRC" | head -1 | cut -d: -f1)
is "it runs on /tmp before the first wine or wineserver call" "yes" \
	"$([ -n "$called" ] && [ -n "$first_wine" ] && [ "$called" -lt "$first_wine" ] && echo yes || echo no)"
fake_tmp="$work/tmproot"
mkdir -p "$fake_tmp"
wine_dir="$fake_tmp/.wine-$(id -u)"
heal_log="$work/heal.log"
run_heal() { : > "$heal_log"; log="$heal_log" heal="$heal" sh -ec 'eval "$heal"; heal_wine_tmp "$1"' heal "$fake_tmp"; }
run_heal
is "no directory, nothing logged" "" "$(cat "$heal_log")"
mkdir "$wine_dir"
chmod 755 "$wine_dir"
run_heal
is "a 755 directory of ours goes back to 700" "700" "$(stat -f %Lp "$wine_dir")"
has "and is logged" "was mode 755, set to 700" "$heal_log"
run_heal
is "a 700 directory is left as it is, silently" "" "$(cat "$heal_log")"
rmdir "$wine_dir"
mkdir "$work/elsewhere"
chmod 755 "$work/elsewhere"
ln -s "$work/elsewhere" "$wine_dir"
run_heal
is "a symlink is never followed" "755" "$(stat -f %Lp "$work/elsewhere")"
is "nor replaced" "yes" "$([ -L "$wine_dir" ] && echo yes || echo no)"
has "and is warned about" "is a symlink, left alone" "$heal_log"
rm "$wine_dir"
printf x > "$wine_dir"
chmod 644 "$wine_dir"
run_heal
is "a file is left alone" "644" "$(stat -f %Lp "$wine_dir")"
has "and is warned about" "is not a directory (Regular File), left alone" "$heal_log"
rm "$wine_dir"
fi

if part "layers: shipped and user defaults for every game"; then
new_case
full_engine
global_conf() { printf '%s\n' "$@" > "$case_dir/support/gamefixes-default/default.conf"; }
user_global_conf() { printf '%s\n' "$@" > "$case_dir/support/gamefixes/default.conf"; }
global_conf 'BACKEND=dxvk' 'RETINA=1' 'WINEDEBUG=-all' 'FRAMEGEN=2'
user_global_conf 'RETINA=0' 'FRAMEGEN=adaptive'
default_conf 'FRAMEGEN=3'
launch waitforexitandrun "$case_dir/game/game.exe"
is "the shipped global conf applies" "dxvk" "$(got backend)"
is "the shipped global conf exports" "-all" "$(got WINEDEBUG)"
is "the user's global conf wins over the shipped one" "0" "$(got NOTPROTON_RETINA)"
is "a shipped per-game conf wins over both global confs" "3" "$(got NOTPROTON_FRAMEGEN)"
has "the shipped global conf is read first" "reading the shipped-global conf" "$case_dir/log"
has "the log names the shipped global layer" "BACKEND in the shipped-global conf" "$case_dir/log"
has "the log names the user's global layer" "applied NOTPROTON_RETINA=0 from the global conf" "$case_dir/log"

new_case
full_engine
global_conf 'BACKEND=dxvk' 'RETINA=1'
user_global_conf 'MTL_HUD_ENABLED=1'
user_conf 'BACKEND=dxmt'
launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_RETINA=0 MTL_HUD_ENABLED=0
is "a user per-game conf wins over the global confs" "dxmt" "$(got backend)"
is "launch options win over the shipped global conf" "0" "$(got NOTPROTON_RETINA)"
is "launch options win over the user's global conf" "0" "$(got MTL_HUD_ENABLED)"

new_case
full_engine
user_global_conf 'BACKEND=d3dmetal'
launch waitforexitandrun "$case_dir/game/game.exe"
is "a global d3dmetal on an engine without it falls back" "dxmt" "$(got backend)"
has "the fallback names the global layer" "BACKEND in the global conf, fell back from d3dmetal" "$case_dir/log"

# After a `command exec`, bash 3.2 (macOS /bin/sh) spins forever on exit.
is "the run script never uses command exec" "0" \
	"$(grep -v '^[[:space:]]*#' "$SRC" | grep -c 'command exec' || true)"
# The game, its env -i start and caffeinate outlive staging; holding fd 5 they would keep the
# ROCKSTAR_SHIM in-use mark after the run script ends.
is "the game's launch does not inherit the in-use mark" "3" "$(grep -c '>> "$log" 2>&1 5>&- 6>&- &$' "$SRC" || true)"
fi

hwgl_case() {
	new_case
	full_engine
	engine hwgl-shim/i386-windows/opengl32.dll
	hwgl_src="$case_dir/engine/lib/notproton-backends/hwgl-shim/i386-windows/opengl32.dll"
	printf 'MZ this build hwgl: loaded\n' > "$hwgl_src"
	exe_dir="$case_dir/game/Game RM/bin/Release"
	mkdir -p "$exe_dir"
}
hwgl_launch() {
	launch "$@" STEAM_COMPAT_INSTALL_PATH="$case_dir/game"
}
staged() { cmp -s "$hwgl_src" "$exe_dir/opengl32.dll" && echo yes || echo no; }
there() { [ -e "$1" ] && echo yes || echo no; }
hwgl_record() { set -- "$case_dir/game"/.bridgeplay-hwgl-shim.*.record; printf '%s\n' "$1"; }
beside_dll() { for f in "$exe_dir"/*; do [ ! -e "$f" ] || [ "${f##*/}" = opengl32.dll ] || printf '%s ' "${f##*/}"; done; }
hwgl_overridden() { case "$(got WINEDLLOVERRIDES)" in *'opengl32=n,b'*) echo yes ;; *) echo no ;; esac; }

if part "HWGL_SHIM stages hwgl-shim/ beside the game exe"; then
hwgl_case
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "opengl32.dll is staged in HWGL_SHIM_DIR" "yes" "$(staged)"
is "and not in the game folder's root" "no" "$(there "$case_dir/game/opengl32.dll")"
is "opengl32=n,b is added to the overrides" "yes" "$(hwgl_overridden)"
is "no backup is made when the game had no opengl32.dll" "no" "$(there "$exe_dir/opengl32.dll.bridgeplay-orig")"
is "system32 gets no opengl32.dll" "missing" "$(sys system32 opengl32)"
user_conf 'HWGL_SHIM=0' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "with the key off the staged copy is removed" "no" "$(there "$exe_dir/opengl32.dll")"
is "and opengl32 is not overridden" "no" "$(hwgl_overridden)"

hwgl_case
printf 'a wrapper of its own\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "an existing opengl32.dll is kept as .bridgeplay-orig" "a wrapper of its own" \
	"$(cat "$exe_dir/opengl32.dll.bridgeplay-orig" 2>/dev/null)"
is "and the shim takes its place" "yes" "$(staged)"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a second launch keeps the backup" "a wrapper of its own" "$(cat "$exe_dir/opengl32.dll.bridgeplay-orig" 2>/dev/null)"
hwgl_launch run "$case_dir/game/game.exe"
is "a helper leaves the staged copy" "yes" "$(staged)"
user_conf 'HWGL_SHIM=0' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "with the key off the existing opengl32.dll is put back" "a wrapper of its own" "$(cat "$exe_dir/opengl32.dll")"
is "and the backup is gone" "no" "$(there "$exe_dir/opengl32.dll.bridgeplay-orig")"

hwgl_case
printf 'a wrapper of its own\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
rm -rf "$case_dir/engine/lib/notproton-backends/hwgl-shim"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "on an engine without the shim the existing opengl32.dll is back" "a wrapper of its own" "$(cat "$exe_dir/opengl32.dll")"
has "an engine without hwgl-shim says so" "hwgl-shim: not in this engine" "$case_dir/log"

hwgl_case
printf 'a wrapper of its own\n' > "$exe_dir/opengl32.dll"
printf 'an older backup\n' > "$exe_dir/opengl32.dll.bridgeplay-orig"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a file and a backup are both left alone" "a wrapper of its own|an older backup" \
	"$(cat "$exe_dir/opengl32.dll")|$(cat "$exe_dir/opengl32.dll.bridgeplay-orig")"
is "and the user's file is not forced native" "no" "$(hwgl_overridden)"

hwgl_case
user_conf 'HWGL_SHIM=1'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "without HWGL_SHIM_DIR it goes in the game folder" "yes" "$(there "$case_dir/game/opengl32.dll")"

hwgl_case
mkdir -p "$case_dir/outside"
ln -s "$case_dir/outside" "$case_dir/game/out"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=out'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a link out of the game folder gets nothing" "no" "$(there "$case_dir/outside/opengl32.dll")"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=../outside'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
has "a folder with .. is rejected" "rejected HWGL_SHIM_DIR: not a relative folder" "$case_dir/log"
fi

if part "HWGL_SHIM keeps the player's own files"; then
hwgl_case
printf 'MZ my own build, hwgl: loaded\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a player's own hwgl build is kept as .bridgeplay-orig" "MZ my own build, hwgl: loaded" \
	"$(cat "$exe_dir/opengl32.dll.bridgeplay-orig" 2>/dev/null)"
is "and the shim takes its place" "yes" "$(staged)"
user_conf 'HWGL_SHIM=0' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "with the key off the player's build is put back" "MZ my own build, hwgl: loaded" "$(cat "$exe_dir/opengl32.dll" 2>/dev/null)"
is "and the record is gone" "no" "$(there "$(hwgl_record)")"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a launch with the key off never removes the player's build" "MZ my own build, hwgl: loaded" "$(cat "$exe_dir/opengl32.dll" 2>/dev/null)"

hwgl_case
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
printf 'MZ a newer build, hwgl: loaded\n' > "$hwgl_src"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a copy from an older shim is replaced" "yes" "$(staged)"
is "and not kept as a backup" "no" "$(there "$exe_dir/opengl32.dll.bridgeplay-orig")"
is "and no older copy is left beside it" "" "$(beside_dll)"
printf 'MZ this build hwgl: loaded\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a player's copy of the older shim is kept once a newer one was staged" "MZ this build hwgl: loaded" \
	"$(cat "$exe_dir/opengl32.dll" 2>/dev/null)"

hwgl_case
printf 'a wrapper of its own\n' > "$exe_dir/opengl32.dll"
ln "$exe_dir/opengl32.dll" "$exe_dir/opengl32.dll.bridgeplay-orig"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a player's own link at the backup name, with no record, is left alone" "a wrapper of its own|a wrapper of its own|no" \
	"$(cat "$exe_dir/opengl32.dll" 2>/dev/null)|$(cat "$exe_dir/opengl32.dll.bridgeplay-orig" 2>/dev/null)|$(hwgl_overridden)"
hwgl_case
printf 'mine\n' > "$exe_dir/opengl32.dll.bridgeplay-new.12345"
printf 'mine too\n' > "$exe_dir/opengl32.dll.bridgeplay-old.12345"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a player's files with names like Bridgeplay's are never touched" "mine|mine too|no" \
	"$(cat "$exe_dir/opengl32.dll.bridgeplay-new.12345" 2>/dev/null)|$(cat "$exe_dir/opengl32.dll.bridgeplay-old.12345" 2>/dev/null)|$(there "$exe_dir/opengl32.dll")"
fi

# A folder D, its record R and the engine's shim; swap_sh runs shell with the helper loaded.
swap_case() {
	swap_dir=$(mktemp -d "$work/swap.XXXXXX")
	mkdir -p "$swap_dir/game/D" "$swap_dir/engine"
	sd="$swap_dir/game/D"
	printf 'MZ the shim\n' > "$swap_dir/engine/opengl32.dll"
	printf 'MZ the player\n' > "$swap_dir/player.dll"
	printf 'MZ the older shim\n' > "$swap_dir/older.dll"
	: > "$swap_dir/log"
}
sum_of() { s=$(/usr/bin/shasum -a 256 < "$1"); printf '%s\n' "${s%% *}"; }
swap_sh() {
	env -i PATH="$PATH" functions="$functions" log="$swap_dir/log" record="$swap_dir/game/R" rel=D \
		hwgl_src="$swap_dir/engine/opengl32.dll" sd="$sd" crash="${crash:-}" sh -c '
		eval "$functions"
		# Stops the run like a killed launch: nothing after the step runs.
		hwgl_swap_at() { [ "$1" != "$crash" ] || kill -9 $$; }
		hwgl_record_load || exit 9
		'"$1"
}
# What the folder holds: the DLL, the backup, the swap name, and the record's lines.
swap_state() {
	for f in opengl32.dll opengl32.dll.bridgeplay-orig opengl32.dll.bridgeplay-swap; do
		if [ -L "$sd/$f" ]; then printf 'link:%s ' "$(readlink "$sd/$f")"
		elif [ -d "$sd/$f" ]; then printf 'folder '
		elif [ -f "$sd/$f" ]; then printf '%s ' "$(head -c 40 "$sd/$f" | tr ' ' _)"
		else printf -- '- '; fi
	done
	if [ -f "$swap_dir/game/R" ]; then sed -e 1d "$swap_dir/game/R" | sed 's/ [0-9a-f]\{64\}$/ SUM/' | tr '\n' ';'; else printf 'no-record'; fi
}
# Each move, killed at each step, then recovered by a fresh run.
for move in dll-backup engine-dll dll-none backup-dll; do
	part "hwgl_swap recovers from the journal alone: $move" || continue
	for step in none journaled taken placing placed; do
		swap_case
		case "$move" in
			dll-backup) cp "$swap_dir/player.dll" "$sd/opengl32.dll"; sha=$(sum_of "$swap_dir/player.dll")
				from_state="MZ_the_player - - no-record"; to_state="- MZ_the_player - backup SUM;" ;;
			engine-dll) sha=$(sum_of "$swap_dir/engine/opengl32.dll")
				from_state="- - - no-record"; to_state="MZ_the_shim - - shim SUM;" ;;
			dll-none) cp "$swap_dir/older.dll" "$sd/opengl32.dll"; sha=$(sum_of "$swap_dir/older.dll")
				printf 'D\nshim %s\n' "$sha" > "$swap_dir/game/R"
				from_state="MZ_the_older_shim - - shim SUM;"; to_state="- - - no-record" ;;
			backup-dll) cp "$swap_dir/player.dll" "$sd/opengl32.dll.bridgeplay-orig"; sha=$(sum_of "$swap_dir/player.dll")
				printf 'D\nbackup %s\n' "$sha" > "$swap_dir/game/R"
				from_state="- MZ_the_player - backup SUM;"; to_state="MZ_the_player - - no-record" ;;
		esac
		crash=$step
		swap_sh "hwgl_swap \"\$sd\" ${move%-*} ${move#*-} $sha" > /dev/null 2>&1 || true
		crash=""
		swap_sh 'hwgl_recover "$sd"' || true
		# Killed before the file was taken, the move never happened; after, it is finished.
		want=$to_state
		[ "$step" != journaled ] || want=$from_state
		is "$move killed at $step: recovered to one whole state" "$want" "$(swap_state)"
		swap_sh 'hwgl_recover "$sd"' || true
		is "$move killed at $step: recovering again changes nothing" "$want" "$(swap_state)"
	done
done

if part "hwgl_swap refuses what is in its way"; then
swap_case
cp "$swap_dir/player.dll" "$sd/opengl32.dll"
sha=$(sum_of "$swap_dir/player.dll")
for at in opengl32.dll.bridgeplay-swap opengl32.dll.bridgeplay-orig; do
	for kind in file folder link dangling; do
		case "$kind" in
			file) printf 'not ours\n' > "$sd/$at" ;;
			folder) mkdir "$sd/$at" ;;
			link) ln -s "$swap_dir/player.dll" "$sd/$at" ;;
			dangling) ln -s "$swap_dir/nowhere" "$sd/$at" ;;
		esac
		before=$(swap_state)
		swap_sh "hwgl_swap \"\$sd\" dll backup $sha" && got=moved || got=refused
		is "a $kind at $at refuses the move and changes nothing" "refused|$before" "$got|$(swap_state)"
		rm -rf "${sd:?}/${at:?}"
	done
done
is "and the file a link points to is untouched" "MZ the player" "$(cat "$swap_dir/player.dll")"

swap_case
ln -s "$swap_dir/player.dll" "$sd/opengl32.dll"
sha=$(sum_of "$swap_dir/player.dll")
swap_sh "hwgl_swap \"\$sd\" dll backup $sha" && got=moved || got=refused
is "a link at opengl32.dll is never taken" "refused|link:$swap_dir/player.dll - - no-record" "$got|$(swap_state)"

# Something put in the way mid-move is never replaced or written through.
for kind in file folder link dangling; do
	swap_case
	cp "$swap_dir/player.dll" "$sd/opengl32.dll.bridgeplay-orig"
	sha=$(sum_of "$swap_dir/player.dll")
	printf 'D\nbackup %s\n' "$sha" > "$swap_dir/game/R"
	mkdir "$swap_dir/elsewhere"
	case "$kind" in
		file) make='printf "MZ a mod\n" > "$sd/opengl32.dll"' ;;
		folder) make='mkdir "$sd/opengl32.dll"' ;;
		link) make="ln -s '$swap_dir/elsewhere' \"\$sd/opengl32.dll\"" ;;
		dangling) make='ln -s nowhere "$sd/opengl32.dll"' ;;
	esac
	swap_sh "hwgl_swap_at() { [ \"\$1\" != placing ] || $make; }; hwgl_swap \"\$sd\" backup dll $sha" && got=moved || got=refused
	is "a $kind put at opengl32.dll before the restore lands is kept, and the backup with it" "refused|MZ the player|backup SUM;" \
		"$got|$(cat "$sd/opengl32.dll.bridgeplay-orig")|$(sed -e 1d -e 's/ [0-9a-f]\{64\}$/ SUM;/' "$swap_dir/game/R")"
	is "and nothing lands inside it ($kind)" "" "$(find "$swap_dir/elsewhere" "$sd/opengl32.dll/" -mindepth 1 2>/dev/null)"
done
swap_case
cp "$swap_dir/older.dll" "$sd/opengl32.dll"
sha=$(sum_of "$swap_dir/older.dll")
printf 'D\nshim %s\n' "$sha" > "$swap_dir/game/R"
swap_sh "hwgl_swap_at() { [ \"\$1\" != journaled ] || { rm \"\$sd/opengl32.dll\"; ln -s '$swap_dir/player.dll' \"\$sd/opengl32.dll\"; }; }; hwgl_swap \"\$sd\" dll none $sha" && got=moved || got=refused
is "a link swapped in before the shim is taken goes back as it was" "refused|link:$swap_dir/player.dll - - shim SUM;|MZ the player" \
	"$got|$(swap_state)|$(cat "$swap_dir/player.dll")"
swap_case
cp "$swap_dir/older.dll" "$sd/opengl32.dll"
sha=$(sum_of "$swap_dir/older.dll")
printf 'D\nshim %s\n' "$sha" > "$swap_dir/game/R"
swap_sh "hwgl_swap_at() { [ \"\$1\" != journaled ] || printf 'MZ a mod\n' > \"\$sd/opengl32.dll\"; }; hwgl_swap \"\$sd\" dll none $sha" && got=moved || got=refused
is "a file changed before the shim is taken is put back, not removed" "refused|MZ_a_mod - - shim SUM;" "$got|$(swap_state)"

# The swap name taken by something else after the journal is written: never touched.
for move in "engine dll" "dll backup"; do
	for killed in no yes; do
		swap_case
		cp "$swap_dir/player.dll" "$sd/opengl32.dll"
		sha=$(sum_of "$swap_dir/player.dll")
		[ "$move" = "dll backup" ] || sha=$(sum_of "$swap_dir/engine/opengl32.dll")
		then_kill=""
		[ "$killed" = no ] || then_kill='; kill -9 $$'
		[ "$move" = "dll backup" ] || rm "$sd/opengl32.dll"
		swap_sh "hwgl_swap_at() { [ \"\$1\" != journaled ] || { printf 'not ours\n' > \"\$sd/opengl32.dll.bridgeplay-swap\" $then_kill; }; }; hwgl_swap \"\$sd\" $move $sha" > /dev/null 2>&1 || true
		swap_sh 'hwgl_recover "$sd"' && got=recovered || got=refused
		want="- - not_ours no-record"
		[ "$move" = "engine dll" ] || want="MZ_the_player - not_ours no-record"
		is "a file put at the swap name during $move (killed: $killed) is kept, and the journal goes" "refused|$want" "$got|$(swap_state)"
	done
done
# Another spelling of opengl32.dll that appears while a move into it is interrupted.
other='hwgl_shim_other_name() { printf "OpenGL32.DLL\n"; }'
swap_case
cp "$swap_dir/engine/opengl32.dll" "$sd/opengl32.dll.bridgeplay-swap"
printf 'D\nmove engine dll %s\n' "$(sum_of "$swap_dir/engine/opengl32.dll")" > "$swap_dir/game/R"
swap_sh "$other; hwgl_recover \"\$sd\"" && got=recovered || got=refused
is "an interrupted stage is not finished beside another spelling" "recovered|- - - no-record" "$got|$(swap_state)"
swap_case
cp "$swap_dir/player.dll" "$sd/opengl32.dll.bridgeplay-swap"
printf 'D\nbackup %s\nmove backup dll %s\n' "$(sum_of "$swap_dir/player.dll")" "$(sum_of "$swap_dir/player.dll")" > "$swap_dir/game/R"
swap_sh "$other; hwgl_recover \"\$sd\"" && got=recovered || got=refused
is "an interrupted restore goes back to the backup beside another spelling" "recovered|- MZ_the_player - backup SUM;" "$got|$(swap_state)"
fi
if part "hwgl_swap finishes or undoes a stopped move"; then
# A stage that fails puts back the player's DLL a killed launch had already set aside.
hwgl_case
printf 'a wrapper of its own\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
(functions="$functions
hwgl_swap_at() { case \"\$rec_move\" in \"dll backup \"*) [ \"\$1\" != placed ] || perl -e 'kill 9, getppid(), \$ARGV[0]' \$\$ ;; esac; }" \
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe") > /dev/null 2>&1 || true
(functions="$functions
$real_fs
hwgl_fs() { if [ \"\$1\" = copy ]; then return 1; fi; real_hwgl_fs \"\$@\"; }" \
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe")
is "a failed stage after a killed one puts the player's DLL back" "a wrapper of its own||no|no" \
	"$(cat "$exe_dir/opengl32.dll" 2>/dev/null)|$(beside_dll)|$(there "$(hwgl_record)")|$(hwgl_overridden)"
# The swap name and the journal.
swap_case
printf 'a file of the player\n' > "$sd/opengl32.dll.bridgeplay-swap"
swap_sh 'hwgl_recover "$sd"' && got=recovered || got=refused
is "an occupied swap name with no journal is never touched" "refused|- - a_file_of_the_player no-record" "$got|$(swap_state)"
swap_case
cp "$swap_dir/player.dll" "$sd/opengl32.dll"
printf 'D\nmove dll backup %s\n' "$(sum_of "$swap_dir/player.dll")" > "$swap_dir/game/R"
swap_sh 'hwgl_recover "$sd"' && got=recovered || got=refused
is "a stale journal whose move never started is dropped" "recovered|MZ_the_player - - no-record" "$got|$(swap_state)"
swap_case
cp "$swap_dir/player.dll" "$sd/opengl32.dll.bridgeplay-orig"
printf 'D\nmove dll backup %s\n' "$(sum_of "$swap_dir/player.dll")" > "$swap_dir/game/R"
swap_sh 'hwgl_recover "$sd"' && got=recovered || got=refused
is "a journal whose move finished is recorded" "recovered|- MZ_the_player - backup SUM;" "$got|$(swap_state)"
swap_case
printf 'D\nmove dll somewhere\n' > "$swap_dir/game/R"
swap_sh 'hwgl_recover "$sd"' && got=recovered || got=refused
is "a journal that does not parse is left for a person" "refused|- - - move dll somewhere;" "$got|$(swap_state)"
# Stuck: the file can go neither forward nor back, so everything stays until it can.
swap_case
cp "$swap_dir/player.dll" "$sd/opengl32.dll.bridgeplay-swap"
printf 'MZ a mod\n' > "$sd/opengl32.dll"
printf 'MZ another\n' > "$sd/opengl32.dll.bridgeplay-orig"
printf 'D\nmove dll backup %s\n' "$(sum_of "$swap_dir/player.dll")" > "$swap_dir/game/R"
swap_sh 'hwgl_recover "$sd"' && got=recovered || got=refused
is "a move that can go neither way keeps the file and the journal" "refused|MZ_a_mod MZ_another MZ_the_player move dll backup SUM;" "$got|$(swap_state)"
rm "$sd/opengl32.dll"
swap_sh 'hwgl_recover "$sd"' && got=recovered || got=refused
is "and puts it back once the way is clear" "recovered|MZ_the_player MZ_another - no-record" "$got|$(swap_state)"
# A copy cut short.
swap_case
printf 'MZ th' > "$sd/opengl32.dll.bridgeplay-swap"
printf 'D\nmove engine dll %s\n' "$(sum_of "$swap_dir/engine/opengl32.dll")" > "$swap_dir/game/R"
swap_sh 'hwgl_recover "$sd"' && got=recovered || got=refused
is "a copy of the shim cut short is dropped" "recovered|- - - no-record" "$got|$(swap_state)"
# A volume that cannot rename without replacing (exFAT, FAT).
swap_case
cp "$swap_dir/player.dll" "$sd/opengl32.dll"
sha=$(sum_of "$swap_dir/player.dll")
swap_sh "$real_fs
hwgl_fs() { if [ \"\$1\" = move ]; then return 4; fi; real_hwgl_fs \"\$@\"; }
hwgl_swap \"\$sd\" dll backup $sha" && got=moved || got=refused
is "a volume without exclusive renames is left alone" "refused|MZ_the_player - - no-record" "$got|$(swap_state)"
has "and says so" "cannot move files without replacing them" "$swap_dir/log"

fi

# Through a launch: killed at each step of each move, the next launch leaves the player's DLL whole.
for move in "dll backup" "engine dll" "dll none" "backup dll"; do
	part "HWGL_SHIM: a launch killed during $move" || continue
	for step in journaled taken placing placed; do
		hwgl_case
		printf 'a wrapper of its own\n' > "$exe_dir/opengl32.dll"
		user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
		case "$move" in "dll none"|"backup dll")
			hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
			user_conf 'HWGL_SHIM=0' ;;
		esac
		(functions="$functions
hwgl_swap_at() { case \"\$rec_move\" in \"$move \"*) [ \"\$1\" != $step ] || perl -e 'kill 9, getppid(), \$ARGV[0]' \$\$ ;; esac; }" \
			hwgl_launch waitforexitandrun "$case_dir/game/game.exe") > /dev/null 2>&1 || true
		user_conf 'HWGL_SHIM=0'
		hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
		is "a launch killed at $step of $move: the next one puts the player's DLL back" "a wrapper of its own||no" \
			"$(cat "$exe_dir/opengl32.dll" 2>/dev/null)|$(beside_dll)|$(there "$(hwgl_record)")"
	done
done

if part "HWGL_SHIM: a copy cut short, other folders and spellings"; then
# Killed mid-copy of the shim, then maybe switched to an engine without it: the next launch
# drops the cut-short copy and puts the player's DLL back.
for next in same missing different; do
	hwgl_case
	printf 'a wrapper of its own\n' > "$exe_dir/opengl32.dll"
	user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
	(functions="$functions
hwgl_swap_at() { case \"\$rec_move\" in \"engine dll \"*) [ \"\$1\" != taken ] || { perl -e 'truncate \$ARGV[0], 4' \"\$swap_x\"; perl -e 'kill 9, getppid(), \$ARGV[0]' \$\$; } ;; esac; }" \
		hwgl_launch waitforexitandrun "$case_dir/game/game.exe") > /dev/null 2>&1 || true
	if [ "$next" = missing ]; then rm -rf "$case_dir/engine/lib/notproton-backends/hwgl-shim"
	elif [ "$next" = different ]; then printf 'MZ a newer build, hwgl: loaded\n' > "$hwgl_src"; fi
	user_conf 'HWGL_SHIM=0'
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
	is "a copy cut short, then an engine with the shim $next: the player's DLL is back" "a wrapper of its own||no" \
		"$(cat "$exe_dir/opengl32.dll" 2>/dev/null)|$(beside_dll)|$(there "$(hwgl_record)")"
done

hwgl_case
printf 'a wrapper of its own\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
user_conf 'HWGL_SHIM=1'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a new HWGL_SHIM_DIR puts the old folder's opengl32.dll back" "a wrapper of its own" "$(cat "$exe_dir/opengl32.dll" 2>/dev/null)"
is "and leaves no backup there" "no" "$(there "$exe_dir/opengl32.dll.bridgeplay-orig")"
is "and stages the shim in the new folder" "yes" "$(cmp -s "$hwgl_src" "$case_dir/game/opengl32.dll" && echo yes || echo no)"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "then the key off removes it from the new folder" "no" "$(there "$case_dir/game/opengl32.dll")"

hwgl_case
printf 'theirs\n' > "$exe_dir/OpenGL32.DLL"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a differently-cased OpenGL32.DLL is left alone" "no|theirs" \
	"$(staged)|$(cat "$exe_dir/OpenGL32.DLL")"
is "and opengl32 is not overridden there" "no" "$(hwgl_overridden)"

hwgl_case
ln -s "$case_dir/elsewhere" "$case_dir/game/.bridgeplay-hwgl-shim.lock"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
has "a game folder that cannot hold the lock says so" "hwgl-shim: could not lock" "$case_dir/log"
is "and skips staging without the shared lock" "no" "$(staged)"
is "without following the link" "no" "$(there "$case_dir/elsewhere")"

hwgl_case
cp "$hwgl_src" "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "an identical player copy is not claimed" "no|no" \
	"$(there "$(hwgl_record)")|$(hwgl_overridden)"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "disabling leaves that copy in place" "yes" "$(staged)"
fi

if part "HWGL_SHIM with several launches at once"; then
hwgl_case
printf 'original DLL\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=0'
ready="$case_dir/inuse-ready"
launch waitforexitandrun "$case_dir/game/game.exe" STEAM_COMPAT_INSTALL_PATH="$case_dir/game" hwgl_hold="$ready" &
holder=$!
while [ ! -e "$ready" ] && kill -0 "$holder" 2>/dev/null; do sleep 0.1; done
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "the first disabled launch prevents concurrent staging" "original DLL|no" \
	"$(cat "$exe_dir/opengl32.dll")|$(hwgl_overridden)"
rm -f "$ready"
wait "$holder"
set -- "$case_dir/game"/.bridgeplay-hwgl-shim.inuse.*
is "completed launches remove their markers" "no" "$(there "$1")"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "the next launch can stage the shim" "yes" "$(staged)"

hwgl_case
printf 'original DLL\n' > "$exe_dir/opengl32.dll"
user_conf 'DLLOVERRIDES=opengl32=n,b'
ready="$case_dir/inuse-ready"
launch waitforexitandrun "$case_dir/game/game.exe" STEAM_COMPAT_INSTALL_PATH="$case_dir/game" hwgl_hold="$ready" &
holder=$!
while [ ! -e "$ready" ] && kill -0 "$holder" 2>/dev/null; do sleep 0.1; done
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "an unconfigured launch with its own opengl32 prevents concurrent staging" "original DLL|no" \
	"$(cat "$exe_dir/opengl32.dll")|$(hwgl_overridden)"
rm -f "$ready"
wait "$holder"

hwgl_case
user_conf 'MSYNC=1'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
set -- "$case_dir/game"/.bridgeplay-hwgl-shim.*
is "an unconfigured launch writes nothing into the game folder" "no" "$(there "$1")"

hwgl_case
printf 'original DLL\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
(umask 077; hwgl_launch waitforexitandrun "$case_dir/game/game.exe")
is "the record is readable by other macOS users" "-rw-r--r--" \
	"$(stat -f %Sp "$(hwgl_record)")"
ready="$case_dir/inuse-ready"
/usr/bin/lockf -k "$case_dir/game/.bridgeplay-hwgl-shim.inuse.other" \
	sh -c 'touch "$1"; while [ -e "$1" ]; do sleep 0.1; done' sh "$ready" &
holder=$!
while [ ! -e "$ready" ] && kill -0 "$holder" 2>/dev/null; do sleep 0.1; done
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a concurrent launch can reuse the same shim" "yes" "$(hwgl_overridden)"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "disabling leaves the shim in place while another launch holds it" "yes" "$(staged)"
rm -f "$ready"
wait "$holder"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "the next launch restores the original once the in-use lock is gone" "original DLL" "$(cat "$exe_dir/opengl32.dll")"
fi

if part "HWGL_SHIM cleanup and recovery"; then
hwgl_case
printf 'original DLL\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
mv "$exe_dir" "$case_dir/game/renamed"
user_conf 'HWGL_SHIM=1'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "an unavailable recorded folder does not block staging elsewhere" "yes" "$(hwgl_overridden)"
mv "$case_dir/game/renamed" "$exe_dir"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "cleanup resumes when the original folder returns" "original DLL" "$(cat "$exe_dir/opengl32.dll")"

hwgl_case
printf 'original DLL\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
printf 'new DLL\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "cleanup leaves a replacement DLL alone and retains recovery information" "new DLL|yes" \
	"$(cat "$exe_dir/opengl32.dll")|$(there "$(hwgl_record)")"
rm "$exe_dir/opengl32.dll"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "the backup is recovered when the replacement goes away" "original DLL" "$(cat "$exe_dir/opengl32.dll")"

hwgl_case
printf 'untracked backup\n' > "$exe_dir/opengl32.dll.bridgeplay-orig"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "the shim is not staged over a vacant path with an untracked backup" "no" "$(staged)"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "the untracked backup stays where it was" "no|untracked backup" \
	"$(there "$exe_dir/opengl32.dll")|$(cat "$exe_dir/opengl32.dll.bridgeplay-orig")"

hwgl_case
printf 'original DLL\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
rm "$exe_dir/opengl32.dll"
cp "$hwgl_src" "$exe_dir/OpenGL32.DLL"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "a differently cased replacement prevents restoring the old backup" "yes|original DLL" \
	"$(cmp -s "$hwgl_src" "$exe_dir/OpenGL32.DLL" && echo yes || echo no)|$(cat "$exe_dir/opengl32.dll.bridgeplay-orig")"
rm "$exe_dir/OpenGL32.DLL"
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "removing the differently cased DLL lets cleanup restore the backup" "original DLL" "$(cat "$exe_dir/opengl32.dll")"

hwgl_case
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
if (set -C; printf 'separate DLL\n' > "$exe_dir/OpenGL32.DLL") 2>/dev/null; then
	user_conf 'HWGL_SHIM=0'
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
	is "cleanup removes the staged lowercase DLL when both spellings exist" "no" "$(there "$exe_dir/opengl32.dll")"
	is "cleanup leaves the separate differently cased DLL alone" "separate DLL" "$(cat "$exe_dir/OpenGL32.DLL")"
fi

hwgl_case
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
unknown_mark="$case_dir/game/.bridgeplay-hwgl-shim.inuse.unreadable"
touch "$unknown_mark"
chmod 000 "$unknown_mark"
if [ ! -r "$unknown_mark" ]; then
	user_conf 'HWGL_SHIM=0'
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
	is "an unreadable marker defers cleanup" "yes" "$(staged)"
	has "a failed marker probe is logged" "hwgl-shim: could not probe $(cd "$case_dir/game" && pwd -P)/${unknown_mark##*/}" "$case_dir/log"
fi
rm -f "$unknown_mark"

hwgl_case
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
chmod 000 "$exe_dir/opengl32.dll"
if [ ! -r "$exe_dir/opengl32.dll" ]; then
	user_conf 'HWGL_SHIM=0'
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
	is "an unreadable staged DLL keeps its recovery record" "yes|yes" \
		"$(there "$exe_dir/opengl32.dll")|$(there "$(hwgl_record)")"
	chmod u+r "$exe_dir/opengl32.dll"
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
	is "cleanup retries once the staged DLL can be read" "no|no" \
		"$(there "$exe_dir/opengl32.dll")|$(there "$(hwgl_record)")"
fi

hwgl_case
printf 'player DLL\n' > "$exe_dir/player.dll"
ln -s player.dll "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "staging leaves a DLL symlink in place" "player.dll|no" \
	"$(readlink "$exe_dir/opengl32.dll")|$(hwgl_overridden)"
rm "$exe_dir/opengl32.dll"
printf 'unreadable player DLL\n' > "$exe_dir/opengl32.dll"
chmod 000 "$exe_dir/opengl32.dll"
if [ ! -r "$exe_dir/opengl32.dll" ]; then
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
	is "staging leaves an unreadable player DLL in place" "yes|no|no" \
		"$(there "$exe_dir/opengl32.dll")|$(there "$exe_dir/opengl32.dll.bridgeplay-orig")|$(hwgl_overridden)"
fi

hwgl_case
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
printf 'player backup\n' > "$exe_dir/opengl32.dll.bridgeplay-orig"
user_conf 'HWGL_SHIM=0'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
is "cleanup leaves a backup it did not create at its original path" "no|player backup" \
	"$(there "$exe_dir/opengl32.dll")|$(cat "$exe_dir/opengl32.dll.bridgeplay-orig")"

hwgl_case
printf 'original DLL\n' > "$exe_dir/opengl32.dll"
user_conf 'HWGL_SHIM=1' 'HWGL_SHIM_DIR=Game RM/bin/Release'
hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
recorded_exe_dir="$exe_dir"
mv "$exe_dir" "$exe_dir.renaming"
exe_dir="${exe_dir%/*}/release"
mv "$recorded_exe_dir.renaming" "$exe_dir"
if [ -d "$recorded_exe_dir" ]; then
	user_conf 'HWGL_SHIM=0'
	hwgl_launch waitforexitandrun "$case_dir/game/game.exe"
	is "a case-only folder rename still restores the original DLL" "original DLL|no" \
		"$(cat "$exe_dir/opengl32.dll")|$(there "$exe_dir/opengl32.dll.bridgeplay-orig")"
fi
fi

rockstar_case() {
	new_case
	full_engine
	engine rockstar-shim/x86_64-windows/version.dll rockstar-shim/x86_64-windows/dxgx.dll
	mkdir -p "$case_dir/data/pfx/drive_c/Program Files/Rockstar Games/Social Club"
	shim_src="$case_dir/engine/lib/notproton-backends/rockstar-shim/x86_64-windows"
	# Every build carries its log prefix, which is how a copy from another engine is known.
	printf 'MZ this build rockstar-shim: DXVK dxgi is dxgi.dll\n' > "$shim_src/version.dll"
	social="$case_dir/data/pfx/drive_c/Program Files/Rockstar Games/Social Club"
}
# The run script reads the game folder from STEAM_COMPAT_INSTALL_PATH.
rockstar_launch() {
	launch "$@" STEAM_COMPAT_INSTALL_PATH="$case_dir/game"
}
if part "ROCKSTAR_SHIM stages rockstar-shim/ next to Social Club and the game"; then
rockstar_case
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "version.dll is staged next to SocialClubHelper.exe" "yes" \
	"$(cmp -s "$shim_src/version.dll" "$social/version.dll" && echo yes || echo no)"
is "version.dll is staged next to the game" "yes" \
	"$(cmp -s "$shim_src/version.dll" "$case_dir/game/version.dll" && echo yes || echo no)"
is "only version.dll goes into the game folder" "no" "$([ -e "$case_dir/game/dxgx.dll" ] && echo yes || echo no)"
case "$(got WINEDLLOVERRIDES)" in *';version=n,b'*) v=yes ;; *) v=no ;; esac
is "version=n,b is added to the overrides" "yes" "$v"
case "$(got WINEDLLOVERRIDES)" in *dxgx*|*'version=b'*) v=yes ;; *) v=no ;; esac
is "rockstar-shim's DLLs are not treated as backend DLLs" "no" "$v"
case "$(got NOTPROTON_ROCKSTAR_DXGI)" in "Z:\\"*"\\rockstar-shim\\x86_64-windows\\dxgx.dll") v=yes ;; *) v=no ;; esac
is "on dxvk GTA5.exe is pointed at DXVK's dxgi" "yes" "$v"
is "system32 gets no version.dll" "no" "$([ -e "$case_dir/data/pfx/drive_c/windows/system32/version.dll" ] && echo yes || echo no)"

user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "without the key the staged copy leaves Social Club" "no" "$([ -e "$social/version.dll" ] && echo yes || echo no)"
is "without the key the staged copy leaves the game folder" "no" "$([ -e "$case_dir/game/version.dll" ] && echo yes || echo no)"
case "$(got WINEDLLOVERRIDES)" in *version=*) v=yes ;; *) v=no ;; esac
is "without the key version is not overridden" "no" "$v"

is "no backup is made when the game had no version.dll" "no" \
	"$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"

rockstar_case
printf 'a game of its own\n' > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "a version.dll that is not the shim is left alone" "a game of its own" "$(cat "$case_dir/game/version.dll")"
is "and a folder with nothing of the shim's gets no lock file" "no" \
	"$([ -e "$case_dir/game/.bridgeplay-rockstar-shim.lock" ] && echo yes || echo no)"
fi

if part "ROCKSTAR_SHIM keeps a version.dll the game already had"; then
rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
orig_inode=$(stat -f %i "$case_dir/game/version.dll")
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "the game's own version.dll is set aside" "a mod loader" "$(cat "$case_dir/game/version.dll.bridgeplay-orig" 2>/dev/null)"
is "by a rename, so a killed launch cannot leave an empty backup" "$orig_inode" \
	"$(stat -f %i "$case_dir/game/version.dll.bridgeplay-orig" 2>/dev/null)"
is "and the shim takes its place" "yes" \
	"$(cmp -s "$shim_src/version.dll" "$case_dir/game/version.dll" && echo yes || echo no)"
has "the move is logged" "moved the version.dll in $case_dir/game to version.dll.bridgeplay-orig" "$case_dir/log"
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "a second launch keeps the backup" "a mod loader" "$(cat "$case_dir/game/version.dll.bridgeplay-orig" 2>/dev/null)"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "without the key the game's own version.dll is back" "a mod loader" "$(cat "$case_dir/game/version.dll")"
is "and the backup is gone" "no" "$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"

rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
rm -rf "$case_dir/engine/lib/notproton-backends/rockstar-shim"
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "on an engine without the shim the game's own version.dll is back" "a mod loader" "$(cat "$case_dir/game/version.dll")"
is "and the backup is gone too" "no" "$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"

rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
printf 'a newer mod loader\n' > "$case_dir/game/version.dll"
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "a version.dll put in after the backup is not replaced" "a newer mod loader" "$(cat "$case_dir/game/version.dll")"
is "nor is the backup" "a mod loader" "$(cat "$case_dir/game/version.dll.bridgeplay-orig" 2>/dev/null)"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "without the key both stay" "a newer mod loader|a mod loader" \
	"$(cat "$case_dir/game/version.dll")|$(cat "$case_dir/game/version.dll.bridgeplay-orig" 2>/dev/null)"

rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch run "$case_dir/game/game.exe"
is "helpers (verb run) do not move the game's own version.dll" "a mod loader" "$(cat "$case_dir/game/version.dll")"

rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
chmod 555 "$case_dir/game"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
chmod 755 "$case_dir/game"
is "a folder the backup cannot go into keeps its own version.dll" "a mod loader|no" \
	"$(cat "$case_dir/game/version.dll")|$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
has "and says so" "could not set aside the version.dll in $case_dir/game, left alone" "$case_dir/log"
has "after falling back to this user's lock" "could not lock $case_dir/game, only this macOS user's launches take turns there" "$case_dir/log"
rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
ln -s /dev/null "$case_dir/game/.bridgeplay-rockstar-shim.lock"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "without the game folder's lock the game's own version.dll is not moved" "a mod loader|no" \
	"$(cat "$case_dir/game/version.dll")|$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
fi

if part "ROCKSTAR_SHIM and an empty backup"; then
# An older build killed between claiming the backup name and the move left it empty.
rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
: > "$case_dir/game/version.dll.bridgeplay-orig"
touch -t 202001010000 "$case_dir/game/version.dll.bridgeplay-orig"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "an empty backup does not keep the shim off" "yes|a mod loader" \
	"$(cmp -s "$shim_src/version.dll" "$case_dir/game/version.dll" && echo yes || echo no)|$(cat "$case_dir/game/version.dll.bridgeplay-orig" 2>/dev/null)"
has "and is logged" "removed an empty version.dll.bridgeplay-orig from $case_dir/game" "$case_dir/log"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "and the game's own version.dll comes back after it" "a mod loader|no" \
	"$(cat "$case_dir/game/version.dll")|$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
: > "$case_dir/game/version.dll.bridgeplay-orig"
touch -t 202001010000 "$case_dir/game/version.dll.bridgeplay-orig"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "without the key an empty backup goes and the game's own file stays" "a mod loader|no" \
	"$(cat "$case_dir/game/version.dll")|$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
: > "$case_dir/game/version.dll.bridgeplay-orig"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "an empty backup an older build is claiming right now is left to it" "a mod loader|yes" \
	"$(cat "$case_dir/game/version.dll")|$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
rockstar_case
: > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
touch -t 202001010000 "$case_dir/game/version.dll.bridgeplay-orig"
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "an empty version.dll of the game's own is set aside and put back" "yes|0|no" \
	"$([ -f "$case_dir/game/version.dll" ] && echo yes || echo no)|$(stat -f %z "$case_dir/game/version.dll" 2>/dev/null)|$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
fi

if part "ROCKSTAR_SHIM waits for a lock"; then
# Another launch holds the lock for two seconds and notes the game folder as it lets go.
rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
/usr/bin/lockf -k "$case_dir/support/.rockstar-shim.lock" \
	sh -c 'sleep 2; cat "$1" > "$2"' sh "$case_dir/game/version.dll" "$case_dir/held" &
holder=$!
sleep 0.5
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
wait "$holder"
is "a launch leaves the folder alone while another holds the lock" "a mod loader" "$(cat "$case_dir/held" 2>/dev/null)"
is "and stages the shim once it is free" "yes|a mod loader" \
	"$(cmp -s "$shim_src/version.dll" "$case_dir/game/version.dll" && echo yes || echo no)|$(cat "$case_dir/game/version.dll.bridgeplay-orig" 2>/dev/null)"
fi

if part "ROCKSTAR_SHIM waits for the game folder's lock"; then
# Another macOS user's launch holds the game folder's own lock.
rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
/usr/bin/lockf -k "$case_dir/game/.bridgeplay-rockstar-shim.lock" \
	sh -c 'sleep 2; cat "$1" > "$2"' sh "$case_dir/game/version.dll" "$case_dir/held" &
holder=$!
sleep 0.5
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
wait "$holder"
is "a launch waits for the game folder's lock too" "a mod loader" "$(cat "$case_dir/held" 2>/dev/null)"
fi

if part "ROCKSTAR_SHIM leaves the shim to a launch still using it"; then
rockstar_case
printf 'a mod loader\n' > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
# Another prefix of this macOS user holds its own mark on the game folder.
mark() { echo "$case_dir/game/.bridgeplay-rockstar-shim.$(id -u)-$(printf '%s' "$1" | cksum | cut -d ' ' -f 1).inuse"; }
/usr/bin/lockf -k "$(mark "$case_dir/other-data")" sleep 3 &
holder=$!
sleep 0.5
(umask 077; rockstar_launch waitforexitandrun "$case_dir/game/game.exe")
inuse=$(mark "$case_dir/data")
is "a launch that stages the shim marks the game folder in use, per user and prefix" "yes" \
	"$([ -f "$inuse" ] && echo yes || echo no)"
is "next to another prefix's mark of the same user" "no" \
	"$(grep -qF 'could not mark the game folder in use' "$case_dir/log" && echo yes || echo no)"
is "and its lock files and staged shim are readable by other macOS users" "-rw-r--r--|-rw-r--r--|-rw-r--r--" \
	"$(stat -f %Sp "$inuse")|$(stat -f %Sp "$case_dir/game/.bridgeplay-rockstar-shim.lock")|$(stat -f %Sp "$case_dir/game/version.dll")"
wait "$holder"
# Another macOS user's session is still running and holds its in-use file.
/usr/bin/lockf -k "$case_dir/game/.bridgeplay-rockstar-shim.4243.inuse" sleep 3 &
holder=$!
sleep 0.5
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "a launch without the key leaves the shim while another session uses it" "yes|a mod loader" \
	"$(cmp -s "$shim_src/version.dll" "$case_dir/game/version.dll" && echo yes || echo no)|$(cat "$case_dir/game/version.dll.bridgeplay-orig" 2>/dev/null)"
has "and says so" "another launch is using the version.dll in $case_dir/game, left alone" "$case_dir/log"
is "Social Club is the launch's own and is still cleaned" "no" "$([ -e "$social/version.dll" ] && echo yes || echo no)"
wait "$holder"
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "once that session ends the game's own version.dll is back" "a mod loader|no" \
	"$(cat "$case_dir/game/version.dll")|$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
rockstar_case
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
: > "$case_dir/game/.bridgeplay-rockstar-shim.4244.inuse"
chmod 000 "$case_dir/game/.bridgeplay-rockstar-shim.4244.inuse"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
chmod 600 "$case_dir/game/.bridgeplay-rockstar-shim.4244.inuse"
is "a mark that cannot be opened does not keep the shim in" "no" "$([ -e "$case_dir/game/version.dll" ] && echo yes || echo no)"
rockstar_case
/usr/bin/lockf -k "$(mark "$case_dir/data")" sleep 3 &
holder=$!
sleep 0.5
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
wait "$holder"
is "a mark a leftover process holds sends the launch to a second one" "no|1" \
	"$(grep -qF 'could not mark the game folder in use' "$case_dir/log" && echo yes || echo no)|$([ -f "$(mark "$case_dir/data" | sed 's/\.inuse$//')-2.inuse" ] && echo 1 || echo 0)"
rockstar_case
ln -s "$case_dir/outside-lock" "$case_dir/game/.bridgeplay-rockstar-shim.lock"
ln -s "$case_dir/outside-mark" "$(mark "$case_dir/data")"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "lock files that are links create nothing where they point" "no|no" \
	"$([ -e "$case_dir/outside-lock" ] && echo yes || echo no)|$([ -e "$case_dir/outside-mark" ] && echo yes || echo no)"
fi

if part "ROCKSTAR_SHIM removes a copy another engine staged"; then
rockstar_case
printf 'MZ older build rockstar-shim: CEF browser composites in process\n' > "$social/version.dll"
cp "$social/version.dll" "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "an older shim build is updated, not backed up" "yes|no" \
	"$(cmp -s "$shim_src/version.dll" "$case_dir/game/version.dll" && echo yes || echo no)|$([ -e "$case_dir/game/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
rockstar_case
printf 'MZ older build rockstar-shim: CEF browser composites in process\n' > "$social/version.dll"
cp "$social/version.dll" "$case_dir/game/version.dll"
rm -rf "$case_dir/engine/lib/notproton-backends/rockstar-shim"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "an engine without the shim removes the copy in Social Club" "no" "$([ -e "$social/version.dll" ] && echo yes || echo no)"
is "and the copy in the game folder" "no" "$([ -e "$case_dir/game/version.dll" ] && echo yes || echo no)"
rockstar_case
printf 'MZ older build rockstar-shim: CEF browser composites in process\n' > "$case_dir/game/version.dll"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "without the key an older shim build is removed" "no" "$([ -e "$case_dir/game/version.dll" ] && echo yes || echo no)"

rockstar_case
user_conf 'BACKEND=dxmt' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
is "off dxvk there is no DXVK dxgi to hand over" "<unset>" "$(got NOTPROTON_ROCKSTAR_DXGI)"
is "off dxvk the CEF fix is still staged" "yes" "$([ -e "$social/version.dll" ] && echo yes || echo no)"

rockstar_case
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch run "$case_dir/game/game.exe"
is "helpers (verb run) stage nothing" "no" "$([ -e "$social/version.dll" ] && echo yes || echo no)"
fi

if part "ROCKSTAR_SHIM next to an Unreal game's exe"; then
# Unreal's exe is in Gameface/Binaries/Win64 (GTA San Andreas DE's SanAndreas.exe).
rockstar_case
mkdir -p "$case_dir/game/Gameface/Binaries/Win64"
win64="$case_dir/game/Gameface/Binaries/Win64"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
# The shim does nothing in SanAndreas.exe, so that folder gets no version.dll.
is "no version.dll is staged next to an Unreal game's exe" "no" "$([ -e "$win64/version.dll" ] && echo yes || echo no)"
is "an Unreal game's exe gets no dxgx.dll beside it" "no" "$([ -e "$win64/dxgx.dll" ] && echo yes || echo no)"
# It imports dxgi.dll statically, so DXVK's dxgi is its dxgi.dll, native first.
is "DXVK's dxgi is staged as dxgi.dll next to an Unreal game's exe" "yes" \
	"$(cmp -s "$shim_src/dxgx.dll" "$win64/dxgi.dll" && echo yes || echo no)"
case "$(got WINEDLLOVERRIDES)" in *';dxgi=n,b'*) v=yes ;; *) v=no ;; esac
is "dxgi=n,b follows the backend's overrides" "yes" "$v"
is "the game folder's root gets no dxgi.dll" "no" "$([ -e "$case_dir/game/dxgi.dll" ] && echo yes || echo no)"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "without the key the copy leaves the Unreal folder" "no" "$([ -e "$win64/version.dll" ] && echo yes || echo no)"
is "and so does DXVK's dxgi.dll" "no" "$([ -e "$win64/dxgi.dll" ] && echo yes || echo no)"
case "$(got WINEDLLOVERRIDES)" in *dxgi=n*) v=yes ;; *) v=no ;; esac
is "and dxgi=n,b is not added" "no" "$v"

# Off dxvk there is no DXVK dxgi to stage.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
user_conf 'BACKEND=dxmt' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "off dxvk the Unreal folder gets no dxgi.dll" "no" "$([ -e "$win64/dxgi.dll" ] && echo yes || echo no)"
is "and says nothing about one" "0" "$(grep -c "DXVK's dxgi staged" "$case_dir/log" || true)"

# Switching away from dxvk with the key still on takes DXVK's dxgi.dll out again, though this
# launch holds its own in-use mark, and puts the user's own one back.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'user dxgi' > "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
user_conf 'BACKEND=dxmt' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "off dxvk with the key on the user's dxgi.dll is back" "user dxgi|no" \
	"$(cat "$win64/dxgi.dll" 2>/dev/null)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)"
is "and the staged note goes with it" "no" "$([ -e "$win64/dxgi.dll.bridgeplay-staged" ] && echo yes || echo no)"

# A dxgi.dll of the user's own is backed up, then put back; a stale one left over after a
# backup was made is left alone and not loaded first.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'user dxgi' > "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "the Unreal folder's own dxgi.dll is backed up and DXVK's staged" "yes|user dxgi" \
	"$(cmp -s "$shim_src/dxgx.dll" "$win64/dxgi.dll" && echo yes || echo no)|$(cat "$win64/dxgi.dll.bridgeplay-orig" 2>/dev/null)"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "a second launch keeps both" "yes|user dxgi" \
	"$(cmp -s "$shim_src/dxgx.dll" "$win64/dxgi.dll" && echo yes || echo no)|$(cat "$win64/dxgi.dll.bridgeplay-orig" 2>/dev/null)"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "without the key the Unreal folder's own dxgi.dll is put back" "user dxgi|no" \
	"$(cat "$win64/dxgi.dll" 2>/dev/null)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)"

rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'user dxgi' > "$win64/dxgi.dll"
printf 'older user dxgi' > "$win64/dxgi.dll.bridgeplay-orig"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "with its own dxgi.dll and a backup both are left alone" "user dxgi|older user dxgi" \
	"$(cat "$win64/dxgi.dll")|$(cat "$win64/dxgi.dll.bridgeplay-orig")"
case "$(got WINEDLLOVERRIDES)" in *dxgi=n*) v=yes ;; *) v=no ;; esac
is "and the user's dxgi.dll is not loaded first" "no" "$v"

# A mod loader's version.dll in the Unreal folder stays in place and keeps loading.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'a mod loader' > "$win64/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "the Unreal folder's own version.dll is left in place" "a mod loader|no" \
	"$(cat "$win64/version.dll" 2>/dev/null)|$([ -e "$win64/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
# A shim an earlier build staged there comes out, and the mod loader it set aside goes back.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'a mod loader' > "$win64/version.dll.bridgeplay-orig"
cp "$shim_src/version.dll" "$win64/version.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "an earlier build's shim in the Unreal folder gives way to the mod loader" "a mod loader|no" \
	"$(cat "$win64/version.dll" 2>/dev/null)|$([ -e "$win64/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
fi

if part "ROCKSTAR_SHIM knows its own dxgi.dll by the note"; then
# DXVK's dxgi.dll is known as staged by its noted sha256: on an engine without the shim it
# comes out and the user's own goes back.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'user dxgi' > "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "the staged dxgi.dll's sha256 is noted" "$(/usr/bin/shasum -a 256 "$shim_src/dxgx.dll" | cut -d ' ' -f 1)" \
	"$(cat "$win64/dxgi.dll.bridgeplay-staged" 2>/dev/null)"
rm -rf "$case_dir/engine/lib/notproton-backends/rockstar-shim"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "on an engine without the shim DXVK's dxgi.dll comes out and the user's is back" "user dxgi|no|no" \
	"$(cat "$win64/dxgi.dll" 2>/dev/null)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)|$([ -e "$win64/dxgi.dll.bridgeplay-staged" ] && echo yes || echo no)"
# After an engine update changes dxgx.dll, the old copy is still ours: replaced, not set aside.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
printf 'newer dxvk dxgi' > "$shim_src/dxgx.dll"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "an engine update's dxgx.dll replaces the old staged copy" "newer dxvk dxgi|no" \
	"$(cat "$win64/dxgi.dll" 2>/dev/null)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "and without the key nothing of ours is left" "no|no|no" \
	"$([ -e "$win64/dxgi.dll" ] && echo yes || echo no)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)|$([ -e "$win64/dxgi.dll.bridgeplay-staged" ] && echo yes || echo no)"
# The same DXVK release copied there by hand has no note, so it is the player's: set aside
# while the key is on and put back after.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
cp "$shim_src/dxgx.dll" "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "a hand-copied DXVK dxgi.dll is set aside, not taken as ours" "yes" \
	"$(cmp -s "$shim_src/dxgx.dll" "$win64/dxgi.dll.bridgeplay-orig" && echo yes || echo no)"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "and without the key it is back, not deleted" "yes|no" \
	"$(cmp -s "$shim_src/dxgx.dll" "$win64/dxgi.dll" && echo yes || echo no)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)"
# A link another user put at the note's name is replaced, never written through, and a note
# this user cannot write is still updated.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'keep me' > "$case_dir/victim"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
rm "$win64/dxgi.dll.bridgeplay-staged"
ln -s "$case_dir/victim" "$win64/dxgi.dll.bridgeplay-staged"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "a linked note's target is untouched" "keep me" "$(cat "$case_dir/victim")"
is "and the note is a file of its own" "file" "$([ -f "$win64/dxgi.dll.bridgeplay-staged" ] && [ ! -L "$win64/dxgi.dll.bridgeplay-staged" ] && echo file || echo other)"
chmod 444 "$win64/dxgi.dll.bridgeplay-staged"
printf 'newer dxvk dxgi' > "$shim_src/dxgx.dll"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "a read-only note is updated with the new copy" "$(/usr/bin/shasum -a 256 "$shim_src/dxgx.dll" | cut -d ' ' -f 1)" \
	"$(cat "$win64/dxgi.dll.bridgeplay-staged")"

# A note that cannot be replaced leaves the staged copy and the backup as they were, both
# still known, and a copy that cannot be removed keeps its note.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'user dxgi' > "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
printf 'newer dxvk dxgi' > "$shim_src/dxgx.dll"
chmod +a "everyone deny delete" "$win64/dxgi.dll.bridgeplay-staged"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
chmod -a "everyone deny delete" "$win64/dxgi.dll.bridgeplay-staged"
is "an unnotable update leaves the staged copy and the backup" "backend rockstar-shim/x86_64-windows/dxgx.dll|user dxgi" \
	"$(cat "$win64/dxgi.dll" 2>/dev/null)|$(cat "$win64/dxgi.dll.bridgeplay-orig" 2>/dev/null)"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
chmod +a "everyone deny delete" "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
chmod -a "everyone deny delete" "$win64/dxgi.dll"
is "a copy that could not be removed keeps its note" "yes" "$([ -f "$win64/dxgi.dll.bridgeplay-staged" ] && echo yes || echo no)"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "and comes out on a later launch, the player's back" "user dxgi|no|no" \
	"$(cat "$win64/dxgi.dll" 2>/dev/null)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)|$([ -e "$win64/dxgi.dll.bridgeplay-staged" ] && echo yes || echo no)"

# A note that cannot be removed never comes to name the player's file: a player's copy of the
# old DXVK release stays in its backup until the note can go, then comes back and stays.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
cp "$shim_src/dxgx.dll" "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
printf 'newer dxvk dxgi' > "$shim_src/dxgx.dll"
chmod +a "everyone deny delete" "$win64/dxgi.dll.bridgeplay-staged"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "while the note stays the player's copy stays in its backup" "yes|yes" \
	"$([ -e "$win64/dxgi.dll" ] && echo yes || echo no)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)"
chmod -a "everyone deny delete" "$win64/dxgi.dll.bridgeplay-staged"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "then it is back for good, with no note" "old dxvk|no|no" \
	"$(LC_ALL=C grep -q newer "$win64/dxgi.dll" 2>/dev/null && echo new || echo old) dxvk|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)|$([ -e "$win64/dxgi.dll.bridgeplay-staged" ] && echo yes || echo no)"
is "and is still there" "yes" "$([ -f "$win64/dxgi.dll" ] && echo yes || echo no)"

# A folder at the note's name: nothing is staged and the player's dxgi.dll stays in place.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64/dxgi.dll.bridgeplay-staged"
printf 'user dxgi' > "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "a folder at the note's name stages nothing and leaves the player's dxgi.dll" "user dxgi|no" \
	"$(cat "$win64/dxgi.dll" 2>/dev/null)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)"
is "and the folder is left empty" "" "$(ls "$win64/dxgi.dll.bridgeplay-staged")"
fi

if part "ROCKSTAR_SHIM killed while staging dxgi.dll"; then
# A launch killed just before or just after staging DXVK's dxgi leaves nothing unknown: the
# next launch stages it, and one without the key puts the player's dxgi.dll back.
real_stage=$(printf '%s\n' "$functions" | sed -n '/^stage_backend_file() {$/,/^}$/p' | sed '1s/^stage_backend_file/real_stage_backend_file/')
for when in before after; do
	case "$when" in
		# The folders run in a subshell: the kill takes it and the launch's shell together.
		before) hook='case "$2" in */Win64/dxgi.dll) perl -e "kill 9, getppid(), \$ARGV[0]" $$ ;; esac; real_stage_backend_file "$@"' ;;
		after) hook='real_stage_backend_file "$@"; case "$2" in */Win64/dxgi.dll) perl -e "kill 9, getppid(), \$ARGV[0]" $$ ;; esac' ;;
	esac
	for next in key no-key; do
		rockstar_case
		win64="$case_dir/game/Gameface/Binaries/Win64"
		mkdir -p "$win64"
		printf 'user dxgi' > "$win64/dxgi.dll"
		user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
		# In a subshell: the killed launch's own "ran to the end" failure is expected.
		# shellcheck disable=SC2030 # the change is meant to stay in the subshell
		(functions="$functions
$real_stage
stage_backend_file() { $hook; }"
			rockstar_launch waitforexitandrun "$win64/SanAndreas.exe") > /dev/null 2>&1
		is "a launch killed $when staging dxgi.dll keeps the player's in its backup ($next)" "user dxgi" \
			"$(cat "$win64/dxgi.dll.bridgeplay-orig" 2>/dev/null)"
		if [ "$next" = key ]; then
			rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
			is "then a launch stages DXVK's dxgi.dll and keeps the backup ($when)" "yes|user dxgi" \
				"$(cmp -s "$shim_src/dxgx.dll" "$win64/dxgi.dll" && echo yes || echo no)|$(cat "$win64/dxgi.dll.bridgeplay-orig" 2>/dev/null)"
		fi
		user_conf 'BACKEND=dxvk'
		rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
		is "and without the key the player's dxgi.dll is back ($when, $next)" "user dxgi|no|no" \
			"$(cat "$win64/dxgi.dll" 2>/dev/null)|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)|$([ -e "$win64/dxgi.dll.bridgeplay-staged" ] && echo yes || echo no)"
	done
done
fi

if part "ROCKSTAR_SHIM leaves the player's dxgi.dll, and other sessions'"; then
# A dxgi.dll the user put over the staged one is theirs.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
printf 'reshade' > "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "a dxgi.dll put over the staged one stays" "reshade|no" \
	"$(cat "$win64/dxgi.dll" 2>/dev/null)|$([ -e "$win64/dxgi.dll.bridgeplay-staged" ] && echo yes || echo no)"

# The Unreal folder is under the game folder's in-use marks: a launch of another macOS user
# still running leaves its shim and the backup alone.
rockstar_case
win64="$case_dir/game/Gameface/Binaries/Win64"
mkdir -p "$win64"
printf 'a mod loader' > "$win64/version.dll"
printf 'user dxgi' > "$win64/dxgi.dll"
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "DXVK's dxgi.dll is readable by other macOS users" "-rw-r--r--" "$(stat -f %Sp "$win64/dxgi.dll")"
is "and so is its note" "-rw-r--r--" "$(stat -f %Sp "$win64/dxgi.dll.bridgeplay-staged")"
/usr/bin/lockf -k "$case_dir/game/.bridgeplay-rockstar-shim.4243.inuse" sleep 3 &
holder=$!
sleep 0.5
user_conf 'BACKEND=dxvk'
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
has "a launch without the key says another session uses the Unreal folder" "another launch is using the dxgi.dll in $win64, left alone" "$case_dir/log"
is "and leaves DXVK's dxgi.dll and the backup" "yes|user dxgi" \
	"$(cmp -s "$shim_src/dxgx.dll" "$win64/dxgi.dll" && echo yes || echo no)|$(cat "$win64/dxgi.dll.bridgeplay-orig" 2>/dev/null)"
wait "$holder"
rockstar_launch waitforexitandrun "$win64/SanAndreas.exe"
is "the mod loader stays throughout" "a mod loader|no" \
	"$(cat "$win64/version.dll")|$([ -e "$win64/version.dll.bridgeplay-orig" ] && echo yes || echo no)"
is "once that session ends its own dxgi.dll is back" "user dxgi|no" \
	"$(cat "$win64/dxgi.dll")|$([ -e "$win64/dxgi.dll.bridgeplay-orig" ] && echo yes || echo no)"

# The shipped San Andreas conf, as it is, with the game's real exe path.
sa_conf="$(dirname "$SRC")/../../gamefixes/1547000.conf"
if [ -f "$sa_conf" ]; then
	rockstar_case
	mkdir -p "$case_dir/game/Gameface/Binaries/Win64"
	cp "$sa_conf" "$case_dir/support/gamefixes-default/4242.conf"
	rockstar_launch waitforexitandrun "$case_dir/game/Gameface/Binaries/Win64/SanAndreas.exe"
	is "gamefixes/1547000.conf selects dxvk" "dxvk" "$(got backend)"
	is "gamefixes/1547000.conf stages no version.dll next to SanAndreas.exe" "no" \
		"$([ -e "$case_dir/game/Gameface/Binaries/Win64/version.dll" ] && echo yes || echo no)"
	is "gamefixes/1547000.conf stages the shim next to Social Club" "yes" \
		"$(cmp -s "$shim_src/version.dll" "$social/version.dll" && echo yes || echo no)"
	is "gamefixes/1547000.conf stages DXVK's dxgi.dll next to SanAndreas.exe" "yes" \
		"$(cmp -s "$shim_src/dxgx.dll" "$case_dir/game/Gameface/Binaries/Win64/dxgi.dll" && echo yes || echo no)"
	case "$(got WINEDLLOVERRIDES)" in *';dxgi=n,b'*) v=yes ;; *) v=no ;; esac
	is "gamefixes/1547000.conf adds dxgi=n,b" "yes" "$v"
fi

new_case
full_engine
user_conf 'BACKEND=dxvk' 'ROCKSTAR_SHIM=1'
rockstar_launch waitforexitandrun "$case_dir/game/game.exe"
has "an engine without rockstar-shim says so" "rockstar-shim: not in this engine" "$case_dir/log"
case "$(got WINEDLLOVERRIDES)" in *version=*) v=yes ;; *) v=no ;; esac
is "and adds no override" "no" "$v"
fi

if part "INT2E_SHIM stages int2e-shim/ into system32 and restores stock when off"; then
int2e_case() {
	new_case
	full_engine
	engine int2e-shim/x86_64-windows/version.dll
	printf 'stock x86_64-windows version\n' > "$case_dir/engine/lib/wine/x86_64-windows/version.dll"
	printf 'stock x86_64-windows version\n' > "$case_dir/data/pfx/drive_c/windows/system32/version.dll"
	int2e_src="$case_dir/engine/lib/notproton-backends/int2e-shim/x86_64-windows/version.dll"
	printf 'MZ this build int2e-shim: VEH active\n' > "$int2e_src"
}
int2e_case
user_conf 'BACKEND=dxmt' 'INT2E_SHIM=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "INT2E_SHIM=1 stages version.dll into system32" "yes" \
	"$(cmp -s "$int2e_src" "$case_dir/data/pfx/drive_c/windows/system32/version.dll" && echo yes || echo no)"
case "$(got WINEDLLOVERRIDES)" in *';version=n,b'*) v=yes ;; *) v=no ;; esac
is "INT2E_SHIM=1 adds version=n,b" "yes" "$v"
case "$(got WINEDLLOVERRIDES)" in *'version=b'*) v=yes ;; *) v=no ;; esac
is "int2e-shim is not treated as a backend DLL" "no" "$v"

user_conf 'BACKEND=dxmt'
launch waitforexitandrun "$case_dir/game/game.exe"
is "without INT2E_SHIM stock version.dll is restored" "stock x86_64-windows version" \
	"$(sys system32 version)"

int2e_case
user_conf 'BACKEND=dxmt' 'INT2E_SHIM=1'
launch waitforexitandrun "$case_dir/game/game.exe"
rm -f "$case_dir/engine/lib/wine/x86_64-windows/version.dll"
user_conf 'BACKEND=dxmt'
launch waitforexitandrun "$case_dir/game/game.exe"
is "without stock version.dll staged int2e-shim stays in system32" "yes" \
	"$(cmp -s "$int2e_src" "$case_dir/data/pfx/drive_c/windows/system32/version.dll" && echo yes || echo no)"
has "missing stock version.dll logs reason" \
	"int2e-shim: no stock version.dll in this engine, the staged copy is left in system32" "$case_dir/log"

int2e_case
user_conf 'BACKEND=dxmt' 'INT2E_SHIM=1'
launch waitforexitandrun "$case_dir/game/game.exe"
user_conf 'BACKEND=dxmt' 'ROCKSTAR_SHIM=1' 'INT2E_SHIM=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "ROCKSTAR_SHIM=1 skips int2e-shim and restores stock version.dll" "stock x86_64-windows version" \
	"$(sys system32 version)"
has "ROCKSTAR_SHIM=1 logs skipped int2e-shim" \
	"int2e-shim: skipped because ROCKSTAR_SHIM=1" "$case_dir/log"

int2e_case
rm -f "$case_dir/engine/lib/wine/x86_64-windows/version.dll"
user_conf 'BACKEND=dxmt' 'INT2E_SHIM=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "int2e-shim requires a restorable stock copy before staging" "stock x86_64-windows version" \
	"$(sys system32 version)"

int2e_case
user_conf 'BACKEND=dxmt' 'INT2E_SHIM=1'
launch waitforexitandrun "$case_dir/game/game.exe"
rm -f "$int2e_src"
launch waitforexitandrun "$case_dir/game/game.exe"
is "switching to an engine without int2e-shim restores stock version.dll" "stock x86_64-windows version" \
	"$(sys system32 version)"

int2e_case
printf 'custom native version\n' > "$case_dir/data/pfx/drive_c/windows/system32/version.dll"
user_conf 'BACKEND=dxmt' 'INT2E_SHIM=1'
launch waitforexitandrun "$case_dir/game/game.exe"
is "custom system32 version.dll is left untouched" "custom native version" "$(sys system32 version)"
has "custom system32 version.dll logs reason" "int2e-shim: system32/version.dll is not Wine's builtin, left alone" "$case_dir/log"

int2e_case
user_conf 'BACKEND=dxmt' 'INT2E_SHIM=2'
launch waitforexitandrun "$case_dir/game/game.exe"
has "invalid INT2E_SHIM value is rejected" "rejected INT2E_SHIM: not 0 or 1" "$case_dir/log"
is "invalid INT2E_SHIM keeps stock version.dll" "stock x86_64-windows version" "$(sys system32 version)"

cpm2_conf="$(dirname "$SRC")/../../gamefixes/4252340.conf"
if [ -f "$cpm2_conf" ]; then
	int2e_case
	cp "$cpm2_conf" "$case_dir/support/gamefixes-default/4242.conf"
	launch waitforexitandrun "$case_dir/game/game.exe"
	is "gamefixes/4252340.conf selects dxmt" "dxmt" "$(got backend)"
	is "gamefixes/4252340.conf stages int2e-shim" "yes" \
		"$(cmp -s "$int2e_src" "$case_dir/data/pfx/drive_c/windows/system32/version.dll" && echo yes || echo no)"
fi
fi
if part "seed"; then
seed_functions=""
for name in gameseed_log gameseed_path_ok gameseed_parse gameseed_target_state gameseed_write seed_game_files; do
	body=$(sed -n "/^$name() {\$/,/^}\$/p" "$SRC")
	[ -n "$body" ] || { echo "FAIL: $name not found in $SRC"; exit 1; }
	seed_functions="$seed_functions
$body"
done
shipped_seed="$(dirname "$0")/../../gamefixes/24810.seed"
kw="AppData/Roaming/Command & Conquer 3 Kane's Wrath/Profiles"
# A prefix with the steamuser profile, a support folder and a seed for app 4242 (SEED, or the shipped one).
seed_case() {
	seed_dir=$(mktemp -d "$work/seed.XXXXXX")
	mkdir -p "$seed_dir/support/gamefixes-default" "$seed_dir/pfx/drive_c/users/steamuser/AppData/Roaming"
	: > "$seed_dir/log"
	if [ "$#" -eq 0 ]; then cp "$shipped_seed" "$seed_dir/support/gamefixes-default/4242.seed"
	else printf '%s\n' "$@" > "$seed_dir/support/gamefixes-default/4242.seed"; fi
}
profile() { printf '%s' "$seed_dir/pfx/drive_c/users/steamuser/$1"; }
# Runs seed_game_files with VERB (default the game launch) and prints the sentinels after it.
seed_run() {
	env -i PATH="${SEED_PATH:-}$PATH" seed_functions="$seed_functions" verb="${1:-waitforexitandrun}" app_id="${2-4242}" \
		log="$seed_dir/log" np_support="$seed_dir/support" WINEPREFIX="$seed_dir/pfx" \
		sh -ec 'path=P dir=D mode=M line=L tmp=T target=G kept=K seed=S seed_scratch=SC
			eval "$seed_functions"; seed_game_files; echo "rc=$?"
			echo "$path$dir$mode$line$tmp$target$kept$seed$seed_scratch"' > "$seed_dir/out" 2>&1 \
		|| bad "seed_game_files ran to the end" "exit 0" "$(cat "$seed_dir/out")"
}
written() { find "$seed_dir/pfx/drive_c/users/steamuser" -type f | sed "s|$seed_dir/pfx/drive_c/users/steamuser/||" | LC_ALL=C sort | tr '\n' ';'; }
hexof() { od -An -tx1 "$1" | tr -d ' \n'; }

seed_case
seed_run
is "a new player gets the shipped profile" \
	"$kw/Player/Options.ini;$kw/directory.ini;" "$(written)"
is "and directory.ini is the game's encoding, LF lines, a blank line at the end" \
	"$(printf 'P_00r_00o_00f_00i_00l_00e_00s_00_3D_00P_00l_00a_00y_00e_00r_00\nC_00u_00r_00r_00e_00n_00t_00P_00r_00o_00f_00i_00l_00e_00_3D_00P_00l_00a_00y_00e_00r_00\n\n' | od -An -tx1 | tr -d ' \n')" \
	"$(hexof "$(profile "$kw/directory.ini")")"
is "and Options.ini is one CRLF line" "$(printf 'IdealStaticGameLOD = UltraHigh\r\n' | od -An -tx1 | tr -d ' \n')" \
	"$(hexof "$(profile "$kw/Player/Options.ini")")"
has "and the log names both" "gamefix: seed: wrote $kw/directory.ini" "$seed_dir/log"
is "and writes directory.ini, the file that decides, last" "$kw/Player/Options.ini
$kw/directory.ini" "$(sed -n 's/^gamefix: seed: wrote //p' "$seed_dir/log")"
has "both" "gamefix: seed: wrote $kw/Player/Options.ini" "$seed_dir/log"
is "and no variable of the launch changed" "rc=0
PDMLTGKSSC" "$(cat "$seed_dir/out")"
is "and no temporary file is left" "" "$(find "$seed_dir/pfx" -name '*.bridgeplay-seed.*')"

seed_run
has "a second launch finds the game's files and writes nothing" "the game's own $kw/directory.ini is there, nothing seeded" "$seed_dir/log"

seed_case
mkdir -p "$(profile "$kw")"; : > "$(profile "$kw/directory.ini")"
seed_run
is "an empty directory.ini, left by a first start that went black, is seeded over" \
	"$kw/Player/Options.ini;$kw/directory.ini;" "$(written)"
if [ -s "$(profile "$kw/directory.ini")" ]; then ok "and now holds the profile"; else bad "and now holds the profile" "non-empty" "empty"; fi

seed_case
mkdir -p "$(profile "$kw/deteego")"; printf 'mine\n' > "$(profile "$kw/directory.ini")"
seed_run
is "a player's own directory.ini keeps the seed out entirely" "$kw/directory.ini;" "$(written)"
is "and stays as it was" "mine" "$(cat "$(profile "$kw/directory.ini")")"
has "and the log says why" "the game's own $kw/directory.ini is there, nothing seeded" "$seed_dir/log"

seed_case
mkdir -p "$(profile "$kw/Player")"; printf 'Resolution = 1 1\r\n' > "$(profile "$kw/Player/Options.ini")"
seed_run
is "a profile restored without directory.ini gets one (Steam Cloud keeps no directory.ini)" \
	"$kw/Player/Options.ini;$kw/directory.ini;" "$(written)"
is "and its own Options.ini is kept" "$(printf 'Resolution = 1 1\r\n' | od -An -tx1 | tr -d ' \n')" \
	"$(hexof "$(profile "$kw/Player/Options.ini")")"
has "and the log says so" "kept the game's own $kw/Player/Options.ini" "$seed_dir/log"
has "and names what it wrote" "wrote $kw/directory.ini" "$seed_dir/log"
lacks "and does not claim to have written the kept one" "wrote $kw/Player/Options.ini" "$seed_dir/log"

seed_case '[lf] first.ini' '|one' '[lf] second.ini' '|two' '[lf] third.ini' '|three'
printf 'mine\n' > "$(profile second.ini)"
seed_run
is "only the first file decides: a later one with data is kept and the rest written" "first.ini;second.ini;third.ini;" "$(written)"
is "and the kept one is unchanged" "mine" "$(cat "$(profile second.ini)")"
is "and the others are seeded" "one three" "$(cat "$(profile first.ini)") $(cat "$(profile third.ini)")"

seed_case '[lf] first.ini' '|one' '[lf] second.ini' '|two'
printf 'mine\n' > "$(profile first.ini)"
seed_run
is "a first file with data keeps every later missing file out" "first.ini;" "$(written)"

seed_case '[lf] first.ini' '|one' '[lf] second.ini' '|two'
: > "$(profile first.ini)"; printf 'mine\n' > "$(profile second.ini)"
seed_run
is "an empty first file does not decide" "one" "$(cat "$(profile first.ini)")"
is "while a later file with data is still kept" "mine" "$(cat "$(profile second.ini)")"

seed_case
seed_run run
is "helpers seed nothing" "" "$(written)"
seed_run waitforexitandrun 4243
is "a game without a seed gets nothing" "" "$(written)"
is "and no seed line in the log" "" "$(cat "$seed_dir/log")"
seed_run waitforexitandrun ''
is "nor does an empty app id" "" "$(written)"
seed_run waitforexitandrun ../gamefixes-default/4242
is "nor an app id that is a path to another seed" "" "$(written)"

seed_case
mkdir -p "$(profile "$kw")"; ln -s /nonexistent "$(profile "$kw/directory.ini")"
seed_run
is "a link in a target's place is never written, the other files still are" "$kw/Player/Options.ini;" "$(written)"
has "and is logged" "$kw/directory.ini is a link, a folder or outside the profile, left alone" "$seed_dir/log"
is "and the link is left alone" "/nonexistent" "$(readlink "$(profile "$kw/directory.ini")")"

seed_case
mkdir -p "$(profile "$kw/directory.ini")"
seed_run
is "so is a folder in a target's place" "$kw/Player/Options.ini;" "$(written)"
has "and is logged" "$kw/directory.ini is a link, a folder or outside the profile, left alone" "$seed_dir/log"

seed_case
mkdir -p "$(profile "$kw")"; : > "$(profile "$kw/Player")"
seed_run
is "so is a file where a folder has to go" "$kw/Player;" "$(written)"
has "and it is refused as unsafe, not tried" "$kw/Player/Options.ini is a link, a folder or outside the profile, left alone" "$seed_dir/log"

seed_case
mkdir -p "$seed_dir/outside" "$(profile "AppData/Roaming")"
ln -s "$seed_dir/outside" "$(profile "AppData/Roaming/Command & Conquer 3 Kane's Wrath")"
seed_run
is "nothing is written through a folder that leads out of the profile" "" "$(find "$seed_dir/outside" -type f)"
has "and each file is logged" "$kw/Player/Options.ini is a link, a folder or outside the profile, left alone" "$seed_dir/log"
has "each" "$kw/directory.ini is a link, a folder or outside the profile, left alone" "$seed_dir/log"

seed_case '[lf] first.ini' '|one' '[lf] Linked/second.ini' '|two' '[lf] third.ini' '|three'
mkdir -p "$seed_dir/outside"; ln -s "$seed_dir/outside" "$(profile Linked)"
seed_run
is "an entry that leads out of the profile is skipped, the rest are written" "third.ini;" "$(written)"
is "and nothing is written outside" "" "$(find "$seed_dir/outside" -type f)"
has "and the first file waits, as after a failed write" "left first.ini out so the next launch tries again" "$seed_dir/log"
rm "$(profile Linked)"
seed_run
is "a launch after the link is gone fills in the rest" "Linked/second.ini;first.ini;third.ini;" "$(written)"

seed_case '[crlf] Documents/Command and Conquer Generals Data/Options.ini' '|IdealStaticGameLOD = High'
mkdir -p "$seed_dir/macdocs"; rm -rf "$(profile Documents)"; ln -s "$seed_dir/macdocs" "$(profile Documents)"
seed_run
is "a Documents folder linked out to the Mac is never written to" "" "$(find "$seed_dir/macdocs" -type f)"
has "and the log names the file" "Documents/Command and Conquer Generals Data/Options.ini is a link, a folder or outside the profile, left alone" "$seed_dir/log"
if grep -q '^rc=0$' "$seed_dir/out"; then ok "and the launch goes on"; else bad "and the launch goes on" "rc=0" "$(cat "$seed_dir/out")"; fi

seed_case
mkdir -p "$(profile "Elsewhere")"
ln -s "../../Elsewhere" "$(profile "AppData/Roaming/Command & Conquer 3 Kane's Wrath")"
seed_run
is "a link that stays inside the profile is followed" \
	"Elsewhere/Profiles/Player/Options.ini;Elsewhere/Profiles/directory.ini;" "$(written)"

seed_case
mkdir -p "$(profile "$kw")"; chmod 555 "$(profile "$kw")"
seed_run
has "a folder it cannot write to is logged" "could not write $kw/Player/Options.ini" "$seed_dir/log"
has "and the first file is left out for the next launch" "left $kw/directory.ini out so the next launch tries again" "$seed_dir/log"
if grep -q '^rc=0$' "$seed_dir/out"; then ok "and the launch goes on"; else bad "and the launch goes on" "rc=0" "$(cat "$seed_dir/out")"; fi
is "and no temporary file is left" "" "$(find "$seed_dir/pfx" -name '*.bridgeplay-seed.*' 2>/dev/null)"
chmod 755 "$(profile "$kw")"
seed_run
is "once the folder is writable, the next launch writes both" \
	"$kw/Player/Options.ini;$kw/directory.ini;" "$(written)"
is "and writes the first file last" "$kw/Player/Options.ini
$kw/directory.ini" "$(sed -n 's/^gamefix: seed: wrote //p' "$seed_dir/log")"

seed_case
mkdir -p "$work/failmv"
printf '#!/bin/sh\nexit 1\n' > "$work/failmv/mv"; chmod +x "$work/failmv/mv"
cp "$work/failmv/mv" "$work/failmv/ln"
(SEED_PATH="$work/failmv:"; seed_run)
has "a file that cannot be put in place is logged" "could not write $kw/Player/Options.ini" "$seed_dir/log"
is "and its temporary file is removed" "" "$(find "$seed_dir/pfx" -name '*.bridgeplay-seed.*')"
is "and nothing is written, so the first file can't block a retry" "" "$(written)"
seed_run
is "the next launch, with mv working, writes both" "$kw/Player/Options.ini;$kw/directory.ini;" "$(written)"

seed_case
mkdir -p "$work/latefile" "$(profile "$kw/Player")"
# This ln first writes the target, as another writer between the check and the write would.
printf '#!/bin/sh\nprintf "mine\\r\\n" > "$2"\nexec /bin/ln "$@"\n' > "$work/latefile/ln"; chmod +x "$work/latefile/ln"
(SEED_PATH="$work/latefile:"; seed_run)
is "a file that appears between the check and the write is never replaced" "mine" "$(tr -d '\r' < "$(profile "$kw/Player/Options.ini")")"
has "and the write is logged as failed" "could not write $kw/Player/Options.ini" "$seed_dir/log"
has "and the first file waits" "left $kw/directory.ini out so the next launch tries again" "$seed_dir/log"
is "and no temporary file is left" "" "$(find "$seed_dir/pfx" -name '*.bridgeplay-seed.*')"

seed_case
mkdir -p "$work/appears" "$(profile "$kw/Player")"
# mktemp runs after the check and before the write: this one first restores the file, as Steam
# Cloud would. The check saw it missing, so the write may only add it, never replace it.
printf '#!/bin/sh\ncase "$1" in *Player/*) printf "restored\\r\\n" > "${1%%/*}/Options.ini" ;; esac\nexec /usr/bin/mktemp "$@"\n' > "$work/appears/mktemp"
chmod +x "$work/appears/mktemp"
(SEED_PATH="$work/appears:"; seed_run)
is "a file restored after the check is never replaced" "restored" "$(tr -d '\r' < "$(profile "$kw/Player/Options.ini")")"
has "and the write is logged as failed" "could not write $kw/Player/Options.ini" "$seed_dir/log"

seed_case
mkdir -p "$(profile "$kw/Player")"; : > "$(profile "$kw/Player/Options.ini")"
mkdir -p "$work/noln"; printf '#!/bin/sh\nexit 1\n' > "$work/noln/ln"; chmod +x "$work/noln/ln"
(SEED_PATH="$work/noln:"; seed_run)
is "an empty file is filled in with mv, not ln" "IdealStaticGameLOD = UltraHigh" "$(tr -d '\r' < "$(profile "$kw/Player/Options.ini")")"

seed_case '[lf] first.ini' '|one' '[lf] sub/second.ini' '|two' '[lf] third.ini' '|three'
mkdir -p "$(profile sub)"; chmod 555 "$(profile sub)"
seed_run
is "a later file that fails leaves the first one out but writes the rest" "third.ini;" "$(written)"
has "and says so" "left first.ini out so the next launch tries again" "$seed_dir/log"
chmod 755 "$(profile sub)"
seed_run
is "and the next launch fills in the rest" "first.ini;sub/second.ini;third.ini;" "$(written)"
is "without touching what it wrote before" "three" "$(cat "$(profile third.ini)")"

seed_case
mkdir -p "$work/failmktemp"
printf '#!/bin/sh\nexit 1\n' > "$work/failmktemp/mktemp"; chmod +x "$work/failmktemp/mktemp"
(SEED_PATH="$work/failmktemp:"; seed_run)
has "a temporary file that can't be made is logged" "could not write $kw/Player/Options.ini" "$seed_dir/log"
is "and nothing is written" "" "$(written)"
if grep -q '^rc=0$' "$seed_dir/out"; then ok "and the launch goes on"; else bad "and the launch goes on" "rc=0" "$(cat "$seed_dir/out")"; fi

seed_case
mkdir -p "$(profile "$kw/Player")"
outside_file=$(mktemp "$work/outside-seed.XXXXXX"); printf 'keep me\n' > "$outside_file"
ln -s "$outside_file" "$(profile "$kw/Player/Options.ini.old")"
seed_run
is "a link beside the target is left alone" "keep me" "$(cat "$outside_file")"
is "and the profile is seeded" "IdealStaticGameLOD = UltraHigh" "$(tr -d '\r' < "$(profile "$kw/Player/Options.ini")")"
is "the temporary file is made by mktemp" "1" \
	"$(sed -n '/^gameseed_write() {$/,/^}$/p' "$SRC" | grep -c 'gameseed_tmp=$(mktemp ')"

seed_case
(umask 022; seed_run)
is "a written file gets the usual permissions, not mktemp's 0600" "644" \
	"$(stat -f %Lp "$(profile "$kw/Player/Options.ini")")"

seed_case
rm -rf "$seed_dir/pfx/drive_c/users/steamuser"
seed_run
has "a prefix without steamuser is logged" "no steamuser profile, nothing seeded" "$seed_dir/log"

seed_case
mkdir -p "$seed_dir/elsewhere/AppData/Roaming"
rm -rf "$seed_dir/pfx/drive_c/users/steamuser"; ln -s "$seed_dir/elsewhere" "$seed_dir/pfx/drive_c/users/steamuser"
seed_run
is "a steamuser linked out of the prefix gets nothing" "" "$(find "$seed_dir/elsewhere" -type f)"
has "and says so" "the steamuser profile leads outside the prefix, nothing seeded" "$seed_dir/log"
if grep -q '^rc=0$' "$seed_dir/out"; then ok "and the launch goes on"; else bad "and the launch goes on" "rc=0" "$(cat "$seed_dir/out")"; fi

seed_case
mkdir -p "$seed_dir/pfx/drive_c/users/crossover"
mv "$seed_dir/pfx/drive_c/users/steamuser"/* "$seed_dir/pfx/drive_c/users/crossover/"
rmdir "$seed_dir/pfx/drive_c/users/steamuser"; ln -s crossover "$seed_dir/pfx/drive_c/users/steamuser"
seed_run
is "a steamuser linked to another folder in the prefix is still seeded" \
	"$kw/Player/Options.ini;$kw/directory.ini;" \
	"$(find "$seed_dir/pfx/drive_c/users/crossover" -type f | sed "s|$seed_dir/pfx/drive_c/users/crossover/||" | LC_ALL=C sort | tr '\n' ';')"

seed_case
printf '[lf] a/b.ini\r\n|one\r\n|two\r\n' > "$seed_dir/support/gamefixes-default/4242.seed"
seed_run
is "a seed saved with CRLF lines is read" "$(printf 'one\ntwo\n' | od -An -tx1 | tr -d ' \n')" "$(hexof "$(profile a/b.ini)")"

seed_case '# just a comment' '' '[crlf] empty.ini'
seed_run
is "a file with no text lines is written empty" "empty.ini;" "$(written)"

seed_case
head -c 70000 /dev/zero | tr '\0' '#' >> "$seed_dir/support/gamefixes-default/4242.seed"
seed_run
is "a seed over 64 KiB is ignored" "" "$(written)"
has "and logged" "is unreadable or over 64 KiB, ignored" "$seed_dir/log"

long=$(printf '%01100d' 0)
# bad_seed REASON LINE...: a seed with a valid file after LINE..., which must write nothing for REASON.
bad_seed() {
	reason=$1; shift
	seed_case "$@" '[lf] good.ini' '|fine'
	seed_run
	is "a malformed seed writes nothing: $(printf '%s/' "$@" | tr '\n\t\033' '/>?' | cut -c1-40)" "" "$(written)"
	has "and says why" "$reason" "$seed_dir/log"
}
for path in '/etc/x.ini' '../x.ini' 'a/../../x.ini' './x.ini' 'a/./x.ini' 'a/' 'a//b.ini' 'a\b.ini' '..' '.' 'a/..' 'a/.'; do
	bad_seed "names an unsafe path, nothing seeded" "[lf] $path"
done
bad_seed "names an unsafe path, nothing seeded" '[lf] '
bad_seed "names a.ini/b.ini inside another file's path, nothing seeded" '[lf] a.ini' '|x' '[lf] a.ini/b.ini' '|y'
bad_seed "names a.ini inside another file's path, nothing seeded" '[lf] a.ini/b.ini' '|y' '[lf] a.ini' '|x'
bad_seed "names options.ini twice, nothing seeded" '[lf] Options.ini' '|x' '[lf] options.ini' '|y'
bad_seed "names a.ini/b.ini inside another file's path, nothing seeded" '[lf] A.ini' '|x' '[lf] a.ini/b.ini' '|y'
seed_case '[lf] nested' '|n' '[lf] other.ini' '|o'
seed_run
is "a file named nested is an ordinary file" "nested;other.ini;" "$(written)"
seed_case '[lf] a/x.ini' '|x' '[lf] a/xy.ini' '|y' '[lf] a.ini' '|z'
seed_run
is "files beside each other, or with a shared name start, still pass" "a.ini;a/x.ini;a/xy.ini;" "$(written)"
bad_seed "has a control character" "$(printf '[lf] a\tb.ini')"
bad_seed "has a control character" '[lf] x.ini' "$(printf '|a\033b')"
bad_seed "is over 1024 characters" '[lf] x.ini' "|$long"
bad_seed "names x.ini twice" '[lf] x.ini' '[crlf] x.ini'
bad_seed "is text before any file" '|text before a file'
for line in '[lf]x.ini' '[cr] x.ini' 'x.ini' ' [lf] x.ini' '; comment'; do
	bad_seed "is not a file, a |text line or a comment" "$line"
done
seed_case '# only comments'
seed_run
is "a seed of only comments writes nothing" "" "$(written)"
has "and says why" "names no files" "$seed_dir/log"
seed_case '[lf] ok.ini' '|fine' '[lf] ../escape.ini' '|bad'
seed_run
is "one bad entry stops the good ones too" "" "$(written)"

for shipped in "$(dirname "$0")"/../../gamefixes/*.seed; do
	[ -f "$shipped" ] || continue
	seed_case
	cp "$shipped" "$seed_dir/support/gamefixes-default/4242.seed"
	seed_run
	want=$(sed -n 's/^\[c\{0,1\}r\{0,1\}lf\] //p' "$shipped" | LC_ALL=C sort | tr '\n' ';')
	is "shipped ${shipped##*/} writes each of its files at its path in a new prefix" "$want" "$(written)"
	is "and logs each" "$(grep -c '^\[c\{0,1\}r\{0,1\}lf\] ' "$shipped")" "$(grep -c 'gamefix: seed: wrote ' "$seed_dir/log")"
	lacks "and refuses nothing" "nothing seeded" "$seed_dir/log"
	lacks "and leaves nothing alone" "left alone" "$seed_dir/log"
done

seed_call=$(grep -n '^seed_game_files$' "$SRC" | cut -d: -f1)
cwd_line=$(grep -n '^game_cwd=\${skip_cwd:-\$(pwd)}$' "$SRC" | cut -d: -f1)
is "the run script seeds right after it notes the game's folder" "$((cwd_line + 1))" "${seed_call:-none}"
fi

if part "system32 dxgi backup and recovery"; then
new_case
full_engine
engine d3dmetal-linked
exe="$case_dir/game/game.exe"
pe_fixture "$exe" 64 string
dll="$case_dir/data/pfx/drive_c/windows/system32/dxgi.dll"
saved="$dll.bridgeplay-orig"
original="$case_dir/custom.dll"
printf 'custom\000dxgi\377\n' > "$original"
cp "$original" "$dll"
cp "$(dirname "$SRC")/../../gamefixes/1665460.conf" "$case_dir/support/gamefixes-default/1665460.conf"
fixture_app_id=1665460
launch waitforexitandrun "$exe" FIXTURE_OCCUPIED_TEMP=1
is "eFootball's shipped gamefix selects DXMT" "dxmt" "$(got backend)"
has "eFootball got DXMT from the shipped conf" "backend=dxmt (BACKEND in the default conf)" "$case_dir/log"
is "DXMT stages a regular DLL and saves the original with the old temporary path occupied" "yes" \
	"$(cmp -s "$original" "$saved" && cmp -s "$dll" "$case_dir/engine/lib/notproton-backends/dxmt/x86_64-windows/dxgi.dll" && echo yes)"
printf 'updated DXMT dxgi\n' > "$case_dir/engine/lib/notproton-backends/dxmt/x86_64-windows/dxgi.dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "eFootball's explicit D3DMetal choice wins" "d3dmetal" "$(got backend)"
is "switching back after an engine update restores the exact original" "yes" \
	"$(cmp -s "$original" "$dll" && [ ! -e "$saved" ] && echo yes)"

# The state after an interrupted rename and before DXMT stages its DLL.
mv "$dll" "$saved"
launch waitforexitandrun "$exe"
is "retry after interruption stages DXMT without changing the backup" "dxmt/yes" \
	"$(got backend)/$(cmp -s "$original" "$saved" && echo yes)"
engine dxvk/x86_64-windows/dxgi.dll
for attempt in first second; do
	launch waitforexitandrun "$exe" CX_GRAPHICS_BACKEND=dxvk
	is "DXVK keeps the restored original on the $attempt launch" "dxvk/yes" \
		"$(got backend)/$(cmp -s "$original" "$dll" && [ ! -e "$saved" ] && echo yes)"
	is "DXVK uses builtin DXGI on the $attempt launch" "d3d10core,d3d11=n,b;d3d10,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" \
		"$(got WINEDLLOVERRIDES)"
done
mv "$dll" "$saved"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "switching back directly after interruption restores the exact original" "yes" \
	"$(cmp -s "$original" "$dll" && [ ! -e "$saved" ] && echo yes)"

dxvk_dll="$case_dir/engine/lib/notproton-backends/dxvk/x86_64-windows/dxgi.dll"
cp "$dxvk_dll" "$dll"
launch waitforexitandrun "$exe" CX_GRAPHICS_BACKEND=dxvk
is "DXVK keeps its native override when the unreceipted DLL matches the selected package" \
	"d3d10core,d3d11,dxgi=n,b;d3d10,d3d12=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
is "matching DXVK does not claim a preexisting DLL" "yes" "$([ ! -e "$dll.bridgeplay-staged" ] && echo yes)"
launch waitforexitandrun "$exe"
is "a manually installed DXVK DLL is backed up even when it matches a shipped DLL" "yes" \
	"$(cmp -s "$dxvk_dll" "$saved" && echo yes)"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "the manually installed DXVK DLL comes back" "yes" \
	"$(cmp -s "$dxvk_dll" "$dll" && [ ! -e "$saved" ] && echo yes)"

stock="$case_dir/engine/lib/notproton-backends/wine-stock/x86_64-windows/dxgi.dll"
cp "$stock" "$dll"
launch waitforexitandrun "$exe"
is "stock DXGI does not need a backup" "yes" "$([ ! -e "$saved" ] && echo yes)"
printf 'another DXMT dxgi update\n' > "$case_dir/engine/lib/notproton-backends/dxmt/x86_64-windows/dxgi.dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "without a backup the receipt restores Wine stock after an engine update" "yes" \
	"$(cmp -s "$stock" "$dll" && echo yes)"

dxmt_dll="$case_dir/engine/lib/notproton-backends/dxmt/x86_64-windows/dxgi.dll"
cp "$dxmt_dll" "$dll"
printf 'dxmt\n' > "$case_dir/data/notproton-backend"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "a previous backend record cannot establish ownership of an unreceipted DLL" "yes" \
	"$(cmp -s "$dxmt_dll" "$dll" && echo yes)"
is "D3DMetal uses builtin DXGI even with an unreceipted DXMT copy in the prefix" \
	"d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
launch waitforexitandrun "$exe"
is "DXMT saves an unreceipted copy even if the bytes match" "yes" \
	"$(cmp -s "$dxmt_dll" "$saved" && echo yes)"
# A launch interrupted after removing the staged copy and before restoring the backup.
rm -f "$dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "the restored matching DLL is never mistaken for an owned copy" "yes" \
	"$(cmp -s "$dxmt_dll" "$dll" && [ ! -e "$saved" ] && [ ! -e "$dll.bridgeplay-staged" ] && echo yes)"

cp "$stock" "$dll"
launch waitforexitandrun "$exe"
mv "$case_dir/engine/lib/notproton-backends" "$case_dir/engine/backends-hidden"
rm "$case_dir/engine/lib/wine/x86_64-windows/dxgi.dll"
cp "$case_dir/engine/backends-hidden/wine-stock/x86_64-windows/dxgi.dll" "$case_dir/engine/lib/wine/x86_64-windows/dxgi.dll"
launch waitforexitandrun "$exe"
is "a legacy layout clears staged DXGI even without an original backup" "dxmt-builtin/yes" \
	"$(got backend)/$(cmp -s "$case_dir/engine/lib/wine/x86_64-windows/dxgi.dll" "$dll" && echo yes)"
mv "$case_dir/engine/backends-hidden" "$case_dir/engine/lib/notproton-backends"

launch waitforexitandrun "$exe"
cp "$dll" "$case_dir/old-dxmt.dll"
printf 'latest DXMT dxgi\n' > "$dxmt_dll"
launch waitforexitandrun "$exe"
cp "$case_dir/old-dxmt.dll" "$dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "after an update a manually reinstalled old DXMT DLL stays in place" "yes" \
	"$(cmp -s "$case_dir/old-dxmt.dll" "$dll" && [ ! -e "$saved" ] && echo yes)"
cp "$dxmt_dll" "$dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "after observing a custom DLL the launcher forgets the previous ownership receipt" "yes" \
	"$(cmp -s "$dxmt_dll" "$dll" && [ ! -e "$dll.bridgeplay-staged" ] && echo yes)"

cp "$original" "$dll"
printf 'older backup\n' > "$saved"
launch waitforexitandrun "$exe"
is "a conflict leaves both custom files alone and falls back" "d3dmetal/yes/older backup" \
	"$(got backend)/$(cmp -s "$original" "$dll" && echo yes)/$(cat "$saved")"
rm -f "$saved"
ln -s "$original" "$saved"
launch waitforexitandrun "$exe"
is "a backup symlink is left alone" "d3dmetal/yes" \
	"$(got backend)/$([ -L "$saved" ] && cmp -s "$original" "$dll" && echo yes)"
rm -f "$saved" "$dll"
ln -s "$original" "$dll"
launch waitforexitandrun "$exe"
is "a DLL symlink is left alone" "d3dmetal/yes" \
	"$(got backend)/$([ -L "$dll" ] && [ ! -e "$saved" ] && echo yes)"
rm -f "$dll"
rmdir "${dll%/*}" 2>/dev/null || mv "${dll%/*}" "$case_dir/old-system32"
mkdir "$case_dir/outside"
cp "$original" "$case_dir/outside/dxgi.dll"
ln -s "$case_dir/outside" "${dll%/*}"
launch waitforexitandrun "$exe"
is "a linked system32 cannot redirect the dxgi backup or staging" "d3dmetal/yes" \
	"$(got backend)/$(cmp -s "$original" "$case_dir/outside/dxgi.dll" && \
		[ "$(ls "$case_dir/outside")" = dxgi.dll ] && echo yes)"
is "a linked system32 still uses the fallback's builtin DLL overrides" \
	"d3d10,d3d10core,d3d11,d3d12,dxgi=b;nvapi64,nvngx=d;$trio" "$(got WINEDLLOVERRIDES)"
is "a linked system32 gets the fallback's engine setting" "d3dmetal" "$(got CX_GRAPHICS_BACKEND)"
unset fixture_app_id
fi

if part "system32 dxgi: unreadable files and links"; then
fixture_app_id=1665460
new_case
full_engine
engine d3dmetal-linked
exe="$case_dir/game/game.exe"
dll="$case_dir/data/pfx/drive_c/windows/system32/dxgi.dll"
receipt="$dll.bridgeplay-staged"
printf 'player DLL\n' > "$dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=dxmt
chmod 000 "$dll"
if [ ! -r "$dll" ]; then
	launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
	is "an unreadable staged DLL keeps the ownership receipt and backup" "yes" \
		"$([ -s "$receipt" ] && [ -s "$dll.bridgeplay-orig" ] && echo yes)"
fi
chmod 644 "$dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "once readable the staged DLL is replaced with the original" "player DLL" "$(cat "$dll")"

wow="$case_dir/data/pfx/drive_c/windows/syswow64"
rmdir "$wow"
mkdir "$case_dir/outside"
ln -s "$case_dir/outside" "$wow"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=dxmt FIXTURE_BACKEND_STAMP=1
is "DXMT without i386 DLLs can use a linked syswow64" "dxmt" "$(got backend)"
is "a linked syswow64 launch does not write a success stamp" "yes" \
	"$([ ! -e "$case_dir/data/backend.stamp" ] && echo yes)"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=dxvk FIXTURE_BACKEND_STAMP=1
is "DXVK requiring i386 DLLs falls back when syswow64 is linked" "d3dmetal" "$(got backend)"
is "staging never follows the syswow64 link" "" "$(ls "$case_dir/outside")"
rm "$wow"
mkdir "$wow"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=dxvk FIXTURE_BACKEND_STAMP=1
is "DXVK stages i386 DLLs after syswow64 returns" "backend dxvk/i386-windows/d3d11.dll" "$(sys syswow64 d3d11)"

# A linked compatdata/<appid> or pfx moves the prefix; Wine runs the game in the folder it
# leads to, and staging happens inside that resolved prefix, with the player's DLL kept.
new_case
full_engine
engine d3dmetal-linked
exe="$case_dir/game/game.exe"
mv "$case_dir/data" "$case_dir/moved"
ln -s "$case_dir/moved" "$case_dir/data"
moved_dll="$case_dir/moved/pfx/drive_c/windows/system32/dxgi.dll"
printf 'player DLL\n' > "$moved_dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=dxmt
is "a linked compatdata folder keeps DXMT, staged in the resolved prefix" "dxmt/player DLL" \
	"$(got backend)/$(cat "$moved_dll.bridgeplay-orig")"
fixture_compat="$case_dir/data/" fixture_prefix="$case_dir/data//pfx/"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
unset fixture_compat fixture_prefix
is "slashes in the paths reach the same prefix, and switching away restores the DLL" "d3dmetal/player DLL/yes" \
	"$(got backend)/$(cat "$moved_dll")/$([ ! -e "$moved_dll.bridgeplay-orig" ] && echo yes)"

# A staged DLL that can't be removed keeps its receipt, so a later launch still restores.
new_case
full_engine
engine d3dmetal-linked
exe="$case_dir/game/game.exe"
dll="$case_dir/data/pfx/drive_c/windows/system32/dxgi.dll"
printf 'player DLL\n' > "$dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=dxmt
if chflags uchg "$dll" 2>/dev/null; then
	launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
	is "a staged DLL that can't be removed keeps the receipt and backup" "yes" \
		"$([ -s "$dll.bridgeplay-staged" ] && [ -s "$dll.bridgeplay-orig" ] && echo yes)"
	chflags nouchg "$dll"
	launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
	is "once removable the staged DLL gives way to the original" "player DLL/yes" \
		"$(cat "$dll")/$([ ! -e "$dll.bridgeplay-orig" ] && [ ! -e "$dll.bridgeplay-staged" ] && echo yes)"
else
	echo "  skip  chflags uchg is unavailable here"
fi

# A link at the lock's name: the lock is never taken through it, and DXGI is left alone.
new_case
full_engine
engine d3dmetal-linked
exe="$case_dir/game/game.exe"
dll="$case_dir/data/pfx/drive_c/windows/system32/dxgi.dll"
printf 'player DLL\n' > "$dll"
printf 'victim\n' > "$case_dir/victim"
ln -s "$case_dir/victim" "$dll.bridgeplay-lock"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=dxmt
is "a linked lock leaves dxgi.dll and the link's target alone and falls back" "d3dmetal/player DLL/victim/no" \
	"$(got backend)/$(cat "$dll")/$(cat "$case_dir/victim")/$([ -e "$dll.bridgeplay-orig" ] && echo yes || echo no)"

# Launches that meet on one prefix's folder lock. $events lists what happened, in order, and
# only the real lockf decides who waits: a launch with FIXTURE_WAITED makes that file once
# lockf has told it another process holds the lock, and then waits as the script does.
# FIXTURE_HOLD is a folder whose new d3d11.dll a launch leaves unrenamed while $held exists.
held="$work/held" waited="$work/waited" events="$work/events"
# shellcheck disable=SC2031 # $functions as the rockstar subshell found it
real_functions=$functions
lock_functions="$(printf '%s\n' "$real_functions" | sed 's|/usr/bin/lockf -s -t 30 4|fixture_lockf|')
"'fixture_lockf() {
	fl_rc=0
	/usr/bin/lockf -s -t 0 4 || fl_rc=$?
	[ "$fl_rc" = 75 ] || return "$fl_rc"
	fl_first=0
	if [ -n "${FIXTURE_WAITED:-}" ] && [ ! -e "$FIXTURE_WAITED" ]; then
		fl_first=1
		echo waited >> "$FIXTURE_EVENTS"
		: > "$FIXTURE_WAITED"
	fi
	fl_rc=0
	/usr/bin/lockf -s -t "${FIXTURE_WAIT:-30}" 4 || fl_rc=$?
	if [ "$fl_rc" != 0 ]; then
		echo gave-up >> "$FIXTURE_EVENTS"
		# The other launch is done just then, so the lock is free for the rest of this one.
		if [ -n "${FIXTURE_FREE:-}" ]; then rm -f "$FIXTURE_FREE"; /usr/bin/lockf -s -t 30 4 || true; fi
	elif [ "$fl_first" = 1 ]; then echo locked >> "$FIXTURE_EVENTS"; fi
	return "$fl_rc"
}
mv() {
	case "${PWD##*/}/$*" in
		"${FIXTURE_HOLD:-none}/"*.d3d11.dll.bridgeplay-new*) ;;
		*) command mv "$@"; return ;;
	esac
	echo held >> "$FIXTURE_EVENTS"
	: > "$FIXTURE_HELD"
	tries=0
	while [ -e "$FIXTURE_HELD" ] && [ "$tries" -lt 600 ]; do sleep 0.1; tries=$((tries + 1)); done
	command mv "$@" && echo renamed >> "$FIXTURE_EVENTS"
}'
is "the folder lock's wait is found in the script" 1 "$(printf '%s\n' "$lock_functions" | grep -c '[^_]fixture_lockf')"
until_file() { while [ ! -e "$1" ] && kill -0 "$2" 2>/dev/null; do sleep 0.1; done; }
# Starts a launch on the prefix of case $1 with backend $2, and returns once it waits or ends.
# With $3 it waits that many seconds, and the lock is given up right after.
waiter=""
start_waiter() {
	fixture_compat="$1/data" fixture_prefix="$1/data/pfx" functions=$lock_functions
	launch waitforexitandrun "$case_dir/game/game.exe" BRIDGEPLAY_BACKEND="$2" FIXTURE_BACKEND_STAMP=1 \
		FIXTURE_WAITED="$waited" FIXTURE_EVENTS="$events" FIXTURE_WAIT="${3:-30}" FIXTURE_FREE="${3:+$held}" &
	waiter=$!
	unset fixture_compat fixture_prefix
	functions=$real_functions
	until_file "$waited" "$waiter"
	[ -e "$waited" ] || echo ended >> "$events"
}
# A new case whose folder $1, $dir, is locked as another launch would lock it.
holder=""
held_case() {
	new_case
	full_engine
	dir="$case_dir/data/pfx/drive_c/windows/$1"
	rm -f "$held" "$waited" "$events"
	/usr/bin/lockf -k "$dir/dxgi.dll.bridgeplay-lock" sh -c '
		: > "$1"; tries=0
		while [ -e "$1" ] && [ "$tries" -lt 600 ]; do sleep 0.1; tries=$((tries + 1)); done
	' hold "$held" &
	holder=$!
	until_file "$held" "$holder"
}
# For a waiter with $3, which ends the holder itself once it has given up.
both_end() { wait "$waiter" || true; wait "$holder" || true; }
release() { rm -f "$held"; both_end; }
new_files() { find "$1/data/pfx" -name '*bridgeplay-new*'; }

# The first launch stops with its new d3d11.dll written and not yet renamed. The second waits
# for it, or, where the folder can't be locked (a folder is at the lock's name), runs to its end.
for where in system32 syswow64 "syswow64 without a lock"; do
	folder=${where%% *}
	rm -f "$held" "$waited" "$events"
	new_case
	full_engine
	first=$case_dir
	order="held waited renamed locked "
	if [ "$where" != "$folder" ]; then
		mkdir "$first/data/pfx/drive_c/windows/$folder/dxgi.dll.bridgeplay-lock"
		# What a killed launch left there goes.
		touch -t 202001010000 "$first/data/pfx/drive_c/windows/$folder/.d3d11.dll.bridgeplay-new.1"
		order="held ended renamed "
	fi
	functions=$lock_functions
	launch waitforexitandrun "$first/game/game.exe" BRIDGEPLAY_BACKEND=dxvk \
		FIXTURE_HOLD="$folder" FIXTURE_HELD="$held" FIXTURE_EVENTS="$events" &
	holder=$!
	functions=$real_functions
	until_file "$held" "$holder"
	new_case
	full_engine
	start_waiter "$first" dxvk
	release
	is "two launches in one $where at once: the second waits only for a lock" "$order" "$(tr '\n' ' ' < "$events")"
	is "and both keep DXVK" "dxvk/dxvk" "$(sed -n 's/^backend=//p' "$first/out")/$(got backend)"
	is "and leave no new file behind" "" "$(new_files "$first")"
done

for folder in system32 syswow64; do
	dll_arch=x86_64-windows
	[ "$folder" = system32 ] || dll_arch=i386-windows
	dxvk_dlls="engine/lib/notproton-backends/dxvk/$dll_arch"

	# What is at the new file's name counts only once the lock is held. d3d10core.dll is the
	# first DLL a DXVK launch stages, so it is the one that waits.
	held_case "$folder"
	mkdir "$dir/.d3d10core.dll.bridgeplay-new"
	start_waiter "$case_dir" dxvk
	rmdir "$dir/.d3d10core.dll.bridgeplay-new"
	release
	is "a launch looks at the new file's name in $folder only under the lock" \
		"waited locked /dxvk/backend dxvk/$dll_arch/d3d10core.dll" \
		"$(tr '\n' ' ' < "$events")/$(got backend)/$(sys "$folder" d3d10core)"

	# The DLL another launch staged during the wait is kept, not written again.
	held_case "$folder"
	start_waiter "$case_dir" dxvk
	cp "$case_dir/$dxvk_dlls/d3d10core.dll" "$dir/d3d10core.dll"
	inode=$(stat -f %i "$dir/d3d10core.dll")
	release
	is "a DLL staged in $folder during the wait is not staged again" "waited locked /dxvk/$inode" \
		"$(tr '\n' ' ' < "$events")/$(got backend)/$(stat -f %i "$dir/d3d10core.dll")"

	# So is one found in place before the wait and swapped for Wine's during it.
	held_case "$folder"
	cp "$case_dir/$dxvk_dlls"/*.dll "$dir/"
	start_waiter "$case_dir" dxvk
	cp "$case_dir/engine/lib/wine/$dll_arch/d3d11.dll" "$dir/d3d11.dll"
	release
	is "a DLL in place in $folder that changes during the wait is staged again" \
		"waited locked /dxvk/backend dxvk/$dll_arch/d3d11.dll" \
		"$(tr '\n' ' ' < "$events")/$(got backend)/$(sys "$folder" d3d11)"

	# A copy of ours the launch meant to take away is the player's own file by its turn.
	held_case "$folder"
	cp "$case_dir/$dxvk_dlls/d3d11.dll" "$dir/d3d11.dll"
	start_waiter "$case_dir" wined3d
	printf 'player d3d11\n' > "$case_dir/player.dll"
	mv "$case_dir/player.dll" "$dir/d3d11.dll"
	release
	is "a player's DLL put in $folder during the wait is not replaced by Wine's" "waited locked /player d3d11" \
		"$(tr '\n' ' ' < "$events")/$(sys "$folder" d3d11)"

	# Another launch keeps the lock for the whole wait: nothing is written without it, and the
	# fallback leaves the DLLs that launch staged, though the lock is free by then.
	held_case "$folder"
	cp "$case_dir/$dxvk_dlls/d3d11.dll" "$dir/d3d11.dll"
	start_waiter "$case_dir" dxvk 1
	both_end
	is "a lock on $folder that is never given up fails the staging" "waited gave-up /wined3d/missing/" \
		"$(tr '\n' ' ' < "$events")/$(got backend)/$(sys "$folder" d3d10core)/$(new_files "$case_dir")"
	is "and the fallback uses builtin DLLs without touching the staged ones" \
		"d3d10core,d3d11,dxgi=b;$trio/backend dxvk/$dll_arch/d3d11.dll" \
		"$(got WINEDLLOVERRIDES)/$(sys "$folder" d3d11)"
	has "and the log says why" "another launch holds the lock on $folder, left alone" "$case_dir/log"
	lacks "and doesn't blame the DLL" "check the DLL and backup" "$case_dir/log"

	held_case "$folder"
	cp "$case_dir/$dxvk_dlls/d3d11.dll" "$dir/d3d11.dll"
	cp "$case_dir/engine/lib/notproton-backends/dxvk/i386-windows/d3d11.dll" "$dir/../syswow64/d3d11.dll"
	start_waiter "$case_dir" wined3d 1
	both_end
	is "nor is Wine's DLL put back in $folder or a later folder, and the next launch tries again" \
		"waited gave-up /backend dxvk/$dll_arch/d3d11.dll/backend dxvk/i386-windows/d3d11.dll/no stamp" \
		"$(tr '\n' ' ' < "$events")/$(sys "$folder" d3d11)/$(sys syswow64 d3d11)/$([ -e "$case_dir/data/backend.stamp" ] || echo no stamp)"
done

# A d3d12-stub that can't go back to Wine's d3d12 on an engine without D3DMetal is not loaded.
held_case system32
engine "$stub"
cp "$case_dir/engine/lib/notproton-backends/$stub" "$dir/d3d12.dll"
start_waiter "$case_dir" wined3d 1
both_end
is "a d3d12-stub left in a busy system32 is overridden" "waited gave-up /backend $stub/d3d10core,d3d11,dxgi,d3d12=b;$trio" \
	"$(tr '\n' ' ' < "$events")/$(sys system32 d3d12)/$(got WINEDLLOVERRIDES)"

# NVAPI=1 on a busy system32: a shim that is in place already is still used.
for shim in missing staged; do
	held_case system32
	engine d3dmetal-linked nvapi-shim/x86_64-windows/nvapi64.dll
	echo NVAPI=1 > "$case_dir/support/gamefixes/${fixture_app_id:-4242}.conf"
	want="nvapi64,nvngx=b"
	if [ "$shim" = staged ]; then
		want="nvapi64=n,b;nvngx=b"
		cp "$case_dir/gptk/nvapi64.dll" "$dir/nvapi.dll"
		cp "$case_dir/engine/lib/notproton-backends/nvapi-shim/x86_64-windows/nvapi64.dll" "$dir/nvapi64.dll"
	fi
	start_waiter "$case_dir" d3dmetal 1
	both_end
	is "with the nvapi shim $shim, a busy system32 gives $want" \
		"waited gave-up /d3d10,d3d10core,d3d11,d3d12,dxgi=b;$want;$trio" \
		"$(tr '\n' ' ' < "$events")/$(got WINEDLLOVERRIDES)"
	[ "$shim" = staged ] || has "and says so" "nvapi-shim not staged, nvapi64 is Apple's own" "$case_dir/log"
done

# A library on another volume: steamapps/compatdata links there, the game's own folder and
# prefix are regular. DXMT still runs, and the user's DLL is saved and restored inside the
# resolved prefix.
new_case
full_engine
engine d3dmetal-linked
exe="$case_dir/game/game.exe"
cp "$(dirname "$SRC")/../../gamefixes/1665460.conf" "$case_dir/support/gamefixes-default/1665460.conf"
mkdir -p "$case_dir/volume/compatdata" "$case_dir/library/steamapps"
mv "$case_dir/data" "$case_dir/volume/compatdata/1665460"
ln -s "$case_dir/volume/compatdata" "$case_dir/library/steamapps/compatdata"
vol_dll="$case_dir/volume/compatdata/1665460/pfx/drive_c/windows/system32/dxgi.dll"
original="$case_dir/custom.dll"
printf 'custom\000dxgi\377\n' > "$original"
cp "$original" "$vol_dll"
fixture_compat="$case_dir/library/steamapps/compatdata/1665460"
fixture_prefix="$fixture_compat/pfx"
launch waitforexitandrun "$exe"
is "a library behind a linked compatdata folder still gets DXMT" "dxmt" "$(got backend)"
lacks "and no symlink fallback is logged" "fell back because a prefix folder is a symlink" "$case_dir/log"
is "the user's DLL is saved and DXMT's staged in the resolved prefix" "yes" \
	"$(cmp -s "$original" "$vol_dll.bridgeplay-orig" && \
		cmp -s "$vol_dll" "$case_dir/engine/lib/notproton-backends/dxmt/x86_64-windows/dxgi.dll" && echo yes)"
is "nothing lands beside the link" "compatdata/link" \
	"$(ls "$case_dir/library/steamapps")/$([ -L "$case_dir/library/steamapps/compatdata" ] && echo link)"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=d3dmetal
is "switching away restores the user's DLL byte for byte" "d3dmetal/yes" \
	"$(got backend)/$(cmp -s "$original" "$vol_dll" && [ ! -e "$vol_dll.bridgeplay-orig" ] && \
		[ ! -e "$vol_dll.bridgeplay-staged" ] && echo yes)"
unset fixture_compat fixture_prefix

# A linked syswow64 makes DXVK fall back before system32 is written, so a custom DLL there
# is never replaced and then "restored" to Wine's copy.
new_case
full_engine
engine d3dmetal-linked
exe="$case_dir/game/game.exe"
wow="$case_dir/data/pfx/drive_c/windows/syswow64"
rmdir "$wow"
mkdir "$case_dir/outside"
ln -s "$case_dir/outside" "$wow"
printf 'player d3d11\n' > "$case_dir/data/pfx/drive_c/windows/system32/d3d11.dll"
launch waitforexitandrun "$exe" BRIDGEPLAY_BACKEND=dxvk
is "DXVK with a linked syswow64 falls back without touching system32" "d3dmetal/player d3d11" \
	"$(got backend)/$(sys system32 d3d11)"
is "and writes nothing through the link" "" "$(ls "$case_dir/outside")"
unset fixture_app_id
fi

# The helpers on their own, in a scratch folder. sw_crash N CODE kills the shell at its N-th
# move, mv, rm or cat, as a crash or a kill would; nothing after that point runs. at_move FROM TO
# runs right before each exclusive move, after every check the script made.
sw="$work/swap"
mkdir -p "$sw"
printf 'dxmt dxgi\n' > "$sw/dxmt.dll"
printf 'stock dxgi\n' > "$sw/stock.dll"
dxmt_sum=$(/usr/bin/shasum -a 256 < "$sw/dxmt.dll" | cut -d ' ' -f 1)
sw_reset() {
	rm -rf "${sw:?}/sys"
	mkdir "$sw/sys"
	printf '%s\n' "${1:-player dxgi}" > "$sw/sys/dxgi.dll"
}
sw_crash() {
	# shellcheck disable=SC2031 # $functions as the rockstar subshell found it
	(cd "$sw/sys" && env -i PATH="$PATH" functions="$functions
$real_fs" log="$sw/log" CX_ROOT="$sw" \
		CRASH_AT="$1" STEPS="$sw/steps" sh -c '
		eval "$functions"
		echo 0 > "$STEPS"
		# Counted in a file, so a step in a subshell counts too.
		hit() {
			read -r step < "$STEPS"; step=$((step + 1)); echo "$step" >| "$STEPS"
			[ "$CRASH_AT" = 0 ] || [ "$step" -lt "$CRASH_AT" ] || kill -9 $$
		}
		mv() { hit; command mv "$@"; }
		rm() { hit; command rm "$@"; }
		at_move() { :; }
		hwgl_fs() { hit; at_move "$2" "$3"; real_hwgl_fs "$@"; }
		cat() { hit; command cat "$@"; }
		'"$2") > /dev/null 2>&1
}
sw_run() { sw_crash 0 "$1"; }
sw_try() { rc=0; sw_run "$1" || rc=1; }
install='swap_install dxgi.dll "$CX_ROOT/dxmt.dll" "$CX_ROOT/stock.dll"'
restore='swap_restore dxgi.dll "$CX_ROOT/stock.dll"'
recover='swap_recover dxgi.dll'
# dll | original | record | journal | new files
sw_state() {
	d="$sw/sys"
	printf '%s|%s|%s|%s|%s' "$(command cat "$d/dxgi.dll" 2>/dev/null || echo -)" \
		"$(command cat "$d/dxgi.dll.bridgeplay-orig" 2>/dev/null || echo -)" \
		"$(if [ -e "$d/dxgi.dll.bridgeplay-staged" ]; then tr '\n' ',' < "$d/dxgi.dll.bridgeplay-staged"; else echo -; fi)" \
		"$([ -e "$d/dxgi.dll.bridgeplay-journal" ] && echo J || echo -)" \
		"$(find "$d" -mindepth 1 -maxdepth 1 -name '*bridgeplay-new*' | wc -l | tr -d ' ')"
}
undone="player dxgi|-|-|-|0"
installed="dxmt dxgi|player dxgi|$dxmt_sum,|-|0"

if part "prefix swap: a kill at every step of an install"; then
# And again at every step of the recovery after it.
k=1
while :; do
	sw_reset
	rc=0; sw_crash $k "$install" || rc=$?
	[ "$rc" = 137 ] || break
	j=1
	while :; do
		r2=0; sw_crash $j "$recover" || r2=$?
		[ "$r2" = 137 ] || break
		j=$((j + 1))
	done
	sw_run "$recover" || true
	got_state=$(sw_state)
	case "$got_state" in
		"$undone"|"$installed") is "install killed at step $k recovers to before or after" yes yes ;;
		*) is "install killed at step $k recovers to before or after" "$undone or $installed" "$got_state" ;;
	esac
	sw_run "$install" || true
	is "and the install then finishes" "$installed" "$(sw_state)"
	sw_run "$restore" || true
	is "and the restore gives back the player's file" "$undone" "$(sw_state)"
	k=$((k + 1))
done
is "an install with no kill succeeds after $((k - 1)) killed ones" "0/$installed" "$rc/$(sw_state)"
[ "$k" -gt 5 ] || is "the install has several steps to kill" "more than 4" "$((k - 1))"
fi

if part "prefix swap: a kill at every step of a restore"; then
k=1
while :; do
	sw_reset
	sw_run "$install"
	rc=0; sw_crash $k "$restore" || rc=$?
	[ "$rc" = 137 ] || break
	sw_run "$recover" || true
	got_state=$(sw_state)
	case "$got_state" in
		"$undone"|"$installed") is "restore killed at step $k recovers to before or after" yes yes ;;
		*) is "restore killed at step $k recovers to before or after" "$undone or $installed" "$got_state" ;;
	esac
	sw_run "$restore" || true
	is "and the restore then finishes" "$undone" "$(sw_state)"
	k=$((k + 1))
done
is "a restore with no kill succeeds" "0/$undone" "$rc/$(sw_state)"
fi

if part "prefix swap: a kill over a player's matching copy"; then
# A player's own copy of the very DXMT build: a kill before it was set aside must never make
# it ours.
k=1
while :; do
	sw_reset "dxmt dxgi"
	rc=0; sw_crash $k "$install" || rc=$?
	[ "$rc" = 137 ] || break
	sw_run "$recover" || true
	got_state=$(sw_state)
	case "$got_state" in
		"dxmt dxgi|-|-|-|0"|"dxmt dxgi|dxmt dxgi|$dxmt_sum,|-|0") is "a matching player copy killed at step $k is never taken as ours" yes yes ;;
		*) is "a matching player copy killed at step $k is never taken as ours" "before or after" "$got_state" ;;
	esac
	sw_run "$install" || true
	sw_run "$restore" || true
	is "and it comes back from its backup" "dxmt dxgi|-|-|-|0" "$(sw_state)"
	k=$((k + 1))
done
sw_reset "dxmt dxgi"
printf 'install\nsaved=1\nnew=%s\n' "$dxmt_sum" > "$sw/sys/dxgi.dll.bridgeplay-journal"
sw_run "$recover"
is "an install journal with no backup yet leaves a matching player copy the player's" "dxmt dxgi|-|-|-|0" "$(sw_state)"
fi

if part "prefix swap: a kill over our own copy"; then
# Over a copy of ours (Wine's own bytes): it is taken away only after it was renamed aside
# and checked, and a kill at any point leaves ours, nothing, or the new copy.
k=1
while :; do
	sw_reset "stock dxgi"
	rc=0; sw_crash $k "$install" || rc=$?
	[ "$rc" = 137 ] || break
	sw_run "$recover" || true
	got_state=$(sw_state)
	case "$got_state" in
		"stock dxgi|-|"*"|-|0"|"-|-|"*"|-|0"|"dxmt dxgi|-|$dxmt_sum,|-|0") is "replacing our copy killed at step $k leaves ours, none or the new" yes yes ;;
		*) is "replacing our copy killed at step $k leaves ours, none or the new" "one of those" "$got_state" ;;
	esac
	sw_run "$install" || true
	is "and the install then finishes, with no backup" "dxmt dxgi|-|$dxmt_sum,|-|0" "$(sw_state)"
	k=$((k + 1))
done
fi

if part "prefix swap: a DLL that turns up during a swap"; then
# One dropped in while the name is free, as from a mod installer, is never replaced.
drop='cat() { printf "mod dxgi\n" > dxgi.dll; command cat "$@"; }; '
sw_reset
sw_try "$drop$install"
is "a DLL dropped in during an install is kept, and so is the backup" "1/mod dxgi/player dxgi/0" \
	"$rc/$(command cat "$sw/sys/dxgi.dll")/$(command cat "$sw/sys/dxgi.dll.bridgeplay-orig")/$(sw_state | cut -d '|' -f 5)"
command rm "$sw/sys/dxgi.dll"
sw_run "$recover"
is "once it is gone the player's file comes back" "$undone" "$(sw_state)"
sw_reset "stock dxgi"
sw_try "$drop$install"
is "one dropped in while our copy is replaced is kept" "1/mod dxgi|-" \
	"$rc/$(sw_state | cut -d '|' -f 1,2)"
sw_run "$install"
is "and the next install backs it up" "dxmt dxgi|mod dxgi|$dxmt_sum,|-|0" "$(sw_state)"

# The same bytes as the new copy are still not ours: they are never recorded, and the next
# install backs them up.
same='cat() { command cat "$CX_ROOT/dxmt.dll" > dxgi.dll; command cat "$@"; }; '
sw_reset "stock dxgi"
sw_try "$same$install"
is "a dropped DLL with the new copy's bytes fails the install and is not recorded" "1/dxmt dxgi|-|-|-|0" \
	"$rc/$(sw_state)"
sw_run "$install"
is "and the next install backs it up as the player's" "dxmt dxgi|dxmt dxgi|$dxmt_sum,|-|0" "$(sw_state)"
sw_reset
sw_try "$same$install"
is "nor is one that turns up after the player's file was set aside" "1/dxmt dxgi|player dxgi|J|0" \
	"$rc/$(sw_state | cut -d '|' -f 1,2,4,5)"

sw_reset "stock dxgi"
sw_try 'at_move() { [ "$1" != dxgi.dll ] || command cat "$CX_ROOT/dxmt.dll" > dxgi.dll; }; '"$install"
is "nor is one that replaces our copy just before it is taken away" "1/dxmt dxgi|-|-|-|0" "$rc/$(sw_state)"

sw_reset
sw_try 'mv() {
	case "$4" in *-staged) full=1; command cat "$CX_ROOT/dxmt.dll" > dxgi.dll ;; esac
	[ -z "$full" ] && command mv "$@"
}; '"$install"
is "nor when the record and journal can't be written" "1/dxmt dxgi|player dxgi|-|-|0" "$rc/$(sw_state)"
sw_reset
sw_run "$install"
sw_try 'at_move() { [ "$1" != dxgi.dll.bridgeplay-orig ] || command cat "$CX_ROOT/dxmt.dll" > dxgi.dll; }; '"$restore"
sw_try "$restore"
is "nor is one that turns up during a restore, on the next one either" "1/dxmt dxgi|player dxgi|-|-|0" \
	"$rc/$(sw_state)"

# Replaced again before it can go back, the first one waits under the set-aside name.
sw_reset "stock dxgi"
sw_try 'at_move() { echo "mod $1" > dxgi.dll; }; '"$install"
is "a DLL replaced while it was checked keeps both files" "1/mod dxgi.dll/mod .dxgi.dll.bridgeplay-old" \
	"$rc/$(command cat "$sw/sys/.dxgi.dll.bridgeplay-old")/$(command cat "$sw/sys/dxgi.dll")"
command rm "$sw/sys/dxgi.dll"
sw_try "swap_pending dxgi.dll && $recover"
is "and the first one comes back once the name is free" "0/mod dxgi.dll|-|-|-|0" "$rc/$(sw_state)"

# A file that turns up at the backup's name is not taken for the backup.
sw_reset "dxmt dxgi"
sw_try 'at_move() { echo arrived > "$2"; }; '"$install"
is "a file that turns up at the backup's name leaves both files and no record" "1/dxmt dxgi|arrived|-|-|0" \
	"$rc/$(sw_state)"

# An update of our copy saves nothing new; the backup from the first install still comes back.
sw_reset
sw_run "$install"
printf 'dxmt dxgi 2\n' > "$sw/dxmt2.dll"
sw_try "$drop"'swap_install dxgi.dll "$CX_ROOT/dxmt2.dll" "$CX_ROOT/stock.dll"'
is "an update that meets a dropped DLL keeps it and the earlier backup" "1/mod dxgi|player dxgi|-|-|0" \
	"$rc/$(sw_state)"
sw_try "$restore"
is "and a restore leaves both" "1/mod dxgi|player dxgi|-|-|0" "$rc/$(sw_state)"
command rm "$sw/sys/dxgi.dll"
sw_run "$restore"
is "and once it is gone a restore brings the earlier backup back" "$undone" "$(sw_state)"
fi

# What each case starts from: a fresh install, one over our copy, a restore, and the
# recoveries a stopped launch leaves behind.
sw_scene() {
	case "$1" in
		"install over ours") sw_reset "stock dxgi" ;;
		*) sw_reset ;;
	esac
	case "$1" in "install"*) sw_code=$install; return ;; esac
	sw_run "$install"
	sw_code=$recover
	case "$1" in
		restore) sw_code=$restore ;;
		"undo of an install")
			command rm "$sw/sys/dxgi.dll"
			printf 'install\nsaved=1\nnew=%s\n' "$dxmt_sum" > "$sw/sys/dxgi.dll.bridgeplay-journal" ;;
		"file set aside")
			command mv "$sw/sys/dxgi.dll.bridgeplay-orig" "$sw/sys/.dxgi.dll.bridgeplay-old"
			command rm "$sw/sys/dxgi.dll" "$sw/sys/dxgi.dll.bridgeplay-staged" ;;
		"unlisted file")
			# Not in the journal, so swap_take puts it back: two moves of the player's own file.
			command rm "$sw/sys/dxgi.dll.bridgeplay-orig"
			printf 'player dxgi\n' > "$sw/sys/dxgi.dll"
			printf 'other\n' > "$sw/sys/dxgi.dll.bridgeplay-orig"
			printf 'restore\nsaved=1\nnew=-\n' > "$sw/sys/dxgi.dll.bridgeplay-journal" ;;
	esac
}

# Something at the destination of the N-th move, made after every check: it stays as it was,
# nothing goes into it or through it, and no file of the player's is lost.
for scene in install "install over ours" restore "undo of an install" "file set aside" "unlisted file"; do
	part "prefix swap: a collision at every move: $scene" || continue
	for kind in file folder link; do
		n=1
		while :; do
			sw_scene "$scene"
			rm -rf "$sw/outside" "$sw/met"
			mkdir "$sw/outside"
			echo 0 > "$sw/moves"
			sw_try 'at_move() {
				read -r m < "$CX_ROOT/moves"; m=$((m + 1)); echo "$m" > "$CX_ROOT/moves"
				[ "$m" = '"$n"' ] || return 0
				echo "$2" > "$CX_ROOT/met"
				case '"$kind"' in
					file) echo arrived > "$2" ;;
					folder) mkdir "$2" ;;
					link) command ln -s ../outside "$2" ;;
				esac
			}; '"$sw_code"
			[ -f "$sw/met" ] || break
			met="$sw/sys/$(command cat "$sw/met")"
			case "$kind" in
				file) stayed=$(command cat "$met" 2>/dev/null) ;;
				folder) stayed=$([ -d "$met" ] && [ ! -L "$met" ] && echo "arrived$(ls -A "$met")") ;;
				link) stayed=$([ -L "$met" ] && echo "arrived$(ls -A "$sw/outside")") ;;
			esac
			kept=yes
			[ "$scene" = "install over ours" ] || grep -rqsx "player dxgi" "$sw/sys" || kept=no
			is "$scene: a $kind at the target of move $n stays, and the player's file too" "1/arrived/yes" \
				"$rc/$stayed/$kept"
			n=$((n + 1))
		done
		[ "$n" -gt 1 ] || is "$scene has a move to collide with" "at least 1" 0
	done
done

if part "prefix swap: a volume without exclusive renames"; then
# exFAT has none.
if ! command -v hdiutil >/dev/null 2>&1; then
	echo "==> gamefixescheck: hdiutil not found, the exFAT cases skipped"
else
	sw_home=$sw
	sw="$sw_home/exfat"
	mkdir "$sw"
	trap 'hdiutil detach -quiet -force "$sw_home/exfat" 2>/dev/null; rm -rf "$work"' EXIT
	if ! hdiutil create -quiet -size 8m -fs ExFAT -volname dxgiswap "$sw_home/exfat.dmg" 2> "$sw_home/hdiutil.err" \
		|| ! hdiutil attach -quiet -nobrowse -mountpoint "$sw" "$sw_home/exfat.dmg" 2>> "$sw_home/hdiutil.err"; then
		is "an exFAT disk image mounts" "a mounted volume" "$(tr '\n' ' ' < "$sw_home/hdiutil.err")"
	else
		cp "$sw_home/dxmt.dll" "$sw_home/stock.dll" "$sw/"
		sw_reset
		sw_try "$install"
		is "exFAT refuses the install and leaves the player's file" "1/$undone" \
			"$rc/$(sw_state)"
		has "and says why" "the volume can't rename a file without replacing one" "$sw/log"
		sw_reset
		command rm "$sw/sys/dxgi.dll"
		sw_try "$install"
		is "with no dxgi.dll there it stages nothing" "1/-|-|-|-|0" "$rc/$(sw_state)"
		# An install an earlier version made there.
		sw_reset "dxmt dxgi"
		printf 'player dxgi\n' > "$sw/sys/dxgi.dll.bridgeplay-orig"
		echo "$dxmt_sum" > "$sw/sys/dxgi.dll.bridgeplay-staged"
		sw_try "$restore"
		is "an earlier install there is kept when a restore can't be done" "1/$installed" "$rc/$(sw_state)"
		sw_try "$install"
		is "and DXMT still runs from it" "0/$installed" "$rc/$(sw_state)"
	fi
	sw=$sw_home
fi
fi

if part "prefix swap: leftovers, links and stale journals"; then
# A file set aside when a launch stopped: one the journal lists goes, any other comes back.
sw_reset
sw_run "$install"
command mv "$sw/sys/dxgi.dll" "$sw/sys/.dxgi.dll.bridgeplay-old"
printf 'restore\nsaved=1\nnew=-\n%s\n' "$dxmt_sum" > "$sw/sys/dxgi.dll.bridgeplay-journal"
sw_run "$recover"
is "a listed copy left aside is removed and the restore finishes" "$undone" "$(sw_state)"
sw_reset
sw_run "$install"
command rm "$sw/sys/dxgi.dll"
printf 'mod dxgi\n' > "$sw/sys/.dxgi.dll.bridgeplay-old"
printf 'restore\nsaved=1\nnew=-\n%s\n' "$dxmt_sum" > "$sw/sys/dxgi.dll.bridgeplay-journal"
rc=0; sw_run "$recover" || rc=$?
is "an unlisted file left aside comes back, and the backup stays" "1/mod dxgi/player dxgi" \
	"$([ "$rc" = 0 ] && echo 0 || echo 1)/$(command cat "$sw/sys/dxgi.dll")/$(command cat "$sw/sys/dxgi.dll.bridgeplay-orig")"

# A link at any name the helpers use: nothing is written through it or beside it.
for name in dxgi.dll dxgi.dll.bridgeplay-orig dxgi.dll.bridgeplay-staged dxgi.dll.bridgeplay-journal \
	.dxgi.dll.bridgeplay-old .dxgi.dll.bridgeplay-new .dxgi.dll.bridgeplay-staged.bridgeplay-new .dxgi.dll.bridgeplay-journal.bridgeplay-new; do
	sw_reset
	printf 'victim\n' > "$sw/victim"
	rm -f "$sw/sys/$name"
	ln -s "$sw/victim" "$sw/sys/$name"
	rc=0; sw_run "$install" || rc=$?
	entries=2
	[ "$name" != dxgi.dll ] || entries=1
	is "a link at $name refuses the install and is left alone" "1/victim/link/$entries" \
		"$([ "$rc" = 0 ] && echo 0 || echo 1)/$(command cat "$sw/victim")/$([ -L "$sw/sys/$name" ] && echo link)/$(find "$sw/sys" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
	[ "$name" = dxgi.dll ] || is "and the player's file is untouched" "player dxgi" "$(command cat "$sw/sys/dxgi.dll")"
done

sw_reset
mkdir "$sw/sys/.dxgi.dll.bridgeplay-new"
rc=0; sw_run "$install" || rc=$?
is "a folder at the new file's name refuses the install" "1/player dxgi/dir" \
	"$([ "$rc" = 0 ] && echo 0 || echo 1)/$(command cat "$sw/sys/dxgi.dll")/$([ -d "$sw/sys/.dxgi.dll.bridgeplay-new" ] && echo dir)"
sw_reset
printf 'left by a kill\n' > "$sw/sys/.dxgi.dll.bridgeplay-new"
sw_run "$install"
is "a regular file left at the new file's name is ours and goes" "$installed" "$(sw_state)"

# Stale journals.
sw_reset
printf 'nonsense\n' > "$sw/sys/dxgi.dll.bridgeplay-journal"
rc=0; sw_run "$install" || rc=$?
is "an unreadable journal leaves everything as it is" "1/player dxgi|-|-|J|0" \
	"$([ "$rc" = 0 ] && echo 0 || echo 1)/$(sw_state)"
sw_reset
sw_run "$install"
printf 'install\nsaved=1\nnew=%s\n' "$dxmt_sum" > "$sw/sys/dxgi.dll.bridgeplay-journal"
sw_run "$recover"
sw_run "$recover"
is "a journal for a finished install only finishes it, twice" "$installed" "$(sw_state)"
sw_run "$restore"
printf 'restore\nsaved=1\nnew=-\n%s\n' "$dxmt_sum" > "$sw/sys/dxgi.dll.bridgeplay-journal"
sw_run "$recover"
is "a journal for a finished restore only clears itself" "$undone" "$(sw_state)"
sw_reset
sw_run "$install"
printf 'player dxgi again\n' > "$sw/sys/dxgi.dll"
printf 'restore\nsaved=1\nnew=-\n%s\n' "$dxmt_sum" > "$sw/sys/dxgi.dll.bridgeplay-journal"
rc=0; sw_run "$recover" || rc=$?
is "a restore journal never removes a file it does not name" "1/player dxgi again/player dxgi" \
	"$([ "$rc" = 0 ] && echo 0 || echo 1)/$(command cat "$sw/sys/dxgi.dll")/$(command cat "$sw/sys/dxgi.dll.bridgeplay-orig")"

# prefix_enter compares the folder before and after: a link is never entered.
mkdir -p "$sw/tree/real"
ln -s real "$sw/tree/linked"
# shellcheck disable=SC2031 # $functions as the rockstar subshell found it
is "prefix_enter enters a folder and refuses a link to one" "ok/refused/" \
	"$(cd "$sw/tree" && env -i PATH="$PATH" functions="$functions" sh -c 'eval "$functions"; (prefix_enter real && echo ok); prefix_enter linked || echo refused' | tr '\n' /)"
fi

parts_done
