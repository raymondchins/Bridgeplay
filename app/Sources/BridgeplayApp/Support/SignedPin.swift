// Pins for the Mach-O files Bridgeplay ships in its bundle and lays into Wine

import Foundation

// Each one is committed signed ad hoc and pinned by that file's sha256. A release re-signs it
// with the Developer ID so Apple notarizes the app (Makefile, `app`), which changes the bytes
// but not the code. So it also matches by its hash without the signature
// (MachOBuild.hashesIgnoringSignature), and an engine laid out by either build stays current.
enum SignedPin {
    // sha256 as committed -> hash without the signature. SignedPinTests checks every entry
    // against the file in Resources, so a rebuilt binary needs its line updated here.
    static let content: [String: String] = [
        // cabextract (PrefixTools, for Winetricks)
        "8c8f3b80ce8998b952df3638abcacd44161793646376fa549d9f33ab8aeea171":
            "d8ac10ff9343a991c7a8d8de6f9576db29c0febe0a0f9ebc807c7a12cfd4d034",
        // libSDL2-2.0.0.dylib (includes IOKit IOUSBLib USB XInput driver)
        "1455cb2f1f478950e41cb7a39e63cabe48292241f88d97e882cc66935d0385d3":
            "ef1cadea8570bf953b7c350b1176f2862d69ecb6c4b70aac85f283aacb03f562",
        // win32u-winecx-11.17.so
        "b012382d09b2ff1b3c0750d93867f72dd04a7c902bc4179be406b6c558ab162d":
            "656c033cb8aa1c8b55117d68047e0d4c39aa0be90db60f366d54a1059abb2988",
        // win32u-winecx-11.23.so
        "73be648ace9b1879d706c62db2b33cfe3692fd6c287b89bab16ff1b3c63f1cc1":
            "74b63614bb81429a40c82d5d85a40b6bf05cefae665ec19eb50591aab424b0ed",
        // winebus-winecx-11.15.so
        "1bc53184f5d026ab84a26cf6ef721348fc3b028c019ff969e69eb6cf9b9d1af9":
            "e57838d1adb71daf921748f2f9591cdcd2d25631a02b84cb9dddd9a110d81b27",
        // winebus-winecx-11.17.so
        "6223c035c824c90708abbc3e733f8d1d6ed6b8b4e9a3e1a5c813493ceba50473":
            "b86ea933eead8dd6ed52863c47a07fa5f79a1ec575e5d55980a1dad0e3f76615",
        // winecoreaudio-winecx-11.17.so
        "119cd426e830583c80d420507acb258f70c6b243788900758da1cd0c3689ef9b":
            "5e9e386f9d602e5373bdd93ac28011fff51f03c5112d264d32005ee24aa2aab9",
        // ntdll-winecx-11.17.so
        "1fabfea57929894f26f9c55776afd38e8a08b8127d234ff4da3c96f457a1d435":
            "c65289dd2c38c974c84a38166ae3e11f8f4a9c4ca3bbe8734c6d6433aa00473c",
        // ntdll-winecx-11.23.so
        "19bcf66cf4aebec20b1ebd9f18752351301e941a5447f30120ae8525bc572c87":
            "4876d9651f3290fcb45b84db53629b1aea8714476c6f543c3459c805eddd3744",
        // winecoreaudio-winecx-11.23.so
        "be140096fc276bf49ecc1e4342add7fa662735aafd6cbbff0f791fb389c59a33":
            "7980a6093766071def6faf06bdc8af4c27b9a6a2dbc44f847e6c98398981b8b2",
        // winemac-winecx-11.15.so
        "76d8f93839386f37e8badf0c82bb31b5ead22ac580f17896f9d2a729af0fc147":
            "bb78304668d8e4098602285e7c0e4061aec627a8ab687aa576092fd2d82765bd",
        // winemac-winecx-11.17.so
        "aa192f846ad15d56de200fc92752eaf2d455700846ae2cf1ccc7b27b535f1c00":
            "2961137b297518ab99ca11f65d00388d3521bd1e9f7a118219f7617523dc841b",
        // winemac-winecx-11.23.so
        "ec6552a1316ec79db53e1a0cf492e2c8901ca5482aa0ef4b044076325b77a259":
            "63b1a2e4428b354e9bf046abae88ddb30c1ed7166f26c6ce385893dff1535f62",
        // winemac-winehq-11.15.so
        "d95fe40b6321ba8a34933a6b394af6d75547220a7168896c357af3a32377b08f":
            "fe3188214322d862ca54761fd9ab70b95afe5b670684a99284dd0b0b5101c383",
    ]

    // The committed bytes, or the same code under any valid signature.
    static func matches(_ file: URL, sha256 pin: String) -> Bool {
        guard let actual = Digest.sha256IfPresent(file) else { return false }
        if actual == pin { return true }
        guard let expected = content[pin],
              (try? Shell.run("/usr/bin/codesign", ["--verify", "--strict", file.path(percentEncoded: false)]))?.succeeded == true,
              let hashes = try? MachOBuild.hashesIgnoringSignature(of: file)
        else { return false }
        return hashes.joined(separator: ",") == expected
    }
}
