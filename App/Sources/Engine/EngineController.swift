import AppKit
import AVFoundation
import Combine
import CoreAudio
import os

enum HushMode: String, CaseIterable, Identifiable {
    case automatic   // only when an app uses "Hush Microphone"
    case always
    case off
    var id: String { rawValue }

    enum Stream { case silent, direct, cleaned }

    func stream(muted: Bool, busy: Bool, client: Bool) -> Stream {
        guard !muted, !busy else { return .silent }
        switch self {
        case .always: return .cleaned
        case .automatic: return client ? .cleaned : .silent
        case .off: return client ? .direct : .silent
        }
    }
}

/// decides when processing runs and restarts it after hw changes (headphones, airpods
/// sample rate, sleep, coreaudiod restart)
@MainActor
final class EngineController: ObservableObject {
    enum Status: Equatable {
        case off                 // turned off by the user
        case waiting             // auto mode, no app using the mic
        case starting
        case running
        case problem(HushError)
    }

    @Published private(set) var status: Status = .off
    private func setStatus(_ new: Status) { if status != new { status = new } }
    @Published private(set) var sourceName: String = ""
    @Published private(set) var clientCount = 0
    /// names of the apps reading Hush Microphone
    @Published private(set) var clientApps: [AudioClient] = []
    private var lastClientAppsRefresh = Date.distantPast
    /// "clean mic" off but an app is listening so raw mic is passed through as is
    @Published private(set) var passthroughActive = false
    private var passthroughError: HushError?
    @Published private(set) var driverState: DriverInstaller.State = DriverInstaller.state
    @Published var muted: Bool {
        didSet {
            defaults.set(muted, forKey: "muted")
            if muted { activeTest?.cancel() }
            reconcile()
            updateRawMonitor()
        }
    }

    @Published private(set) var output: OutputRoute?
    @Published private(set) var headphones: HeadphoneOptions = []
    private var outputListener: AudioPropertyListener?
    private var gainKey: String?
    var effectiveMode: HushMode { headphones.contains(.bypass) ? .off : mode }

    func setOption(_ option: HeadphoneOptions, enabled: Bool) {
        guard let output else { return }
        if enabled { headphones.insert(option) } else { headphones.remove(option) }
        defaults.set(headphones.rawValue, forKey: "headphones." + output.key)
        applyRoute()
    }

    private func refreshOutput() {
        let route = OutputRoute.current()
        guard route != output else { return }
        output = route
        outputListener = nil
        headphones = []
        guard let route else { return }
        headphones = HeadphoneOptions(rawValue: defaults.integer(forKey: "headphones." + route.key))
        outputListener = AudioPropertyListener(object: route.id, selector: kAudioDevicePropertyDataSource,
                                               scope: kAudioObjectPropertyScopeOutput) { [weak self] in
            self?.handleHardwareChange(kAudioHardwarePropertyDefaultOutputDevice)
        }
    }

    private func applyRoute() {
        activeTest?.cancel()
        if engine.isRunning && wantsRunning {
            scheduleRestart(reason: "output")
        } else {
            reconcile()
            updateRawMonitor()
        }
    }

    func toggleCleanup() {
        if headphones.contains(.bypass) {
            setOption(.bypass, enabled: false)
            if mode != .off { return }
        }
        let previous = HushMode(rawValue: defaults.string(forKey: "lastEnabledMode") ?? "")
        mode = mode == .off ? (previous == .always ? .always : .automatic) : .off
    }

    @Published var mode: HushMode {
        didSet {
            if oldValue != .off { defaults.set(oldValue.rawValue, forKey: "lastEnabledMode") }
            defaults.set(mode.rawValue, forKey: Keys.mode)
            log.notice("mode : \(self.mode.rawValue, privacy: .public)")
            reconcile()
        }
    }
    @Published private(set) var microphones = MicrophoneList(inputs: [], defaultID: nil)
    var selectedSource: AudioInputDevice? { headphones.source(in: microphones, preferred: sourceUID) }
    var preferredUnavailable: Bool { !sourceUID.isEmpty && !microphones.inputs.contains { $0.uid == sourceUID } }

