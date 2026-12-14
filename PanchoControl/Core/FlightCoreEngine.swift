import CoreLocation
import Foundation

/// Immutable snapshot published from the dedicated 20 Hz Flight Core loop to `@MainActor` UI at ~10 Hz
/// (or immediately on state transitions, failsafes, or waypoint events).
struct FlightCoreSnapshot: Sendable {
    let revision: Int
    let approachWaypoint: MissionWaypoint?
    let telemetry: DroneTelemetry
    let isOsdFresh: Bool
    let lastOsdAgeSeconds: Double?
    let homeCoordinate: CLLocationCoordinate2D?
    let missionState: MissionState
    let activeWaypointIndex: Int
    let isRunningRelativeNoGPS: Bool
    let lastGuidance: GuidanceOutput?
    let lastCrossTrackErrorMeters: Double
    let lastStickOutput: StickInput
    let isLowBattery: Bool
    let rejectedGPSGlitches: Int
    let transportStats: TransportStats
    let blackboxSampleCount: Int
}

enum FlightCoreEvent: Sendable {
    case log(LogCategory, String)
    case gimbalPitchCommanded(Double)
    case waypointReached(index: Int, label: String)
    case capturePhoto(String)
    case startVideoRecording(seconds: Double, label: String)
    case stopVideoRecording
    case enableVisionAI
    case aiTriggerFired(target: String, action: String, label: String)
    case lowBatteryCheckpoint(percent: Int, nextWaypointIndex: Int)
    case gpsWarning(String)
    case missionCompleted(name: String, finishAction: MissionFinishAction, wasNoGPS: Bool)
    case nativeRTHTriggered(String)
    case emergencyStopped(String)
    case stateChanged(MissionState)
}

/// Deterministic 20 Hz Flight Core engine running on a dedicated high-priority GCD queue
/// (`DispatchSourceTimer`, `.userInteractive`), completely decoupled from UIKit, SwiftUI, MapKit,
/// Video decoding, and Vision AI.
final class FlightCoreEngine: @unchecked Sendable {
    private let controlQueue = DispatchQueue(label: "com.panchocontrol.flightcore.loop", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    // Lock-protected inputs written from MFi RX / MainActor and read on `controlQueue`
    private let transportBox = LockedValue<(any DroneTransport)?>(nil)
    private let latestTelemetryBox = LockedValue<DroneTelemetry?>(nil)
    private let latestBatteryBox = LockedValue<BatteryStatus?>(nil)
    // Preflight needs the latest position. In flight, latch even a brief override between ticks.
    private let physicalSticks = LockedValue((deflected: false, pendingOverride: false))
    private let linkDisconnectedReasonBox = LockedValue<String?>(nil)
    private let latestAIDetectionTokensBox = LockedValue<Set<String>>([])
    private let activeTrackEnabledBox = LockedValue(false)
    private let latestAITargetBox = LockedValue<(centerX: Double, centerY: Double, area: Double, updatedAt: Date)?>(nil)

    // State exclusively mutated on `controlQueue`
    private var framing: LinkFraming = .rclink
    private var senderByte: UInt8 = 0x02
    private var revision = 0
    private var approachWaypoint: MissionWaypoint?
    private var entryIndex = 0
    private var commandedPitch: Double?
    private var pitchReadyAt: TimeInterval = 0
    private var mission: MissionPlan?
    private var safety = SafetyLimits()
    private var stateMachine = FlightStateMachine()
    private var activeWaypointIndex: Int = 0
    private var isRunningRelativeNoGPS: Bool = false
    private var homeCoordinate: CLLocationCoordinate2D?
    private var initialFlightStateCode: UInt8?
    private var hoverEndDate: Date?
    private var activeVideoRecordingHover: Bool = false
    private var activeAIScanTarget: String?
    private var activeAIScanAction: String?
    private var activeAIScanLabel: String = ""
    private var relativeStepIndex: Int = 0
    private var relativeStepEndDate: Date?
    private var relativeStepTargetAlt: Double?
    private var relativeStepTargetYaw: Double?
    private var stickCounter: Int = 0
    private var loggedFirstMissionStick: Bool = false
    private var lastStickOutput: StickInput = .neutral
    private var lastGuidance: GuidanceOutput?
    private var lastCrossTrackMeters: Double = 0
    private var currentTelemetry: DroneTelemetry = .empty
    private var isLowBattery: Bool = false
    private var lastLoggedFlightState: UInt8?
    private var lastPeriodicOsdLog: Date = .distantPast
    private var lastPauseHoverLog: Date = .distantPast
    private var tickCount: Int = 0
    private var lastTickUptime: TimeInterval = ProcessInfo.processInfo.systemUptime

    private var sanityFilter = TelemetrySanityFilter()
    private var guidanceController = FlightGuidanceController()
    private var safetySupervisor = SafetySupervisor()
    let blackbox = BlackboxRecorder()

    private let onSnapshotBox = LockedValue<(@Sendable (FlightCoreSnapshot) -> Void)?>(nil)
    private let onEventBox = LockedValue<(@Sendable (FlightCoreEvent, Int) -> Void)?>(nil)

    // MARK: - Callbacks

    func setSnapshotHandler(_ handler: (@Sendable (FlightCoreSnapshot) -> Void)?) {
        onSnapshotBox.value = handler
    }

    func setEventHandler(_ handler: (@Sendable (FlightCoreEvent, Int) -> Void)?) {
        onEventBox.value = handler
    }

    // MARK: - Lock-Free Input Ingestion (Called from MFi RX thread)

    func ingestTelemetry(_ telemetry: DroneTelemetry) {
        latestTelemetryBox.value = telemetry
    }

    func ingestBattery(_ battery: BatteryStatus) {
        latestBatteryBox.value = battery
    }

    func ingestPhysicalStickDeflection(_ deflected: Bool) {
        physicalSticks.withLock { sticks in
            sticks.deflected = deflected
            if deflected { sticks.pendingOverride = true }
        }
    }

    func ingestAIDetectionTokens(_ tokens: Set<String>) {
        latestAIDetectionTokensBox.value = tokens
    }

    func ingestAITargetBox(centerX: Double, centerY: Double, area: Double) {
        latestAITargetBox.value = (centerX, centerY, area, Date())
    }

    func clearAITargetBox() {
        latestAITargetBox.value = nil
    }

    func setActiveTrackEnabled(_ enabled: Bool) {
        activeTrackEnabledBox.value = enabled
        if !enabled {
            sendSpacedNeutralBurst()
        } else {
            startLoop()
        }
    }

    func sendGimbalPitch(_ degrees: Double) {
        controlQueue.async { [weak self] in
            self?.sendGimbalPitchLocked(degrees)
        }
    }

    private func sendGimbalPitchLocked(_ degrees: Double) {
        guard let transport = transportBox.value, transport.isOpen else { return }
        let duration: UInt8 = 8
        let frame = FlightControlPackets.gimbalPitchFrame(degrees: degrees, durationTenths: duration, sender: senderByte)
        let wire = RCLinkEnvelope.encode(DUMLCodec.encode(frame), framing: framing, route: transport.currentRoute)
        guard transport.write(wire) else {
            emitEvent(.log(.flight, "No se pudo enviar la inclinación de cámara."))
            return
        }
        commandedPitch = degrees
        pitchReadyAt = ProcessInfo.processInfo.systemUptime + Double(duration) / 10
        emitEvent(.gimbalPitchCommanded(degrees))
        emitEvent(.log(.flight, String(format: "🎥 Gimbal pitch → %.0f°", degrees)))
    }

    func ingestLinkDisconnected(reason: String) {
        linkDisconnectedReasonBox.value = reason
        // Immediately wake controlQueue to evaluate emergencyStop without waiting for the next 50 ms tick
        controlQueue.async { [weak self] in
            self?.tickOnControlQueue(forcePublish: true)
        }
    }

    var isPhysicalStickDeflected: Bool {
        physicalSticks.value.deflected
    }

    func clearPhysicalStickDeflection() {
        physicalSticks.value = (false, false)
    }

    private func consumePhysicalOverride() -> Bool {
        physicalSticks.withLock { sticks in
            defer { sticks.pendingOverride = false }
            return sticks.deflected || sticks.pendingOverride
        }
    }

    // MARK: - Transport & Configuration Sync

    func setTransport(_ transport: (any DroneTransport)?, framing: LinkFraming, senderByte: UInt8) {
        transportBox.value = transport
        if transport == nil {
            latestBatteryBox.value = nil
            latestTelemetryBox.value = nil
        }
        linkDisconnectedReasonBox.value = nil
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.framing = framing
            self.senderByte = senderByte
            if transport == nil {
                self.homeCoordinate = nil
                self.currentTelemetry = .empty
                self.isLowBattery = false
                self.sanityFilter.reset()
            }
        }
    }

