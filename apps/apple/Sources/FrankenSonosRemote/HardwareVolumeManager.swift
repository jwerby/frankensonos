import Foundation
import SwiftUI
import FrankenSonosKit

#if os(iOS)
import AVFoundation
import MediaPlayer
import UIKit

@MainActor
private final class BackgroundTaskToken {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor [weak self] in
                self?.end()
            }
        }
    }

    func end() {
        guard id != .invalid else { return }
        let current = id
        id = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}

private final class VolumeSliderContainerView: UIView {
    let volumeView = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    var onSliderFound: ((UISlider) -> Void)?
    private weak var reportedSlider: UISlider?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        alpha = 0.01
        volumeView.showsVolumeSlider = true
        volumeView.isUserInteractionEnabled = false
        clipsToBounds = false
        addSubview(volumeView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        locateSlider()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        volumeView.frame = bounds
        locateSlider()
    }

    private func locateSlider() {
        guard let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else { return }
        if reportedSlider !== slider {
            reportedSlider = slider
            onSliderFound?(slider)
        }
    }
}

struct VolumeSliderHost: UIViewRepresentable {
    let manager: HardwareVolumeManager

    func makeUIView(context: Context) -> UIView {
        let view = VolumeSliderContainerView(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
        view.onSliderFound = { [weak manager] slider in
            Task { @MainActor in
                manager?.attachSlider(slider)
            }
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let container = uiView as? VolumeSliderContainerView else { return }
        container.onSliderFound = { [weak manager] slider in
            Task { @MainActor in
                manager?.attachSlider(slider)
            }
        }
    }
}

@MainActor
final class HardwareVolumeManager: ObservableObject {
    private enum DefaultsKey {
        static let mode = "frankensonos.hardwareVolume.mode"
        static let stepSize = "frankensonos.hardwareVolume.stepSize"
        static let autoDisarmExternalRoute = "frankensonos.hardwareVolume.autoDisarmExternalRoute"
        static let idleTimeoutMinutes = "frankensonos.hardwareVolume.idleTimeoutMinutes"
        static let targetSingleRoom = "frankensonos.hardwareVolume.targetSingleRoom"
    }

    @Published var mode: HardwareVolumeMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.mode)
            if mode != oldValue {
                disarmReason = nil
                reconcileSession()
            }
        }
    }

    @Published var stepSize: Int {
        didSet {
            let clamped = min(max(stepSize, 1), 10)
            if clamped != stepSize {
                stepSize = clamped
                return
            }
            UserDefaults.standard.set(stepSize, forKey: DefaultsKey.stepSize)
        }
    }

    @Published var autoDisarmOnExternalRoute: Bool {
        didSet {
            UserDefaults.standard.set(autoDisarmOnExternalRoute, forKey: DefaultsKey.autoDisarmExternalRoute)
        }
    }

    @Published var idleTimeoutMinutes: Int {
        didSet {
            UserDefaults.standard.set(idleTimeoutMinutes, forKey: DefaultsKey.idleTimeoutMinutes)
            resetIdleTimerIfNeeded()
        }
    }

    @Published var targetSingleRoom: Bool {
        didSet {
            UserDefaults.standard.set(targetSingleRoom, forKey: DefaultsKey.targetSingleRoom)
        }
    }

    @Published private(set) var isArmed = false
    @Published private(set) var isPocketRunning = false
    @Published private(set) var lastFeedback: String?
    @Published private(set) var disarmReason: String?

    var keepsBackgroundSessionAlive: Bool {
        mode == .pocket && isPocketRunning
    }

    var onBackgroundDisarm: (@MainActor () -> Void)?

    private(set) weak var model: RemoteModel?
    private weak var slider: UISlider?
    private var sceneIsActive = true
    private var stopped = false

    private var detector = VolumeButtonDetector(anchor: 0.5, initialVolume: 0.5)
    private var coalescer: VolumeDeltaCoalescer?
    private var savedSystemVolume: Float?
    private var armedExclusive: Bool?
    private var volumeObservation: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    private var silentPlayer: AVAudioPlayer?
    private var resetWorkItem: DispatchWorkItem?
    private var verifyWorkItem: DispatchWorkItem?
    private var idleTask: Task<Void, Never>?
    private var feedbackClearTask: Task<Void, Never>?
    private var remoteTargetsInstalled = false
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private let hapticGenerator = UIImpactFeedbackGenerator(style: .light)

    private let artworkSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        return URLSession(configuration: config)
    }()
    private var cachedArtworkURL: URL?
    private var cachedArtworkItem: MPMediaItemArtwork?
    private var lastNowPlayingSignature: String?
    private var artworkFetchTask: Task<Void, Never>?
    private var lastActivityDate = Date()

    init() {
        let defaults = UserDefaults.standard
        if let rawMode = defaults.string(forKey: DefaultsKey.mode),
           let storedMode = HardwareVolumeMode(rawValue: rawMode) {
            self.mode = storedMode
        } else {
            self.mode = .foreground
        }
        let storedStep = defaults.integer(forKey: DefaultsKey.stepSize)
        self.stepSize = (1...10).contains(storedStep) ? storedStep : 3
        if defaults.object(forKey: DefaultsKey.autoDisarmExternalRoute) != nil {
            self.autoDisarmOnExternalRoute = defaults.bool(forKey: DefaultsKey.autoDisarmExternalRoute)
        } else {
            self.autoDisarmOnExternalRoute = true
        }
        if defaults.object(forKey: DefaultsKey.idleTimeoutMinutes) != nil {
            self.idleTimeoutMinutes = defaults.integer(forKey: DefaultsKey.idleTimeoutMinutes)
        } else {
            self.idleTimeoutMinutes = 10
        }
        self.targetSingleRoom = defaults.bool(forKey: DefaultsKey.targetSingleRoom)

        self.coalescer = VolumeDeltaCoalescer(
            dispatch: { [weak self] zone, delta, group in
                guard let self else { throw CancellationError() }
                return try await self.dispatchVolume(delta: delta, in: zone, group: group)
            },
            onResult: { [weak self] result, zone, delta in
                await self?.handleDispatchResult(result, zone: zone, delta: delta)
            }
        )
        installAudioNotifications()
    }

    func attachSlider(_ slider: UISlider) {
        let isNew = self.slider !== slider
        self.slider = slider
        if isNew && isArmed {
            parkSliderAtAnchor()
        }
    }

    func sync(model: RemoteModel) {
        self.model = model
        reconcileSession()
        updateNowPlayingInfo()
        resetIdleTimerIfNeeded()
    }

    func handleScenePhase(_ phase: ScenePhase, model: RemoteModel) {
        self.model = model
        switch phase {
        case .active:
            sceneIsActive = true
            reconcileSession()
            updateNowPlayingInfo()
        case .inactive:
            if mode == .foreground {
                sceneIsActive = false
                disarm(restoreVolume: true, reason: nil)
            }
        case .background:
            sceneIsActive = false
            if mode == .foreground {
                disarm(restoreVolume: true, reason: nil)
            } else if mode == .pocket {
                reconcileSession()
                updateNowPlayingInfo()
            }
        @unknown default:
            break
        }
    }

    func rearm() {
        if disarmReason != nil { disarmReason = nil }
        reconcileSession()
    }

    func stop() {
        stopped = true
        disarm(restoreVolume: true, reason: nil)
        artworkFetchTask?.cancel()
        artworkFetchTask = nil
        artworkSession.invalidateAndCancel()
        feedbackClearTask?.cancel()
        feedbackClearTask = nil
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
            self.routeObserver = nil
        }
    }

    private func reconcileSession() {
        guard !stopped, let model, model.selectedZone != nil else {
            if isArmed || isPocketRunning {
                disarm(restoreVolume: true, reason: nil)
            }
            return
        }
        switch mode {
        case .off:
            if isArmed || isPocketRunning {
                disarm(restoreVolume: true, reason: nil)
            }
        case .foreground:
            if isPocketRunning { stopSilentPlayer() }
            if remoteTargetsInstalled { teardownRemoteCommands() }
            if lastNowPlayingSignature != nil { clearNowPlaying() }
            if sceneIsActive && model.active {
                if autoDisarmOnExternalRoute && isExternalAudioRouteActive() {
                    if isArmed {
                        disarm(restoreVolume: true, reason: "Paused while using headphones or external audio")
                    }
                    return
                }
                arm(exclusive: false)
            } else if isArmed {
                disarm(restoreVolume: true, reason: nil)
            }
        case .pocket:
            if model.active {
                if autoDisarmOnExternalRoute && isExternalAudioRouteActive() {
                    if isArmed || isPocketRunning {
                        disarm(restoreVolume: true, reason: "Paused while using external audio")
                        if !sceneIsActive { onBackgroundDisarm?() }
                    }
                    return
                }
                arm(exclusive: true)
                startSilentPlayer()
                installRemoteCommands()
                updateNowPlayingInfo()
                resetIdleTimerIfNeeded()
            } else if isArmed || isPocketRunning {
                disarm(restoreVolume: true, reason: nil)
            }
        }
    }

    private func arm(exclusive: Bool) {
        if isArmed && armedExclusive == exclusive && volumeObservation != nil {
            return
        }

        let session = AVAudioSession.sharedInstance()
        do {
            let options: AVAudioSession.CategoryOptions = exclusive ? [] : [.mixWithOthers]
            try session.setCategory(.playback, mode: .default, options: options)
            try session.setActive(true)
        } catch {
            showFeedback("Audio session unavailable: \(error.localizedDescription)")
            return
        }

        if !isArmed {
            savedSystemVolume = session.outputVolume
        }
        let current = session.outputVolume
        detector.arm(anchor: 0.5, currentVolume: current, now: Date(), suppressionDuration: 0.4)
        armedExclusive = exclusive
        if !isArmed { isArmed = true }
        if disarmReason != nil { disarmReason = nil }

        if volumeObservation == nil {
            volumeObservation = Self.observeOutputVolume(session) { [weak self] observed in
                Task { @MainActor [weak self] in
                    self?.handleSystemVolumeChange(observed)
                }
            }
        }
        hapticGenerator.prepare()
        parkSliderAtAnchor()
    }

    nonisolated private static func observeOutputVolume(
        _ session: AVAudioSession,
        handler: @escaping @Sendable (Float) -> Void
    ) -> NSKeyValueObservation {
        session.observe(\.outputVolume, options: [.new]) { _, change in
            let observed = change.newValue ?? AVAudioSession.sharedInstance().outputVolume
            handler(observed)
        }
    }

    private func disarm(restoreVolume: Bool, reason: String?) {
        resetWorkItem?.cancel()
        resetWorkItem = nil
        verifyWorkItem?.cancel()
        verifyWorkItem = nil
        idleTask?.cancel()
        idleTask = nil

        volumeObservation?.invalidate()
        volumeObservation = nil
        stopSilentPlayer()
        teardownRemoteCommands()
        clearNowPlaying()

        let previousVolume = savedSystemVolume
        savedSystemVolume = nil
        armedExclusive = nil
        if isArmed { isArmed = false }
        if isPocketRunning { isPocketRunning = false }
        if let reason, disarmReason != reason {
            disarmReason = reason
        }

        if restoreVolume, let previousVolume {
            slider?.setValue(previousVolume, animated: false)
        }
        Task { await coalescer?.cancel() }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func parkSliderAtAnchor() {
        guard let slider else { return }
        detector.beginResetSuppression(until: Date().addingTimeInterval(0.4))
        slider.setValue(detector.anchor, animated: false)
        scheduleResetVerification()
    }

    private func scheduleSliderReset() {
        resetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isArmed else { return }
            self.parkSliderAtAnchor()
        }
        resetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: item)
    }

    private func scheduleResetVerification() {
        verifyWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isArmed else { return }
            let actual = AVAudioSession.sharedInstance().outputVolume
            self.detector.verifyReset(currentVolume: actual)
        }
        verifyWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: item)
    }

    private func handleSystemVolumeChange(_ volume: Float) {
        guard isArmed, let zone = model?.selectedZone else { return }
        guard let result = detector.handleOutputVolume(volume, at: Date()) else { return }

        if result.needsReset {
            scheduleSliderReset()
        }

        let delta = result.direction.rawValue * stepSize
        lastActivityDate = Date()
        resetIdleTimerIfNeeded()

        if UIApplication.shared.applicationState == .active {
            hapticGenerator.impactOccurred()
        }

        let isGroup = !targetSingleRoom && zone.members.count > 1
        let coalescer = coalescer
        Task {
            await coalescer?.enqueue(delta: delta, zone: zone, group: isGroup)
        }
    }

    private func dispatchVolume(delta: Int, in zone: Zone, group: Bool) async throws -> CommandReceipt {
        guard let model else {
            throw ContractError.invalid("Remote session disconnected.")
        }
        let bgToken = BackgroundTaskToken(name: "FrankenSonosVolume")
        defer { bgToken.end() }
        let room: String? = (!group && zone.members.count > 1)
            ? (model.selectedRoom?.room ?? zone.coordinatorRoom)
            : nil
        return try await model.adjustVolumeImmediately(delta: delta, in: zone, room: room, group: group)
    }

    private func handleDispatchResult(_ result: Result<CommandReceipt, Error>, zone: Zone, delta: Int) {
        switch result {
        case .success(let receipt):
            let sign = delta > 0 ? "+\(delta)" : "\(delta)"
            showFeedback("\(zone.title) \(sign) · \(receipt.detail)")
        case .failure(let error):
            showFeedback(error.localizedDescription)
        }
    }

    private func showFeedback(_ message: String) {
        lastFeedback = message
        feedbackClearTask?.cancel()
        feedbackClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.lastFeedback = nil
        }
    }

    private func startSilentPlayer() {
        if let player = silentPlayer, player.isPlaying {
            if !isPocketRunning { isPocketRunning = true }
            return
        }
        guard let url = Bundle.main.url(forResource: "silence", withExtension: "caf") else {
            showFeedback("Missing silence.caf bundle resource for Pocket Mode.")
            if isPocketRunning { isPocketRunning = false }
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.volume = 1.0
            player.prepareToPlay()
            if player.play() {
                silentPlayer = player
                if !isPocketRunning { isPocketRunning = true }
            } else {
                if isPocketRunning { isPocketRunning = false }
                showFeedback("Could not start Pocket Mode audio session.")
            }
        } catch {
            if isPocketRunning { isPocketRunning = false }
            showFeedback("Pocket Mode audio failed: \(error.localizedDescription)")
        }
    }

    private func stopSilentPlayer() {
        silentPlayer?.stop()
        silentPlayer = nil
        if isPocketRunning { isPocketRunning = false }
    }

    private func installAudioNotifications() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
            }
        }

        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleRouteChange(reasonRaw: reasonRaw)
            }
        }
    }

    private func handleInterruption(typeRaw: UInt?, optionsRaw: UInt) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            if mode == .pocket {
                stopSilentPlayer()
                disarm(restoreVolume: !isExternalAudioRouteActive(), reason: "Paused for another audio app or call")
                if !sceneIsActive { onBackgroundDisarm?() }
            } else {
                disarm(restoreVolume: true, reason: nil)
            }
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            if options.contains(.shouldResume),
               mode == .pocket,
               model?.selectedState?.isPlaying == true {
                disarmReason = nil
                reconcileSession()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonRaw: UInt?) {
        guard mode != .off, autoDisarmOnExternalRoute else { return }
        if isExternalAudioRouteActive() {
            disarm(restoreVolume: true, reason: "Paused while using external audio")
            if !sceneIsActive {
                onBackgroundDisarm?()
            }
        }
    }

    private func isExternalAudioRouteActive() -> Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let externalTypes: Set<AVAudioSession.Port> = [
            .carAudio,
            .bluetoothA2DP,
            .bluetoothHFP,
            .bluetoothLE,
            .headphones,
            .usbAudio,
            .airPlay,
            .HDMI,
            .lineOut
        ]
        return outputs.contains { externalTypes.contains($0.portType) }
    }

    private func resetIdleTimerIfNeeded() {
        idleTask?.cancel()
        idleTask = nil
        guard mode == .pocket, isPocketRunning, idleTimeoutMinutes > 0 else { return }
        if model?.selectedState?.isPlaying == true {
            lastActivityDate = Date()
            return
        }
        let timeoutSeconds = TimeInterval(idleTimeoutMinutes * 60)
        let deadline = lastActivityDate.addingTimeInterval(timeoutSeconds)
        let remaining = max(1, deadline.timeIntervalSinceNow)
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, let self else { return }
            guard self.mode == .pocket, self.isPocketRunning, self.model?.selectedState?.isPlaying != true else {
                return
            }
            self.disarm(restoreVolume: true, reason: "Pocket Mode paused after \(self.idleTimeoutMinutes)m inactivity")
            if !self.sceneIsActive {
                self.onBackgroundDisarm?()
            }
        }
    }

    private func installRemoteCommands() {
        guard !remoteTargetsInstalled else { return }
        remoteTargetsInstalled = true
        let center = MPRemoteCommandCenter.shared()

        let entries: [(MPRemoteCommand, ImmediateTransportAction)] = [
            (center.playCommand, .play),
            (center.pauseCommand, .pause),
            (center.togglePlayPauseCommand, .togglePlayPause),
            (center.nextTrackCommand, .next),
            (center.previousTrackCommand, .previous)
        ]

        for (command, action) in entries {
            command.isEnabled = true
            let token = Self.addRemoteTarget(command) { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.handleRemoteCommand(action)
                }
            }
            remoteTargets.append((command, token))
        }
    }

    nonisolated private static func addRemoteTarget(
        _ command: MPRemoteCommand,
        handler: @escaping @Sendable () -> Void
    ) -> Any {
        command.addTarget { _ in
            handler()
            return .success
        }
    }

    private func teardownRemoteCommands() {
        guard remoteTargetsInstalled else { return }
        remoteTargetsInstalled = false
        for (command, token) in remoteTargets {
            command.removeTarget(token)
            command.isEnabled = false
        }
        remoteTargets.removeAll()
    }

    private func handleRemoteCommand(_ action: ImmediateTransportAction) async {
        guard let model, let zone = model.selectedZone else { return }
        lastActivityDate = Date()
        resetIdleTimerIfNeeded()
        let bgToken = BackgroundTaskToken(name: "FrankenSonosTransport")
        defer { bgToken.end() }
        do {
            let receipt = try await model.sendImmediateTransport(action, in: zone)
            showFeedback("\(zone.title) · \(receipt.title)")
        } catch {
            showFeedback(error.localizedDescription)
        }
    }

    private func clearNowPlaying() {
        lastNowPlayingSignature = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func updateNowPlayingInfo() {
        guard mode == .pocket, isPocketRunning, let model, let zone = model.selectedZone else {
            return
        }
        let state = model.selectedState
        let track = state?.track
        let artURL = model.artworkURL(for: zone)
        if let artURL, cachedArtworkURL != artURL {
            fetchArtworkIfNeeded(for: artURL)
        } else if artURL == nil {
            cachedArtworkURL = nil
            cachedArtworkItem = nil
            artworkFetchTask?.cancel()
            artworkFetchTask = nil
        }

        let hasArt = (artURL != nil && cachedArtworkURL == artURL && cachedArtworkItem != nil)
        let signature = [
            zone.id.address,
            track?.uri ?? "",
            track?.displayTitle ?? "",
            track?.creator ?? "",
            track?.album ?? "",
            String(state?.isPlaying ?? false),
            String(track?.durationSecs ?? 0),
            String(hasArt)
        ].joined(separator: "|")
        guard signature != lastNowPlayingSignature else { return }
        lastNowPlayingSignature = signature

        var info: [String: Any] = [
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPMediaItemPropertyTitle: track?.displayTitle ?? zone.title,
            MPMediaItemPropertyArtist: track?.creator ?? zone.title,
            MPMediaItemPropertyAlbumTitle: track?.album ?? "Sonos · \(zone.title)",
            MPNowPlayingInfoPropertyPlaybackRate: (state?.isPlaying == true ? 1.0 : 0.0)
        ]
        if let duration = track?.durationSecs, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = Double(duration)
        }
        if let timeline = model.selectedTimeline, let elapsed = timeline.position(at: Date()) {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        }
        if hasArt, let item = cachedArtworkItem {
            info[MPMediaItemPropertyArtwork] = item
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    nonisolated private static func decodeArtwork(_ data: Data) -> (Data, CGSize)? {
        guard let image = UIImage(data: data) else { return nil }
        return (data, image.size)
    }

    nonisolated private static func makeArtwork(data: Data, size: CGSize) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: size) { _ in
            UIImage(data: data) ?? UIImage()
        }
    }

    private func fetchArtworkIfNeeded(for url: URL) {
        guard cachedArtworkURL != url else { return }
        cachedArtworkURL = url
        cachedArtworkItem = nil
        artworkFetchTask?.cancel()
        let session = artworkSession
        artworkFetchTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let (data, response) = try await session.data(from: url)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      data.count <= 2 * 1_024 * 1_024,
                      let (validData, size) = Self.decodeArtwork(data) else { return }
                await MainActor.run {
                    guard let self, self.cachedArtworkURL == url else { return }
                    self.cachedArtworkItem = Self.makeArtwork(data: validData, size: size)
                    self.lastNowPlayingSignature = nil
                    self.updateNowPlayingInfo()
                }
            } catch {
                // Keep text metadata even when artwork fetch fails or cancels.
            }
        }
    }
}

