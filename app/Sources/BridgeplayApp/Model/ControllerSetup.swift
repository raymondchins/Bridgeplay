import Darwin
import Foundation
import IOKit

// The Controllers page's logic: which pads macOS sees, whether Steam may read them, and which
// of the three steps (Connect, Allow, Test) the player is on.
enum ControllerSetup {

    // MARK: Steam's Input Monitoring access

    enum SteamAccess: Equatable, Sendable {
        case granted, denied, unknown
    }

    // One line, granted | denied | unknown, written by the dylib inside Steam.
    static let accessFile = "steam-input-access"

    static func parseAccess(_ text: String) -> SteamAccess {
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        switch line {
        case "granted": return .granted
        case "denied": return .denied
        default: return .unknown
        }
    }

    // A file written before the running Steam started is from an older Steam: unknown until
    // this one checks. With Steam closed the last answer stands.
    static func access(contents: String?, written: Date?, steamStarted: Date?) -> SteamAccess {
        guard let contents else { return .unknown }
        if let steamStarted, (written ?? .distantPast) < steamStarted { return .unknown }
        return parseAccess(contents)
    }

    static func clearAccess(folder: URL = SteamHealthStore.supportFolder()) {
        try? FileManager.default.removeItem(at: folder.appending(path: accessFile))
    }

    static func readAccess(folder: URL = SteamHealthStore.supportFolder(), steamStarted: Date? = steamStart()) -> SteamAccess {
        let file = folder.appending(path: accessFile)
        let written = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return access(contents: try? String(contentsOf: file, encoding: .utf8), written: written, steamStarted: steamStarted)
    }

    // When this user's steam_osx started, nil when it isn't running.
    static func steamStart() -> Date? {
        let starts = SteamHealthStore.allPids().filter(SteamHealthStore.isThisUsersSteam).compactMap { pid -> Date? in
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1e6)
        }
        return starts.max()
    }

    // MARK: Pads

    struct Pad: Equatable, Identifiable, Sendable {
        enum Connection: Equatable, Sendable {
            case usb, bluetooth, other
        }

        let id: UInt64
        let name: String?
        let vendor: Int
        let product: Int
        let connection: Connection
        // A USB XInput pad: no HID interface, so macOS has no driver for it.
        let usbXInput: Bool
        var usbXInputReleaseSupported = false
        var usbXInputReleaseEnabled = false

        var usable: Bool { !usbXInput || usbXInputReleaseEnabled }
        // Games see it through Steam Input's virtual pad, not directly.
        var isSteamController: Bool { vendor == valveVendor }

        var ids: String { String(format: "%04x:%04x", vendor, product) }
    }

    static func connection(transport: String?) -> Pad.Connection {
        switch transport?.lowercased() {
        case "usb": .usb
        case let value? where value.hasPrefix("bluetooth"): .bluetooth
        default: .other
        }
    }

    // Generic Desktop joystick, gamepad or multi-axis controller.
    static func isGamepad(usagePage: Int?, usage: Int?) -> Bool {
        usagePage == 1 && [4, 5, 8].contains(usage ?? 0)
    }

    static let valveVendor = 0x28de

    // A real Valve controller. It reports itself as a mouse and keyboard, not a gamepad;
    // Steam Input's own virtual devices share the vendor ID but use the Virtual transport.
    static func isSteamController(vendor: Int?, transport: String?) -> Bool {
        vendor == valveVendor && !isVirtual(transport: transport)
    }

    // Steam Input's virtual pad mirrors a real controller that is listed on its own.
    static func isVirtual(transport: String?) -> Bool { transport?.lowercased() == "virtual" }

    // Xbox 360 (0xFF/0x5D/0x01) and Xbox One (0xFF/0x47/0xD0) style USB interfaces.
    static func isUSBXInput(interfaceClass: Int?, subclass: Int?, protocol: Int?) -> Bool {
        guard interfaceClass == 0xFF else { return false }
        return (subclass == 0x5D && `protocol` == 0x01) || (subclass == 0x47 && `protocol` == 0xD0)
    }

    // Read from the I/O Registry only: no device is opened, so Bridgeplay never needs Input
    // Monitoring itself and macOS never asks for it.
    static func connectedPads() -> [Pad] {
        var pads: [Pad] = []
        let releaseMarker = SteamHealthStore.supportFolder().appending(path: "release-xinput-usb")
        let releaseEnabled = FileManager.default.fileExists(atPath: releaseMarker.path)
        forEachService("IOHIDDevice") { service in
            let pairs = property(service, "DeviceUsagePairs") as? [[String: Int]] ?? []
            let vendor = int(service, "VendorID") ?? 0, product = int(service, "ProductID") ?? 0
            let transport = string(service, "Transport")
            guard !isVirtual(transport: transport) else { return }
            if isSteamController(vendor: vendor, transport: transport) {
                // One entry per controller, even when it exposes several HID interfaces.
                guard !pads.contains(where: { $0.vendor == vendor && $0.product == product }) else { return }
                pads.append(Pad(id: entryID(service), name: "Steam Controller", vendor: vendor, product: product,
                                connection: connection(transport: transport), usbXInput: false))
                return
            }
            guard isGamepad(usagePage: int(service, "PrimaryUsagePage"), usage: int(service, "PrimaryUsage"))
                || pairs.contains(where: { isGamepad(usagePage: $0["DeviceUsagePage"], usage: $0["DeviceUsage"]) })
            else { return }
            pads.append(Pad(id: entryID(service), name: string(service, "Product"), vendor: vendor, product: product,
                            connection: connection(transport: transport), usbXInput: false))
        }
        forEachService("IOUSBHostInterface") { service in
            guard isUSBXInput(interfaceClass: int(service, "bInterfaceClass"), subclass: int(service, "bInterfaceSubClass"),
                              protocol: int(service, "bInterfaceProtocol")) else { return }
            var parent: io_registry_entry_t = 0
            let device = IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS ? parent : 0
            defer { if device != 0 { IOObjectRelease(device) } }
            let id = device != 0 ? entryID(device) : entryID(service)
            guard !pads.contains(where: { $0.id == id }) else { return }
            let source = device != 0 ? device : service
            let releaseSupported = int(service, "bInterfaceSubClass") == 0x5D
            pads.append(Pad(id: id, name: string(source, "USB Product Name") ?? string(source, "kUSBProductString"),
                            vendor: int(source, "idVendor") ?? 0, product: int(source, "idProduct") ?? 0,
                            connection: .usb, usbXInput: true, usbXInputReleaseSupported: releaseSupported,
                            usbXInputReleaseEnabled: releaseSupported && releaseEnabled))
        }
        return pads
    }

    private static func forEachService(_ className: String, _ body: (io_service_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            body(service)
            IOObjectRelease(service)
        }
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func int(_ entry: io_registry_entry_t, _ key: String) -> Int? { property(entry, key) as? Int }

    private static func string(_ entry: io_registry_entry_t, _ key: String) -> String? {
        (property(entry, key) as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func entryID(_ entry: io_registry_entry_t) -> UInt64 {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(entry, &id)
        return id
    }

    // MARK: Steps

    enum Step: Int, Comparable, Sendable {
        case connect, allow, test, ready

        static func < (lhs: Step, rhs: Step) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    // The first step still to do.
    static func step(pads: [Pad], gameControllers: Int, access: SteamAccess, tested: Bool) -> Step {
        guard gameControllers > 0 || pads.contains(where: \.usable) else { return .connect }
        guard access == .granted else { return .allow }
        return tested ? .ready : .test
    }
}
