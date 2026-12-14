import CoreLocation
import ExternalAccessory
import Foundation
import Observation
import UIKit

enum MissionFinishAction: String, Sendable, CaseIterable, Identifiable {
    case hover = "Mantener Hover"
    case returnHome = "Volver a Home"
    case land = "Aterrizar"

    var id: String { rawValue }
}

enum MissionEntryMode: String, Sendable, CaseIterable, Identifiable {
    case firstWaypoint = "WP 1 (Inicio)"
    case nearestWaypoint = "WP más cercano"
    case customWaypoint = "Elegir WP"

    var id: String { rawValue }
}

struct MissionLaunchOptions: Sendable, Equatable {
    /// If true, overrides every waypoint altitude with `fixedAltitudeMeters`.
    var overrideAltitude: Bool = false
    var fixedAltitudeMeters: Double = 15.0
    /// If true, overrides every waypoint speed with `fixedSpeedMs`.
    var overrideSpeed: Bool = false
    var fixedSpeedMs: Double = 2.0
    /// If true, forces `capturePhoto = true` on every waypoint (Ghost / Timelapse).
    var capturePhotoAtEveryWaypoint: Bool = false
    var maxStickScale: Double = 0.40
    var finishAction: MissionFinishAction = .hover
    /// Which waypoint to enter the mission at.
    var entryMode: MissionEntryMode = .firstWaypoint
    /// Zero-based waypoint index used when `entryMode == .customWaypoint`.
    var customStartIndex: Int = 0
    /// If true, inserts a pure vertical climb at the drone's current position when entry WP is > 5 m away and higher.
    var safeClimbFirst: Bool = true
}

enum AltitudeOverrideMode: String, Sendable, CaseIterable, Identifiable {
    case fromRoute = "Respetar ruta (KMZ)"
    case fixed = "Fijar altura"

    var id: String { rawValue }
}

enum SpeedOverrideMode: String, Sendable, CaseIterable, Identifiable {
    case fromRoute = "Respetar ruta"
    case fixed = "Fijar velocidad"

    var id: String { rawValue }
}

enum YawOverrideMode: String, Sendable, CaseIterable, Identifiable {
    case fromRoute = "Según ruta"
    case facePath = "Mirar avance"
    case lockCurrent = "Rumbo fijo"

    var id: String { rawValue }
}

// MARK: - Safety Configuration

struct SafetyLimits: Sendable, Equatable {
    /// Conservative cap on stick deflection [0.1 ... 1.0].
    var maxStickScale: Double = 0.50
    /// Target horizontal cruise speed cap (m/s).
    var maxHorizontalSpeedMs: Double = 2.0
    /// Target vertical climb/descent speed cap (m/s).
    var maxVerticalSpeedMs: Double = 1.0
    /// Maximum allowed relative altitude (m).
    var maxAltitudeMeters: Double = 50.0
    /// Maximum horizontal length of each flight leg, independent of the Home radius.
    static let maxLegMeters = 1_000.0
    /// Account for roundoff when converting a point on the boundary to GPS coordinates and back.
    private static let distanceEpsilon = 1e-6

    static func exceedsLegLimit(_ meters: Double) -> Bool {
        !meters.isFinite || meters > maxLegMeters + distanceEpsilon
    }

    func exceedsHomeRadius(_ meters: Double) -> Bool {
        !meters.isFinite || meters > maxDistanceFromHomeMeters + Self.distanceEpsilon
    }

    /// Maximum allowed distance from takeoff/home point (m).
    var maxDistanceFromHomeMeters: Double = 1_000.0
    /// Horizontal arrival radius to advance to next waypoint (m).
    var arrivalRadiusMeters: Double = 1.5
    /// Altitude tolerance to consider waypoint reached (m).
    var altitudeToleranceMeters: Double = 0.8
    /// Yaw tolerance when a waypoint has an explicit target heading (deg).
    var yawToleranceDegrees: Double = 8.0
    /// Failsafe abort if OSD telemetry stops arriving for longer than this (seconds).
    /// Tuned to 2.5 s because DJI Neo 2 OSD rate can briefly dip to ~1 Hz under 20 Hz TX + HEVC video load;
    /// physical USB/MFi disconnects still abort in < 0.1 s via stream callback.
    var osdTimeoutSeconds: TimeInterval = 2.5
    /// Minimum battery percentage before warning / auto-aborting a mission.
    var lowBatteryWarningPercent: Int = 20
    /// Action to take when the last waypoint is reached.
    var finishAction: MissionFinishAction = .hover
    /// Whether to follow each waypoint's altitude from the KMZ/route or override with a fixed altitude.
    var altitudeMode: AltitudeOverrideMode = .fromRoute
    /// Fixed relative altitude (m) used when `altitudeMode == .fixed`.
    var fixedAltitudeMeters: Double = 15.0
    /// Whether to follow each waypoint's speed from the route or override with a fixed speed.
    var speedMode: SpeedOverrideMode = .fromRoute
    /// Fixed cruise speed (m/s) used when `speedMode == .fixed`.
    var fixedSpeedMs: Double = 2.0
    /// Heading behavior during waypoint flight.
    var yawMode: YawOverrideMode = .fromRoute
    /// Heading captured at mission start when `yawMode == .lockCurrent`.
    var lockedYawDegrees: Double? = nil
    /// PID & wind tuning profile for DJI Neo 2.
    var flightProfile: FlightProfile = .normal
    /// Audible + haptic outdoor alerts.
    var audioAlertsEnabled: Bool = true
}

struct BatteryLaunchConfirmation: Identifiable, Sendable, Equatable {
    let id = UUID()
    let message: String
    let entryIndex: Int
    let useRelativeNoGPS: Bool
}

struct MissionResumeCheckpoint: Sendable, Equatable {
    let mission: MissionPlan
    let nextWaypointIndex: Int
    let savedAt: Date
}

// MARK: - Pure Closed-Loop Guidance Controller

struct GuidanceOutput: Sendable, Equatable {
    let stick: StickInput
    let horizontalDistanceMeters: Double
    let altitudeErrorMeters: Double
    let yawErrorDegrees: Double
    let reached: Bool
}

enum WaypointGuidance {
    /// Conservative PD gains tuned for an ultralight aircraft (DJI Neo 2, ~151 g).
    static let kpHoriz: Double = 0.14
    static let kdHoriz: Double = 0.08
    static let kpVert: Double = 0.25
    static let kdVert: Double = 0.12
    static let kpYaw: Double = 0.015