@MainActor
struct HardwareVolumeCard: View {
    @ObservedObject var manager: HardwareVolumeManager
    let zone: Zone
    @State private var showSettings = false

    private var statusText: String {
        if manager.mode == .off { return "Off" }
        if manager.mode == .pocket && manager.isPocketRunning { return "Pocket Active" }
        if manager.isArmed { return "Armed" }
        return "Paused"
    }

    private var statusColor: Color {
        if manager.mode == .pocket && manager.isPocketRunning { return .green }
        if manager.isArmed { return RemoteStyle.accent }
        return .secondary
    }

    private var activeRoomName: String {
        manager.model?.selectedRoom?.room ?? zone.coordinatorRoom
    }

    private var targetLabel: String {
        if zone.members.count > 1 && !manager.targetSingleRoom {
            return "Group"
        }
        return activeRoomName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Label("Volume Buttons", systemImage: "iphone.gen3.radiowaves.left.and.right")
                    .font(.headline)
                Spacer()
                if manager.disarmReason != nil {
                    Button("Re-arm") { manager.rearm() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                Text(statusText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(statusColor)
            }

            Picker("Hardware volume mode", selection: $manager.mode) {
                ForEach(HardwareVolumeMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text(manager.disarmReason ?? manager.lastFeedback ?? manager.mode.summary)
                .font(.caption)
                .foregroundStyle(manager.disarmReason != nil ? Color.orange : Color.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .topLeading)

            DisclosureGroup("Button settings · \(targetLabel)", isExpanded: $showSettings) {
                VStack(alignment: .leading, spacing: 12) {
                    if zone.members.count > 1 {
                        Picker("Control", selection: $manager.targetSingleRoom) {
                            Text("Group").tag(false)
                            Text("This room (\(activeRoomName))").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }

                    Picker("Step per click", selection: $manager.stepSize) {
                        ForEach([1, 2, 3, 5], id: \.self) { step in
                            Text("\(step)%").tag(step)
                        }
                    }
                    .pickerStyle(.segmented)

                    if manager.mode == .pocket {
                        Toggle("Pause on Bluetooth / CarPlay", isOn: $manager.autoDisarmOnExternalRoute)
                            .font(.callout)

                        Picker("Pocket idle timeout", selection: $manager.idleTimeoutMinutes) {
                            Text("5 min").tag(5)
                            Text("10 min").tag(10)
                            Text("30 min").tag(30)
                            Text("Never").tag(0)
                        }
                        .pickerStyle(.menu)
                    }
                }
                .padding(.top, 8)
            }
            .font(.subheadline.weight(.medium))
        }
        .remoteCard()
    }
}

#else

@MainActor
final class HardwareVolumeManager: ObservableObject {
    var keepsBackgroundSessionAlive: Bool { false }
    var onBackgroundDisarm: (@MainActor () -> Void)?
    init() {}
    func sync(model: RemoteModel) {}
    func handleScenePhase(_ phase: ScenePhase, model: RemoteModel) {}
    func stop() {}
}

#endif
