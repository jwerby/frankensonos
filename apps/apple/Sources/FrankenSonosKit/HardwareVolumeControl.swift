import Foundation

public enum HardwareVolumeMode: String, CaseIterable, Sendable, Identifiable {
    case off
    case foreground
    case pocket

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: "Off"
        case .foreground: "In App"
        case .pocket: "Pocket"
        }
    }

    public var summary: String {
        switch self {
        case .off: "Side buttons control your iPhone volume as usual."
        case .foreground: "Side buttons adjust Sonos volume while FrankenSonos is open."
        case .pocket: "Side buttons and Lock Screen controls stay active when your iPhone is locked or in your pocket."
        }
    }
}

public enum HardwareVolumeDirection: Int, Sendable, Equatable {
    case up = 1
    case down = -1
}

public enum ImmediateTransportAction: String, Sendable, Equatable {
    case play
    case pause
    case togglePlayPause
    case next
    case previous
}

public struct HardwareVolumeConfig: Equatable, Sendable {
    public var stepSize: Int {
        didSet { stepSize = Self.clampStep(stepSize) }
    }
    public var anchorLevel: Float {
        didSet { anchorLevel = Self.clampAnchor(anchorLevel) }
    }
    public var idleTimeoutSeconds: TimeInterval
    public var autoDisarmOnExternalRoute: Bool

    public init(
        stepSize: Int = 3,
        anchorLevel: Float = 0.5,
        idleTimeoutSeconds: TimeInterval = 600,
        autoDisarmOnExternalRoute: Bool = true
    ) {
        self.stepSize = Self.clampStep(stepSize)
        self.anchorLevel = Self.clampAnchor(anchorLevel)
        self.idleTimeoutSeconds = max(0, idleTimeoutSeconds)
        self.autoDisarmOnExternalRoute = autoDisarmOnExternalRoute
    }

    private static func clampStep(_ value: Int) -> Int {
        min(max(value, 1), 10)
    }

    private static func clampAnchor(_ value: Float) -> Float {
        min(max(value, 0.2), 0.8)
    }
}

public struct VolumeButtonDetector: Equatable, Sendable {
    public private(set) var anchor: Float
    public private(set) var lastObserved: Float
    public private(set) var suppressResetsUntil: Date?
    public private(set) var fallbackRelativeMode = false
    public private(set) var isParkedAtAnchor = false
    public private(set) var awaitingReset = false

    private static let anchorMatchTolerance: Float = 0.02
    private static let deadband: Float = 0.005

    public init(anchor: Float = 0.5, initialVolume: Float = 0.5) {
        let clampedAnchor = min(max(anchor, 0.2), 0.8)
        let clampedInitial = min(max(initialVolume, 0), 1)
        self.anchor = clampedAnchor
        self.lastObserved = clampedInitial
        self.isParkedAtAnchor = abs(clampedInitial - clampedAnchor) < Self.anchorMatchTolerance
    }

    public mutating func arm(
        anchor: Float,
        currentVolume: Float,
        now: Date,
        suppressionDuration: TimeInterval = 0.35
    ) {
        let clampedAnchor = min(max(anchor, 0.2), 0.8)
        let clampedCurrent = min(max(currentVolume, 0), 1)
        self.anchor = clampedAnchor
        self.lastObserved = clampedCurrent
        self.fallbackRelativeMode = false
        self.isParkedAtAnchor = abs(clampedCurrent - clampedAnchor) < Self.anchorMatchTolerance
        self.awaitingReset = !self.isParkedAtAnchor
        self.suppressResetsUntil = now.addingTimeInterval(max(0, suppressionDuration))
    }

    public mutating func beginResetSuppression(until deadline: Date) {
        suppressResetsUntil = deadline
        awaitingReset = true
    }

