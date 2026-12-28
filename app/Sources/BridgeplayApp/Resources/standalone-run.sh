#!/bin/sh
# Standalone Bridgeplay WineCX runner for non-Steam launchers (e.g. Legendary / Epic Games).
# Invoked as: standalone-run.sh <game.exe> [args...]
# Set BRIDGEPLAY_INIT_ONLY=1 to bootstrap the Wine prefix without launching a game.
set -e

runner_started=0
runner_error=""

write_status() {
  rc="$1"
  if [ -n "${BRIDGEPLAY_STATUS_FILE:-}" ]; then
    tmp="${BRIDGEPLAY_STATUS_FILE}.tmp.$$"
    {
      printf 'started=%s\n' "$runner_started"
      printf 'exit_code=%s\n' "$rc"
      if [ -n "$runner_error" ]; then
        printf 'error=%s\n' "$runner_error"
      fi
    } > "$tmp" 2>/dev/null && mv -f "$tmp" "$BRIDGEPLAY_STATUS_FILE" 2>/dev/null || true
  fi
}

fail_runner() {
  rc="$1"
  runner_error="$2"
  echo "$runner_error" >&2
  exit "$rc"
}

trap 'rc=$?; write_status "$rc"' EXIT

if [ "${BRIDGEPLAY_INIT_ONLY:-0}" != "1" ] && [ "$#" -lt 1 ]; then
  fail_runner 2 "usage: standalone-run.sh <executable> [args...]"
fi

if [ -z "${BRIDGEPLAY_RUNNER_ROOT:-}" ]; then
  fail_runner 2 "standalone-run: BRIDGEPLAY_RUNNER_ROOT is not set"
fi

if [ -z "${BRIDGEPLAY_PREFIX:-}" ]; then
  fail_runner 2 "standalone-run: BRIDGEPLAY_PREFIX is not set"
fi

backend="${BRIDGEPLAY_BACKEND:-d3dmetal}"
retina="${BRIDGEPLAY_RETINA:-1}"
CX_ROOT="$BRIDGEPLAY_RUNNER_ROOT"
export CX_ROOT

if [ -f "$CX_ROOT/lib64/apple_gptk/external/libd3dshared.dylib" ]; then
  export CX_APPLEGPTK_LIBD3DSHARED_PATH="$CX_ROOT/lib64/apple_gptk/external/libd3dshared.dylib"
elif [ -f "$CX_ROOT/lib/external/libd3dshared.dylib" ]; then
  export CX_APPLEGPTK_LIBD3DSHARED_PATH="$CX_ROOT/lib/external/libd3dshared.dylib"
fi

wine_unix="$CX_ROOT/lib/wine/x86_64-unix"
WINELOADER="$wine_unix/wine"
WINESERVER="$CX_ROOT/bin/wineserver"
[ -x "$WINESERVER" ] || WINESERVER="$CX_ROOT/bin/wineserver-x86"

