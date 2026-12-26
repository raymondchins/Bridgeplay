import GameController
import SwiftUI
import BridgeplayUI

// Connect -> Allow -> Test, the one place a player sets up a controller (ControllerSetup).
struct ControllersView: View {
    @Environment(SystemStatus.self) private var status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var resetResult: StatusRow?
    @State private var monitor = ControllerMonitor()

    private var step: ControllerSetup.Step {
        ControllerSetup.step(pads: monitor.pads, gameControllers: monitor.controllers.count,
                             access: monitor.access, tested: monitor.tested)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                SetupCard {
                    connectStep
                    SetupHairline()
                    allowStep
                    SetupHairline()
                    testStep
                }
            }
            .padding(.horizontal, BP.pageMargin)
            .padding(.top, 14)
            .padding(.bottom, 28)
            .frame(maxWidth: BP.pageWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Controllers")
        // Polls only while the page is open
        .task { await monitor.run() }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: step)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Controllers")
                .font(BP.sans(11, .semibold))
                .tracking(0.9)
                .textCase(.uppercase)
                .foregroundStyle(BP.iridescent)
            Text("Set up a controller")
                .font(BP.sans(30, .semibold))
                .tracking(-1)
            Text("Connect it, allow Steam to read it, then press a few buttons.")
                .font(BP.sans(14))
                .foregroundStyle(BP.fg2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // A finished step shows a check, the others their number.
    private func row(_ number: Int, _ of: ControllerSetup.Step, _ row: StatusRow) -> some View {
        let done = step > of
        var row = row
        if done { row.tone = .ok }
        return WizardRow(row: row, number: done ? nil : number)
            .opacity(step < of ? 0.6 : 1)
    }

    // MARK: 1 Connect

    @ViewBuilder
    private var connectStep: some View {
        let usable = monitor.pads.filter(\.usable)
        let value = monitor.pads.isEmpty && monitor.controllers.isEmpty
            ? String(localized: "Connect a controller by USB or Bluetooth.")
            : usable.isEmpty && monitor.controllers.isEmpty
                ? String(localized: "This controller may need a different connection mode.")
                : String(localized: "macOS sees your controller.")
        row(1, .connect, StatusRow(title: String(localized: "Connect"), value: value))
        if !monitor.pads.isEmpty || !monitor.controllers.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                if monitor.pads.isEmpty {
                    // Seen by the GameController framework only
                    ForEach(Array(monitor.controllers.enumerated()), id: \.offset) { _, controller in
                        padLine(name: controller.vendorName, connection: nil, ids: nil, warning: nil)
                    }
                } else {
                    ForEach(monitor.pads) { pad in
                        padLine(name: pad.name, connection: label(pad.connection), ids: pad.ids,
                                warning: connectionWarning(pad))
                    }
                }
            }
            .padding(.leading, 54)
            .padding(.trailing, 16)
            .padding(.bottom, 13)
        }
    }

    private func connectionWarning(_ pad: ControllerSetup.Pad) -> String? {
        guard !pad.usable else { return nil }
        if pad.usbXInputReleaseSupported {
            return String(localized: "This pad uses Xbox USB mode. Try Bluetooth if it doesn't work. Bridgeplay also supports an optional USB driver for this mode.")
        }
        return String(localized: "This pad uses Xbox's USB mode, which macOS has no driver for, so games can't read it over USB. Connect it by Bluetooth instead.")
    }

    private func label(_ connection: ControllerSetup.Pad.Connection) -> String? {
        switch connection {
        case .usb: "USB"
        case .bluetooth: "Bluetooth"
        case .other: nil
        }
    }

    private func padLine(name: String?, connection: String?, ids: String?, warning: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "gamecontroller")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(warning == nil ? BP.fg2 : BP.orange)
                    .accessibilityHidden(true)
                Text(name ?? String(localized: "Controller"))
                    .font(BP.sans(13, .medium))
                if let connection {
                    Text(verbatim: connection)
                        .font(BP.sans(11, .semibold))
                        .foregroundStyle(BP.fg2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(BP.raise2, in: Capsule())
                }
                if let ids {
                    Text(verbatim: ids)
                        .font(BP.sans(11))
                        .monospacedDigit()
                        .foregroundStyle(BP.fg3)
                        .textSelection(.enabled)
                }
            }
            if let warning {
                Text(warning)
                    .font(BP.sans(12))
                    .foregroundStyle(BP.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: 2 Allow Steam

    @ViewBuilder
    private var allowStep: some View {
        let title = String(localized: "Allow Steam")
        switch monitor.access {
        case .granted:
            row(2, .allow, StatusRow(title: title, value: String(localized: "Steam can read your controller.")))
        case .denied:
            row(2, .allow, StatusRow(title: title,
                                     value: String(localized: "macOS blocks Steam from reading controllers. In Input Monitoring, turn on Steam, then come back."),
                                     action: inputMonitoring))
        case .unknown:
            row(2, .allow, StatusRow(title: title,
                                     value: monitor.steamRunning
                                        ? String(localized: "Steam is checking. If macOS asks about Input Monitoring, click Allow. Or turn on Steam there, then come back.")
                                        : String(localized: "Open Steam once so it can check. If macOS asks about Input Monitoring, click Allow."),
                                     secondaryAction: monitor.steamRunning ? nil : StatusAction(label: String(localized: "Open Steam")) {
                                         NSWorkspace.shared.open(SupportPaths.Steam.app)
                                     },
                                     action: inputMonitoring))
        }
        // Steam signed ad hoc: macOS forgot the permission, and forgets it again next update.
        if status.steamSignedAdHoc {
            SetupHairline()
            WizardRow(row: StatusView.adHocSteamRow(status))
        }
        // The fallback when macOS kept the permission of a Steam before Bridgeplay's update.
        if !status.controllerResetFailures.isEmpty {
            SetupHairline()
            WizardRow(row: StatusRow(
                title: String(localized: "macOS kept Steam's old permission"),
                value: String(localized: "In Input Monitoring, turn Steam off and on again, then restart Steam."),
                tone: .warning,
                action: StatusAction(label: String(localized: "Try Again"), isEnabled: status.isIdle) {
                    Task { await resetPermission() }
                }))
        } else if monitor.access != .granted {
            SetupHairline()
            WizardRow(row: StatusRow(
                title: String(localized: "Steam is on but the controller still doesn't work?"),
                value: String(localized: "Reset Steam's permission so macOS asks again."),
                tone: .neutral,
                action: StatusAction(label: String(localized: "Reset"), isEnabled: status.isIdle) {
                    Task { await resetPermission() }
                }))
        }
        if let resetResult {
            SetupHairline()
            WizardRow(row: resetResult)
        }
    }

    private func resetPermission() async {
        resetResult = nil
        await status.resetControllerPermission()
        if let failure = status.failure {
            resetResult = StatusRow(title: String(localized: "Failed"), value: failure, tone: .bad)
        } else if let outcome = status.outcome {
            resetResult = StatusRow(title: String(localized: "Done"), value: outcome, tone: .ok)
        }
    }

    private var inputMonitoring: StatusAction {
        StatusAction(label: String(localized: "Open Input Monitoring"), isProminent: true) { SystemStatus.openInputMonitoring() }
    }

    // MARK: 3 Test

    @ViewBuilder
    private var testStep: some View {
        let value = monitor.input == nil
            ? (monitor.pads.contains(where: \.isSteamController)
                ? String(localized: "Steam Input handles this controller, so it can't be tested here. Try it in Steam's controller settings or in a game.")
                : monitor.pads.contains(where: \.usable)
                ? String(localized: "Live testing is unavailable for this controller. Try its buttons in a game.")
                : String(localized: "Connect a controller to try its buttons here."))
            : step == .ready
                ? String(localized: "Ready. Press Play in Steam.")
                : monitor.tested
                    ? String(localized: "Controller input detected.")
                    : String(localized: "Press any button or move a stick.")
        row(3, .test, StatusRow(title: String(localized: "Test"), value: value, trailing: monitor.activeName))
        if let input = monitor.input {
            PadVisualizer(input: input)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
        }
    }
}

// MARK: - Live state

@MainActor @Observable
final class ControllerMonitor {
    var pads: [ControllerSetup.Pad] = []
    var controllers: [GCController] = []
    var access: ControllerSetup.SteamAccess = .unknown
    var steamRunning = false
    var tested = false
    var input: PadInput?
    var activeName: String?
    private weak var activeController: GCController?

    func run() async {
        #if DEBUG
        if let demo = Self.demo { apply(demo); return }
        #endif
        let center = NotificationCenter.default
        let tokens = [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshControllers() }
            }
        }
        defer { tokens.forEach(center.removeObserver) }
        refreshControllers()
        while !Task.isCancelled {
            let (pads, access, running) = await Task.detached(priority: .utility) {
                let start = ControllerSetup.steamStart()
                return (ControllerSetup.connectedPads(), ControllerSetup.readAccess(steamStarted: start), start != nil)
            }.value
            if pads != self.pads { self.pads = pads }
            self.access = access
            steamRunning = running
            try? await Task.sleep(for: .seconds(2))
        }
        controllers.forEach { $0.extendedGamepad?.valueChangedHandler = nil }
    }

    private func refreshControllers() {
        controllers.forEach { $0.extendedGamepad?.valueChangedHandler = nil }
        controllers = GCController.controllers().filter { $0.extendedGamepad != nil }
        for controller in controllers {
            controller.extendedGamepad?.valueChangedHandler = { [weak self, weak controller] gamepad, _ in
                MainActor.assumeIsolated {
                    guard let self, let controller, self.controllers.contains(where: { $0 === controller }) else { return }
                    let input = PadInput(gamepad)
                    if self.activeController !== controller {
                        guard input.isActive else { return }
                        self.selectController(controller)
                    }
                    self.input = input
                    if input.isActive { self.tested = true }
                }
            }
        }
        if activeController == nil || !controllers.contains(where: { $0 === activeController }) {
            selectController(controllers.first)
        }
    }

    private func selectController(_ controller: GCController?) {
        activeController = controller
        activeName = controller?.vendorName
        input = controller?.extendedGamepad.map(PadInput.init)
        tested = false
    }
}

