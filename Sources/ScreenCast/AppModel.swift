import AppKit
import CoreAudio
import CoreWLAN
import ScreenCaptureKit

enum AppError: LocalizedError {
    case screenRecordingPermission
    case noDisplay
    case noWindow
    case virtualDisplayFailed

    var errorDescription: String? {
        switch self {
        case .screenRecordingPermission:
            "Screen Cast needs permission to record your screen. Turn it on in Privacy & Security › Screen & System Audio Recording (if it isn't listed, click + and add it), then quit and reopen the app."
        case .noDisplay:
            "Couldn't find a screen to cast."
        case .noWindow:
            "Couldn't find the window to cast. Pick another one."
        case .virtualDisplayFailed:
            "macOS didn't create the second display for the TV. Try Mirror instead."
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    enum Phase { case idle, starting, casting, stopping }

    enum Mode: String {
        /// Show what's on one of the Mac's screens.
        case mirror
        /// Show one window, wherever it is.
        case window
        /// Add the TV as an extra display that windows can be dragged onto.
        case extend
    }

    /// How long the TV waits before showing each frame. Shorter feels snappier; longer leaves time to
    /// resend anything Wi-Fi drops, so the picture stays smooth.
    enum Delay: Int, CaseIterable, Identifiable {
        case lowest = 50
        case low = 100
        case smooth = 250

        var id: Self { self }

        var label: String {
            switch self {
            case .lowest: "Lowest (0.05 s)"
            case .low: "Low (0.1 s)"
            case .smooth: "Smoothest (0.25 s)"
            }
        }
    }

    enum ConnectionQuality {
        case excellent, good, poor
    }

    struct WiFiLink {
        /// Link speed between the Mac and the Wi-Fi router, in Mbps.
        let rate: Int
        /// Signal strength in dBm (closer to 0 is stronger).
        let signal: Int
    }

    /// How big things look on the TV when it's a second display. Smaller sizes mean larger text.
    enum TVResolution: String, CaseIterable, Identifiable {
        case large = "1280x720"
        case medium = "1600x900"
        case full = "1920x1080"

        var id: Self { self }

        var size: VirtualDisplay.Size {
            switch self {
            case .large: VirtualDisplay.Size(width: 1280, height: 720)
            case .medium: VirtualDisplay.Size(width: 1600, height: 900)
            case .full: VirtualDisplay.Size(width: 1920, height: 1080)
            }
        }

        var label: String {
            switch self {
            case .large: "Larger text (1280 × 720)"
            case .medium: "Medium (1600 × 900)"
            case .full: "More space (1920 × 1080)"
            }
        }
    }

    struct Display: Identifiable, Hashable {
        let id: CGDirectDisplayID
        let name: String
    }

    struct WindowInfo: Identifiable, Hashable {
        let id: CGWindowID
        let appName: String
        let title: String

        var label: String {
            title.isEmpty ? appName : "\(appName) — \(title)"
        }
    }

    @Published private(set) var devices: [CastDevice] = []
    @Published var selectedDeviceID: String? {
        didSet { if let selectedDeviceID { UserDefaults.standard.set(selectedDeviceID, forKey: "lastDeviceID") } }
    }
    @Published private(set) var displays: [Display] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published private(set) var windows: [WindowInfo] = []
    @Published var selectedWindowID: CGWindowID? {
        didSet { if let selectedWindowID { UserDefaults.standard.set(Int(selectedWindowID), forKey: "lastWindowID") } }
    }
    @Published var mode = Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .mirror {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "mode")
            if mode == .window { refreshWindows() }
        }
    }
    @Published var tvResolution = TVResolution(rawValue: UserDefaults.standard.string(forKey: "tvResolution") ?? "") ?? .large {
        didSet {
            UserDefaults.standard.set(tvResolution.rawValue, forKey: "tvResolution")
            if phase == .casting, virtualDisplay != nil { resizeTVDisplay() }  // takes effect right away
        }
    }
    @Published var delay = Delay(rawValue: UserDefaults.standard.integer(forKey: "delay")) ?? .low {
        didSet {
            UserDefaults.standard.set(delay.rawValue, forKey: "delay")
            session?.setTargetDelay(delay.rawValue)  // takes effect right away while casting
        }
    }
    @Published var includeAudio = true
    @Published private(set) var phase = Phase.idle
    @Published private(set) var status = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var showsPermissionHelp = false
    @Published private(set) var statistics: CastStreamingSession.Statistics?
    @Published private(set) var wifi: WiFiLink?