find_wine() {
  for candidate in \
    "$WINELOADER" \
    "$CX_ROOT/CrossOver-Hosted Application/wine64" \
    "$CX_ROOT/bin/wine64" \
    "$CX_ROOT/bin/wine"
  do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

wine_bin=""
if [ "${BRIDGEPLAY_DRY_RUN:-0}" = "1" ]; then
  wine_bin="$WINELOADER"
else
  wine_bin=$(find_wine) || fail_runner 1 "standalone-run: no wine binary found under $CX_ROOT"
fi

export WINELOADER="$wine_bin"
[ -x "$WINESERVER" ] && export WINESERVER
export WINEDLLPATH="$CX_ROOT/lib/wine/x86_64-windows:$wine_unix${WINEDLLPATH:+:$WINEDLLPATH}"
export PATH="$CX_ROOT/bin:$PATH"

export WINEPREFIX="$BRIDGEPLAY_PREFIX"
export WINEARCH="win64"
export WINEESYNC=1
export WINEMSYNC=1
export ROSETTA_ADVERTISE_AVX=1
export SDL_JOYSTICK_MFI=0
export MVK_CONFIG_RESUME_LOST_DEVICE=1

if [ "$backend" = "d3dmetal" ] \
  && [ -d "$CX_ROOT/lib/notproton-backends" ] \
  && [ ! -f "$CX_ROOT/lib/notproton-backends/d3dmetal.enabled" ] \
  && [ ! -f "$CX_ROOT/lib64/apple_gptk/external/libd3dshared.dylib" ] \
  && [ -d "$CX_ROOT/lib/notproton-backends/dxmt" ]; then
  echo "standalone-run: D3DMetal is not linked in $CX_ROOT; falling back to dxmt" >&2
  backend="dxmt"
fi

case "$backend" in
  d3dmetal)
    export CX_GRAPHICS_BACKEND="d3dmetal"
    export D3DM_ENABLE_METALFX=1
    ;;
  dxmt)
    export CX_GRAPHICS_BACKEND="dxmt"
    export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+${WINEDLLOVERRIDES};}d3d10core,d3d11,dxgi,d3d12=n,b"
    ;;
  dxvk)
    export CX_GRAPHICS_BACKEND="dxvk"
    export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+${WINEDLLOVERRIDES};}d3d10core,d3d11,dxgi=n,b"
    ;;
  *)
    fail_runner 2 "standalone-run: unknown BRIDGEPLAY_BACKEND '$backend' (expected d3dmetal, dxmt, or dxvk)"
    ;;
esac

if [ -n "${BRIDGEPLAY_OVERLAY_SHIM:-}" ] && [ -f "$BRIDGEPLAY_OVERLAY_SHIM" ]; then
  export DYLD_INSERT_LIBRARIES="${BRIDGEPLAY_OVERLAY_SHIM}${DYLD_INSERT_LIBRARIES:+:${DYLD_INSERT_LIBRARIES}}"
fi

if [ "${BRIDGEPLAY_DRY_RUN:-0}" = "1" ]; then
  printf 'WINE=%s\n' "$wine_bin"
  printf 'WINEPREFIX=%s\n' "$WINEPREFIX"
  printf 'BACKEND=%s\n' "$backend"
  printf 'RETINA=%s\n' "$retina"
  printf 'EXEC=%s\n' "$*"
  exit 0
fi

mkdir -p "$WINEPREFIX"

if [ ! -s "$WINEPREFIX/system.reg" ]; then
  if ! "$wine_bin" wineboot -u >/dev/null 2>&1; then
    if [ "${BRIDGEPLAY_INIT_ONLY:-0}" = "1" ]; then
      fail_runner 1 "standalone-run: wineboot failed to initialize prefix at $WINEPREFIX"
    fi
  fi
fi

if [ "${BRIDGEPLAY_INIT_ONLY:-0}" = "1" ]; then
  if [ ! -s "$WINEPREFIX/system.reg" ]; then
    fail_runner 1 "standalone-run: prefix initialization did not create $WINEPREFIX/system.reg"
  fi
  exit 0
fi