    public mutating func handleOutputVolume(
        _ volume: Float,
        at now: Date
    ) -> (direction: HardwareVolumeDirection, needsReset: Bool)? {
        let clamped = min(max(volume, 0), 1)
        if let suppressResetsUntil, now < suppressResetsUntil,
           abs(clamped - anchor) < Self.anchorMatchTolerance {
            self.suppressResetsUntil = nil
            lastObserved = clamped
            fallbackRelativeMode = false
            isParkedAtAnchor = true
            awaitingReset = false
            return nil
        }

        let useAnchor = isParkedAtAnchor && !fallbackRelativeMode && !awaitingReset
            && abs(lastObserved - anchor) < Self.anchorMatchTolerance
        let baseline = useAnchor ? anchor : lastObserved
        let diff = clamped - baseline
        guard abs(diff) >= Self.deadband else {
            lastObserved = clamped
            return nil
        }

        let direction: HardwareVolumeDirection = diff > 0 ? .up : .down
        lastObserved = clamped
        awaitingReset = true
        isParkedAtAnchor = abs(clamped - anchor) < Self.anchorMatchTolerance
        // Always ask the host to re-park the slider so fallback mode can recover.
        return (direction, true)
    }

    public mutating func verifyReset(currentVolume: Float) {
        let clamped = min(max(currentVolume, 0), 1)
        lastObserved = clamped
        let parked = abs(clamped - anchor) <= Self.anchorMatchTolerance
        isParkedAtAnchor = parked
        fallbackRelativeMode = !parked
        awaitingReset = false
    }
}

public actor VolumeDeltaCoalescer {
    public typealias Dispatcher = @Sendable (Zone, Int, Bool) async throws -> CommandReceipt
    public typealias ResultHandler = @Sendable (Result<CommandReceipt, Error>, Zone, Int) async -> Void

    private let dispatch: Dispatcher
    private let onResult: ResultHandler?
    private let maxStepPerFlush: Int
    private var inFlight = false
    private var pendingZone: Zone?
    private var pendingDelta = 0
    private var pendingGroup = false
    private var generation: UInt64 = 0
    private var activeTask: Task<Void, Never>?

    public init(
        maxStepPerFlush: Int = 15,
        dispatch: @escaping Dispatcher,
        onResult: ResultHandler? = nil
    ) {
        self.maxStepPerFlush = min(max(maxStepPerFlush, 1), 100)
        self.dispatch = dispatch
        self.onResult = onResult
    }

    public func enqueue(delta: Int, zone: Zone, group: Bool) {
        guard delta != 0 else { return }
        if !inFlight {
            inFlight = true
            generation &+= 1
            let gen = generation
            let clamped = clampDelta(delta)
            activeTask = Task { [weak self] in
                await self?.flushLoop(initialZone: zone, initialDelta: clamped, initialGroup: group, generation: gen)
            }
            return
        }

        if let pendingZone, pendingZone.id == zone.id && pendingGroup == group {
            pendingDelta = clampDelta(pendingDelta + delta)
            if pendingDelta == 0 {
                self.pendingZone = nil
                self.pendingGroup = false
            }
        } else {
            pendingZone = zone
            pendingGroup = group
            pendingDelta = clampDelta(delta)
        }
    }

    public func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        pendingZone = nil
        pendingDelta = 0
        pendingGroup = false
        inFlight = false
    }

    private func flushLoop(initialZone: Zone, initialDelta: Int, initialGroup: Bool, generation gen: UInt64) async {
        var currentZone = initialZone
        var currentDelta = clampDelta(initialDelta)
        var currentGroup = initialGroup

        while gen == generation && !Task.isCancelled {
            if currentDelta != 0 {
                do {
                    let receipt = try await dispatch(currentZone, currentDelta, currentGroup)
                    if let onResult, gen == generation, !Task.isCancelled {
                        await onResult(.success(receipt), currentZone, currentDelta)
                    }
                } catch {
                    if let onResult, gen == generation, !Task.isCancelled {
                        await onResult(.failure(error), currentZone, currentDelta)
                    }
                }
            }

            guard gen == generation, !Task.isCancelled else { return }
            if let nextZone = pendingZone, pendingDelta != 0 {
                currentZone = nextZone
                currentDelta = pendingDelta
                currentGroup = pendingGroup
                pendingZone = nil
                pendingDelta = 0
                pendingGroup = false
            } else {
                pendingZone = nil
                pendingDelta = 0
                pendingGroup = false
                inFlight = false
                activeTask = nil
                return
            }
        }
    }

    private func clampDelta(_ delta: Int) -> Int {
        min(max(delta, -maxStepPerFlush), maxStepPerFlush)
    }
}
