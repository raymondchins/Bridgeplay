import Foundation
import Testing

@testable import BridgeplayApp

@Suite("Reports describe the Mac and the last launch")
struct GameReportTests {

    private let log = """
        runner: build winecx-11.15 (WineCX 11.15 (msync, D3DMetal)) at /Users/tester/Library/Application Support/bridgeplay/runners/a
        graphics: backend=dxmt
        === launching (run): /Users/tester/Library/Application Support/bridgeplay/runners/a/wine
        runner: build winecx-11.17 (WineCX 11.17 (msync, D3DMetal)) at /Users/tester/Library/Application Support/bridgeplay/runners/b
        graphics: backend=d3dmetal (carried over from the last launch)
        """

    @Test("Chip is named by pattern, memory maps onto the form's options")
    func machineFields() {
        #expect(GameReport.chip("Apple M5 Max") == "M5 Max")
        #expect(GameReport.chip("Apple M9") == "M9")
        #expect(GameReport.chip("Apple M6 Pro") == "M6 Pro")
        #expect(GameReport.chip("Apple M4 Ultra") == "M4 Ultra")
        #expect(GameReport.chip("Apple A18 Pro") == "A18 Pro")
        #expect(GameReport.chip("  Apple  M5   Max ") == "M5 Max")
        #expect(GameReport.chip("M3") == "M3")
        for unknown in ["", "Apple", "Apple M5 Max (Virtual)", "Apple M7 Extreme", "Apple M0", "Apple m5",
                        "Apple Mac17,5", "Intel(R) Core(TM) i9-9980HK CPU @ 2.40GHz", "Apple M5 Max Pro"] {
            #expect(GameReport.chip(unknown) == "Other")
        }
        #expect(GameReport.memory(64 * 1_073_741_824) == "64 GB")
        #expect(GameReport.memory(20 * 1_073_741_824) == "Other")
    }

    @Test("The last launch in the log wins")
    func lastLaunch() {
        let launch = GameReport.lastLaunch(in: log)
        #expect(launch.engine == "WineCX 11.17 (msync, D3DMetal)")
        #expect(launch.backend == "d3dmetal")
    }

    @Test("A run aborted before launch does not replace the one that ran",
          arguments: ["bridgeplay", "notproton"])
    func abortedRun(abortedHeader: String) {
        let runs = """
            === bridgeplay run Thu Oct 22 09:44:35 WIB 2026 ===
            runner: build winecx-11.17 (WineCX 11.17 (msync, D3DMetal)) at /a
            graphics: backend=d3dmetal (auto-detected, the engine has D3DMetal)
            === launching (waitforexitandrun): /a/wine /g/INSIDE.exe ===
            === \(abortedHeader) run Thu Oct 22 09:48:47 WIB 2026 ===
            runner: build winehq-11.15 (WineHQ 11.15 - Rosetta) at /b
            === prefix was last run by build winecx-11.17 and this compatibility tool runs winehq-11.15 ===
            === aborted during prefix build check (exit 1) before launch ===
            """
        let launch = GameReport.lastLaunch(in: runs)
        #expect(launch.engine == "WineCX 11.17 (msync, D3DMetal)")
        #expect(launch.backend == "d3dmetal")
        #expect(launch.id == "winecx-11.17")
        let only = GameReport.lastLaunch(in: runs.components(separatedBy: "\n").suffix(4).joined(separator: "\n"))
        #expect(only.engine == "WineHQ 11.15 - Rosetta")
    }

    @Test("A Steam helper does not replace the game that ran before it", arguments: ["run", "runinprefix"])
    func helperRun(verb: String) {
        let launch = GameReport.lastLaunch(in: """
            === bridgeplay run earlier ===
            verb=waitforexitandrun
            runner: build winecx-11.17 (WineCX 11.17) at /a
            graphics: backend=d3dmetal
            === bridgeplay run later ===
            verb=\(verb)
            runner: build winehq-11.15 (WineHQ 11.15) at /b
            graphics: backend=dxvk
            """)
        #expect(launch.id == "winecx-11.17")
        #expect(launch.backend == "d3dmetal")
    }

