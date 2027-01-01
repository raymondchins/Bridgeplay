#!/bin/sh
# Builds discord-bridge/discord-bridge.exe (x86_64 PE). Reproducible: no timestamp or build id.
set -eu
cd "$(dirname "$0")"
x86_64-w64-mingw32-gcc -O2 -s -Wall -Wextra -Wno-unused-parameter \
  -Wl,--no-insert-timestamp -Wl,--build-id=none \
  -o discord-bridge.exe bridge.c -lws2_32 -lntdll
shasum -a 256 discord-bridge.exe