    func refreshMicrophones() {
        guard !isHeadless else { return }
        let current = MicrophoneList.current()
        refreshOutput()
        if current != microphones { microphones = current }
    }

    @Published var sourceUID: String {
        didSet {
            guard sourceUID != oldValue else { return }
            activeTest?.cancel()
            defaults.set(sourceUID, forKey: Keys.source)
            if engine.isRunning {
                scheduleRestart(reason: "source")
            } else if engine.isPassingThrough {
                reconcile()
            } else {
                updateRawMonitor()
                nextRetry = .distantPast
            }
        }
    }
    @Published var keepAppleDucking: Bool {
        didSet { defaults.set(keepAppleDucking, forKey: Keys.ducking); scheduleRestart(reason: "ducking") }
    }
    /// voice level: "auto" (voice driven agc) or a fixed gain in dB ("0", "6"…)
    @Published var voiceLevel: String {
        didSet {
            defaults.set(voiceLevel, forKey: Keys.voiceLevel)
            applyVoiceLevel()
        }
    }
    @Published var onboardingCompleted: Bool {
        didSet { defaults.set(onboardingCompleted, forKey: Keys.onboarding) }
    }

    /// agc starting gain before a session has stored its own
    static let defaultAutomaticGainDB: Float = 10

    enum Keys {
        static let mode = "mode", source = "sourceUID", ducking = "keepAppleDucking", onboarding = "onboardingCompleted"
        static let voiceLevel = "voiceLevel", automaticGain = "automaticGainDB"
    }

    let engine = VoiceEngine()
    private var shm: SharedMemory?
    private let log = Logger(subsystem: "io.github.showdown76py.Hush", category: "controller")
    private var listeners: [AudioPropertyListener] = []
    private var deviceListeners: [AudioPropertyListener] = []
    private var timer: Timer?
    private var restartWork: DispatchWorkItem?
    private var lastClientSeen = Date.distantPast
    private var startCount: UInt64 = 0
    private var lastCallbackCount: UInt64 = 0
    private var lastGainSave = Date()
    private var lastCallbackProgress = Date()
    private var failures = 0
    private var nextRetry = Date.distantPast
    private var sleeping = false
    weak var activeTest: BeforeAfterTest?
    @Published private(set) var testing = false

    func beginTest(_ test: BeforeAfterTest) -> Bool {
        guard !muted, !sleeping, !testing, clientCount == 0, (shm?.stats.clients ?? 0) == 0 else { return false }
        activeTest = test
        testing = true
        reconcile()
        engine.stopRawMonitor()
        return true
    }

    func endTest(_ test: BeforeAfterTest) {
        guard activeTest === test else { return }
        activeTest = nil
        testing = false
        reconcile()
        updateRawMonitor()
    }

    private var activeDevice: AudioDeviceID?

    private let defaults: UserDefaults

    init(defaults d: UserDefaults = .standard) {
        defaults = d
        muted = screenshotDirectory == nil && d.bool(forKey: "muted")
        mode = HushMode(rawValue: d.string(forKey: Keys.mode) ?? "") ?? .automatic
        sourceUID = d.string(forKey: Keys.source) ?? ""
        keepAppleDucking = d.bool(forKey: Keys.ducking)
        voiceLevel = d.string(forKey: Keys.voiceLevel) ?? "auto"
        onboardingCompleted = d.bool(forKey: Keys.onboarding)
        applyVoiceLevel()
        guard !isHeadless else { return }   // no audio or shm (tests, screenshots)
        shm = try? SharedMemory()
        installListeners()
        refreshMicrophones()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        reconcile()
    }

    private var stream: HushMode.Stream {
        effectiveMode.stream(muted: muted, busy: sleeping || testing, client: hasRecentClient)
    }

    private var wantsRunning: Bool { stream == .cleaned }

    /// 3 s hysteresis after the last client leaves
    private var hasRecentClient: Bool {
        clientCount > 0 || Date().timeIntervalSince(lastClientSeen) < 3
    }

