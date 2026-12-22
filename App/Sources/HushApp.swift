import Sparkle
import SwiftUI

@main
struct HushApp: App {
    @StateObject private var controller = EngineController()
    @StateObject private var shortcuts = GlobalShortcuts()
    private let updates = UpdateController()

    init() {
        if let dir = screenshotDirectory {
            DispatchQueue.main.async { MainActor.assumeIsolated { Screenshots.render(to: dir) } }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environmentObject(controller)
                .environmentObject(updates)
        } label: {
            MenuBarLabel()
                .environmentObject(shortcuts)
                .environmentObject(controller)
        }
        .menuBarExtraStyle(.window)

        Window(Text("Welcome to Hush"), id: WindowID.onboarding) {
            OnboardingView()
                .environmentObject(controller)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window(Text("Use Hush in your apps"), id: WindowID.guide) {
            AppGuideView()
                .padding(28)
                .frame(width: 580)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window(Text("Test my voice"), id: WindowID.test) {
            VoiceTestWindow().environmentObject(controller)
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView()
                .environmentObject(shortcuts)
                .environmentObject(controller)
                .environmentObject(updates)
        }
    }
}

let isRunningUnitTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
/// "--render-screenshots <dir>" mode: renders screens to PNG then quits (README, design review)
let screenshotDirectory: String? = {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--render-screenshots"), i + 1 < args.count else { return nil }
    return args[i + 1]
}()
/// no audio, no auto window
let isHeadless = isRunningUnitTests || screenshotDirectory != nil

enum WindowID {
    static let onboarding = "onboarding"
    static let test = "voice-test"
    static let guide = "guide"
}

/// auto updates (sparkle). off until the EdDSA public key is set
/// in Info.plist (dev builds)
final class UpdateController: ObservableObject {
    let controller: SPUStandardUpdaterController?

    init() {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        controller = key.isEmpty || isHeadless
            ? nil : SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }

    var isAvailable: Bool { controller != nil }
    func checkForUpdates() { controller?.checkForUpdates(nil) }
}

/// also opens onboarding on first launch
struct MenuBarLabel: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var shortcuts: GlobalShortcuts
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var speaking = false

    private var badgeColor: NSColor? {
        if case .problem = controller.status { return .systemRed }
        return controller.driverState == .updateAvailable ? .systemOrange : nil
    }

    var body: some View {
        let look = controller.muted ? MenuBarIcon.Look.off : controller.status.menuBarLook
        Image(nsImage: MenuBarIcon.image(look: look, badge: controller.muted ? .systemRed : badgeColor,
                                         speaking: speaking))
            .task(id: controller.status == .running && !reduceMotion) {
                speaking = false
                guard controller.status == .running, !reduceMotion else { return }
                while !Task.isCancelled {
                    let active = controller.cleanMeterLevel() > (speaking ? 0.008 : 0.02)
                    if active != speaking { speaking = active }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            .task {
                guard !isHeadless else { return }
                shortcuts.install { [weak controller = controller, weak shortcuts = shortcuts, openWindow] key in
                    guard let controller, let shortcuts else { return }
                    switch key {
                    case .cleanup:
                        controller.toggleCleanup()
                        let enabled = controller.effectiveMode != .off
                        shortcuts.show(enabled ? "Clean microphone on" : "Clean microphone off", icon: "waveform")
                    case .mute:
                        controller.muted.toggle()
                        shortcuts.show(controller.muted ? "Muted" : "Unmuted", icon: controller.muted ? "mic.slash.fill" : "mic.fill")
                    case .test:
                        openWindow(id: WindowID.test)
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
                if !controller.onboardingCompleted {
                    openWindow(id: WindowID.onboarding)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            .accessibilityLabel(controller.muted ? Text("Muted") : Text("Hush"))
    }
}

/// taken from the app logo: a mic between two waves. w/ a colored badge the image can't be
/// a template image or macOS would wipe the color
enum MenuBarIcon {
    enum Look { case active, standby, direct, off }

    static func image(look: Look, badge: NSColor?, speaking: Bool = false) -> NSImage {
        let size = NSSize(width: 22, height: 16)
        let image = NSImage(size: size, flipped: false) { _ in
            // drawn at display time so `textColor` follows the menu bar appearance when there's a badge
            let ink = badge == nil ? NSColor.black : NSColor.textColor
            draw(look: look, ink: ink, in: size, speaking: speaking)
            if let badge {
                badge.setFill()
                NSBezierPath(ovalIn: NSRect(x: size.width - 6, y: size.height - 6, width: 6, height: 6)).fill()
            }
            return true
        }
        image.isTemplate = badge == nil
        image.accessibilityDescription = "Hush"
        return image
    }

    private static func draw(look: Look, ink: NSColor, in size: NSSize, speaking: Bool) {
        let cx = size.width / 2
        // mic: capsule, yoke and stand
        ink.setFill()
        NSBezierPath(roundedRect: NSRect(x: cx - 2.4, y: 6.6, width: 4.8, height: 8.2), xRadius: 2.4, yRadius: 2.4).fill()
        ink.setStroke()
        let stirrup = NSBezierPath()
        stirrup.appendArc(withCenter: NSPoint(x: cx, y: 9.4), radius: 4.4, startAngle: 200, endAngle: 340)
        stirrup.lineWidth = 1.4
        stirrup.lineCapStyle = .round
        stirrup.stroke()
        let stand = NSBezierPath()
        stand.move(to: NSPoint(x: cx, y: 5.0)); stand.line(to: NSPoint(x: cx, y: 2.4))
        stand.move(to: NSPoint(x: cx - 2.6, y: 1.6)); stand.line(to: NSPoint(x: cx + 2.6, y: 1.6))
        stand.lineWidth = 1.4
        stand.lineCapStyle = .round
        stand.stroke()
        // "(" and ")" waves, faded when idle, gone when hush is off
        if look == .direct { return }
        if look != .off {
            ink.withAlphaComponent(look == .active ? 1 : 0.35).setStroke()
            for (start, end) in [(140.0, 220.0), (-40.0, 40.0)] {
                let wave = NSBezierPath()
                wave.appendArc(withCenter: NSPoint(x: cx, y: 8.6), radius: 8.6, startAngle: start, endAngle: end)
                wave.lineWidth = speaking && look == .active ? 2.5 : 1.4
                wave.lineCapStyle = .round
                wave.stroke()
            }
        } else {
            ink.setStroke()
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: cx - 6, y: 14.5)); slash.line(to: NSPoint(x: cx + 6, y: 1.5))
            slash.lineWidth = 1.6
            slash.lineCapStyle = .round
            slash.stroke()
        }
    }
}

extension EngineController.Status {
    var menuBarLook: MenuBarIcon.Look {
        switch self {
        case .running: .active
        case .starting, .waiting, .problem: .standby
        case .off: .direct
        }
    }
}

private struct VoiceTestWindow: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TestStep(standalone: true) { dismiss() }
            .padding(32)
            .frame(width: 560, height: 460)
    }
}