    /// Computes body-frame PD stick commands to steer from `telemetry` toward `waypoint`.
    ///
    /// Telemetry sign conventions (NED):
    /// - `vx`: North velocity (m/s), `vy`: East velocity (m/s)
    /// - `vz`: Down velocity (m/s) -> upward velocity `vUp = -vz`
    /// - `heading360`: [0, 360) clockwise from true North
    static func compute(
        telemetry: DroneTelemetry,
        waypoint: MissionWaypoint,
        limits: SafetyLimits
    ) -> GuidanceOutput {
        // Compute North/East offset to target in meters
        let dist = GeoMath.distanceMeters(
            fromLat: telemetry.latitude, fromLon: telemetry.longitude,
            toLat: waypoint.latitude, toLon: waypoint.longitude
        )
        let bearingDeg = GeoMath.bearingDegrees(
            fromLat: telemetry.latitude, fromLon: telemetry.longitude,
            toLat: waypoint.latitude, toLon: waypoint.longitude
        )
        let bearingRad = bearingDeg * .pi / 180.0
        let northErr = dist * cos(bearingRad)
        let eastErr = dist * sin(bearingRad)

        // Rotate world NED (North, East) error & velocity into drone body frame (Forward, Right)
        let yawRad = telemetry.heading360 * .pi / 180.0
        let cosYaw = cos(yawRad)
        let sinYaw = sin(yawRad)

        let forwardErr = northErr * cosYaw + eastErr * sinYaw
        let rightErr = -northErr * sinYaw + eastErr * cosYaw

        let vForward = telemetry.vx * cosYaw + telemetry.vy * sinYaw
        let vRight = -telemetry.vx * sinYaw + telemetry.vy * cosYaw
        let vUp = -telemetry.vz

        let rawTargetAlt = (limits.altitudeMode == .fixed) ? limits.fixedAltitudeMeters : waypoint.altitudeMeters
        let targetAlt = max(1.5, min(rawTargetAlt, limits.maxAltitudeMeters))
        let altErr = targetAlt - telemetry.relativeAltitude

        // Heading target according to yaw override mode
        let desiredHeading: Double
        let requiresYawMatch: Bool
        switch limits.yawMode {
        case .fromRoute:
            if let explicitYaw = waypoint.targetYawDegrees {
                desiredHeading = explicitYaw
                requiresYawMatch = true
            } else if dist > max(limits.arrivalRadiusMeters, 2.0) {
                desiredHeading = bearingDeg
                requiresYawMatch = false
            } else {
                desiredHeading = telemetry.heading360
                requiresYawMatch = false
            }
        case .facePath:
            desiredHeading = dist > max(limits.arrivalRadiusMeters, 2.0) ? bearingDeg : telemetry.heading360
            requiresYawMatch = false
        case .lockCurrent:
            desiredHeading = limits.lockedYawDegrees ?? telemetry.heading360
            requiresYawMatch = false
        }
        let yawErr = GeoMath.wrapAngle180(desiredHeading - telemetry.heading360)

        let maxScale = max(0.1, min(1.0, limits.maxStickScale))

        // PD control: proportional pull minus derivative damping
        var pitchCmd = forwardErr * kpHoriz - vForward * kdHoriz
        var rollCmd = rightErr * kpHoriz - vRight * kdHoriz
        // Preserve direction vector when clamping horizontal magnitude
        let horizMag = (pitchCmd * pitchCmd + rollCmd * rollCmd).squareRoot()
        let speedRatio: Double
        if limits.speedMode == .fixed {
            let refSpeed = max(limits.maxHorizontalSpeedMs, 4.0)
            speedRatio = min(1.0, limits.fixedSpeedMs / refSpeed)
        } else {
            speedRatio = min(1.0, waypoint.speedMs / max(0.5, limits.maxHorizontalSpeedMs))
        }
        let horizCap = maxScale * max(0.25, speedRatio)
        if horizMag > horizCap {
            let scale = horizCap / horizMag
            pitchCmd *= scale
            rollCmd *= scale
        }

        let throttleCmd = max(-maxScale, min(maxScale, altErr * kpVert - vUp * kdVert))
        let yawCmd = max(-maxScale, min(maxScale, yawErr * kpYaw))

        let horizontalOK = dist <= limits.arrivalRadiusMeters
        let altitudeOK = abs(altErr) <= limits.altitudeToleranceMeters
        let yawOK = !requiresYawMatch || abs(yawErr) <= limits.yawToleranceDegrees

        let reached = horizontalOK && altitudeOK && yawOK
        let stick = reached ? StickInput.neutral : StickInput(
            roll: rollCmd,
            pitch: pitchCmd,
            throttle: throttleCmd,
            yaw: yawCmd
        ).clamped

        return GuidanceOutput(
            stick: stick,
            horizontalDistanceMeters: dist,
            altitudeErrorMeters: altErr,
            yawErrorDegrees: yawErr,
            reached: reached
        )
    }
}

// MARK: - Mission State

enum MissionState: Equatable, Sendable {
    case idle
    case running
    case hovering(remainingSeconds: Double)
    case paused
    case completed
    case emergencyStopped(String)

    var isActive: Bool {
        switch self {
        case .running, .hovering: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .idle: return "Listo"
        case .running: return "Ejecutando misión"
        case .hovering(let sec): return String(format: "Esperando %.1fs", sec)
        case .paused: return "Pausado"
        case .completed: return "Misión completada"
        case .emergencyStopped(let reason): return "STOP: \(reason)"
        }
    }
}

// MARK: - Main Controller

@MainActor
@Observable
final class PanchoController {
    // Connection state
    private(set) var isConnected = false
    private(set) var transportName = "Desconectado"
    private(set) var accessories: [MFiAccessorySummary] = []
    private(set) var transportStats = TransportStats()
    var framing: LinkFraming = .rclink {
        didSet {
            transportBox.value?.framing = framing
            flightCore.updateLinkConfig(framing: framing, senderByte: senderByte)
            log("Framing cambiado a \(framing.label)", category: .mfi)
        }
    }
    var preferredProtocol: String = "" {
        didSet {
            log("Protocolo MFi preferido: \(preferredProtocol.isEmpty ? "Auto" : preferredProtocol)", category: .mfi)
        }
    }
    var senderByte: UInt8 = 0x02 {
        didSet {
            flightCore.updateLinkConfig(framing: framing, senderByte: senderByte)
            log(String(format: "Sender DUML cambiado a 0x%02X", senderByte), category: .mfi)
        }
    }
    var useTunnelForDiscreteCommands = false

    /// Live OSD freshness indicator for UI HUD.
    private(set) var isOsdFresh = false
    private(set) var lastOsdAgeSeconds: Double?

    // Live telemetry
    private(set) var telemetry: DroneTelemetry = .empty
    private(set) var homeCoordinate: CLLocationCoordinate2D?
    private(set) var trailCoordinates: [CLLocationCoordinate2D] = []
    private(set) var isLowBattery = false
    private(set) var routeBatteryWarning: String?
    private(set) var pendingBatteryLaunch: BatteryLaunchConfirmation?
    private var lastRouteCheckAt: TimeInterval = 0
    var followDroneOnMap = true

    var distanceToHomeMeters: Double? {
        guard let home = homeCoordinate, telemetry.hasValidGPS else { return nil }
        return GeoMath.distanceMeters(
            fromLat: home.latitude, fromLon: home.longitude,
            toLat: telemetry.latitude, toLon: telemetry.longitude
        )
    }

    // Interactive Tap-to-Plan Map Waypoints
    var isPlanningOnMap = false
    private(set) var draftWaypoints: [MissionWaypoint] = []
    var draftAltitudeMeters: Double = 15.0

    // Mission & Guidance
    /// Only explicit loads and edits change the source. Launch overrides live in the execution copy.
    private(set) var loadedMission: MissionPlan? {
        didSet { discardLaunchOverrides() }
    }
    private var launchOverrides: (plan: MissionPlan, stick: Double, finish: MissionFinishAction, climb: Bool)?
    var mission: MissionPlan? { launchOverrides?.plan ?? loadedMission }
    private(set) var approachWaypoint: MissionWaypoint?
    private var missionRevision = 0
    private(set) var missionState: MissionState = .idle
    private(set) var activeWaypointIndex: Int = 0
    private(set) var lastGuidance: GuidanceOutput?
    private(set) var lastStickOutput: StickInput = .neutral
    private(set) var lastMissionError: String?
    private(set) var isRunningRelativeNoGPS = false
    private(set) var rejectedGPSGlitches: Int = 0
    private(set) var blackboxSampleCount: Int = 0
    private(set) var resumeCheckpoint: MissionResumeCheckpoint?
    var gimbalPitchDegrees: Double = 0.0
    var activeTrackEnabled: Bool = false {
        didSet {
            if activeTrackEnabled && !aiVisionEnabled {
                aiVisionEnabled = true
            }
            flightCore.setActiveTrackEnabled(activeTrackEnabled)
            log("🎯 ActiveTrack IA \(activeTrackEnabled ? "ACTIVADO (seguimiento suave)" : "desactivado").", category: .flight)
        }
    }
    var safeClimbFirstEnabled = true
    var safety = SafetyLimits() {
        didSet {
            flightCore.updateSafety(safety)
            audioHaptics.enabled = safety.audioAlertsEnabled
        }
    }

    // Route Recorder & Route Manager
    private(set) var savedRoutes: [SavedRoute] = []
    private(set) var isRecordingRoute = false
    private(set) var recordedWaypoints: [MissionWaypoint] = []
    var recorderMinStepMeters: Double = 2.5 {
        didSet { recorder.minHorizontalStepMeters = recorderMinStepMeters }
    }

    // Video decoder, Vision AI & media capture
    let videoDecoder = VideoStreamDecoder()
    let visionAI = VisionAIEngine()
    private(set) var videoStats = VideoStreamStats()
    private(set) var aiDetections: [AIDetectionBox] = []
    private(set) var aiPinnedCoordinates: [CLLocationCoordinate2D] = []
    var aiVisionEnabled = false {
        didSet {
            visionAI.isEnabled = aiVisionEnabled
            videoDecoder.setAIFrameTap(enabled: aiVisionEnabled) { [weak self] pb in
                self?.visionAI.process(pixelBuffer: pb)
            }
            if !aiVisionEnabled {
                aiDetections = []
            }
            log("🤖 Visión IA \(aiVisionEnabled ? "ACTIVADA (Neural Engine)" : "desactivada").", category: .info)
        }
    }
    private(set) var isRecordingVideo = false
    private(set) var lastCaptureToast: String?
    var videoCodecMode: VideoCodecMode = .hevc {
        didSet {
            videoDecoder.mode = videoCodecMode
            log("Códec de video cambiado a \(videoCodecMode.rawValue)", category: .rx)
        }
    }

    // Logs
    private(set) var logs: [LogEntry] = []
    private(set) var seenCommands: [String: Int] = [:]