    @Test("A legacy run can succeed after an aborted run")
    func legacyRunAfterAbort() {
        let runs = """
            === bridgeplay run earlier ===
            runner: build winecx-11.15 (WineCX 11.15) at /a
            graphics: backend=dxmt
            === bridgeplay run aborted ===
            runner: build winehq-11.15 (WineHQ 11.15) at /b
            === aborted during prefix build check (exit 1) before launch ===
            === notproton run later ===
            runner: build winecx-11.17 (WineCX 11.17) at /c
            graphics: backend=d3dmetal
            """
        let launch = GameReport.lastLaunch(in: runs)
        #expect(launch.engine == "WineCX 11.17")
        #expect(launch.backend == "d3dmetal")
        #expect(launch.id == "winecx-11.17")
    }

    @Test("The copied log hides the home folder")
    func redaction() {
        let text = GameReport.redacted(log, home: "/Users/tester")
        #expect(!text.contains("/Users/tester"))
        #expect(text.contains("~/Library/Application Support/bridgeplay"))
    }

    @Test("A numbered computer name is hidden before whitespace and at the end of the log")
    func numberedComputerName() {
        let name = "Jane's MacBook Pro (2)"
        let raw = "host \(name) connected\npeer \(name)"
        let text = GameReport.redacted(raw, home: "", user: "", computerNames: [name])
        #expect(text == "host <computer> connected\npeer <computer>")
    }

    @Test("The copy hides Steam accounts, IDs, user, computer and drive names")
    func privateDetails() {
        let raw = """
            SteamUser=player_one
            SteamAppUser=player_one
            STEAMVIDEOTOKEN=1002
            SteamAppId=1245620
            SteamInternal_SetMinidumpSteamID:  Caching Steam ID:  76561198012345678 [API loaded no]
            account [U:1:52079950] signed in
            bash    76349 tester    8w   REG   1,18        0 57027247 /Users/tester/Library/x.lock
            STEAM_COMPAT_LIBRARY_PATHS=/Volumes/Tester's T7/SteamLibrary:/Volumes/Preboot/x
            host Testers-MacBook-Pro wrote to someone@example.com
            C:/users/crossover/AppData
            could not open working directory L"Z:\\Users\\oldname\\Library" C:\\users\\crossover
            """
        let text = GameReport.redacted(raw, home: "/Users/tester", user: "tester",
                                       computerNames: ["Tester's MacBook Pro", "Testers-MacBook-Pro"])
        for secret in ["oldname", "player_one", "1002", "76561198012345678", "52079950", "tester", "Tester's T7",
                       "Testers-MacBook-Pro", "someone@example.com"] {
            #expect(!text.contains(secret), "\(secret) is still in the log")
        }
        #expect(text.contains("SteamUser=<redacted>"))
        #expect(text.contains("SteamAppId=1245620"))
        #expect(text.contains("bash    76349 <user>    8w"))
        #expect(text.contains("/Volumes/<drive>/SteamLibrary:/Volumes/Preboot/x"))
        #expect(text.contains("C:/users/crossover/AppData"))
        #expect(text.contains("~/Library/x.lock"))
    }