    func updateLinkConfig(framing: LinkFraming, senderByte: UInt8) {
        controlQueue.async { [weak self] in
            self?.framing = framing
            self?.senderByte = senderByte
        }
    }

    func updateSafety(_ limits: SafetyLimits) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.safety = limits
            self.guidanceController.applyProfile(limits.flightProfile)
        }
    }

    func setHomeCoordinate(_ coord: CLLocationCoordinate2D?) {
        controlQueue.async { [weak self] in
            self?.homeCoordinate = coord
        }
    }

    func resetForLoadedMission(_ plan: MissionPlan?, revision: Int) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.revision = revision
            self.commandedPitch = nil
            self.pitchReadyAt = 0
            self.approachWaypoint = nil
            self.mission = plan
            self.activeWaypointIndex = 0
            self.isRunningRelativeNoGPS = false
            self.relativeStepIndex = 0
            self.relativeStepEndDate = nil
            self.relativeStepTargetAlt = nil
            self.relativeStepTargetYaw = nil
            self.hoverEndDate = nil
            self.stateMachine.forceReset()
            self.guidanceController.reset()
            self.guidanceController.applyProfile(safety.flightProfile)
            self.safetySupervisor.reset()
            self.lastStickOutput = .neutral
            self.lastGuidance = nil
            self.lastCrossTrackMeters = 0
        }
    }

    // MARK: - Loop Lifecycle

    func startLoop() {
        controlQueue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            self.lastTickUptime = ProcessInfo.processInfo.systemUptime
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: self.controlQueue)
            t.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in
                self?.tickOnControlQueue(forcePublish: false)
            }
            t.resume()
            self.timer = t
        }
    }

    func stopLoop() {
        controlQueue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    // MARK: - Mission Commands (Executed deterministically on `controlQueue`)

    func startMission(
        plan: MissionPlan,
        revision: Int,
        approach: MissionWaypoint?,
        startIndex: Int,
        useRelativeNoGPS: Bool,
        safety: SafetyLimits,
        homeCoordinate: CLLocationCoordinate2D?,
        initialTelemetry: DroneTelemetry
    ) {
        physicalSticks.withLock { $0.pendingOverride = $0.deflected }
        linkDisconnectedReasonBox.value = nil
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.revision = revision
            self.commandedPitch = nil
            self.pitchReadyAt = 0
            self.mission = plan
            self.safety = safety
            self.activeWaypointIndex = max(0, min(startIndex, max(0, plan.waypoints.count - 1)))
            self.entryIndex = self.activeWaypointIndex
            self.approachWaypoint = approach
            self.lastStickOutput = .neutral
            self.lastGuidance = nil
            self.lastCrossTrackMeters = 0
            self.isRunningRelativeNoGPS = useRelativeNoGPS
            self.homeCoordinate = homeCoordinate ?? (initialTelemetry.hasValidGPS ? initialTelemetry.coordinate : nil)
            self.initialFlightStateCode = initialTelemetry.flightStateCode
            self.currentTelemetry = initialTelemetry
            self.hoverEndDate = nil
            self.activeVideoRecordingHover = false
            self.activeAIScanTarget = nil
            self.activeAIScanAction = nil
            self.activeAIScanLabel = ""
            self.relativeStepIndex = 0
            self.relativeStepEndDate = nil
            self.relativeStepTargetAlt = nil
            self.relativeStepTargetYaw = nil
            self.loggedFirstMissionStick = false
            self.guidanceController.reset()
            self.guidanceController.applyProfile(safety.flightProfile)
            self.safetySupervisor.reset()
            self.sanityFilter.reset()
            _ = self.sanityFilter.filter(initialTelemetry)
            _ = self.stateMachine.transition(to: .running)
            if !useRelativeNoGPS, let pitch = plan.waypoints[self.entryIndex].gimbalPitchDegrees {
                self.sendGimbalPitchLocked(pitch)
            }
            self.blackbox.startSession(missionName: plan.name)
            self.publishSnapshotLocked()
        }
        startLoop()
    }

    func pauseMission(reason: String = "Misión pausada. Sticks en neutro.") {
        controlQueue.async { [weak self] in
            guard let self, self.stateMachine.state.isActive else { return }
            _ = self.stateMachine.transition(to: .paused)
            self.isRunningRelativeNoGPS = false
            self.hoverEndDate = nil
            self.relativeStepEndDate = nil
            self.relativeStepTargetAlt = nil
            self.relativeStepTargetYaw = nil
            self.guidanceController.reset()
            self.sendSpacedNeutralBurstLocked()
            self.blackbox.stopSession()
            self.emitEvent(.log(.mission, reason))
            self.emitEvent(.stateChanged(.paused))
            self.publishSnapshotLocked()
        }
    }

    func emergencyStop(reason: String, keepLoopRunning: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.triggerEmergencyStopLocked(reason: reason, keepLoopRunning: keepLoopRunning)
        }
    }

    /// Transmits a single stick packet via latest-wins path on `controlQueue` (e.g. stick test pulse).
    func sendManualTestStick(_ stick: StickInput, logWire: Bool = false) {
        controlQueue.async { [weak self] in
            self?.transmitStickLocked(stick, logWire: logWire)
        }
    }

    /// Sends 5 neutral stick frames spaced 25 ms apart on `controlQueue` (never flooded in 1 ms).
    func sendSpacedNeutralBurst() {
        controlQueue.async { [weak self] in
            self?.sendSpacedNeutralBurstLocked()
        }
    }

    // MARK: - 20 Hz Real-Time Tick (Runs strictly on `controlQueue`)

    private func tickOnControlQueue(forcePublish: Bool) {
        tickCount += 1
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let dt = max(0.02, min(0.20, nowUptime - lastTickUptime))
        lastTickUptime = nowUptime
        let now = Date()

        // 1. Pull latest telemetry + battery and pass through GPS/altitude sanity filter
        var glitchRejected = false
        if var fresh = latestTelemetryBox.value {
            if let bat = latestBatteryBox.value {
                fresh.batteryPercent = bat.percent
                fresh.batteryVoltageV = bat.voltageV
                let low = bat.percent <= safety.lowBatteryWarningPercent
                if low && !isLowBattery {
                    emitEvent(.log(.safety, "⚠️ Batería baja: \(bat.percent)% (\(String(format: "%.2fV", bat.voltageV)))"))
                    if stateMachine.state.isActive, !isRunningRelativeNoGPS {
                        emitEvent(.lowBatteryCheckpoint(percent: bat.percent, nextWaypointIndex: activeWaypointIndex))
                    }
                }
                isLowBattery = low
            }
            let filtered = sanityFilter.filter(fresh)
            glitchRejected = filtered.wasGlitch
            currentTelemetry = filtered.telemetry
            if glitchRejected {
                emitEvent(.log(.safety, "🛡️ Glitch de telemetría GPS/Altitud filtrado (#\(sanityFilter.rejectedGlitchCount))."))
            }

            if homeCoordinate == nil && currentTelemetry.hasValidGPS {
                homeCoordinate = currentTelemetry.coordinate
                emitEvent(.log(.osd, String(format: "Home GPS fijado en %.6f, %.6f (Alt %.1fm)",
                                            currentTelemetry.latitude, currentTelemetry.longitude, currentTelemetry.relativeAltitude)))
            }
            if lastLoggedFlightState != currentTelemetry.flightStateCode {
                lastLoggedFlightState = currentTelemetry.flightStateCode
                emitEvent(.log(.osd, String(format: "Cambio de modo de vuelo: %@ (0x%02X)",
                                            currentTelemetry.flightModeName, currentTelemetry.flightStateCode)))
            }
            if now.timeIntervalSince(lastPeriodicOsdLog) >= 2.0 {
                lastPeriodicOsdLog = now
                let stats = transportBox.value?.stats ?? TransportStats()
                emitEvent(.log(.osd, String(format: "OSD: GPS=%.6f,%.6f Alt=%.1fm Vel=%.1fm/s Yaw=%.0f° Sat=%@ Bat=%@ Mode=%@ | RX=%dB (%d OSD) TX=%dB (drop=%d)",
                                            currentTelemetry.latitude, currentTelemetry.longitude, currentTelemetry.relativeAltitude,
                                            currentTelemetry.horizontalSpeedMs, currentTelemetry.heading360,
                                            currentTelemetry.gpsSatellites.map(String.init) ?? "—",
                                            currentTelemetry.batteryPercent.map { "\($0)%" } ?? "—",
                                            currentTelemetry.flightModeName,
                                            stats.bytesRead, stats.osdFramesDecoded,
                                            stats.bytesWritten, stats.droppedStickFrames)))
            }
        }

        // 2. If not actively executing a mission, run ActiveTrack soft-follow (if armed) or publish telemetry at 10 Hz
        guard stateMachine.state.isActive, let mission else {
            if activeTrackEnabledBox.value {
                tickActiveTrackLocked(now: now)
            }
            if forcePublish || (tickCount % 2 == 0) {
                publishSnapshotLocked(now: now)
            }
            return
        }

        // 3. Independent SafetySupervisor evaluation (has full veto over sticks)
        let physDeflected = consumePhysicalOverride()
        let disconnectReason = linkDisconnectedReasonBox.value
        let decision = safetySupervisor.evaluate(
            telemetry: currentTelemetry,
            safety: safety,
            homeCoordinate: homeCoordinate,
            isRunningRelativeNoGPS: isRunningRelativeNoGPS,
            physicalStickDeflected: physDeflected,
            initialFlightStateCode: initialFlightStateCode,
            linkDisconnectedReason: disconnectReason,
            now: now
        )

        var computedStick: StickInput = .neutral
        var sentStick: StickInput = .neutral
        var distMeters: Double = 0
        var xtrackMeters: Double = 0
        var altErrMeters: Double = 0
        var stateChangedNow = false

        switch decision {
        case .emergencyStop(let reason):
            recordBlackboxSample(
                mono: nowUptime, dist: 0, xtrack: 0, altErr: 0,
                computed: .neutral, sent: .neutral, failsafe: decision.codeLabel, glitch: glitchRejected
            )
            triggerEmergencyStopLocked(reason: reason, keepLoopRunning: transportBox.value?.isOpen == true)
            return

        case .nativeRTH(let reason):
            recordBlackboxSample(
                mono: nowUptime, dist: 0, xtrack: 0, altErr: 0,
                computed: .neutral, sent: .neutral, failsafe: decision.codeLabel, glitch: glitchRejected
            )
            sendDiscreteDirectLocked(.returnHome)
            triggerEmergencyStopLocked(reason: reason, keepLoopRunning: transportBox.value?.isOpen == true)
            emitEvent(.nativeRTHTriggered(reason))
            return

        case .pauseHover(let reason):
            if now.timeIntervalSince(lastPauseHoverLog) >= 1.0 {
                lastPauseHoverLog = now
                emitEvent(.log(.safety, "⏸️ \(reason)"))
                emitEvent(.gpsWarning(reason))
            }
            applyStickLocked(.neutral)
            recordBlackboxSample(
                mono: nowUptime, dist: 0, xtrack: 0, altErr: 0,
                computed: .neutral, sent: .neutral, failsafe: decision.codeLabel, glitch: glitchRejected
            )
            if forcePublish || (tickCount % 2 == 0) {
                publishSnapshotLocked(now: now)
            }
            return

        case .allow:
            break
        }

        // 4. Relative No-GPS block execution
        if isRunningRelativeNoGPS {
            let (raw, sent, changed) = tickRelativeNoGPSStepLocked(in: mission, now: now)
            computedStick = raw
            sentStick = sent
            stateChangedNow = changed
            recordBlackboxSample(
                mono: nowUptime, dist: 0, xtrack: 0, altErr: 0,
                computed: computedStick, sent: sentStick, failsafe: decision.codeLabel, glitch: glitchRejected
            )
            if forcePublish || stateChangedNow || (tickCount % 2 == 0) {
                publishSnapshotLocked(now: now)
            }
            return
        }

        // 5. Hover / Video Recording / AI Scan dwell state at waypoint
        if case .hovering = stateMachine.state {
            // If scanning for an Apple Vision AI target, check live detections at 20 Hz
            if let targetToken = activeAIScanTarget, let actionToken = activeAIScanAction {
                if aiDetectionMatches(targetToken: targetToken, tokens: latestAIDetectionTokensBox.value) {
                    let label = activeAIScanLabel
                    activeAIScanTarget = nil
                    activeAIScanAction = nil
                    emitEvent(.log(.mission, "🤖 IA detectó '\(targetToken)' en \(label) → ejecutando \(actionToken)"))
                    emitEvent(.aiTriggerFired(target: targetToken, action: actionToken, label: label))
                    if actionToken == "PAUSAR" {
                        hoverEndDate = nil
                        _ = stateMachine.transition(to: .paused)
                        sendSpacedNeutralBurstLocked()
                        emitEvent(.stateChanged(.paused))
                        publishSnapshotLocked(now: now)
                        return
                    } else if actionToken == "GRABAR" {
                        activeVideoRecordingHover = true
                        hoverEndDate = now.addingTimeInterval(5.0)
                        _ = stateMachine.transition(to: .hovering(remainingSeconds: 5.0))
                        emitEvent(.startVideoRecording(seconds: 5.0, label: label))
                        applyStickLocked(.neutral)
                        publishSnapshotLocked(now: now)
                        return
                    } else {
                        hoverEndDate = nil
                        advanceToNextWaypointLocked(in: mission)
                        publishSnapshotLocked(now: now)
                        return
                    }
                }
            }

            if let end = hoverEndDate {
                let remaining = end.timeIntervalSince(now)
                if remaining <= 0 {
                    hoverEndDate = nil
                    if activeVideoRecordingHover {
                        activeVideoRecordingHover = false
                        emitEvent(.stopVideoRecording)
                    }
                    if let targetToken = activeAIScanTarget {
                        emitEvent(.log(.mission, "🤖 Escaneo IA finalizado sin detectar '\(targetToken)'. Continuando ruta."))
                        activeAIScanTarget = nil
                        activeAIScanAction = nil
                    }
                    advanceToNextWaypointLocked(in: mission)
                    stateChangedNow = true
                } else {
                    _ = stateMachine.transition(to: .hovering(remainingSeconds: remaining))
                    applyStickLocked(.neutral)
                }
            }
            recordBlackboxSample(
                mono: nowUptime, dist: 0, xtrack: 0, altErr: 0,
                computed: .neutral, sent: .neutral, failsafe: decision.codeLabel, glitch: glitchRejected
            )
            if forcePublish || stateChangedNow || (tickCount % 2 == 0) {
                publishSnapshotLocked(now: now)
            }
            return
        }

        // 6. Closed-loop PID + Pure Pursuit / Cross-Track + Slew-Rate + Dwell Hysteresis
        guard activeWaypointIndex < mission.waypoints.count else {
            completeMissionLocked(mission: mission, wasNoGPS: false)
            return
        }

        // A vertical approach never consumes a route index or contributes a previous leg.
        let target = approachWaypoint ?? mission.waypoints[activeWaypointIndex]
        let previous = activeWaypointIndex > entryIndex ? mission.waypoints[activeWaypointIndex - 1] : nil
        let adv = guidanceController.step(
            telemetry: currentTelemetry,
            target: target,
            previous: previous,
            limits: safety,
            dt: dt
        )
        distMeters = adv.horizontalDistanceMeters
        xtrackMeters = adv.crossTrackErrorMeters
        altErrMeters = adv.altitudeErrorMeters
        computedStick = adv.rawStick
        sentStick = adv.smoothedStick
        lastCrossTrackMeters = adv.crossTrackErrorMeters
        lastGuidance = GuidanceOutput(
            stick: adv.smoothedStick,
            horizontalDistanceMeters: adv.horizontalDistanceMeters,
            altitudeErrorMeters: adv.altitudeErrorMeters,
            yawErrorDegrees: adv.yawErrorDegrees,
            reached: adv.reached
        )

        if adv.reached, approachWaypoint != nil {
            approachWaypoint = nil
            guidanceController.reset()
            applyStickLocked(.neutral)
            sentStick = .neutral
            stateChangedNow = true
            emitEvent(.log(.mission, "Ascenso seguro completado. Aproximando al waypoint inicial."))
        } else if adv.reached && nowUptime < pitchReadyAt {
            // Give the absolute pitch command its transition time before triggering actions.
            applyStickLocked(.neutral)
            sentStick = .neutral
        } else if adv.reached {
            if target.capturePhoto {
                emitEvent(.capturePhoto(target.label))
            }
            if let aiTarget = target.aiTriggerTarget, let aiAction = target.aiTriggerAction, target.aiScanSeconds > 0 {
                activeAIScanTarget = aiTarget
                activeAIScanAction = aiAction
                activeAIScanLabel = target.label
                hoverEndDate = now.addingTimeInterval(target.aiScanSeconds)
                _ = stateMachine.transition(to: .hovering(remainingSeconds: target.aiScanSeconds))
                emitEvent(.enableVisionAI)
                applyStickLocked(.neutral)
                sentStick = .neutral
                emitEvent(.log(.mission, "🤖 Escaneando '\(aiTarget)' con Apple Vision (\(Int(target.aiScanSeconds))s)..."))
                stateChangedNow = true
            } else if target.recordVideoSeconds > 0 {
                activeVideoRecordingHover = true
                hoverEndDate = now.addingTimeInterval(target.recordVideoSeconds)
                _ = stateMachine.transition(to: .hovering(remainingSeconds: target.recordVideoSeconds))
                emitEvent(.startVideoRecording(seconds: target.recordVideoSeconds, label: target.label))
                applyStickLocked(.neutral)
                sentStick = .neutral
                emitEvent(.log(.mission, "🎥 Grabando video \(Int(target.recordVideoSeconds))s en \(target.label)..."))
                stateChangedNow = true
            } else if target.hoverSeconds > 0 {
                hoverEndDate = now.addingTimeInterval(target.hoverSeconds)
                _ = stateMachine.transition(to: .hovering(remainingSeconds: target.hoverSeconds))
                applyStickLocked(.neutral)
                sentStick = .neutral
                emitEvent(.log(.mission, "Llegó a \(target.label). Esperando \(String(format: "%.1fs", target.hoverSeconds))..."))
                stateChangedNow = true
            } else {
                advanceToNextWaypointLocked(in: mission)
                stateChangedNow = true
            }
        } else {
            applyStickLocked(adv.smoothedStick)
        }

        recordBlackboxSample(
            mono: nowUptime,
            dist: distMeters,
            xtrack: xtrackMeters,
            altErr: altErrMeters,
            computed: computedStick,
            sent: sentStick,
            failsafe: decision.codeLabel,
            glitch: glitchRejected
        )

        if forcePublish || stateChangedNow || (tickCount % 2 == 0) {
            publishSnapshotLocked(now: now)
        }
    }

    // MARK: - Waypoint & Relative Step Transitions (on `controlQueue`)

    private func advanceToNextWaypointLocked(in mission: MissionPlan) {
        let finished = mission.waypoints[activeWaypointIndex]
        emitEvent(.log(.mission, "Waypoint completado: \(finished.label)"))
        emitEvent(.waypointReached(index: activeWaypointIndex, label: finished.label))
        if activeWaypointIndex + 1 < mission.waypoints.count {
            activeWaypointIndex += 1
            let next = mission.waypoints[activeWaypointIndex]
            if let pitch = next.gimbalPitchDegrees, pitch != commandedPitch {
                sendGimbalPitchLocked(pitch)
            }
            guidanceController.resetForNewWaypoint(next.id)
            _ = stateMachine.transition(to: .running)
        } else {
            completeMissionLocked(mission: mission, wasNoGPS: false)
        }
    }

    private func completeMissionLocked(mission: MissionPlan, wasNoGPS: Bool) {
        isRunningRelativeNoGPS = false
        _ = stateMachine.transition(to: .completed)
        lastStickOutput = .neutral
        guidanceController.reset()
        sendSpacedNeutralBurstLocked()
        blackbox.stopSession()
        emitEvent(.log(.mission, "✅ Misión '\(mission.name)' finalizada con éxito (acción final: \(safety.finishAction.rawValue))."))
        emitEvent(.missionCompleted(name: mission.name, finishAction: safety.finishAction, wasNoGPS: wasNoGPS))
        publishSnapshotLocked()
    }

    private func tickRelativeNoGPSStepLocked(in mission: MissionPlan, now: Date) -> (StickInput, StickInput, Bool) {
        let steps = mission.relativeSteps
        guard relativeStepIndex < steps.count else {
            completeMissionLocked(mission: mission, wasNoGPS: true)
            return (.neutral, .neutral, true)
        }

        activeWaypointIndex = min(relativeStepIndex, max(0, mission.waypoints.count - 1))
        let step = steps[relativeStepIndex]
        let maxStick = safety.maxStickScale
        let vUp = -currentTelemetry.vz

        switch step.kind {
        case .climb, .descend:
            let delta = (step.kind == .climb) ? abs(step.value) : -abs(step.value)
            if relativeStepTargetAlt == nil {
                relativeStepTargetAlt = max(1.0, min(currentTelemetry.relativeAltitude + delta, safety.maxAltitudeMeters))
            }
            let targetAlt = relativeStepTargetAlt ?? currentTelemetry.relativeAltitude
            let altErr = targetAlt - currentTelemetry.relativeAltitude
            if abs(altErr) <= safety.altitudeToleranceMeters {
                advanceRelativeStepLocked(label: step.label)
                return (.neutral, .neutral, true)
            } else {
                let rawT = WaypointGuidance.kpVert * altErr - WaypointGuidance.kdVert * vUp
                let stick = StickInput(roll: 0, pitch: 0, throttle: max(-maxStick, min(maxStick, rawT)), yaw: 0)
                applyStickLocked(stick)
                return (stick, stick, false)
            }

        case .rotate:
            if relativeStepTargetYaw == nil {
                var target = (currentTelemetry.heading360 + step.value).truncatingRemainder(dividingBy: 360.0)
                if target < 0 { target += 360.0 }
                relativeStepTargetYaw = target
            }
            let targetYaw = relativeStepTargetYaw ?? currentTelemetry.heading360
            let yawErr = GeoMath.wrapAngle180(targetYaw - currentTelemetry.heading360)
            if abs(yawErr) <= safety.yawToleranceDegrees {
                advanceRelativeStepLocked(label: step.label)
                return (.neutral, .neutral, true)
            } else {
                let yawCmd = max(-maxStick, min(maxStick, WaypointGuidance.kpYaw * yawErr))
                let stick = StickInput(roll: 0, pitch: 0, throttle: 0, yaw: yawCmd)
                applyStickLocked(stick)
                return (stick, stick, false)
            }

        case .hover:
            if relativeStepEndDate == nil {
                relativeStepEndDate = now.addingTimeInterval(max(0.1, step.value))
            }
            let remaining = (relativeStepEndDate ?? now).timeIntervalSince(now)
            if remaining <= 0 {
                advanceRelativeStepLocked(label: step.label)
                return (.neutral, .neutral, true)
            } else {
                _ = stateMachine.transition(to: .hovering(remainingSeconds: remaining))
                applyStickLocked(.neutral)
                return (.neutral, .neutral, false)
            }

        case .photo:
            emitEvent(.capturePhoto(step.label))
            advanceRelativeStepLocked(label: step.label)
            return (.neutral, .neutral, true)

        case .recordVideo:
            if relativeStepEndDate == nil {
                let dur = max(1.0, step.value)
                relativeStepEndDate = now.addingTimeInterval(dur)
                activeVideoRecordingHover = true
                emitEvent(.startVideoRecording(seconds: dur, label: step.label))
            }
            let remaining = (relativeStepEndDate ?? now).timeIntervalSince(now)
            if remaining <= 0 {
                if activeVideoRecordingHover {
                    activeVideoRecordingHover = false
                    emitEvent(.stopVideoRecording)
                }
                advanceRelativeStepLocked(label: step.label)
                return (.neutral, .neutral, true)
            } else {
                _ = stateMachine.transition(to: .hovering(remainingSeconds: remaining))
                applyStickLocked(.neutral)
                return (.neutral, .neutral, false)
            }

        case .ifDetectAI:
            let targetToken = step.aiTarget ?? "PERSONA"
            let actionToken = step.aiAction ?? "FOTO"
            if relativeStepEndDate == nil {
                let dur = max(2.0, step.value)
                relativeStepEndDate = now.addingTimeInterval(dur)
                emitEvent(.enableVisionAI)
            }
            if aiDetectionMatches(targetToken: targetToken, tokens: latestAIDetectionTokensBox.value) {
                emitEvent(.aiTriggerFired(target: targetToken, action: actionToken, label: step.label))
                if actionToken == "PAUSAR" {
                    relativeStepEndDate = nil
                    _ = stateMachine.transition(to: .paused)
                    sendSpacedNeutralBurstLocked()
                    emitEvent(.stateChanged(.paused))
                    return (.neutral, .neutral, true)
                } else if actionToken == "GRABAR" {
                    activeVideoRecordingHover = true
                    relativeStepEndDate = now.addingTimeInterval(5.0)
                    emitEvent(.startVideoRecording(seconds: 5.0, label: step.label))
                    applyStickLocked(.neutral)
                    return (.neutral, .neutral, false)
                } else {
                    advanceRelativeStepLocked(label: step.label)
                    return (.neutral, .neutral, true)
                }
            }
            let remaining = (relativeStepEndDate ?? now).timeIntervalSince(now)
            if remaining <= 0 {
                if activeVideoRecordingHover {
                    activeVideoRecordingHover = false
                    emitEvent(.stopVideoRecording)
                }
                advanceRelativeStepLocked(label: step.label)
                return (.neutral, .neutral, true)
            } else {
                _ = stateMachine.transition(to: .hovering(remainingSeconds: remaining))
                applyStickLocked(.neutral)
                return (.neutral, .neutral, false)
            }

        case .forward, .backward, .right, .left:
            let speed = max(0.5, min(step.speedMs, safety.maxHorizontalSpeedMs))
            let mag = min(maxStick, max(0.15, speed / 5.0))
            if relativeStepEndDate == nil {
                let duration = max(0.2, abs(step.value) / speed)
                relativeStepEndDate = now.addingTimeInterval(duration)
                relativeStepTargetAlt = currentTelemetry.relativeAltitude
            }
            if (relativeStepEndDate ?? now).timeIntervalSince(now) <= 0 {
                advanceRelativeStepLocked(label: step.label)
                return (.neutral, .neutral, true)
            } else {
                let holdAlt = relativeStepTargetAlt ?? currentTelemetry.relativeAltitude
                let altErr = holdAlt - currentTelemetry.relativeAltitude
                let throttle = max(-maxStick * 0.5, min(maxStick * 0.5, WaypointGuidance.kpVert * altErr - WaypointGuidance.kdVert * vUp))
                let roll: Double
                let pitch: Double
                switch step.kind {
                case .forward:  roll = 0;    pitch = mag
                case .backward: roll = 0;    pitch = -mag
                case .right:    roll = mag;  pitch = 0
                case .left:     roll = -mag; pitch = 0
                default:        roll = 0;    pitch = 0
                }
                let stick = StickInput(roll: roll, pitch: pitch, throttle: throttle, yaw: 0)
                applyStickLocked(stick)
                return (stick, stick, false)
            }
        }
    }

    private func advanceRelativeStepLocked(label: String) {
        emitEvent(.log(.mission, "Paso relativo completado: \(label)"))
        relativeStepIndex += 1
        relativeStepEndDate = nil
        relativeStepTargetAlt = nil
        relativeStepTargetYaw = nil
        _ = stateMachine.transition(to: .running)
        applyStickLocked(.neutral)
    }

    // MARK: - Emergency Stop & Wire Transmission (on `controlQueue`)

    private func aiDetectionMatches(targetToken: String, tokens: Set<String>) -> Bool {
        guard !tokens.isEmpty else { return false }
        switch targetToken.uppercased() {
        case "PERSONA", "PERSON", "HUMANO":
            return tokens.contains("PERSONA")
        case "ANIMAL", "MASCOTA", "PET":
            return tokens.contains("ANIMAL")
        default:
            return true
        }
    }

    private func tickActiveTrackLocked(now: Date) {
        // ActiveTrack shares the same physical stick override & airborne safety checks
        let physDeflected = consumePhysicalOverride()
        if physDeflected || linkDisconnectedReasonBox.value != nil {
            activeTrackEnabledBox.value = false
            sendSpacedNeutralBurstLocked()
            emitEvent(.log(.safety, "🎯 ActiveTrack IA detenido (override físico o desconexión)."))
            return
        }
        guard currentTelemetry.relativeAltitude >= PreFlightValidator.minimumAirborneAltitudeMeters,
              now.timeIntervalSince(currentTelemetry.timestamp) < safety.osdTimeoutSeconds else {
            applyStickLocked(.neutral)
            return
        }
        guard let target = latestAITargetBox.value, now.timeIntervalSince(target.updatedAt) < 1.0 else {
            applyStickLocked(.neutral)
            return
        }
        // Soft yaw centering + gentle distance-keeping pitch (capped at 0.25 stick for safety)
        let xErr = target.centerX - 0.5 // + right, - left
        let yawCmd = abs(xErr) > 0.05 ? max(-0.25, min(0.25, xErr * 0.65)) : 0.0
        let areaErr = 0.08 - target.area // keep target at ~8% of frame area
        let pitchCmd = abs(areaErr) > 0.025 ? max(-0.15, min(0.15, areaErr * 1.4)) : 0.0
        applyStickLocked(StickInput(roll: 0, pitch: pitchCmd, throttle: 0, yaw: yawCmd))
    }

    private func triggerEmergencyStopLocked(reason: String, keepLoopRunning: Bool) {
        activeTrackEnabledBox.value = false
        if activeVideoRecordingHover {
            activeVideoRecordingHover = false
            emitEvent(.stopVideoRecording)
        }
        activeAIScanTarget = nil
        activeAIScanAction = nil
        _ = stateMachine.transition(to: .emergencyStopped(reason))
        isRunningRelativeNoGPS = false
        hoverEndDate = nil
        relativeStepEndDate = nil
        relativeStepTargetAlt = nil
        relativeStepTargetYaw = nil
        guidanceController.reset()
        lastStickOutput = .neutral
        sendSpacedNeutralBurstLocked()
        blackbox.stopSession()
        if !keepLoopRunning {
            timer?.cancel()
            timer = nil
        }
        emitEvent(.log(.safety, "⚠️ STOP DE EMERGENCIA: \(reason)"))
        emitEvent(.emergencyStopped(reason))
        publishSnapshotLocked()
    }

    private func applyStickLocked(_ stick: StickInput) {
        lastStickOutput = stick
        let shouldLog = !loggedFirstMissionStick
        if shouldLog { loggedFirstMissionStick = true }
        transmitStickLocked(stick, logWire: shouldLog)
    }

    private func transmitStickLocked(_ stick: StickInput, logWire: Bool) {
        guard let transport = transportBox.value, transport.isOpen else { return }
        stickCounter = (stickCounter + 1) & 0x00FF_FFFF
        let frame = FlightControlPackets.stickFrame(stick, counter: stickCounter, sender: senderByte)
        let wire = RCLinkEnvelope.encode(DUMLCodec.encode(frame), framing: framing, route: transport.currentRoute)
        let ok = transport.writeLatestStick(wire)
        if logWire {
            emitEvent(.log(.tx, String(format: "TX Stick (r=%.2f p=%.2f t=%.2f y=%.2f, ok=%@, %dB): [%@]",
                                       stick.roll, stick.pitch, stick.throttle, stick.yaw, ok ? "SI" : "NO", wire.count, formatHex(wire, limit: 36))))
        }
    }

    private func sendSpacedNeutralBurstLocked() {
        lastStickOutput = .neutral
        // Send first neutral immediately, then 4 more spaced 25 ms apart (100 ms total) so FC reliably clears stick state.
        transmitStickLocked(.neutral, logWire: false)
        for i in 1..<5 {
            controlQueue.asyncAfter(deadline: .now() + .milliseconds(i * 25)) { [weak self] in
                guard let self, !self.stateMachine.state.isActive else { return }
                self.transmitStickLocked(.neutral, logWire: false)
            }
        }
    }

    private func sendDiscreteDirectLocked(_ action: DiscreteFlightAction) {
        guard let transport = transportBox.value, transport.isOpen else { return }
        let frame = FlightControlPackets.discreteCommandFrame(action, sender: senderByte)
        let wire = RCLinkEnvelope.encode(DUMLCodec.encode(frame), framing: framing, route: transport.currentRoute)
        _ = transport.write(wire)
        emitEvent(.log(.flight, "🚀 TX \(action.label) directo (0x03/0x2a [0x\(String(format: "%02X", action.rawValue))])"))
    }

    private func recordBlackboxSample(
        mono: Double,
        dist: Double,
        xtrack: Double,
        altErr: Double,
        computed: StickInput,
        sent: StickInput,
        failsafe: String,
        glitch: Bool
    ) {
        blackbox.record(BlackboxSample(
            monotonicSeconds: mono,
            telemetry: currentTelemetry,
            waypointIndex: activeWaypointIndex,
            horizontalDistanceMeters: dist,
            crossTrackErrorMeters: xtrack,
            altitudeErrorMeters: altErr,
            computedStick: computed,
            sentStick: sent,
            failsafeCode: failsafe,
            stateLabel: stateMachine.state.label,
            glitchRejected: glitch
        ))
    }

    private func publishSnapshotLocked(now: Date = Date()) {
        let age: Double? = currentTelemetry.timestamp == .distantPast ? nil : now.timeIntervalSince(currentTelemetry.timestamp)
        let fresh = age.map { $0 < safety.osdTimeoutSeconds } ?? false
        let snap = FlightCoreSnapshot(
            revision: revision,
            approachWaypoint: stateMachine.state.isActive ? approachWaypoint : nil,
            telemetry: currentTelemetry,
            isOsdFresh: fresh,
            lastOsdAgeSeconds: age,
            homeCoordinate: homeCoordinate,
            missionState: stateMachine.state,
            activeWaypointIndex: activeWaypointIndex,
            isRunningRelativeNoGPS: isRunningRelativeNoGPS,
            lastGuidance: lastGuidance,
            lastCrossTrackErrorMeters: lastCrossTrackMeters,
            lastStickOutput: lastStickOutput,
            isLowBattery: isLowBattery,
            rejectedGPSGlitches: sanityFilter.rejectedGlitchCount,
            transportStats: transportBox.value?.stats ?? TransportStats(),
            blackboxSampleCount: blackbox.sampleCount
        )
        onSnapshotBox.value?(snap)
    }

    private func emitEvent(_ event: FlightCoreEvent) {
        onEventBox.value?(event, revision)
    }
}