    var microphonePermission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    func reconcile() {
        guard !isHeadless else { return }
        if !wantsRunning {
            if engine.isRunning {
                saveAutomaticGain()
                engine.stop()
                updateRawMonitor()
            }
            failures = 0
            updatePassthrough()
            if let passthroughError { setStatus(.problem(passthroughError)) } else { setStatus(muted || effectiveMode == .off ? .off : .waiting) }
            return
        }
        if engine.isPassingThrough { stopPassthrough() }
        if engine.isRunning { return }
        guard Date() >= nextRetry else { return }
        start()
    }

    private func start() {
        switch microphonePermission {
        case .authorized:
            break
        case .notDetermined:
            // app replaced by a build w/ a different signature
            requestMicrophoneAccessOnce()
            setStatus(.starting)
            return
        default:
            setStatus(.problem(.microphonePermissionDenied))
            return
        }
        guard let source = selectedSource else {
            setStatus(.problem(.noInputDevice))
            return
        }
        if shm == nil { shm = try? SharedMemory() }
        setStatus(.starting)
        do {
            let key = Keys.automaticGain + "." + source.uid
            let savedGain = defaults.object(forKey: key) as? Float ?? Self.defaultAutomaticGainDB
            startCount = engine.callbackCount
            engine.resetAutomaticGain(to: savedGain)
            try engine.start(.init(inputDevice: source.id, keepAppleDucking: keepAppleDucking), shm: shm?.pointer)
            gainKey = key
            lastGainSave = Date()
            sourceName = source.name
            activeDevice = source.id
            watchDevice(source.id)
            updateRawMonitor()
            failures = 0
            lastCallbackCount = engine.callbackCount
            lastCallbackProgress = Date()
            setStatus(driverState == .notInstalled ? .problem(.virtualMicrophoneMissing) : .running)
        } catch {
            failures += 1
            let delays: [TimeInterval] = [1, 2, 5, 10, 30]
            nextRetry = Date().addingTimeInterval(delays[min(failures - 1, delays.count - 1)])
            log.error("échec du démarrage (\(self.failures)) : \(String(describing: error), privacy: .public)")
            setStatus(.problem(error as? HushError ?? .voiceProcessingFailed))
        }
    }

    private func applyVoiceLevel() {
        engine.setVoiceLevel(automatic: voiceLevel == "auto", fixedDB: Float(voiceLevel) ?? 0)
    }

    private func saveAutomaticGain() {
        guard voiceLevel == "auto", let gainKey, engine.callbackCount != startCount else { return }
        defaults.set(engine.automaticGainDB, forKey: gainKey)
    }

    private var wantsPassthrough: Bool {
        stream == .direct && microphonePermission == .authorized
    }

    /// raw mic only opened if an app listens to Hush Microphone (else macOS orange
    /// indicator stays on forever)
    private func updatePassthrough() {
        guard wantsPassthrough, let shm, let source = selectedSource else {
            if engine.isPassingThrough { stopPassthrough() }
            passthroughError = nil
            return
        }
        guard !engine.isPassingThrough || engine.rawDevice != source.id else { return }
        do {
            if engine.isPassingThrough { try? engine.setPassthrough(nil) }   // mic changed
            try engine.startRawMonitor(device: source.id)
            try engine.setPassthrough(shm.pointer)
            sourceName = source.name
            activeDevice = source.id
            watchDevice(source.id)
            passthroughActive = true
            passthroughError = nil
        } catch {
            log.error("passage direct impossible : \(String(describing: error), privacy: .public)")
            passthroughActive = false
            if !popoverVisible { engine.stopRawMonitor() }
            passthroughError = error as? HushError ?? .voiceProcessingFailed
        }
    }

    private func stopPassthrough() {
        try? engine.setPassthrough(nil)
        passthroughActive = false
        updateRawMonitor()   // cuts the mic if popover is closed
    }

