import Carbon
import SwiftUI

enum HushShortcut: UInt32, CaseIterable {
    case cleanup = 1, mute, test

    var letter: String {
        switch self {
        case .cleanup: "H"
        case .mute: "M"
        case .test: "T"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .cleanup: "Toggle voice cleanup"
        case .mute: "Mute or unmute"
        case .test: "Test my voice"
        }
    }

    var keyCode: UInt32? {
        // M moves between qwerty and azerty
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData),
              let bytes = CFDataGetBytePtr(unsafeBitCast(pointer, to: CFData.self)) else { return nil }
        return withExtendedLifetime(source) {
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            for code in UInt16(0)..<128 {
                var state: UInt32 = 0
                var count = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let result = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysMask), &state, 4, &count, &chars)
                if result == noErr, count == 1, String(utf16CodeUnits: chars, count: count).uppercased() == letter {
                    return UInt32(code)
                }
            }
            return nil
        }
    }
}

@MainActor
final class GlobalShortcuts: ObservableObject {
    @Published var enabled = UserDefaults.standard.object(forKey: "shortcuts") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "shortcuts")
            register()
        }
    }
    @Published private(set) var unavailable = Set<HushShortcut>()
    private var keys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var layoutObserver: NSObjectProtocol?
    private var action: ((HushShortcut) -> Void)?
    private var panel: NSPanel?
    private var hide: Task<Void, Never>?

    func install(action: @escaping (HushShortcut) -> Void) {
        self.action = action
        guard handler == nil else { return }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var id = EventHotKeyID()
            guard let context, let event,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x48757368, let key = HushShortcut(rawValue: id.id) else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated {
                Unmanaged<GlobalShortcuts>.fromOpaque(context).takeUnretainedValue().action?(key)
            }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        layoutObserver = NotificationCenter.default.addObserver(forName: NSTextInputContext.keyboardSelectionDidChangeNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.register() }
        }
        register()
    }

    deinit {
        if let handler { RemoveEventHandler(handler) }
        if let layoutObserver { NotificationCenter.default.removeObserver(layoutObserver) }
        keys.forEach { UnregisterEventHotKey($0) }
    }

    private func register() {
        keys.forEach { UnregisterEventHotKey($0) }
        keys.removeAll()
        unavailable = []
        guard enabled, !isHeadless else { return }
        for key in HushShortcut.allCases {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x48757368, id: key.rawValue)
            if handler != nil, let code = key.keyCode,
               RegisterEventHotKey(code, UInt32(optionKey | shiftKey), id, GetApplicationEventTarget(), 0, &ref) == noErr,
               let ref {
                keys.append(ref)
            } else {
                unavailable.insert(key)
            }
        }
    }

    func show(_ title: LocalizedStringKey, icon: String) {
        hide?.cancel()
        panel?.orderOut(nil)
        let view = Label(title, systemImage: icon)
            .font(.headline).padding(.horizontal, 22).padding(.vertical, 14)
            .background(.regularMaterial, in: Capsule())
        let host = NSHostingView(rootView: view)
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = host
        window.backgroundColor = .clear
        window.isOpaque = false
        window.ignoresMouseEvents = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.center()
        window.orderFrontRegardless()
        panel = window
        hide = Task {
            try? await Task.sleep(for: .seconds(1.3))
            if !Task.isCancelled { window.orderOut(nil) }
        }
    }
}