    // Internal
    let flightCore = FlightCoreEngine()
    let audioHaptics = FlightAudioHaptics()
    let srtWriter = SRTTelemetryWriter()
    private let routeStore = RouteStore()
    private let logExporter = LogExporter()
    private var recorder = RouteRecorder()
    private let transportBox = LockedValue<(any DroneTransport)?>(nil)
    private let seenCmdCountsBox = LockedValue<[String: Int]>([:])
    private var discreteRetryTimer: Timer?
    private var discreteRetryRemaining = 0
    private var accessoryObservers: [NSObjectProtocol] = []
    private var lifecycleObservers: [NSObjectProtocol] = []

    init() {
        savedRoutes = routeStore.loadAll()
        refreshAccessories()
        startAccessoryNotifications()
        startAppLifecycleNotifications()
        bindFlightCoreCallbacks()
        videoDecoder.setLogHandler { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.log(msg, category: .rx)
            }
        }
        visionAI.setResultHandler { [weak self] boxes in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.aiDetections = boxes
                var tokens = Set<String>()
                for box in boxes {
                    switch box.kind {
                    case .person: tokens.insert("PERSONA")
                    case .animal: tokens.insert("ANIMAL")
                    case .tracked: tokens.insert("TRACKED")
                    }
                }
                self.flightCore.ingestAIDetectionTokens(tokens)
                if let primary = boxes.first(where: { $0.kind == .tracked }) ?? boxes.first {
                    let r = primary.rect
                    self.flightCore.ingestAITargetBox(
                        centerX: Double(r.midX),
                        centerY: Double(r.midY),
                        area: Double(r.width * r.height)
                    )
                } else {
                    self.flightCore.clearAITargetBox()
                }
            }
        }
        log("PanchoControl iniciado. Protocolos MFi declarados: \(MFiTransport.declaredProtocols.joined(separator: ", "))", category: .mfi)
        log("Listo para conectar RC-N3 (\(savedRoutes.count) rutas guardadas).", category: .info)
    }

    private func bindFlightCoreCallbacks() {
        flightCore.setSnapshotHandler { [weak self] snap in
            DispatchQueue.main.async { [weak self] in
                guard let self, snap.revision == self.missionRevision else { return }
                self.applyFlightCoreSnapshot(snap)
            }
        }
        flightCore.setEventHandler { [weak self] event, revision in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if revision != self.missionRevision {
                    // Preserve diagnostics and recording cleanup, never run old waypoint/finish actions.
                    switch event {
                    case .log, .stopVideoRecording: break
                    default: return
                    }
                }
                self.handleFlightCoreEvent(event)
            }
        }
    }

    private func applyFlightCoreSnapshot(_ snap: FlightCoreSnapshot) {
        telemetry = snap.telemetry
        isOsdFresh = snap.isOsdFresh
        lastOsdAgeSeconds = snap.lastOsdAgeSeconds
        if let h = snap.homeCoordinate {
            homeCoordinate = h
        }
        // A delayed pause snapshot from the previous route must not cancel a new return prompt.
        if missionState.isActive && !snap.missionState.isActive && pendingBatteryLaunch == nil {
            discardLaunchOverrides()
        }
        approachWaypoint = snap.approachWaypoint
        missionState = snap.missionState
        activeWaypointIndex = snap.activeWaypointIndex
        isRunningRelativeNoGPS = snap.isRunningRelativeNoGPS
        lastGuidance = snap.lastGuidance
        lastStickOutput = snap.lastStickOutput
        isLowBattery = snap.isLowBattery
        updateRouteBatteryWarning()
        rejectedGPSGlitches = snap.rejectedGPSGlitches
        transportStats = snap.transportStats
        blackboxSampleCount = snap.blackboxSampleCount
        videoStats = videoDecoder.stats
        seenCommands = seenCmdCountsBox.value

        if isRecordingRoute {
            if recorder.sample(telemetry, gimbalPitchDegrees: gimbalPitchDegrees) {
                recordedWaypoints = recorder.waypoints
            }
        }
        if isRecordingVideo {
            srtWriter.append(telemetry: telemetry, distanceToHomeMeters: distanceToHomeMeters)
        }
        updateIdleTimer()
    }

    /// Run on the UI side of the snapshot boundary, away from the 20 Hz control loop.
    private func updateRouteBatteryWarning() {
        guard missionState.isActive, let mission else {
            routeBatteryWarning = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastRouteCheckAt >= 1 else { return }
        lastRouteCheckAt = now
        guard isRunningRelativeNoGPS || telemetry.hasValidGPS else { return }
        let check = PreFlightValidator.checkRoute(
            mission: mission, startIndex: activeWaypointIndex, telemetry: telemetry, safety: safety,
            homeCoordinate: homeCoordinate, relativeNoGPS: isRunningRelativeNoGPS
        )
        if let warning = check.batteryWarning, routeBatteryWarning == nil {
            audioHaptics.play(.lowBattery)
            log(warning, category: .safety)
        }
        routeBatteryWarning = check.batteryWarning
    }

    private func handleFlightCoreEvent(_ event: FlightCoreEvent) {
        switch event {
        case .log(let cat, let msg):
            log(msg, category: cat)
        case .gimbalPitchCommanded(let pitch):
            gimbalPitchDegrees = pitch
        case .waypointReached:
            audioHaptics.play(.waypointReached)
        case .capturePhoto(let label):
            captureSnapshot()
            log("📸 Foto automática en \(label)", category: .mission)
        case .startVideoRecording(let seconds, let label):
            if !isRecordingVideo {
                toggleVideoRecording()
            }
            showToast("🎥 Grabando \(Int(seconds))s (\(label))")
        case .stopVideoRecording:
            if isRecordingVideo {
                toggleVideoRecording()
            }
        case .enableVisionAI:
            if !aiVisionEnabled {
                aiVisionEnabled = true
            }
        case .aiTriggerFired(let target, let action, _):
            audioHaptics.play(.aiDetected)
            switch action {
            case "FOTO":
                captureSnapshot()
                showToast("🤖 IA detectó \(target) → Foto")
            case "PIN_FOTO":
                markAIPinAtDroneLocation()
                showToast("🤖 IA detectó \(target) → Pin + Foto")
            case "GRABAR":
                showToast("🤖 IA detectó \(target) → Grabando 5s")
            case "PAUSAR":
                showToast("🤖 IA detectó \(target) → Pausado")
            default:
                break
            }
        case .lowBatteryCheckpoint(let pct, let nextWP):
            audioHaptics.play(.lowBattery)
            if let current = mission, nextWP < current.waypoints.count {
                resumeCheckpoint = MissionResumeCheckpoint(mission: current, nextWaypointIndex: nextWP, savedAt: Date())
                log("🔋 Checkpoint multi-batería guardado en WP \(nextWP + 1)/\(current.waypoints.count) (Bat \(pct)%).", category: .mission)
            }
        case .gpsWarning:
            audioHaptics.play(.gpsWarning)
        case .missionCompleted(_, let finishAction, let wasNoGPS):
            audioHaptics.play(.missionCompleted)
            resumeCheckpoint = nil
            switch finishAction {
            case .hover:
                break
            case .returnHome:
                if !wasNoGPS {
                    returnToHome()
                }
            case .land:
                sendDiscreteAction(.land)
            }
        case .nativeRTHTriggered(let reason):
            audioHaptics.play(.lowBattery)
            lastMissionError = reason
            showToast("🏠 RTH Nativo activado")
        case .emergencyStopped(let reason):
            audioHaptics.play(.emergencyStop)
            discreteRetryTimer?.invalidate()
            discreteRetryTimer = nil
            activeTrackEnabled = false
            lastMissionError = reason
            updateIdleTimer()
        case .stateChanged:
            updateIdleTimer()
        }
    }

    private func startAppLifecycleNotifications() {
        let nc = NotificationCenter.default
        let willResign = nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppLifecycleInterruption(reason: "App pasó a segundo plano / interrupción de iOS")
            }
        }
        let didBg = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppLifecycleInterruption(reason: "App en background — sticks neutralizados")
            }
        }
        lifecycleObservers = [willResign, didBg]
    }

    /// Immediately neutralizes sticks and pauses any active mission when iOS interrupts the app
    /// (incoming phone call, screen lock, or switching apps).
    func handleAppLifecycleInterruption(reason: String) {
        cancelBatteryLaunch()
        guard missionState.isActive else { return }
        missionState = .paused
        approachWaypoint = nil
        isRunningRelativeNoGPS = false
        lastStickOutput = .neutral
        flightCore.pauseMission(reason: "⚠️ \(reason)")
        discardLaunchOverrides()
        showToast("⏸️ Misión pausada (interrupción iOS)")
        updateIdleTimer()
    }

    private func startAccessoryNotifications() {
        EAAccessoryManager.shared().registerForLocalNotifications()
        let nc = NotificationCenter.default
        let didConnect = nc.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshAccessories()
                if !self.isConnected, MFiTransport.findDJIController() != nil {
                    self.log("🔌 RC-N3 enchufado detectado automáticamente. Conectando...", category: .mfi)
                    self.connectRC()
                }
            }
        }
        let didDisconnect = nc.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshAccessories()
                if self.isConnected, MFiTransport.findDJIController() == nil {
                    self.log("🔌 Cable RC-N3 desconectado.", category: .mfi)
                    self.disconnectRC()
                }
            }
        }
        accessoryObservers = [didConnect, didDisconnect]
    }

    // MARK: - Accessories & MFi Connection

    func refreshAccessories() {
        accessories = MFiTransport.connectedAccessories()
        if accessories.isEmpty {
            log("Escaneo MFi: 0 accesorios conectados.", category: .mfi)
        } else {
            for acc in accessories {
                log("Accesorio MFi detectado: \(acc.manufacturer) / \(acc.name) (model=\(acc.modelNumber), sn=\(acc.serialNumber), fw=\(acc.firmwareRevision), protos=[\(acc.protocolStrings.joined(separator: ", "))])", category: .mfi)
            }
        }
    }

    func connectRC() {
        refreshAccessories()
        guard let accessory = MFiTransport.findDJIController() else {
            log(MFiTransportError.noControllerConnected.localizedDescription, category: .mfi)
            return
        }
        let ranked = MFiTransport.rankedProtocols(for: accessory)
        log("Intentando abrir sesión MFi en \(accessory.name). Candidatos: [\(ranked.joined(separator: ", "))]", category: .mfi)
        do {
            let mfi = try MFiTransport(
                accessory: accessory,
                preferredProtocol: preferredProtocol.isEmpty ? nil : preferredProtocol
            )
            mfi.framing = framing
            seenCmdCountsBox.value = [:]
            seenCommands = [:]

            mfi.setLogHandler { [weak self] cat, msg in
                Task { @MainActor [weak self] in
                    self?.log(msg, category: cat)
                }
            }
            attachTransport(mfi)
            log("Conectado a \(mfi.name) con framing \(framing.label). Esperando telemetría OSD (0x03/0x43)...", category: .mfi)
        } catch {
            log("Error al conectar RC-N3: \(error.localizedDescription)", category: .mfi)
        }
    }

    /// Attaches any `DroneTransport` (real `MFiTransport` or SIL `SimulatedDroneTransport` in tests)
    /// and binds RX frame decoding + immediate disconnect callback directly into `FlightCoreEngine`.
    func attachTransport(_ transport: any DroneTransport) {
        (transportBox.value as? MFiTransport)?.setVideoListener(nil)
        videoDecoder.reset()
        videoStats = videoDecoder.stats
        if let mfi = transport as? MFiTransport {
            mfi.setVideoListener { [weak videoDecoder, weak mfi] bytes in
                guard mfi?.isOpen == true else { return }
                videoDecoder?.feed(bytes)
            }
        }
        transport.setDisconnectListener { [weak self] reason in
            self?.flightCore.ingestLinkDisconnected(reason: reason)
        }
        transport.setFrameListener { [weak self] response in
            guard let self else { return }
            let key = String(format: "0x%02X/0x%02X", response.cmdSet, response.cmdId)
            let count = self.seenCmdCountsBox.withLock { map -> Int in
                let next = (map[key] ?? 0) + 1
                map[key] = next
                return next
            }

            // Log first sighting of every unique (cmdSet/cmdId) + flight ACKs
            if count == 1 {
                let msg = String(format: "Nueva trama RX %@ (0x%02X→0x%02X type=0x%02X seq=%u len=%d) hex=[%@]",
                                 key, response.sender, response.receiver, response.cmdType,
                                 response.sequence, response.payload.count, formatHex(response.payload, limit: 24))
                Task { @MainActor [weak self] in self?.log(msg, category: .rx) }
            }
            if response.cmdSet == 0x03 && response.cmdId == 0x2A {
                let status = response.payload.first
                let msg = String(format: "Respuesta vuelo %@ (0x%02X→0x%02X seq=%u) hex=[%@]",
                                 key, response.sender, response.receiver, response.sequence, formatHex(response.payload, limit: 24))
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if count > 1 { self.log(msg, category: .flight) }
                    if status == 0x00, self.discreteRetryTimer != nil {
                        self.discreteRetryTimer?.invalidate()
                        self.discreteRetryTimer = nil
                        self.log("✅ Comando aceptado por el Flight Controller (ACK 0x00).", category: .flight)
                    }
                }
            }

            // Battery telemetry (0x0D/0x02)
            if response.cmdSet == 0x0D && response.cmdId == 0x02 {
                if let bat = BatteryStatus.decode(response.payload) {
                    self.flightCore.ingestBattery(bat)
                }
            }

            // Physical RC-N3 stick deflection (0x06/0x05) -> instant manual override detection
            if response.cmdSet == 0x06 && response.cmdId == 0x05 {
                if let rc = RCPhysicalSticks.decode(response.payload) {
                    self.flightCore.ingestPhysicalStickDeflection(rc.isDeflected())
                }
            }

            // OSD General (0x03/0x43) -> direct ingestion into FlightCoreEngine
            if response.cmdSet == OsdDecoder.flycSet && response.cmdId == OsdDecoder.osdGeneralId {
                if let decoded = OsdDecoder.decodeGeneral(response.payload) {
                    self.flightCore.ingestTelemetry(decoded)
                    if count == 1 {
                        let firstMsg = String(format: "Primer OSD (0x03/0x43) decodificado: GPS=%.6f,%.6f (valid=%@) Alt=%.1fm Vel=%.1fm/s Yaw=%.1f° Mode=%@(0x%02X) raw=[%@]",
                                              decoded.latitude, decoded.longitude, decoded.hasValidGPS ? "SI" : "NO",
                                              decoded.relativeAltitude, decoded.horizontalSpeedMs, decoded.heading360,
                                              decoded.flightModeName, decoded.flightStateCode, formatHex(response.payload, limit: 32))
                        Task { @MainActor [weak self] in self?.log(firstMsg, category: .osd) }
                    }
                } else if count <= 3 {
                    let badMsg = "OSD (0x03/0x43) no decodificado (len=\(response.payload.count)): [\(formatHex(response.payload, limit: 32))]"
                    Task { @MainActor [weak self] in self?.log(badMsg, category: .osd) }
                }
            }
        }
        transport.start()
        transportBox.value = transport
        flightCore.setTransport(transport, framing: framing, senderByte: senderByte)
        isConnected = true
        transportName = transport.name
        homeCoordinate = nil
        trailCoordinates = []
        updateIdleTimer()
        flightCore.startLoop()
    }

    func disconnectRC() {
        cancelBatteryLaunch()
        if missionState.isActive {
            emergencyStop(reason: "Desconexión del control")
        }
        (transportBox.value as? MFiTransport)?.setVideoListener(nil)
        transportBox.value?.close()
        transportBox.value = nil
        flightCore.setTransport(nil, framing: framing, senderByte: senderByte)
        flightCore.stopLoop()
        videoDecoder.reset()
        videoStats = videoDecoder.stats
        isConnected = false
        telemetry.batteryPercent = nil
        telemetry.batteryVoltageV = nil
        isLowBattery = false
        transportName = "Desconectado"
        isOsdFresh = false
        lastOsdAgeSeconds = nil
        updateIdleTimer()
        log("Sesión MFi cerrada.", category: .mfi)
    }

    /// Sends non-intrusive version pings (0x00/0x01) to RC (0x06) and FC (0x03)
    /// across both senders (0x02, 0x82) and framings (RCLink, Raw) without spinning motors.
    func runLinkDiagnostics() {
        guard let transport = transportBox.value, transport.isOpen else {
            log("Diagnóstico cancelado: conecta el RC-N3 primero.", category: .mfi)
            return
        }
        let route = transport.currentRoute
        log("🔍 Iniciando Diagnóstico de Enlace (Ping 0x00/0x01 a RC 0x06 y FC 0x03, route=\(formatHex(route)))...", category: .mfi)
        let senders: [UInt8] = [0x02, 0x82]
        let targets: [(UInt8, String)] = [(0x06, "RC"), (0x03, "FC")]
        var delay = 0.0
        for frm in LinkFraming.allCases {
            for snd in senders {
                for (dst, label) in targets {
                    let scheduledDelay = delay
                    DispatchQueue.main.asyncAfter(deadline: .now() + scheduledDelay) { [weak self] in
                        guard let self, let t = self.transportBox.value, t.isOpen else { return }
                        let frame = DUMLFrame(sender: snd, receiver: dst, cmdType: 0x40, cmdSet: 0x00, cmdId: 0x01)
                        let wire = RCLinkEnvelope.encode(DUMLCodec.encode(frame), framing: frm, route: t.currentRoute)
                        let ok = t.write(wire)
                        self.log(String(format: "Ping %@ (0x%02X→0x%02X, %@, ok=%@): [%@]",
                                        label, snd, dst, frm.label, ok ? "SI" : "NO", formatHex(wire, limit: 24)), category: .tx)
                    }
                    delay += 0.12
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { [weak self] in
            guard let self else { return }
            self.seenCommands = self.seenCmdCountsBox.value
            let summary = self.seenCommands.isEmpty
                ? "sin respuestas aún"
                : self.seenCommands.keys.sorted().map { "\($0)=\(self.seenCommands[$0] ?? 0)" }.joined(separator: ", ")
            self.log("🔍 Diagnóstico finalizado. Tramas RX vistas: \(summary)", category: .mfi)
        }
    }

    // MARK: - Mission Loading

    @discardableResult
    func loadMission(from url: URL) -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let originLat = telemetry.hasValidGPS ? telemetry.latitude : -33.4489
        let originLon = telemetry.hasValidGPS ? telemetry.longitude : -70.6693
        let originAlt = max(5.0, telemetry.relativeAltitude)

        do {
            log("Importando archivo '\(url.lastPathComponent)'...", category: .mission)
            let plan = try MissionParser.parseFile(
                at: url,
                originLat: originLat,
                originLon: originLon,
                originAlt: originAlt,
                originHeading: telemetry.heading360
            )
            applyLoadedMission(plan)
            return true
        } catch {
            let message = "Error cargando archivo '\(url.lastPathComponent)': \(error.localizedDescription)"
            lastMissionError = message
            log(message, category: .mission)
            return false
        }
    }

    func loadRelativeScript(_ script: String, name: String = "Ruta Relativa") {
        let originLat = telemetry.hasValidGPS ? telemetry.latitude : -33.4489
        let originLon = telemetry.hasValidGPS ? telemetry.longitude : -70.6693
        let originAlt = max(5.0, telemetry.relativeAltitude)

        do {
            let plan = try MissionParser.parseRelativeScript(
                script,
                name: name,
                originLat: originLat,
                originLon: originLon,
                originAlt: originAlt,
                originHeading: telemetry.heading360
            )
            applyLoadedMission(plan)
        } catch {
            log("Error en script: \(error.localizedDescription)")
        }
    }

    private func applyLoadedMission(_ plan: MissionPlan) {
        if missionState.isActive {
            emergencyStop(reason: "Nueva misión cargada")
        }
        if activeTrackEnabled { activeTrackEnabled = false }
        missionRevision += 1
        routeBatteryWarning = nil
        loadedMission = plan
        approachWaypoint = nil
        lastGuidance = nil
        lastStickOutput = .neutral
        activeWaypointIndex = 0
        safeClimbFirstEnabled = true
        var limits = safety
        limits.altitudeMode = .fromRoute
        limits.speedMode = .fromRoute
        limits.yawMode = .fromRoute
        limits.lockedYawDegrees = nil
        safety = limits
        isRunningRelativeNoGPS = false
        missionState = .idle
        flightCore.resetForLoadedMission(plan, revision: missionRevision)
        lastMissionError = nil
        trailCoordinates = telemetry.hasValidGPS ? [telemetry.coordinate] : []
        log(String(format: "Misión '%@' cargada (%@): %d waypoints, %.1f m totales.",
                   plan.name, plan.sourceFormat, plan.waypoints.count, plan.totalDistanceMeters))
        if plan.hasAbsoluteAltitudeWarning, let warning = plan.altitudeWarningMessage {
            lastMissionError = warning
            showToast("⚠️ Altitud AMSL detectada — revisa Misiones")
            log(warning, category: .safety)
        }
    }

    /// Rewrites all waypoints in the active mission to a safe relative altitude and clears AMSL warnings.
    func applySafeRelativeAltitude(_ meters: Double) {
        guard !missionState.isActive, var current = loadedMission else { return }
        let safeAlt = max(2.0, min(meters, safety.maxAltitudeMeters))
        for i in current.waypoints.indices {
            current.waypoints[i].altitudeMeters = safeAlt
        }
        current.altitudeMode = .relative
        current.hasAbsoluteAltitudeWarning = false
        current.altitudeWarningMessage = nil
        loadedMission = current
        lastMissionError = nil
        showToast("Altura segura aplicada: \(Int(safeAlt)) m")
        log("Altura relativa segura aplicada (\(String(format: "%.1f m", safeAlt))) a \(current.waypoints.count) waypoints.", category: .mission)
    }

    /// Applies pre-flight overrides (fixed altitude/speed, photo capture, stick scale, finish action)
    /// to the active mission before launching.
    func applyLaunchOptions(_ options: MissionLaunchOptions) {
        guard !missionState.isActive, var current = loadedMission else { return }
        discardLaunchOverrides()
        if options.overrideAltitude {
            let safeAlt = max(2.0, min(options.fixedAltitudeMeters, safety.maxAltitudeMeters))
            for i in current.waypoints.indices {
                current.waypoints[i].altitudeMeters = safeAlt
            }
            current.altitudeMode = .relative
            current.hasAbsoluteAltitudeWarning = false
            current.altitudeWarningMessage = nil
        }
        if options.overrideSpeed {
            let safeSpeed = max(0.5, min(6.0, options.fixedSpeedMs))
            for i in current.waypoints.indices {
                current.waypoints[i].speedMs = safeSpeed
            }
        }
        if options.capturePhotoAtEveryWaypoint {
            for i in current.waypoints.indices {
                current.waypoints[i].capturePhoto = true
                if current.waypoints[i].hoverSeconds < 0.6 {
                    current.waypoints[i].hoverSeconds = 0.6
                }
            }
        }
        launchOverrides = (plan: current, stick: safety.maxStickScale, finish: safety.finishAction, climb: safeClimbFirstEnabled)
        var limits = safety
        limits.maxStickScale = max(0.15, min(0.80, options.maxStickScale))
        limits.finishAction = options.finishAction
        safety = limits
        activeWaypointIndex = resolveEntryIndex(for: options, in: current)
        safeClimbFirstEnabled = options.safeClimbFirst
        lastMissionError = nil
        log(String(format: "Parámetros pre-vuelo aplicados: alt=%@, vel=%@, stick=%d%%, entrada=WP %d, climbFirst=%@, fin=%@",
                   options.overrideAltitude ? "\(Int(options.fixedAltitudeMeters))m fija" : "ruta/KMZ",
                   options.overrideSpeed ? String(format: "%.1fm/s fija", options.fixedSpeedMs) : "ruta/KMZ",
                   Int(safety.maxStickScale * 100),
                   activeWaypointIndex + 1,
                   safeClimbFirstEnabled ? "SI" : "NO",
                   safety.finishAction.rawValue), category: .mission)
    }

    private func discardLaunchOverrides() {
        pendingBatteryLaunch = nil
        guard let overrides = launchOverrides else { return }
        launchOverrides = nil
        var limits = safety
        limits.maxStickScale = overrides.stick
        limits.finishAction = overrides.finish
        safety = limits
        safeClimbFirstEnabled = overrides.climb
    }

    func startMission(with options: MissionLaunchOptions) {
        guard !missionState.isActive else { return }
        applyLaunchOptions(options)
        launchPreparedMission()
    }

    /// Minimum GPS satellite count required for GPS-guided waypoint missions when satellite count is reported in OSD.
    static let minimumGPSSatellites: Int = 8

    /// True when OSD reports valid GPS coordinates and at least `minimumGPSSatellites` (if reported).
    var hasAdequateGPS: Bool {
        guard telemetry.hasValidGPS else { return false }
        if let sats = telemetry.gpsSatellites, sats < Self.minimumGPSSatellites {
            return false
        }
        return true
    }

    /// Distance in meters from the drone's current GPS position to the given waypoint index.
    func distanceToWaypoint(at index: Int) -> Double? {
        guard telemetry.hasValidGPS,
              let mission = loadedMission,
              mission.waypoints.indices.contains(index) else { return nil }
        let wp = mission.waypoints[index]
        return GeoMath.distanceMeters(
            fromLat: telemetry.latitude, fromLon: telemetry.longitude,
            toLat: wp.latitude, toLon: wp.longitude
        )
    }

    /// Resolves the zero-based entry waypoint index for the given launch options.
    func resolveEntryIndex(for options: MissionLaunchOptions, in mission: MissionPlan) -> Int {
        guard !mission.waypoints.isEmpty else { return 0 }
        switch options.entryMode {
        case .firstWaypoint:
            return 0
        case .nearestWaypoint:
            if telemetry.hasValidGPS {
                return mission.nearestWaypointIndex(toLat: telemetry.latitude, lon: telemetry.longitude)
            }
            return 0
        case .customWaypoint:
            return max(0, min(options.customStartIndex, mission.waypoints.count - 1))
        }
    }

    /// Translates the active mission so its first waypoint aligns with the drone's current GPS position.
    func relocateMissionToDrone() {
        guard !missionState.isActive else { return }
        guard telemetry.hasValidGPS, let current = loadedMission else {
            showToast("Sin GPS válido para trasladar la ruta")
            return
        }
        loadedMission = current.relocated(toLat: telemetry.latitude, lon: telemetry.longitude)
        activeWaypointIndex = 0
        lastMissionError = nil
        showToast("📍 Ruta trasladada a tu posición actual")
        log(String(format: "📍 Ruta '%@' trasladada a la posición actual del dron (%.6f, %.6f).",
                   current.name, telemetry.latitude, telemetry.longitude), category: .mission)
    }

    // MARK: - Mission Execution & Safety

    /// Allowed active flight states for starting/running a mission (matches FlightCore/SafetySupervisor).
    static let validMissionFlightStates: Set<UInt8> = PreFlightValidator.validMissionFlightStates
    static let minimumAirborneAltitudeMeters: Double = 0.5

    func startMission() {
        guard !missionState.isActive else { return }
        discardLaunchOverrides()
        activeWaypointIndex = 0
        launchPreparedMission()
    }

    func cancelBatteryLaunch() {
        guard pendingBatteryLaunch != nil else { return }
        discardLaunchOverrides()
        activeWaypointIndex = 0
    }

    func confirmBatteryLaunch(id: UUID) {
        guard let pending = pendingBatteryLaunch, pending.id == id else { return }
        pendingBatteryLaunch = nil
        // Idle snapshots may have reset the index while the alert was visible.
        activeWaypointIndex = pending.entryIndex
        launchPreparedMission(confirmation: pending)
    }

    private func launchPreparedMission(confirmation: BatteryLaunchConfirmation? = nil) {
        lastMissionError = nil
        approachWaypoint = nil

        guard var activeMission = mission, !activeMission.waypoints.isEmpty else {
            rejectMissionStart("No hay misión cargada.", category: .mission)
            return
        }
        if activeWaypointIndex >= activeMission.waypoints.count {
            activeWaypointIndex = 0
        }

        let check = PreFlightValidator.validate(
            mission: activeMission,
            startIndex: activeWaypointIndex,
            isConnected: isConnected,
            telemetry: telemetry,
            safety: safety,
            physicalStickDeflected: flightCore.isPhysicalStickDeflected,
            homeCoordinate: homeCoordinate
        )
        guard check.ok else {
            rejectMissionStart(check.failureReason ?? "Validación pre-vuelo fallida.", category: check.failureCategory)
            return
        }

        // Acknowledgement applies only to the estimate. Always revalidate the live flight state.
        if let confirmation, check.useRelativeNoGPS != confirmation.useRelativeNoGPS {
            rejectMissionStart("Cambió el modo GPS. Revisa la ruta antes de iniciar.", category: .safety)
            return
        }
        if let warning = check.batteryWarning {
            if confirmation == nil {
                let entry = check.useRelativeNoGPS ? "modo relativo" : "WP \(activeWaypointIndex + 1)"
                pendingBatteryLaunch = BatteryLaunchConfirmation(
                    message: "\(activeMission.name) · \(entry)\n\n\(warning)\n\n¿Quieres continuar de todos modos?",
                    entryIndex: activeWaypointIndex, useRelativeNoGPS: check.useRelativeNoGPS
                )
                log(warning, category: .safety)
                return
            }
            log("El piloto confirmó el inicio con aviso de batería. \(warning)", category: .safety)
        }

        let useRelativeNoGPS = check.useRelativeNoGPS
        if useRelativeNoGPS {
            isRunningRelativeNoGPS = true
            activeWaypointIndex = 0
        } else {
            isRunningRelativeNoGPS = false

            if activeMission.sourceFormat != "RTH" {
                activeMission.resolveCameraTargets()
            }
            // Safe Approach (Climb-First): climb vertically at current GPS before horizontal transit
            let entryWP = activeMission.waypoints[activeWaypointIndex]
            let distToEntry = GeoMath.distanceMeters(
                fromLat: telemetry.latitude, fromLon: telemetry.longitude,
                toLat: entryWP.latitude, toLon: entryWP.longitude
            )
            let rawEntryAlt = (safety.altitudeMode == .fixed) ? safety.fixedAltitudeMeters : entryWP.altitudeMeters
            let entryTargetAlt = max(1.5, min(rawEntryAlt, safety.maxAltitudeMeters))
            if safeClimbFirstEnabled && distToEntry > 5.0 && telemetry.relativeAltitude < entryTargetAlt - 0.8 {
                approachWaypoint = MissionWaypoint(
                    index: activeWaypointIndex,
                    latitude: telemetry.latitude,
                    longitude: telemetry.longitude,
                    altitudeMeters: entryTargetAlt,
                    speedMs: min(2.0, entryWP.speedMs),
                    label: "Ascenso seguro"
                )
                log(String(format: "🛡️ Ascenso seguro (Climb-First) insertado: subir a %.1f m antes de volar %.0f m hacia %@.",
                           entryTargetAlt, distToEntry, entryWP.label), category: .safety)
            }

            if homeCoordinate == nil { homeCoordinate = telemetry.coordinate }
        }

        missionRevision += 1
        if safety.yawMode == .lockCurrent {
            safety.lockedYawDegrees = telemetry.heading360
        } else {
            safety.lockedYawDegrees = nil
        }
        lastRouteCheckAt = 0
        routeBatteryWarning = nil
        missionState = .running
        updateIdleTimer()
        if isRunningRelativeNoGPS {
            let stepCount = activeMission.relativeSteps.count
            log("🧭 Iniciando misión por bloques SIN GPS '\(activeMission.name)' (\(stepCount) pasos, IMU/brújula, maxStick=\(Int(safety.maxStickScale * 100))%)...", category: .mission)
        } else {
            let altDesc = safety.altitudeMode == .fixed
                ? String(format: "Fija %.0fm", safety.fixedAltitudeMeters)
                : "Ruta (máx \(Int(safety.maxAltitudeMeters))m)"
            let spdDesc = safety.speedMode == .fixed
                ? String(format: "Fija %.1fm/s", safety.fixedSpeedMs)
                : "Ruta"
            log("Iniciando misión '\(activeMission.name)' (\(activeMission.waypoints.count) WPs, inicio=WP \(activeWaypointIndex + 1), alt=\(altDesc), vel=\(spdDesc), yaw=\(safety.yawMode.rawValue), maxStick=\(Int(safety.maxStickScale * 100))%, fin=\(safety.finishAction.rawValue))...", category: .mission)
        }
        flightCore.startMission(
            plan: activeMission,
            revision: missionRevision,
            approach: approachWaypoint,
            startIndex: activeWaypointIndex,
            useRelativeNoGPS: useRelativeNoGPS,
            safety: safety,
            homeCoordinate: homeCoordinate,
            initialTelemetry: telemetry
        )
    }

    private func rejectMissionStart(_ reason: String, category: LogCategory) {
        discardLaunchOverrides()
        activeWaypointIndex = 0
        lastMissionError = reason
        showToast(reason)
        log(reason, category: category)
    }

    /// Helper for unit tests to inject pre-flight connection and telemetry state.
    func configureTestState(connected: Bool, telemetry: DroneTelemetry, mission: MissionPlan?) {
        self.isConnected = connected
        self.telemetry = telemetry
        missionRevision += 1
        self.loadedMission = mission
        self.activeWaypointIndex = 0
        self.missionState = .idle
        self.lastMissionError = nil
        self.flightCore.clearPhysicalStickDeflection()
        self.flightCore.resetForLoadedMission(mission, revision: missionRevision)
        self.flightCore.ingestTelemetry(telemetry)
    }

    func pauseMission() {
        guard missionState.isActive else { return }
        missionState = .paused
        approachWaypoint = nil
        isRunningRelativeNoGPS = false
        lastStickOutput = .neutral
        updateIdleTimer()
        flightCore.pauseMission()
        discardLaunchOverrides()
    }

    /// Immediate safety stop: cancels mission, sends spaced neutral stick burst, yields full control to RC-N3.
    func emergencyStop(reason: String = "Botón STOP pulsado") {
        discreteRetryTimer?.invalidate()
        discreteRetryTimer = nil
        missionState = .emergencyStopped(reason)
        approachWaypoint = nil
        isRunningRelativeNoGPS = false
        lastStickOutput = .neutral
        updateIdleTimer()
        flightCore.emergencyStop(reason: reason, keepLoopRunning: isConnected)
        discardLaunchOverrides()
    }

    // MARK: - Hardware Probes & Discrete Commands

    func sendDiscreteAction(_ action: DiscreteFlightAction) {
        discreteRetryTimer?.invalidate()
        discreteRetryTimer = nil

        guard transportBox.value?.isOpen == true else {
            log("No hay conexión MFi activa.", category: .mfi)
            return
        }

        // Send immediately + retry at ~3 Hz for up to ~4.5s (12 attempts),
        // stopping early as soon as OSD confirms takeoff/landing.
        discreteRetryRemaining = 12
        log("🚀 Solicitando \(action.label) (directo 0x03/0x2a + túnel 0x51/0x01, máx. 12 reintentos a 3 Hz)...", category: .flight)
        sendDiscreteActionOnce(action, logWire: true)
        discreteRetryTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if action == .takeoff && (self.telemetry.relativeAltitude >= 0.4 || self.telemetry.flightStateCode == 0x0A || self.telemetry.flightStateCode == 0x0B) {
                    self.log("✅ Despegue confirmado por OSD (Alt=\(String(format: "%.1fm", self.telemetry.relativeAltitude)), Mode=\(self.telemetry.flightModeName)).", category: .flight)
                    self.discreteRetryTimer?.invalidate()
                    self.discreteRetryTimer = nil
                    return
                }
                if (action == .land || action == .forceLand) && self.telemetry.flightStateCode == 0x0C {
                    self.log("✅ Aterrizaje confirmado por OSD (\(self.telemetry.flightModeName)).", category: .flight)
                    self.discreteRetryTimer?.invalidate()
                    self.discreteRetryTimer = nil
                    return
                }
                self.discreteRetryRemaining -= 1
                if self.discreteRetryRemaining <= 0 {
                    self.log("Reintentos de \(action.label) finalizados.", category: .flight)
                    self.discreteRetryTimer?.invalidate()
                    self.discreteRetryTimer = nil
                    return
                }
                self.sendDiscreteActionOnce(action, logWire: false)
            }
        }
    }

    private func sendDiscreteActionOnce(_ action: DiscreteFlightAction, logWire: Bool) {
        guard let transport = transportBox.value, transport.isOpen else { return }
        let route = transport.currentRoute
        let directFrame = FlightControlPackets.discreteCommandFrame(action, sender: senderByte)
        let directWire = RCLinkEnvelope.encode(DUMLCodec.encode(directFrame), framing: framing, route: route)
        let okDirect = transport.write(directWire)

        if useTunnelForDiscreteCommands {
            let innerSeq = SequenceGenerator.shared.next()
            let outerSeq = SequenceGenerator.shared.next()
            let tunneledFrame = FlightControlPackets.wrapTunnel(directFrame, innerSeq: innerSeq, outerSeq: outerSeq)
            let tunneledWire = RCLinkEnvelope.encode(DUMLCodec.encode(tunneledFrame), framing: framing, route: route)
            let okTunnel = transport.write(tunneledWire)
            if logWire {
                log("TX \(action.label) directo (ok=\(okDirect), \(directWire.count)B): [\(formatHex(directWire, limit: 36))]", category: .tx)
                log("TX \(action.label) túnel (ok=\(okTunnel), \(tunneledWire.count)B): [\(formatHex(tunneledWire, limit: 36))]", category: .tx)
            }
        } else if logWire {
            log("TX \(action.label) directo (ok=\(okDirect), \(directWire.count)B): [\(formatHex(directWire, limit: 36))]", category: .tx)
        }
    }

    /// Sends a brief, gentle yaw pulse (or neutral burst) to verify if the Neo 2 responds to 0x01/0x0a via RC-N3.
    func sendSafeStickTestPulse(yaw: Double = 0.15) {
        guard !missionState.isActive else {
            log("Detén la misión antes de hacer una prueba de stick.", category: .safety)
            return
        }
        let stick = StickInput(roll: 0, pitch: 0, throttle: 0, yaw: yaw)
        log(String(format: "Prueba de stick (yaw=%.2f) durante 0.35s (7 tramas a 20Hz)...", yaw), category: .flight)
        for i in 0..<7 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.05) { [weak self] in
                self?.flightCore.sendManualTestStick(stick, logWire: i == 0)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.40) { [weak self] in
            self?.flightCore.sendSpacedNeutralBurst()
            self?.log("Prueba de stick finalizada (burst espaciado de 5 tramas neutras enviado).", category: .flight)
        }
    }

    // MARK: - 20 Hz Control Loop (Delegated to FlightCoreEngine)

    private func startControlLoop() {
        flightCore.startLoop()
    }

    /// Exports the latest 20 Hz Blackbox CSV file for sharing/analysis.
    func exportBlackboxFile() -> URL? {
        guard let url = flightCore.blackbox.latestExportURL() else {
            showToast("Aún no hay registro Blackbox 20 Hz")
            log("No se encontró ningún archivo Blackbox CSV para exportar.", category: .info)
            return nil
        }
        log("📦 Blackbox 20 Hz exportado: \(url.lastPathComponent)", category: .info)
        return url
    }

    func setGimbalPitch(_ degrees: Double) {
        let clamped = max(-90.0, min(20.0, degrees))
        gimbalPitchDegrees = clamped
        flightCore.sendGimbalPitch(clamped)
    }

    /// Resumes an interrupted multi-battery mission from the saved waypoint checkpoint with Climb-First enabled.
    func resumeFromCheckpoint() {
        guard let cp = resumeCheckpoint else { return }
        applyLoadedMission(cp.mission)
        activeWaypointIndex = min(cp.nextWaypointIndex, max(0, cp.mission.waypoints.count - 1))
        safeClimbFirstEnabled = true
        log("🔋 Reanudando misión '\(cp.mission.name)' desde WP \(activeWaypointIndex + 1)/\(cp.mission.waypoints.count) (Climb-First)...", category: .mission)
        launchPreparedMission()
    }

    func clearResumeCheckpoint() {
        resumeCheckpoint = nil
    }

    /// Flies back to the recorded Home GPS coordinate at a safe altitude.
    func returnToHome() {
        guard let home = homeCoordinate else {
            log("No hay punto Home GPS fijado para RTH.", category: .safety)
            return
        }
        let safeAlt = max(telemetry.relativeAltitude, 10.0)
        let rthWaypoint = MissionWaypoint(
            index: 0,
            latitude: home.latitude,
            longitude: home.longitude,
            altitudeMeters: min(safeAlt, safety.maxAltitudeMeters),
            speedMs: min(2.5, safety.maxHorizontalSpeedMs),
            label: "Home (RTH)"
        )
        let rthPlan = MissionPlan(name: "Regreso a Home", sourceFormat: "RTH", waypoints: [rthWaypoint])
        // A battery prompt for the return leg must not leave the old route flying behind it.
        if missionState.isActive { pauseMission() }
        loadedMission = rthPlan
        activeWaypointIndex = 0
        safety.finishAction = .hover
        log("🏠 Iniciando Regreso a Home (Alt \(String(format: "%.1fm", rthWaypoint.altitudeMeters)))...", category: .flight)
        launchPreparedMission()
    }

    // MARK: - Interactive Tap-to-Plan Map Waypoints

    func addDraftWaypoint(at coordinate: CLLocationCoordinate2D) {
        let wp = MissionWaypoint(
            index: draftWaypoints.count,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            altitudeMeters: draftAltitudeMeters,
            speedMs: min(2.5, safety.maxHorizontalSpeedMs),
            label: "WP \(draftWaypoints.count + 1)"
        )
        draftWaypoints.append(wp)
        log(String(format: "📍 Punto #%d agregado al mapa (%.6f, %.6f, Alt %.0fm)", wp.index + 1, wp.latitude, wp.longitude, wp.altitudeMeters), category: .route)
    }

    func removeLastDraftWaypoint() {
        guard !draftWaypoints.isEmpty else { return }
        draftWaypoints.removeLast()
    }

    func clearDraftWaypoints() {
        draftWaypoints.removeAll()
    }

    func saveAndLoadDraftRoute(name: String) {
        guard !draftWaypoints.isEmpty else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = clean.isEmpty ? Self.defaultRouteName() : clean
        let saved = SavedRoute(
            id: UUID(),
            name: finalName,
            createdAt: Date(),
            sourceFormat: "Mapa",
            waypoints: draftWaypoints
        )
        persistRoute(saved)
        applyLoadedMission(saved.toMissionPlan())
        draftWaypoints.removeAll()
        isPlanningOnMap = false
        log("💾 Ruta '\(finalName)' creada en el mapa (\(saved.waypoints.count) WPs, \(String(format: "%.0fm", saved.totalDistanceMeters))).", category: .route)
    }

    // MARK: - Vision AI Controls & Mission Generators

    func tapToTrackOnVideo(normalizedPoint: CGPoint) {
        if !aiVisionEnabled {
            aiVisionEnabled = true
        }
        visionAI.startTracking(atNormalizedTopLeft: normalizedPoint)
        showToast("🎯 Rastreador IA fijado")
        log(String(format: "🎯 Rastreador IA fijado en (%.2f, %.2f)", normalizedPoint.x, normalizedPoint.y), category: .info)
    }

    func clearAITracking() {
        visionAI.clearTracking()
        log("Rastreador IA liberado.", category: .info)
    }

    func markAIPinAtDroneLocation() {
        guard telemetry.hasValidGPS else {
            showToast("Sin GPS para marcar pin")
            return
        }
        aiPinnedCoordinates.append(telemetry.coordinate)
        captureSnapshot()
        showToast("📍 Pin IA #\(aiPinnedCoordinates.count) + Foto")
        log(String(format: "📍 Hallazgo IA marcado en %.6f, %.6f (Alt %.1fm, %d detecciones)",
                   telemetry.latitude, telemetry.longitude, telemetry.relativeAltitude, aiDetections.count), category: .route)
    }

    func loadGeneratedMission(_ plan: MissionPlan, saveToLibrary: Bool = true) {
        applyLoadedMission(plan)
        if saveToLibrary {
            saveCurrentMissionToLibrary(customName: plan.name)
        }
    }

    // MARK: - Local Video Recording & Snapshot

    func toggleVideoRecording() {
        if isRecordingVideo {
            let srtURL = srtWriter.finish()
            videoDecoder.stopRecording { [weak self] url in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isRecordingVideo = false
                    if let url {
                        let srtNote = srtURL != nil ? " + .SRT" : ""
                        self.showToast("Video guardado\(srtNote): \(url.lastPathComponent)")
                        self.log("🎥 Video MP4 guardado en \(url.lastPathComponent)\(srtNote)", category: .info)
                    } else {
                        self.log("⚠️ No se pudo guardar el video MP4.", category: .info)
                    }
                }
            }
        } else {
            if videoDecoder.startRecording() {
                isRecordingVideo = true
                if let url = videoDecoder.currentRecordingURL {
                    srtWriter.start(forVideoURL: url)
                }
                showToast("Grabando video 1080p + SRT...")
                log("🎥 Grabación local de video MP4 + subtítulos SRT iniciada.", category: .info)
            } else {
                showToast("Esperando señal de video HEVC...")
                log("⚠️ No se puede grabar video aún: esperando cabeceras HEVC.", category: .info)
            }
        }
    }

    func captureSnapshot() {
        videoDecoder.requestSnapshot { [weak self] url in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let url {
                    self.showToast("Foto guardada")
                    self.log("📸 Captura guardada en \(url.lastPathComponent)", category: .info)
                } else {
                    self.showToast("Sin señal de video para foto")
                    self.log("⚠️ No se pudo capturar foto (sin frame HEVC disponible).", category: .info)
                }
            }
        }
    }

    private func showToast(_ text: String) {
        lastCaptureToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.lastCaptureToast == text {
                self?.lastCaptureToast = nil
            }
        }
    }

    // MARK: - Route Recording & Route Manager

    func startRecordingRoute() {
        guard !isRecordingRoute else { return }
        if !telemetry.hasValidGPS {
            log("Aviso: grabando ruta, esperando fijación GPS válida...", category: .route)
        }
        recorder.minHorizontalStepMeters = recorderMinStepMeters
        recorder.start(initialTelemetry: telemetry, gimbalPitchDegrees: gimbalPitchDegrees)
        isRecordingRoute = true
        recordedWaypoints = recorder.waypoints
        updateIdleTimer()
        startControlLoop()
        log("🔴 Grabación de ruta iniciada (cada \(String(format: "%.1fm", recorderMinStepMeters))).")
    }

    func markManualWaypoint() {
        guard isRecordingRoute else { return }
        if recorder.sample(telemetry, gimbalPitchDegrees: gimbalPitchDegrees, force: true) {
            recordedWaypoints = recorder.waypoints
            log("📍 Waypoint manual #\(recordedWaypoints.count) marcado (Alt \(String(format: "%.1fm", telemetry.relativeAltitude))).")
        } else {
            log("No se pudo marcar waypoint: sin GPS válido.")
        }
    }

    func stopAndSaveRecordedRoute(name: String) {
        guard isRecordingRoute else { return }
        let points = recorder.stop(finalTelemetry: telemetry, gimbalPitchDegrees: gimbalPitchDegrees)
        isRecordingRoute = false
        recordedWaypoints = []
        updateIdleTimer()

        guard !points.isEmpty else {
            log("Grabación detenida sin puntos válidos.")
            return
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let routeName = cleanName.isEmpty ? Self.defaultRouteName() : cleanName
        let saved = SavedRoute(
            id: UUID(),
            name: routeName,
            createdAt: Date(),
            sourceFormat: "Grabada",
            waypoints: points
        )
        persistRoute(saved)
        applyLoadedMission(saved.toMissionPlan())
        log("💾 Ruta '\(routeName)' guardada (\(points.count) waypoints, \(String(format: "%.1fm", saved.totalDistanceMeters))).")
    }

    func cancelRecordingRoute() {
        recorder.cancel()
        isRecordingRoute = false
        recordedWaypoints = []
        updateIdleTimer()
        log("Grabación de ruta cancelada.", category: .route)
    }

    private func updateIdleTimer() {
        let keepAwake = isConnected || isRecordingRoute || missionState.isActive
        UIApplication.shared.isIdleTimerDisabled = keepAwake
    }

    func saveCurrentMissionToLibrary(customName: String? = nil) {
        guard let mission = loadedMission, !mission.waypoints.isEmpty else {
            log("No hay misión cargada para guardar.")
            return
        }
        let cleanName = (customName ?? mission.name).trimmingCharacters(in: .whitespacesAndNewlines)
        let route = SavedRoute(
            id: UUID(),
            name: cleanName.isEmpty ? Self.defaultRouteName() : cleanName,
            createdAt: Date(),
            sourceFormat: mission.sourceFormat,
            waypoints: mission.waypoints,
            relativeSteps: mission.relativeSteps,
            altitudeMode: mission.altitudeMode,
            hasAbsoluteAltitudeWarning: mission.hasAbsoluteAltitudeWarning,
            altitudeWarningMessage: mission.altitudeWarningMessage
        )
        persistRoute(route)
        log("💾 Misión '\(route.name)' guardada en el Administrador de Rutas.")
    }

    func loadSavedRoute(_ route: SavedRoute) {
        applyLoadedMission(route.toMissionPlan())
    }

    func renameSavedRoute(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = savedRoutes.firstIndex(where: { $0.id == id }) else { return }
        savedRoutes[idx].name = trimmed
        do {
            try routeStore.save(savedRoutes[idx])
            log("Ruta renombrada a '\(trimmed)'.")
        } catch {
            log("Error al renombrar ruta: \(error.localizedDescription)")
        }
    }

    func deleteSavedRoute(id: UUID) {
        do {
            try routeStore.delete(id: id)
            savedRoutes.removeAll { $0.id == id }
            log("Ruta eliminada.")
        } catch {
            log("Error al eliminar ruta: \(error.localizedDescription)")
        }
    }

    func exportKML(for route: SavedRoute) -> URL? {
        do {
            let url = try routeStore.exportKML(route)
            log("📤 Exportado KML: \(url.lastPathComponent)")
            return url
        } catch {
            log("Error al exportar KML: \(error.localizedDescription)")
            return nil
        }
    }

    private func persistRoute(_ route: SavedRoute) {
        do {
            try routeStore.save(route)
            savedRoutes = routeStore.loadAll()
        } catch {
            log("Error al guardar ruta: \(error.localizedDescription)")
        }
    }

    private static func defaultRouteName() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return "Ruta \(f.string(from: Date()))"
    }

    // MARK: - Logging & Export

    func log(_ message: String, category: LogCategory = .info) {
        let entry = LogEntry(timestamp: Date(), category: category, text: message)
        logs.append(entry)
        logExporter.appendLine(entry)
        if logs.count > 2000 {
            logs.removeFirst(logs.count - 2000)
        }
    }

    func clearLogs() {
        logs.removeAll()
        log("Registro limpiado por el usuario.", category: .info)
    }

    func exportLogFile() -> URL? {
        do {
            let url = try logExporter.writeExportFile(
                entries: logs,
                transportName: transportName,
                framing: framing,
                stats: transportStats,
                telemetry: telemetry,
                seenCommands: seenCommands
            )
            log("📤 Log exportado a \(url.lastPathComponent) (\(logs.count) líneas).", category: .info)
            return url
        } catch {
            log("Error al exportar log: \(error.localizedDescription)", category: .info)
            return nil
        }
    }
}