struct PadInput: Equatable {
    struct Button: Equatable {
        var symbol: String
        var pressed: Bool
    }

    var face: [Button]        // A B X Y
    var dpad: [Button]        // up down left right
    var shoulders: [Button]   // L1 R1
    var triggers: [Button]    // L2 R2, pressed past half
    var triggerValues: [Float]
    var center: [Button]      // options, menu
    var sticks: [CGPoint]
    var stickButtons: [Button]

    init(_ pad: GCExtendedGamepad) {
        func button(_ element: GCControllerButtonInput?, _ fallback: String) -> Button {
            Button(symbol: element?.sfSymbolsName ?? fallback, pressed: element?.isPressed ?? false)
        }
        face = [button(pad.buttonA, "a.circle"), button(pad.buttonB, "b.circle"),
                button(pad.buttonX, "x.circle"), button(pad.buttonY, "y.circle")]
        dpad = [button(pad.dpad.up, "arrowtriangle.up"), button(pad.dpad.down, "arrowtriangle.down"),
                button(pad.dpad.left, "arrowtriangle.left"), button(pad.dpad.right, "arrowtriangle.right")]
        shoulders = [button(pad.leftShoulder, "l1.rectangle.roundedbottom"), button(pad.rightShoulder, "r1.rectangle.roundedbottom")]
        triggers = [button(pad.leftTrigger, "l2.rectangle.roundedtop"), button(pad.rightTrigger, "r2.rectangle.roundedtop")]
        triggerValues = [pad.leftTrigger.value, pad.rightTrigger.value]
        center = [button(pad.buttonOptions, "line.3.horizontal.circle"), button(pad.buttonMenu, "line.3.horizontal.circle")]
        sticks = [CGPoint(x: CGFloat(pad.leftThumbstick.xAxis.value), y: CGFloat(pad.leftThumbstick.yAxis.value)),
                  CGPoint(x: CGFloat(pad.rightThumbstick.xAxis.value), y: CGFloat(pad.rightThumbstick.yAxis.value))]
        stickButtons = [button(pad.leftThumbstickButton, "l.joystick.press.down"), button(pad.rightThumbstickButton, "r.joystick.press.down")]
    }

