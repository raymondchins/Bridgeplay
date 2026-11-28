# gamefixes

Per-game defaults shipped with Bridgeplay: one `<appid>.conf` per game, plus `default.conf`
for every game, and an `<appid>.seed` for the few games that need files in place before their
first start. `make app-payload` bundles them into the app, which installs them into
`~/Library/Application Support/bridgeplay/gamefixes-default/`. The format, the allowed keys
and the order the files are read in are in [docs/GAMEFIXES.md](../docs/GAMEFIXES.md).

Add a file only with evidence, and cite it in a comment: a PCGamingWiki page, a umu-protonfixes
`gamefixes-steam/<appid>.py`, or a test run in `compat/runs/`. Launch arguments from
umu-protonfixes go in `ARGS`. Winetricks has no equivalent here. Files a game needs before its
first start go in `<appid>.seed` (format in docs/GAMEFIXES.md, Seed files), and only with a
test run showing the game breaks without them. Checked 2026-10-09 against all appids in `compat/games.json`: only 782330,
1245620, 377160, 22380, 489830 have a protonfix.

`EXE` and `EXE_FROM` start a game's own exe when its publisher launcher fails under Wine
(`949230.conf`, Cities: Skylines II). Seed one only when reports show the launcher failing and
the game running started directly, always with `EXE_FROM` naming the launcher, and never for a
launcher that anti-cheat or DRM needs (the run script refuses those anyway). See
[Skipping a launcher](../docs/GAMEFIXES.md#skipping-a-launcher).