    private let browser = DeviceBrowser()
    private var castTask: Task<Void, Never>?
    private var client: CastClient?
    private var session: CastStreamingSession?
    private var stopSource: (() -> Void)?
    private var virtualDisplay: VirtualDisplay?
    private var resizeTask: Task<Void, Never>?
    private var activeDevice: CastDevice?
    private var activeStreamer: ScreenStreamer?
    private var streamSize = CGSize(width: 1280, height: 720)
    private var reconnectTask: Task<Void, Never>?
    /// Device we muted for the cast, so only that one gets unmuted — and only if the user hasn't unmuted it themselves.
    private var mutedDevice: AudioDeviceID?
    /// Total budget for reconnecting after a network drop. Reset whenever the TV confirms it's still playing.
    private var reconnectDeadline: Date?

    init() {
        browser.onChange = { [weak self] devices in self?.devicesChanged(devices) }
        browser.start()
        refreshDisplays()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshDisplays() }
        }
    }

    var isActive: Bool { phase != .idle }

    // MARK: - Casting

    func startCasting(testPattern: Bool = false) {
        guard phase == .idle, let device = devices.first(where: { $0.id == selectedDeviceID }) else { return }
        errorMessage = nil
        showsPermissionHelp = false
        phase = .starting
        castTask = Task { await cast(to: device, testPattern: testPattern) }
    }

    /// Casts a test card to the first TV found for `seconds`, then quits. For testing the connection
    /// without Screen Recording permission: `open "Screen Cast.app" --args --test-cast 20`.
    func runTestCast(seconds: Int) {
        Task {
            for _ in 0..<100 where devices.isEmpty {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            startCasting(testPattern: true)
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            stopCasting { NSApp.terminate(nil) }
        }
    }

    func stopCasting(then completion: (() -> Void)? = nil) {
        guard phase == .starting || phase == .casting else {
            completion?()
            return
        }
        phase = .stopping
        status = "Stopping…"
        shutDown(stopTV: true) { [weak self] in
            self?.phase = .idle
            self?.status = ""
            completion?()
        }
    }

    private func cast(to device: CastDevice, testPattern: Bool) async {
        do {
            var size = CGSize(width: 1280, height: 720)
            var capture: (display: SCDisplay, excludedApps: [SCRunningApplication])?
            var captureWindow: SCWindow?
            if !testPattern {
                guard CGPreflightScreenCaptureAccess() else {
                    // On macOS 15, asking ScreenCaptureKit is what shows the system prompt and adds the app
                    // to the list in Settings; CGRequestScreenCaptureAccess alone no longer does.
                    _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    CGRequestScreenCaptureAccess()
                    UserDefaults.standard.set(true, forKey: "screenCapturePrompted")
                    throw AppError.screenRecordingPermission
                }
                switch mode {
                case .extend:
                    capture = try await makeTVDisplay(named: device.name)
                    size = ScreenStreamer.outputSize(for: CGSize(width: capture!.display.width, height: capture!.display.height))
                case .mirror:
                    capture = try await chosenDisplay()
                    size = ScreenStreamer.outputSize(for: CGSize(width: capture!.display.width, height: capture!.display.height))
                case .window:
                    let window = try await chosenWindow()
                    captureWindow = window
                    size = ScreenStreamer.outputSize(for: window.frame.size)
                }
            }

            activeDevice = device
            streamSize = size
            try await connectAndStream(to: device, size: size)
            guard let session else { throw CastError.disconnected }

            if let captureWindow {
                try await startCapture(of: captureWindow, into: session)
            } else if let capture {
                try await startCapture(of: capture.display, excluding: capture.excludedApps, into: session)
            } else {
                let pattern = TestPattern(width: Int(size.width), height: Int(size.height))
                stopSource = pattern.stop
                pattern.onVideoFrame = session.sendVideoFrame
                pattern.onAudio = includeAudio ? session.sendAudio : nil
                pattern.start(frameRate: ScreenStreamer.frameRate)
            }
            try Task.checkCancellation()

            if includeAudio, !testPattern { muteSystemAudio() }
            phase = .casting
            status = castingStatus(for: device, testPattern: testPattern)
        } catch {
            guard !Task.isCancelled else { return }
            fail(error)
        }
    }

    private func castingStatus(for device: CastDevice, testPattern: Bool) -> String {
        mode == .extend && !testPattern ? "\(device.name) is your second display" : "Casting to \(device.name)"
    }

    /// Opens the control channel, launches the mirroring receiver and negotiates the streams.
    private func connectAndStream(to device: CastDevice, size: CGSize) async throws {
        status = "Connecting to \(device.name)…"
        let client = CastClient(endpoint: device.endpoint)
        self.client = client
        client.onSessionEnded = { [weak self] reason in self?.sessionEnded(reason) }
        let address = try await client.connect()
        try Task.checkCancellation()
        try await client.launch(appID: CastClient.mirroringAppID)
        try Task.checkCancellation()

        status = "Starting the stream…"
        let session = try CastStreamingSession(configuration: .init(
            width: Int(size.width), height: Int(size.height),
            frameRate: ScreenStreamer.frameRate, includeAudio: includeAudio, targetDelay: delay.rawValue))
        self.session = session
        session.onFailure = { [weak self] error in self?.streamFailed(error) }
        session.onStatistics = { [weak self] statistics in self?.statisticsChanged(statistics) }
        let answer = try await client.negotiate(offer: session.offer)
        try Task.checkCancellation()
        try session.start(answer: answer, receiverAddress: address)
    }

    /// Points the running capture at a fresh streaming session after a reconnect.
    private func rewireCapture(into session: CastStreamingSession) {
        activeStreamer?.onVideoFrame = session.sendVideoFrame
        activeStreamer?.onAudio = session.sendAudio
    }

    private func startCapture(of display: SCDisplay, excluding excludedApps: [SCRunningApplication],
                              into session: CastStreamingSession) async throws {
        let streamer = ScreenStreamer()
        activeStreamer = streamer
        stopSource = streamer.stop
        streamer.onVideoFrame = session.sendVideoFrame
        streamer.onAudio = session.sendAudio
        streamer.onFailure = { [weak self] error in self?.captureStopped(error) }
        try await streamer.start(display: display, excluding: excludedApps, includeAudio: includeAudio)
    }

    private func startCapture(of window: SCWindow, into session: CastStreamingSession) async throws {
        let streamer = ScreenStreamer()
        activeStreamer = streamer
        stopSource = streamer.stop
        streamer.onVideoFrame = session.sendVideoFrame
        streamer.onAudio = session.sendAudio
        streamer.onFailure = { [weak self] error in self?.captureStopped(error) }
        try await streamer.start(window: window, includeAudio: includeAudio)
    }

    /// Windows the user can pick: normal on-screen windows of other apps, big enough to be worth casting.
    static func castableWindows(_ windows: [SCWindow]) -> [SCWindow] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return windows.filter { window in
            guard window.isOnScreen, window.windowLayer == 0,
                  let app = window.owningApplication, app.processID != ownPID
            else { return false }
            return window.frame.width >= 64 && window.frame.height >= 64
        }
    }

    /// The window picked for casting; falls back to the first available one if it's gone.
    private func chosenWindow() async throws -> SCWindow {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = Self.castableWindows(content.windows)
        guard let window = windows.first(where: { $0.windowID == selectedWindowID }) ?? windows.first
        else { throw AppError.noWindow }
        return window
    }

    /// Reloads the list of windows the user can pick, keeping the current selection when possible.
    func refreshWindows() {
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            else { return }
            let list = Self.castableWindows(content.windows).map { window in
                WindowInfo(id: window.windowID,
                           appName: window.owningApplication?.applicationName ?? "Unknown",
                           title: window.title ?? "")
            }
            windows = list
            if let selectedWindowID, list.contains(where: { $0.id == selectedWindowID }) { return }
            let lastUsed = CGWindowID(UserDefaults.standard.integer(forKey: "lastWindowID"))
            selectedWindowID = list.first { $0.id == lastUsed }?.id ?? list.first?.id
        }
    }

    /// The Mac screen picked for mirroring, leaving this app's window off the TV.
    private func chosenDisplay() async throws -> (display: SCDisplay, excludedApps: [SCRunningApplication]) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == selectedDisplayID })
                ?? content.displays.first else { throw AppError.noDisplay }
        let ownApp = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        return (display, ownApp)
    }

    /// Adds a 1080p virtual display for the TV and waits for macOS to bring it online.
    private func makeTVDisplay(named name: String) async throws -> (display: SCDisplay, excludedApps: [SCRunningApplication]) {
        guard let virtualDisplay = VirtualDisplay(name: name, sizes: TVResolution.allCases.map(\.size)) else {
            throw AppError.virtualDisplayFailed
        }
        self.virtualDisplay = virtualDisplay
        return (try await tvDisplay(at: tvResolution.size), [])
    }

    /// Switches the TV display to `size` and waits until macOS reports it at that size. (Capturing it any
    /// earlier picks up a stale size, and the picture ends up small in the middle of the TV.)
    private func tvDisplay(at size: VirtualDisplay.Size) async throws -> SCDisplay {
        guard let virtualDisplay else { throw AppError.virtualDisplayFailed }
        for _ in 0..<50 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let display = content.displays.first(where: { $0.displayID == virtualDisplay.displayID }) {
                if display.width == size.width, display.height == size.height { return display }
                virtualDisplay.use(size)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw AppError.virtualDisplayFailed
    }

    /// Applies a new resolution while casting, restarting capture so it picks up the display's new size.
    private func resizeTVDisplay() {
        resizeTask?.cancel()
        resizeTask = Task {
            do {
                let display = try await tvDisplay(at: tvResolution.size)
                guard !Task.isCancelled, phase == .casting, let session else { return }
                stopSource?()
                try await startCapture(of: display, excluding: [], into: session)
            } catch {
                guard !Task.isCancelled else { return }
                fail(error)
            }
        }
    }

    // The cast streams the Mac's audio to the TV, so playing it locally too would echo
    // with the stream's delay. Muted here, restored in shutDown — including failure paths.
    private func muteSystemAudio() {
        guard let device = SystemMute.defaultOutputDevice(),
              SystemMute.isMuted(device: device) == false else { return }
        SystemMute.setMuted(true, device: device)
        mutedDevice = device
    }

    private func restoreSystemAudio() {
        guard let device = mutedDevice else { return }
        mutedDevice = nil
        // Only unmute if it's still muted: if the user unmuted mid-cast, that was their choice.
        if SystemMute.isMuted(device: device) == true {
            SystemMute.setMuted(false, device: device)
        }
    }

    private func shutDown(stopTV: Bool, completion: @escaping () -> Void = {}) {
        restoreSystemAudio()
        castTask?.cancel()
        castTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectDeadline = nil
        stopSource?()
        stopSource = nil
        activeStreamer = nil
        activeDevice = nil
        session?.stop()
        session = nil
        statistics = nil
        wifi = nil
        // Removing the TV display sends its windows back to the Mac's screen.
        virtualDisplay = nil
        let client = self.client
        self.client = nil
        if let client, stopTV {
            client.stop(completion: completion)
        } else {
            client?.stop()
            completion()
        }
    }

    /// The media stream broke while casting. Network-class failures get a reconnect attempt;
    /// anything else (or a reconnect budget that's run out) is a plain failure.
    private func streamFailed(_ error: Error) {
        beginReconnect(error)
    }

    /// Tears down only the Cast side and rebuilds it with backoff, keeping the capture alive so
    /// the picture resumes where it was. Never reconnects on an intentional stop — those don't
    /// reach here, they end the cast in `sessionEnded` or `stopCasting`.
    private func beginReconnect(_ error: Error) {
        guard phase == .casting, let device = activeDevice, activeStreamer != nil else {
            fail(error)
            return
        }
        if reconnectDeadline == nil {
            reconnectDeadline = Date().addingTimeInterval(20)
        }
        guard let deadline = reconnectDeadline, Date() < deadline else {
            fail(error)
            return
        }
        session?.stop()
        session = nil
        client?.stop()
        client = nil
        statistics = nil
        status = "Reconnecting to \(device.name)…"
        scheduleReconnect(device)
    }

    private func scheduleReconnect(_ device: CastDevice, attempt: Int = 0) {
        let delays: [TimeInterval] = [0, 2, 5, 10]
        guard attempt < delays.count, let deadline = reconnectDeadline, Date() < deadline else {
            fail(CastError.disconnected)
            return
        }
        reconnectTask?.cancel()  // two failures landing together must not start parallel reconnects
        reconnectTask = Task { [weak self] in
            let backoff = delays[attempt]
            if backoff > 0 {
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
            guard let self, !Task.isCancelled, phase == .casting else { return }
            do {
                try await connectAndStream(to: device, size: streamSize)
                guard !Task.isCancelled, phase == .casting, let session = self.session else { return }
                rewireCapture(into: session)
                status = castingStatus(for: device, testPattern: false)
            } catch {
                guard !Task.isCancelled else { return }
                scheduleReconnect(device, attempt: attempt + 1)
            }
        }
    }

    private func fail(_ error: Error) {
        guard phase == .starting || phase == .casting else { return }
        if isPermissionError(error) {
            errorMessage = permissionMessage
            showsPermissionHelp = true
        } else {
            errorMessage = Self.userMessage(for: error)
        }
        phase = .idle
        status = ""
        shutDown(stopTV: true)
    }

    private func sessionEnded(_ reason: SessionEndReason) {
        guard phase == .starting || phase == .casting else { return }
        if reason.isReconnectable {
            beginReconnect(CastError.disconnected)
        } else {
            // Someone ended the cast on purpose: respect it.
            errorMessage = reason.message
            phase = .idle
            status = ""
            shutDown(stopTV: false)
        }
    }

    private func captureStopped(_ error: Error) {
        let error = error as NSError
        // Stopping from the screen-sharing item in the menu bar is a normal way to end.
        if error.domain == SCStreamErrorDomain, error.code == SCStreamError.Code.userStopped.rawValue {
            stopCasting()
        } else if mode == .window {
            // With window capture, the commonest cause is the window being closed mid-cast.
            fail(AppError.noWindow)
        } else {
            fail(error)
        }
    }

    // MARK: - Statistics

    /// An overall rating from what the TV reports: lost packets, late frames, and network round trip.
    var connectionQuality: ConnectionQuality? {
        guard let statistics else { return nil }
        let roundTrip = statistics.roundTrip ?? 0
        if statistics.packetLoss >= 0.05 || statistics.lateFrames >= 3 || roundTrip > 100 { return .poor }
        if statistics.packetLoss >= 0.01 || statistics.lateFrames >= 1 || roundTrip > 40 { return .good }
        return .excellent
    }

    private func statisticsChanged(_ statistics: CastStreamingSession.Statistics) {
        guard phase == .casting else { return }
        // A round trip means the TV's feedback is really arriving: the reconnect budget has done its job.
        // (Statistics fire every second even without feedback, so resetting on their mere arrival
        // would loop forever when TLS works but UDP is blocked.)
        if statistics.roundTrip != nil { reconnectDeadline = nil }
        self.statistics = statistics
        if let interface = CWWiFiClient.shared().interface(), interface.transmitRate() > 0 {
            wifi = WiFiLink(rate: Int(interface.transmitRate()), signal: interface.rssiValue())
        } else {
            wifi = nil  // on Ethernet, or Wi-Fi is off
        }
    }

    /// Plain-language version of whatever the failure was. CastError and AppError already speak
    /// plainly; everything else (NWError POSIX codes, SCStream internals) must not leak through.
    nonisolated static func userMessage(for error: Error) -> String {
        if error is AppError || error is CastError { return error.localizedDescription }
        let error = error as NSError
        if error.domain == SCStreamErrorDomain {
            return "macOS stopped the screen capture. Try casting again."
        }
        if error.domain == "NWError" || error.domain == NSPOSIXErrorDomain || error.domain == NSURLErrorDomain {
            return "The TV can't be reached. Check that the Mac and the TV are on the same Wi-Fi."
        }
        return "Casting failed unexpectedly. Try again."
    }

    private func isPermissionError(_ error: Error) -> Bool {
        if case AppError.screenRecordingPermission = error { return true }
        let error = error as NSError
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.userDeclined.rawValue
    }

    private var permissionMessage: String {
        if UserDefaults.standard.bool(forKey: "screenCapturePrompted") {
            return AppError.screenRecordingPermission.localizedDescription
        }
        return "macOS will ask permission to record your screen. Click Allow, then quit and reopen Screen Cast."
    }

    func openScreenRecordingSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    // MARK: - Devices and displays

    private func devicesChanged(_ devices: [CastDevice]) {
        self.devices = devices
        // Keep the current pick, and don't swap TVs mid-cast if one briefly drops off the network.
        if let selectedDeviceID, devices.contains(where: { $0.id == selectedDeviceID }) { return }
        guard phase == .idle else { return }
        let lastUsed = UserDefaults.standard.string(forKey: "lastDeviceID")
        selectedDeviceID = devices.first { $0.id == lastUsed }?.id ?? devices.first?.id
    }

    private func refreshDisplays() {
        displays = NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { return nil }
            return Display(id: id, name: screen.localizedName)
        }
        if !displays.contains(where: { $0.id == selectedDisplayID }) {
            selectedDisplayID = displays.first?.id
        }
    }
}