    // A press, a trigger or a stick pushed well off centre.
    var isActive: Bool {
        (face + dpad + shoulders + triggers + center + stickButtons).contains(where: \.pressed)
            || sticks.contains { max(abs($0.x), abs($0.y)) > 0.5 }
    }
}

private struct PadVisualizer: View {
    let input: PadInput

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                key(input.triggers[0], fill: input.triggerValues[0])
                key(input.shoulders[0])
                Spacer()
                ForEach(Array(input.center.enumerated()), id: \.offset) { _, button in key(button) }
                Spacer()
                key(input.shoulders[1])
                key(input.triggers[1], fill: input.triggerValues[1])
            }
            HStack(alignment: .center) {
                stick(input.sticks[0], pressed: input.stickButtons[0].pressed)
                Spacer()
                cross(input.dpad)
                Spacer()
                // Y top, A bottom, X left, B right
                cross([input.face[3], input.face[0], input.face[2], input.face[1]])
                Spacer()
                stick(input.sticks[1], pressed: input.stickButtons[1].pressed)
            }
        }
        .padding(16)
        .background(BP.raise2, in: RoundedRectangle(cornerRadius: BP.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: BP.radius, style: .continuous).strokeBorder(BP.line, lineWidth: 1))
        .accessibilityHidden(true)
    }

    private func key(_ button: PadInput.Button, fill: Float? = nil) -> some View {
        let on = button.pressed || (fill ?? 0) > 0.05
        return Image(systemName: button.symbol)
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(on ? BP.accent : BP.fg3)
            .opacity(fill.map { 0.45 + 0.55 * Double($0) } ?? 1)
            .frame(width: 34, height: 30)
    }

    // up, down, left, right
    private func cross(_ buttons: [PadInput.Button]) -> some View {
        VStack(spacing: 0) {
            key(buttons[0])
            HStack(spacing: 18) { key(buttons[2]); key(buttons[3]) }
            key(buttons[1])
        }
    }

    private func stick(_ position: CGPoint, pressed: Bool) -> some View {
        ZStack {
            Circle().strokeBorder(BP.line, lineWidth: 1).background(Circle().fill(BP.raise))
            Circle()
                .fill(pressed ? BP.accent : BP.fg2)
                .frame(width: 18, height: 18)
                .offset(x: position.x * 24, y: -position.y * 24)
        }
        .frame(width: 66, height: 66)
    }
}

