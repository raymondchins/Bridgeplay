# discord-bridge

`discord-bridge.exe` carries a Windows game's Discord RPC to the native macOS Discord client.
The run script starts it in the game's prefix with the TCP port of the Mac helper's relay. It
serves `\\.\pipe\discord-ipc-0` through `\\.\pipe\discord-ipc-9`; for each client connection it
connects to `127.0.0.1:<port>`, sends the 32-byte `BRIDGEPLAY_DISCORD_TOKEN` from its
environment and one index byte (0 to 9), then copies bytes in both directions. The relay checks
the token and maps index N to Discord's `discord-ipc-N` Unix socket. It marks itself a Wine
system process and exits when wineserver shuts down, so it does not keep a finished game
running in Steam.

The app ships it in its payload beside the `discord-presence` helper, and the run script starts
it with the selected engine's Wine loader. No engine file changes, so a pin change does not
send installed engines to Update and Set Up.

## Build

    discord-bridge/build.sh    # needs x86_64-w64-mingw32-gcc (brew install mingw-w64)

The build is reproducible and prints the sha256. Copy `discord-bridge.exe` to
`app/Sources/BridgeplayApp/Resources/discord-bridge.exe`, update `discordBridgePin` in
`app/Sources/BridgeplayApp/Model/InstallPayload.swift`, and update the sha256 row in
`docs/WINECX.md`.
