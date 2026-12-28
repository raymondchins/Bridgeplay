import Foundation
import Testing

@testable import BridgeplayApp

@Suite("Controllers page")
struct ControllerSetupTests {

    private static func pad(xinput: Bool = false) -> ControllerSetup.Pad {
        .init(id: 1, name: "Pad", vendor: 0x045e, product: 0x028e, connection: .usb, usbXInput: xinput)
    }

    @Test("The status file's first line, any case, anything else unknown")
    func parsesAccess() {
        #expect(ControllerSetup.parseAccess("granted\n") == .granted)
        #expect(ControllerSetup.parseAccess(" Denied \nextra") == .denied)
        #expect(ControllerSetup.parseAccess("unknown") == .unknown)
        #expect(ControllerSetup.parseAccess("") == .unknown)
        #expect(ControllerSetup.parseAccess("yes") == .unknown)
    }

    @Test("Missing, or written before the running Steam started, is unknown")
    func staleness() {
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(ControllerSetup.access(contents: nil, written: nil, steamStarted: nil) == .unknown)
        #expect(ControllerSetup.access(contents: "granted", written: start.addingTimeInterval(-1), steamStarted: start) == .unknown)
        #expect(ControllerSetup.access(contents: "granted", written: start.addingTimeInterval(5), steamStarted: start) == .granted)
        #expect(ControllerSetup.access(contents: "granted", written: nil, steamStarted: start) == .unknown)
        // Steam closed: the last answer stands
        #expect(ControllerSetup.access(contents: "denied", written: start, steamStarted: nil) == .denied)
    }

    @Test("Reads the file from a support folder")
    func readsFile() throws {
        let folder = URL.temporaryDirectory.appending(path: "bp-pad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(ControllerSetup.readAccess(folder: folder, steamStarted: nil) == .unknown)
        try Data("granted\n".utf8).write(to: folder.appending(path: ControllerSetup.accessFile))
        #expect(ControllerSetup.readAccess(folder: folder, steamStarted: nil) == .granted)
        #expect(ControllerSetup.readAccess(folder: folder, steamStarted: .now.addingTimeInterval(60)) == .unknown)
    }

    @Test("USB XInput interfaces: Xbox 360 and Xbox One styles only")
    func xinput() {
        #expect(ControllerSetup.isUSBXInput(interfaceClass: 0xFF, subclass: 0x5D, protocol: 0x01))
        #expect(ControllerSetup.isUSBXInput(interfaceClass: 0xFF, subclass: 0x47, protocol: 0xD0))
        #expect(!ControllerSetup.isUSBXInput(interfaceClass: 0xFF, subclass: 0x5D, protocol: 0x03))
        #expect(!ControllerSetup.isUSBXInput(interfaceClass: 0x03, subclass: 0x5D, protocol: 0x01))
        #expect(!ControllerSetup.isUSBXInput(interfaceClass: nil, subclass: nil, protocol: nil))
    }

    @Test("HID gamepads and transports")
    func hid() {
        #expect(ControllerSetup.isGamepad(usagePage: 1, usage: 5))
        #expect(ControllerSetup.isGamepad(usagePage: 1, usage: 4))
        #expect(!ControllerSetup.isGamepad(usagePage: 1, usage: 6))
        #expect(!ControllerSetup.isGamepad(usagePage: 12, usage: 5))
        #expect(ControllerSetup.isSteamController(vendor: 0x28de, transport: "Bluetooth Low Energy"))
        #expect(ControllerSetup.isSteamController(vendor: 0x28de, transport: "USB"))
        #expect(!ControllerSetup.isSteamController(vendor: 0x28de, transport: "Virtual"))
        #expect(!ControllerSetup.isSteamController(vendor: 0x045e, transport: "USB"))
        #expect(ControllerSetup.isVirtual(transport: "Virtual"))
        #expect(!ControllerSetup.isVirtual(transport: "Bluetooth Low Energy"))
        #expect(!ControllerSetup.isVirtual(transport: nil))
        #expect(ControllerSetup.connection(transport: "USB") == .usb)
        #expect(ControllerSetup.connection(transport: "Bluetooth Low Energy") == .bluetooth)
        #expect(ControllerSetup.connection(transport: nil) == .other)
    }

    @Test("The first step not done")
    func steps() {
        #expect(ControllerSetup.step(pads: [], gameControllers: 0, access: .granted, tested: true) == .connect)
        #expect(ControllerSetup.step(pads: [Self.pad(xinput: true)], gameControllers: 0, access: .granted, tested: false) == .connect)
        #expect(ControllerSetup.step(pads: [Self.pad()], gameControllers: 0, access: .unknown, tested: true) == .allow)
        #expect(ControllerSetup.step(pads: [], gameControllers: 1, access: .denied, tested: false) == .allow)
        #expect(ControllerSetup.step(pads: [Self.pad()], gameControllers: 1, access: .granted, tested: false) == .test)
        #expect(ControllerSetup.step(pads: [Self.pad()], gameControllers: 1, access: .granted, tested: true) == .ready)
    }
}