#if DEBUG
// Debug builds only: `--controllers-demo empty|allow|test|ready|xinput` shows that state with
// made-up pads, for design review (`--setup-preview --main --pane controllers`).
extension ControllerMonitor {
    static let demo: String? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--controllers-demo"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }()

    func apply(_ demo: String) {
        let dualSense = ControllerSetup.Pad(id: 1, name: "DualSense Wireless Controller", vendor: 0x054c, product: 0x0ce6,
                                            connection: .bluetooth, usbXInput: false)
        let xbox360 = ControllerSetup.Pad(id: 2, name: "Xbox 360 Wired Controller", vendor: 0x045e, product: 0x028e,
                                          connection: .usb, usbXInput: true)
        steamRunning = true
        switch demo {
        case "empty": access = .unknown
        case "allow": pads = [dualSense]; access = .denied
        case "xinput": pads = [xbox360]; access = .granted
        case "test": pads = [dualSense]; access = .granted; input = PadInput(demoPressing: false)
        default: pads = [dualSense]; access = .granted; input = PadInput(demoPressing: true); tested = true
        }
        activeName = input == nil ? nil : "DualSense Wireless Controller"
    }
}

extension PadInput {
    init(demoPressing pressing: Bool) {
        func b(_ symbol: String, _ pressed: Bool = false) -> Button { Button(symbol: symbol, pressed: pressed) }
        face = [b("xmark.circle", pressing), b("circle.circle"), b("square.circle"), b("triangle.circle")]
        dpad = [b("arrowtriangle.up"), b("arrowtriangle.down"), b("arrowtriangle.left"), b("arrowtriangle.right", pressing)]
        shoulders = [b("l1.rectangle.roundedbottom"), b("r1.rectangle.roundedbottom", pressing)]
        triggers = [b("l2.rectangle.roundedtop"), b("r2.rectangle.roundedtop", pressing)]
        triggerValues = [0, pressing ? 0.8 : 0]
        center = [b("line.3.horizontal.circle"), b("line.3.horizontal.circle")]
        sticks = [pressing ? CGPoint(x: -0.6, y: 0.5) : .zero, .zero]
        stickButtons = [b("l.joystick.press.down"), b("r.joystick.press.down")]
    }
}
#endif