    @Test("The account ID in a Steam userdata path is hidden")
    func userdataPaths() {
        let raw = #"""
            C:\Program Files (x86)\Steam\userdata\52345678\1245620\remote\save.dat
            C:\\Program Files (x86)\\Steam\\userdata\\52345678\\730\\cfg
            /Users/tester/Library/Application Support/Steam/userdata/52345678/730/local/cfg/config.cfg
            """#
        let text = GameReport.redacted(raw, home: "/Users/tester", user: "tester", computerNames: [])
        #expect(!text.contains("52345678"))
        #expect(text.contains(#"userdata\<id>\1245620"#))
        #expect(text.contains(#"userdata\\<id>\\730"#))
        #expect(text.contains("userdata/<id>/730"))
    }

    @Test("A drive name in a Windows path is hidden")
    func windowsDrivePaths() {
        let raw = #"""
            could not open working directory L"Z:\\Volumes\\Tester's T7\\SteamLibrary\\steamapps"
            Z:\Volumes\Tester's T7\SteamLibrary\steamapps\common\Game\game.exe
            L"Z:\\Volumes\\Cl\00e9 perso\\SteamLibrary"
            Z:\Volumes\Macintosh HD\Games
            """#
        let text = GameReport.redacted(raw, home: "/Users/tester", user: "tester", computerNames: [])
        #expect(!text.contains("T7") && !text.contains("perso"))
        #expect(text.contains(#"L"Z:\\Volumes\\<drive>\\SteamLibrary\\steamapps""#))
        #expect(text.contains(#"Z:\Volumes\<drive>\SteamLibrary\steamapps\common\Game\game.exe"#))
        #expect(text.contains(#"L"Z:\\Volumes\\<drive>\\SteamLibrary""#))
        #expect(text.contains(#"Z:\Volumes\Macintosh HD\Games"#))
    }

    @Test("Hiding a Windows drive name keeps what follows it", arguments: [
        (#"Z:\Volumes\Backup\2026\Game.exe"#, #"Z:\Volumes\<drive>\2026\Game.exe"#),
        (#"Z:\Volumes\Backup\Decade\game.exe"#, #"Z:\Volumes\<drive>\Decade\game.exe"#),
        (#"L"Z:\\Volumes\\Backup\\2026\\Game.exe""#, #"L"Z:\\Volumes\\<drive>\\2026\\Game.exe""#),
        (#"L"Z:\\Volumes\\Backup" (access denied)"#, #"L"Z:\\Volumes\\<drive>" (access denied)"#),
        (#"L"Z:\\Volumes\\Backup" L"Z:\\Users\\alice\\file""#, #"L"Z:\\Volumes\\<drive>" L"Z:\\Users\\<user>\\file""#),
        (#"Z:\Volumes\Preboot"#, #"Z:\Volumes\Preboot"#),
        (#"L"Z:\\Volumes\\Macintosh HD""#, #"L"Z:\\Volumes\\Macintosh HD""#),
        (#"L"Z:\\Volumes\\Preboot\00e9 perso\\Games""#, #"L"Z:\\Volumes\\<drive>\\Games""#),
    ])
    func windowsDrivePathEnds(raw: String, expected: String) {
        #expect(GameReport.redacted(raw, home: "/Users/tester", user: "tester", computerNames: []) == expected)
    }

    @Test("A home folder that isn't spelled like this one's is hidden too")
    func otherHomes() {
        let raw = """
            === exit cause: wine: could not load /Users/josé/Library/x.dll ===
            lsof: /Users/other/Library/y.lock and /Users/tester/z
            STEAM_COMPAT_LIBRARY_PATHS=/Users/Shared/SteamLibrary
            accounts named like it: /Users/Shared-jane/a /Users/Shared.work/b
            only the folder: /Users/Shared
            """
        let text = GameReport.redacted(raw, home: "/Users/tester", user: "tester", computerNames: [])
        #expect(!text.contains("jos") && !text.contains("other") && !text.contains("jane") && !text.contains("work"))
        #expect(text.contains("like it: /Users/<user>/a /Users/<user>/b"))
        #expect(text.contains("only the folder: /Users/Shared"))
        #expect(text.contains("load /Users/<user>/Library/x.dll"))
        #expect(text.contains("lsof: /Users/<user>/Library/y.lock and ~/z"))
        #expect(text.contains("=/Users/Shared/SteamLibrary"))
    }
}