stage_backend_dlls() {
  backend_root="$CX_ROOT/lib/notproton-backends"
  [ -d "$backend_root" ] || return 0

  sys32="$WINEPREFIX/drive_c/windows/system32"
  syswow="$WINEPREFIX/drive_c/windows/syswow64"
  [ -d "$sys32" ] || return 0

  staged_list="$WINEPREFIX/.bridgeplay-staged-dlls"
  staged_new="$WINEPREFIX/.bridgeplay-staged-dlls.new"

  was_staged() {
    [ -f "$staged_list" ] && grep -Fxq "$1" "$staged_list" 2>/dev/null
  }

  restore_dll() {
    rel="$1"
    dst="$WINEPREFIX/drive_c/windows/$rel"
    bak="$dst.bridgeplay-user-bak"
    arch_dir="x86_64-windows"
    case "$rel" in syswow64/*) arch_dir="i386-windows" ;; esac
    dll="${rel#*/}"
    if [ -f "$bak" ]; then
      mv -f "$bak" "$dst"
    elif [ -e "$CX_ROOT/lib/wine/$arch_dir/$dll" ]; then
      cp -fL "$CX_ROOT/lib/wine/$arch_dir/$dll" "$dst" 2>/dev/null || true
    fi
  }

  place_dll() {
    src="$1"
    rel="$2"
    dst="$WINEPREFIX/drive_c/windows/$rel"
    bak="$dst.bridgeplay-user-bak"
    if [ -e "$dst" ] && [ ! -f "$bak" ] && ! was_staged "$rel"; then
      cp -fP "$dst" "$bak" 2>/dev/null || true
    fi
    cp -fL "$src" "$dst"
    printf '%s\n' "$rel" >> "$staged_new"
  }

  # Restore any DLLs previously staged by Bridgeplay before applying the chosen backend.
  if [ -f "$staged_list" ]; then
    while IFS= read -r rel; do
      [ -n "$rel" ] && restore_dll "$rel"
    done < "$staged_list"
    rm -f "$staged_list"
  fi

  : > "$staged_new"

  case "$backend" in
    dxmt|dxvk)
      if [ -d "$backend_root/$backend/x86_64-windows" ]; then
        for src in "$backend_root/$backend/x86_64-windows/"*.dll; do
          [ -f "$src" ] && place_dll "$src" "system32/${src##*/}"
        done
      fi
      if [ -d "$syswow" ] && [ -d "$backend_root/$backend/i386-windows" ]; then
        for src in "$backend_root/$backend/i386-windows/"*.dll; do
          [ -f "$src" ] && place_dll "$src" "syswow64/${src##*/}"
        done
      fi
      if [ "$backend" = "dxmt" ] \
        && [ -f "$backend_root/d3dmetal.enabled" ] \
        && [ -f "$backend_root/d3d12-stub/x86_64-windows/d3d12.dll" ]; then
        place_dll "$backend_root/d3d12-stub/x86_64-windows/d3d12.dll" "system32/d3d12.dll"
      fi
      # DXVK does not ship its own dxgi.dll; on D3DMetal engines restore Wine's stock
      # dxgi.dll (non-symlink) instead of Apple's D3DMetal dxgi.dll.
      if [ "$backend" = "dxvk" ] && [ ! -f "$backend_root/dxvk/x86_64-windows/dxgi.dll" ]; then
        stock_dxgi="$backend_root/wine-stock/x86_64-windows/dxgi.dll"
        if [ -f "$stock_dxgi" ] && [ ! -L "$stock_dxgi" ]; then
          place_dll "$stock_dxgi" "system32/dxgi.dll"
        elif [ -e "$CX_ROOT/lib/wine/x86_64-windows/dxgi.dll" ]; then
          place_dll "$CX_ROOT/lib/wine/x86_64-windows/dxgi.dll" "system32/dxgi.dll"
        fi
      fi
      ;;
  esac

  if [ -s "$staged_new" ]; then
    mv -f "$staged_new" "$staged_list"
  else
    rm -f "$staged_new"
  fi
}

stage_backend_dlls

if [ "$retina" = "1" ]; then
  "$wine_bin" reg add 'HKCU\Software\Wine\Mac Driver' /v RetinaMode /t REG_SZ /d y /f >/dev/null 2>&1 || true
else
  "$wine_bin" reg delete 'HKCU\Software\Wine\Mac Driver' /v RetinaMode /f >/dev/null 2>&1 || true
fi

runner_started=1
if [ -n "${BRIDGEPLAY_STATUS_FILE:-}" ]; then
  set +e
  "$wine_bin" "$@"
  game_rc=$?
  exit "$game_rc"
fi

if [ "${BRIDGEPLAY_SYNC_SAVES:-0}" = "1" ] && [ -x "${BRIDGEPLAY_LEGENDARY_BIN:-}" ] && [ -n "${BRIDGEPLAY_APP_NAME:-}" ]; then
  set +e
  "$wine_bin" "$@"
  game_rc=$?
  LANG="${LANG:-en_US.UTF-8}" LC_ALL="${LC_ALL:-en_US.UTF-8}" \
    "$BRIDGEPLAY_LEGENDARY_BIN" -y sync-saves "$BRIDGEPLAY_APP_NAME" --accept-path --skip-download </dev/null >/dev/null 2>&1 || true
  exit "$game_rc"
fi

exec "$wine_bin" "$@"