    func scheduleRestart(reason: String, delay: TimeInterval = 0.5) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.log.notice("relance : \(reason, privacy: .public)")
                if self.engine.isRunning { self.saveAutomaticGain(); self.engine.stop() }
                if self.engine.isPassingThrough {
                    try? self.engine.setPassthrough(nil)
                    self.engine.stopRawMonitor()
                    self.passthroughActive = false
                }
                self.refreshMicrophones()
                self.nextRetry = .distantPast
                self.reconcile()
                if !self.engine.isRunning { self.updateRawMonitor() }
            }
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func tick() {
        if let stats = shm?.stats {
            let changed = stats.clients != clientCount
            if changed {
                log.notice("apps clientes de Hush Microphone : \(stats.clients)")
                clientCount = stats.clients
            }
            if stats.clients > 0 { lastClientSeen = Date(); activeTest?.cancel() }
            // the count can stay the same while apps swap so also poll every 2 s
            if popoverVisible && (changed || (stats.clients > 0 && Date().timeIntervalSince(lastClientAppsRefresh) > 2)) {
                let apps = stats.clients > 0 ? AudioDevices.appsReading(deviceUID: AudioDevices.hushDeviceUID) : []
                if apps != clientApps { clientApps = apps }
                lastClientAppsRefresh = Date()
            }
        }
        if engine.isRunning, Date().timeIntervalSince(lastGainSave) > 10 {
            saveAutomaticGain()
            lastGainSave = Date()
        }
        if engine.isRunning {
            // watchdog: no audio callback for 1.5 s so restart
            let count = engine.callbackCount
            if count != lastCallbackCount {
                lastCallbackCount = count
                lastCallbackProgress = Date()
                if case .problem(.voiceProcessingFailed) = status { setStatus(.running) }
            } else if Date().timeIntervalSince(lastCallbackProgress) > 1.5 {
                log.error("plus de callbacks audio : relance")
                engine.stop()
                setStatus(.problem(.voiceProcessingFailed))
                failures += 1
                nextRetry = Date().addingTimeInterval(1)
            }
        }
        reconcile()
    }

    private func installListeners() {
        let sys = AudioDevices.system
        let restartSelectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDefaultOutputDevice,   // headphones, airpods…
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioHardwarePropertyDevices,               // plug / unplug
        ]
        for sel in restartSelectors {
            if let l = AudioPropertyListener(object: sys, selector: sel, handler: { [weak self] in
                self?.handleHardwareChange(sel)
            }) { listeners.append(l) }
        }
        if let l = AudioPropertyListener(object: sys, selector: kAudioHardwarePropertyServiceRestarted, handler: { [weak self] in
            self?.log.info("coreaudiod a redémarré")
            self?.refreshMicrophones()
            self?.driverState = DriverInstaller.state
            self?.scheduleRestart(reason: "coreaudiod", delay: 1.5)
        }) { listeners.append(l) }

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sleeping = true
                self?.activeTest?.cancel()
                self?.updateRawMonitor()
                self?.reconcile()
            }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshMicrophones()
                self?.sleeping = false
                self?.scheduleRestart(reason: "réveil", delay: 1.5)
            }
        }
    }

    private func handleHardwareChange(_ selector: AudioObjectPropertySelector) {
        driverState = DriverInstaller.state
        let previousOutput = output
        refreshMicrophones()
        if selector != kAudioHardwarePropertyDefaultOutputDevice && previousOutput == output {
            if !engine.isRunning {
                if engine.isPassingThrough { reconcile() } else { updateRawMonitor() }
                return
            }
            guard selectedSource?.id != activeDevice else { return }
        } else {
            applyRoute()
            return
        }
        scheduleRestart(reason: "matériel")
    }

    private func watchDevice(_ id: AudioDeviceID) {
        // the vp reconfigures the mic async after start (built-in mic w/ airpods output: 48 -> 24 kHz once)
        // and the HAL keeps notifying. restarting on every notification looped forever so compare values
        let rate = AudioDevices.nominalSampleRate(id)
        deviceListeners = [
            AudioPropertyListener(object: id, selector: kAudioDevicePropertyNominalSampleRate) { [weak self] in
                let now = AudioDevices.nominalSampleRate(id)
                guard now != rate else { return }
                self?.scheduleRestart(reason: "fréquence \(rate ?? 0) -> \(now ?? 0) Hz")
            },
            AudioPropertyListener(object: id, selector: kAudioDevicePropertyDeviceIsAlive) { [weak self] in
                guard AudioDevices.uint32(id, kAudioDevicePropertyDeviceIsAlive) != 1 else { return }
                self?.scheduleRestart(reason: "périphérique disparu")
            },
        ].compactMap { $0 }
    }

    /// "mic" meter only listens to the mic while the popover is open
    var popoverVisible = false {
        didSet {
            updateRawMonitor()
            if !popoverVisible && !isHeadless {
                clientApps = []
                lastClientAppsRefresh = .distantPast
            }
        }
    }

    func updateRawMonitor() {
        guard !isHeadless, !testing else { return }
        if engine.isPassingThrough { return }   // raw unit already used for passthrough
        guard popoverVisible, !muted, !sleeping, let source = selectedSource,
              microphonePermission == .authorized else {
            engine.stopRawMonitor()
            return
        }
        try? engine.startRawMonitor(device: source.id)
    }

    /// while vp runs other clients of the same mic get a signal
    /// ~17 dB lower (measured on MacBook Air)
    var rawMeterOffsetDB: Float { engine.isRunning ? 17 : 0 }

    /// demo values for screenshots
    var previewLevels: (raw: Float, clean: Float)?
    func rawMeterLevel() -> Float { previewLevels?.raw ?? engine.rawLevel }
    func cleanMeterLevel() -> Float {
        if let previewLevels { return previewLevels.clean }
        if engine.isRunning { return engine.cleanLevel }
        return engine.isPassingThrough ? engine.rawLevel : 0
    }

    func applyPreview(status: Status, clients: [String], source: String, levels: (raw: Float, clean: Float),
                      driverState: DriverInstaller.State = .installed) {
        output = OutputRoute(id: 1, key: "preview", name: "AirPods Pro")
        self.driverState = driverState
        self.status = status
        clientCount = clients.count
        clientApps = clients.map { AudioClient(name: $0, bundle: nil) }
        sourceName = source
        previewLevels = levels
    }

    /// line under "Hush" in the menu, the badge next to it carries the state itself
    var statusDetail: String {
        if muted { return String(localized: "No audio sent to apps") }
        if testing { return String(localized: "Voice test in progress") }
        if headphones.contains(.bypass) { return String(localized: "Headphones · direct audio") }
        let users = clientApps.map(\.name).formatted(.list(type: .and))
        switch status {
        case .running where !clientApps.isEmpty: return String(localized: "Used by \(users)")
        case .running where clientCount > 0: return String(localized: "Used by an app")
        case .running: return String(localized: "Ready for any app")
        case .starting: return String(localized: "Starting…")
        case .waiting: return String(localized: "Turns on when an app needs it")
        case .off where passthroughActive && !clientApps.isEmpty: return String(localized: "Used by \(users)")
        case .off: return String(localized: "Voice cleanup is paused")
        case .problem(let e): return e.title
        }
    }

    private var requestingPermission = false

    private func requestMicrophoneAccessOnce() {
        guard !requestingPermission else { return }
        requestingPermission = true
        NSApp.activate(ignoringOtherApps: true)   // system dialog has to come to front
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            requestingPermission = false
            reconcile()
        }
    }

    func requestMicrophoneAccess() async -> Bool {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        reconcile()
        return granted
    }

    func installDriver() async throws {
        try await DriverInstaller.install()
        driverState = DriverInstaller.state
        scheduleRestart(reason: "installation", delay: 1)
    }

    func uninstallDriver() async throws {
        engine.stop()
        try await DriverInstaller.uninstall()
        driverState = DriverInstaller.state
        reconcile()
    }

    func refreshDriverState() { driverState = DriverInstaller.state }
}
