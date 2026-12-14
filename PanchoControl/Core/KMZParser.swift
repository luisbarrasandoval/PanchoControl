import CoreLocation
import Foundation

// MARK: - Mission Data Model

struct MissionWaypoint: Sendable, Identifiable, Equatable, Codable {
    let id: UUID
    var index: Int
    var latitude: Double
    var longitude: Double
    var altitudeMeters: Double
    var speedMs: Double
    var hoverSeconds: Double
    /// Optional explicit heading in degrees [0, 360). Nil means face along path.
    var targetYawDegrees: Double?
    /// Absolute commanded camera pitch. Missing values inherit the last pitch in the route.
    var gimbalPitchDegrees: Double?
    /// If true (e.g. Mapping Grid or Ghost Route Timelapse), automatically captures a 1080p photo on arrival.
    var capturePhoto: Bool
    /// If > 0, records local MP4 video for this many seconds while hovering at the waypoint.
    var recordVideoSeconds: Double
    /// Optional Apple Vision / Intelligence trigger target token (`PERSONA`, `ANIMAL`, `CUALQUIERA`).
    var aiTriggerTarget: String?
    /// Optional action token when `aiTriggerTarget` is detected (`FOTO`, `GRABAR`, `PIN_FOTO`, `PAUSAR`).
    var aiTriggerAction: String?
    /// Scan duration (seconds) while hovering for an AI trigger.
    var aiScanSeconds: Double
    var label: String

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    init(
        id: UUID = UUID(),
        index: Int,
        latitude: Double,
        longitude: Double,
        altitudeMeters: Double,
        speedMs: Double = 2.0,
        hoverSeconds: Double = 0,
        targetYawDegrees: Double? = nil,
        gimbalPitchDegrees: Double? = nil,
        capturePhoto: Bool = false,
        recordVideoSeconds: Double = 0,
        aiTriggerTarget: String? = nil,
        aiTriggerAction: String? = nil,
        aiScanSeconds: Double = 0,
        label: String = ""
    ) {
        self.id = id
        self.index = index
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeMeters = altitudeMeters
        self.speedMs = speedMs
        self.hoverSeconds = hoverSeconds
        self.targetYawDegrees = targetYawDegrees
        self.gimbalPitchDegrees = gimbalPitchDegrees
        self.capturePhoto = capturePhoto
        self.recordVideoSeconds = recordVideoSeconds
        self.aiTriggerTarget = aiTriggerTarget
        self.aiTriggerAction = aiTriggerAction
        self.aiScanSeconds = aiScanSeconds
        self.label = label.isEmpty ? "WP \(index + 1)" : label
    }

    enum CodingKeys: String, CodingKey {
        case id, index, latitude, longitude, altitudeMeters, speedMs, hoverSeconds, targetYawDegrees, gimbalPitchDegrees, capturePhoto, recordVideoSeconds, aiTriggerTarget, aiTriggerAction, aiScanSeconds, label
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        index = try c.decode(Int.self, forKey: .index)
        latitude = try c.decode(Double.self, forKey: .latitude)
        longitude = try c.decode(Double.self, forKey: .longitude)
        altitudeMeters = try c.decode(Double.self, forKey: .altitudeMeters)
        speedMs = try c.decodeIfPresent(Double.self, forKey: .speedMs) ?? 2.0
        hoverSeconds = try c.decodeIfPresent(Double.self, forKey: .hoverSeconds) ?? 0
        targetYawDegrees = try c.decodeIfPresent(Double.self, forKey: .targetYawDegrees)
        gimbalPitchDegrees = try c.decodeIfPresent(Double.self, forKey: .gimbalPitchDegrees)
        capturePhoto = try c.decodeIfPresent(Bool.self, forKey: .capturePhoto) ?? false
        recordVideoSeconds = try c.decodeIfPresent(Double.self, forKey: .recordVideoSeconds) ?? 0
        aiTriggerTarget = try c.decodeIfPresent(String.self, forKey: .aiTriggerTarget)
        aiTriggerAction = try c.decodeIfPresent(String.self, forKey: .aiTriggerAction)
        aiScanSeconds = try c.decodeIfPresent(Double.self, forKey: .aiScanSeconds) ?? 0
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? "WP \(index + 1)"
    }
}

enum AltitudeReferenceMode: String, Sendable, Equatable, Codable {
    case relative
    case absolute
    case unknown
}

enum RelativeStepKind: String, Sendable, Equatable, Codable {
    case climb
    case descend
    case forward
    case backward
    case right
    case left
    case rotate
    case hover
    case photo
    case recordVideo
    case ifDetectAI
}

/// A single relative command step from a block/text script, allowing execution
/// even without GPS using live altitude, live yaw, and timed horizontal legs.
struct RelativeStep: Sendable, Identifiable, Equatable, Codable {
    let id: UUID
    let kind: RelativeStepKind
    let value: Double      // meters, degrees, or seconds
    let speedMs: Double
    let label: String
    let aiTarget: String?
    let aiAction: String?

    init(
        id: UUID = UUID(),
        kind: RelativeStepKind,
        value: Double,
        speedMs: Double = 2.0,
        label: String,
        aiTarget: String? = nil,
        aiAction: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.value = value
        self.speedMs = speedMs
        self.label = label
        self.aiTarget = aiTarget
        self.aiAction = aiAction
    }
}

struct MissionPlan: Sendable, Equatable {
    var name: String
    var sourceFormat: String
    var waypoints: [MissionWaypoint]
    var altitudeMode: AltitudeReferenceMode = .relative
    var hasAbsoluteAltitudeWarning: Bool = false
    var altitudeWarningMessage: String? = nil
    /// Non-empty for block/script missions so they can also execute without GPS.
    var relativeSteps: [RelativeStep] = []

    var supportsNoGPSExecution: Bool {
        !relativeSteps.isEmpty
    }

    var totalDistanceMeters: Double {
        guard waypoints.count >= 2 else { return 0 }
        var total = 0.0
        for i in 1..<waypoints.count {
            total += GeoMath.distanceMeters(
                fromLat: waypoints[i - 1].latitude,
                fromLon: waypoints[i - 1].longitude,
                toLat: waypoints[i].latitude,
                toLon: waypoints[i].longitude
            )
        }
        return total
    }

    /// Resolve camera targets from route geometry alone, before any approach or custom entry.
    /// The first leg sets the initial bearing. Vertical legs retain the previous heading.
    mutating func resolveCameraTargets() {
        guard let first = waypoints.first else { return }
        func bearing(_ a: MissionWaypoint, _ b: MissionWaypoint) -> Double {
            GeoMath.bearingDegrees(fromLat: a.latitude, fromLon: a.longitude,
                                   toLat: b.latitude, toLon: b.longitude)
        }
        var heading = waypoints.first(where: {
            $0.latitude != first.latitude || $0.longitude != first.longitude
        }).map { bearing(first, $0) } ?? 0
        var pitch = 0.0
        for i in waypoints.indices {
            let point = waypoints[i]
            if let yaw = point.targetYawDegrees {
                heading = yaw
            } else if i > 0 {
                let previous = waypoints[i - 1]
                if previous.latitude != point.latitude || previous.longitude != point.longitude {
                    heading = bearing(previous, point)
                }
            }
            pitch = max(-90, min(20, point.gimbalPitchDegrees ?? pitch))
            waypoints[i].targetYawDegrees = heading
            waypoints[i].gimbalPitchDegrees = pitch
        }
    }

    /// Translates all waypoints so `waypoints[0]` sits at `(newOriginLat, newOriginLon)`,
    /// preserving the exact relative geometry of the mission.
    func relocated(toLat newOriginLat: Double, lon newOriginLon: Double) -> MissionPlan {
        guard let first = waypoints.first else { return self }
        var copy = self
        copy.waypoints = waypoints.enumerated().map { idx, wp in
            if idx == 0 {
                var w = wp
                w.latitude = newOriginLat
                w.longitude = newOriginLon
                return w
            }
            let dist = GeoMath.distanceMeters(
                fromLat: first.latitude, fromLon: first.longitude,
                toLat: wp.latitude, toLon: wp.longitude
            )
            let bearing = GeoMath.bearingDegrees(
                fromLat: first.latitude, fromLon: first.longitude,
                toLat: wp.latitude, toLon: wp.longitude
            )
            let rad = bearing * .pi / 180.0
            let moved = GeoMath.offsetCoordinate(
                lat: newOriginLat, lon: newOriginLon,
                northMeters: dist * cos(rad),
                eastMeters: dist * sin(rad)
            )
            var w = wp
            w.latitude = moved.lat
            w.longitude = moved.lon
            return w
        }
        return copy
    }

    /// Index of the waypoint closest horizontally to `(lat, lon)`.
    func nearestWaypointIndex(toLat lat: Double, lon: Double) -> Int {
        guard !waypoints.isEmpty else { return 0 }
        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (i, wp) in waypoints.enumerated() {
            let d = GeoMath.distanceMeters(fromLat: lat, fromLon: lon, toLat: wp.latitude, toLon: wp.longitude)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        return bestIdx
    }
}

enum MissionParseError: LocalizedError {
    case unsupportedFile
    case noWaypointsFound
    case invalidScriptLine(Int, String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFile:
            return "Formato no soportado. Usa un archivo .kmz, .kml, .wpml o .txt."
        case .noWaypointsFound:
            return "No se encontraron waypoints válidos en el archivo."
        case .invalidScriptLine(let line, let text):
            return "Línea \(line) inválida en la ruta: \"\(text)\""
        }
    }
}

// MARK: - KMZ / KML / WPML & Relative Script Parser

enum MissionParser {

    /// Loads a `.kmz`, `.kml`, `.wpml`, or `.txt` relative-command file from disk.
    static func parseFile(
        at url: URL,
        originLat: Double = -33.4489,
        originLon: Double = -70.6693,
        originAlt: Double = 10.0,
        originHeading: Double = 0.0
    ) throws -> MissionPlan {
        let data = try Data(contentsOf: url)
        let ext = url.pathExtension.lowercased()
        let baseName = url.deletingPathExtension().lastPathComponent

        switch ext {
        case "kmz":
            return try parseKMZ(data: data, name: baseName)
        case "kml", "wpml":
            return try parseKML(data: data, name: baseName, format: ext.uppercased())
        case "txt":
            guard let text = String(data: data, encoding: .utf8) else {
                throw MissionParseError.unsupportedFile
            }
            return try parseRelativeScript(
                text,
                name: baseName,
                originLat: originLat,
                originLon: originLon,
                originAlt: originAlt,
                originHeading: originHeading
            )
        default:
            // Auto-detect ZIP magic (PK\x03\x04) vs XML vs text
            if data.count >= 4, data[0] == 0x50, data[1] == 0x4B {
                return try parseKMZ(data: data, name: baseName)
            }
            if let text = String(data: data, encoding: .utf8), text.contains("<kml") {
                return try parseKML(data: data, name: baseName, format: "KML")
            }
            throw MissionParseError.unsupportedFile
        }
    }

    /// Extracts `.wpml` or `.kml` from a `.kmz` archive and parses all waypoints.
    static func parseKMZ(data: Data, name: String = "Misión KMZ") throws -> MissionPlan {
        let entries = try ZipReader.extractAll(from: data)
        // Prefer DJI WPML waylines.wpml -> template.kml -> any .wpml -> any .kml
        let sorted = entries.sorted { lhs, rhs in
            priority(for: lhs.path) < priority(for: rhs.path)
        }

        for entry in sorted where entry.path.lowercased().hasSuffix(".wpml") || entry.path.lowercased().hasSuffix(".kml") {
            if let plan = try? parseKML(data: entry.data, name: name, format: "KMZ (\(URL(fileURLWithPath: entry.path).lastPathComponent))"),
               !plan.waypoints.isEmpty {
                return plan
            }
        }
        throw MissionParseError.noWaypointsFound
    }

    /// Parses standard KML (`<Placemark>`, `<Point>`, `<LineString>`) and DJI WPML (`<wpml:executeHeight>`, `<wpml:waypointSpeed>`).
    static func parseKML(data: Data, name: String = "Misión KML", format: String = "KML") throws -> MissionPlan {
        let delegate = KMLXMLDelegate()
        let xml = XMLParser(data: data)
        xml.delegate = delegate
        guard xml.parse(), xml.parserError == nil else {
            throw xml.parserError ?? MissionParseError.noWaypointsFound
        }

        let rawWaypoints = !delegate.pointWaypoints.isEmpty
            ? delegate.orderedPoints
            : delegate.lineStringWaypoints

        let deduped = deduplicateConsecutive(rawWaypoints)
        guard !deduped.isEmpty else {
            throw MissionParseError.noWaypointsFound
        }

        let maxAlt = deduped.map(\.altitudeMeters).max() ?? 0
        let mode = delegate.resolvedAltitudeMode
        let suspiciousHighAlt = (mode != .relative) && (maxAlt > 60.0)
        let hasWarning = (mode == .absolute) || suspiciousHighAlt
        let warningMsg: String?
        if hasWarning {
            let reason = delegate.rawAltitudeModeLabel ?? "no especificado (posible AMSL)"
            warningMsg = String(
                format: "⚠️ Altitud absoluta/AMSL detectada (máx. %.0f m, modo: %@). Aplica una altura relativa segura antes de volar.",
                maxAlt, reason
            )
        } else {
            warningMsg = nil
        }

        return MissionPlan(
            name: name,
            sourceFormat: format,
            waypoints: deduped,
            altitudeMode: mode,
            hasAbsoluteAltitudeWarning: hasWarning,
            altitudeWarningMessage: warningMsg
        )
    }

    /// Removes consecutive duplicate waypoints (horizontal distance < 0.2 m and altitude diff < 0.2 m)
    /// and normalizes indices to `0..<count`.
    static func deduplicateConsecutive(_ input: [MissionWaypoint]) -> [MissionWaypoint] {
        var result = [MissionWaypoint]()
        for wp in input {
            if let last = result.last {
                let d = GeoMath.distanceMeters(
                    fromLat: last.latitude, fromLon: last.longitude,
                    toLat: wp.latitude, toLon: wp.longitude
                )
                let dh = abs(last.altitudeMeters - wp.altitudeMeters)
                if d < 0.2 && dh < 0.2,
                   last.speedMs == wp.speedMs, last.targetYawDegrees == wp.targetYawDegrees,
                   last.gimbalPitchDegrees == wp.gimbalPitchDegrees,
                   last.hoverSeconds == 0, wp.hoverSeconds == 0,
                   !last.capturePhoto, !wp.capturePhoto,
                   last.recordVideoSeconds == 0, wp.recordVideoSeconds == 0,
                   last.aiTriggerTarget == nil, wp.aiTriggerTarget == nil {
                    continue
                }
            }
            var copy = wp
            copy.index = result.count
            result.append(copy)
        }
        return result
    }

    /// Converts a human-readable relative flight script into GPS waypoints anchored at the drone's position.
    ///
    /// Supported commands (Spanish or English, case-insensitive):
    /// - `SUBIR <metros>` / `UP <m>`
    /// - `BAJAR <metros>` / `DOWN <m>`
    /// - `ADELANTE <metros>` / `FORWARD <m>`
    /// - `ATRAS <metros>` / `BACK <m>`
    /// - `DERECHA <metros>` / `RIGHT <m>`
    /// - `IZQUIERDA <metros>` / `LEFT <m>`
    /// - `GIRAR <grados>` / `TURN <deg>` (positivo = derecha / horario, negativo = izquierda)
    /// - `ESPERAR <segundos>` / `HOVER <sec>`
    /// - `VELOCIDAD <m/s>` / `SPEED <m/s>`
    static func parseRelativeScript(
        _ script: String,
        name: String = "Ruta Relativa",
        originLat: Double,
        originLon: Double,
        originAlt: Double = 5.0,
        originHeading: Double = 0.0
    ) throws -> MissionPlan {
        var curLat = originLat
        var curLon = originLon
        var curAlt = max(1.5, originAlt)
        var curHeading = originHeading
        var curSpeed = 2.0

        var waypoints = [MissionWaypoint]()
        var steps = [RelativeStep]()

        let lines = script.components(separatedBy: .newlines)
        for (idx, rawLine) in lines.enumerated() {
            let cleaned = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty || cleaned.hasPrefix("#") || cleaned.hasPrefix("//") {
                continue
            }
            let parts = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let firstPart = parts.first else { continue }
            let cmd = firstPart.uppercased()

            if cmd == "FOTO" || cmd == "PHOTO" || cmd == "SNAP" {
                let hover = (parts.count >= 2 ? Double(parts[1].replacingOccurrences(of: ",", with: ".")) : nil) ?? 0.5
                steps.append(RelativeStep(kind: .photo, value: max(0, hover), speedMs: curSpeed, label: "Foto"))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    hoverSeconds: max(0, hover),
                    targetYawDegrees: curHeading,
                    capturePhoto: true,
                    label: "Foto"
                ))
                continue
            }

            if cmd == "SI_IA" || cmd == "IF_AI" || cmd == "DETECTAR" {
                let targetToken = parts.count >= 2 ? String(parts[1]).uppercased() : "PERSONA"
                let actionToken = parts.count >= 3 ? String(parts[2]).uppercased() : "FOTO"
                let scanSecs = max(2.0, min(30.0, (parts.count >= 4 ? Double(parts[3].replacingOccurrences(of: ",", with: ".")) : nil) ?? 5.0))
                let label = "Si IA: \(targetToken) → \(actionToken) (\(Int(scanSecs))s)"
                steps.append(RelativeStep(kind: .ifDetectAI, value: scanSecs, speedMs: curSpeed, label: label, aiTarget: targetToken, aiAction: actionToken))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    hoverSeconds: scanSecs,
                    targetYawDegrees: curHeading,
                    aiTriggerTarget: targetToken,
                    aiTriggerAction: actionToken,
                    aiScanSeconds: scanSecs,
                    label: label
                ))
                continue
            }

            guard parts.count >= 2 else {
                throw MissionParseError.invalidScriptLine(idx + 1, cleaned)
            }
            let rawToken = String(parts[1]).uppercased().replacingOccurrences(of: ",", with: ".")
            let isCm = rawToken.hasSuffix("CM")
            let numericToken = rawToken
                .replacingOccurrences(of: "CM", with: "")
                .replacingOccurrences(of: "M", with: "")
                .replacingOccurrences(of: "S", with: "")
            guard let rawNumber = Double(numericToken) else {
                throw MissionParseError.invalidScriptLine(idx + 1, cleaned)
            }
            let value = isCm ? (rawNumber / 100.0) : rawNumber

            switch cmd {
            case "VELOCIDAD", "SPEED":
                curSpeed = max(0.5, min(8.0, rawNumber))
            case "GRABAR", "VIDEO", "RECORD":
                let secs = max(1.0, min(60.0, rawNumber))
                let label = String(format: "Grabar %.0fs", secs)
                steps.append(RelativeStep(kind: .recordVideo, value: secs, speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    hoverSeconds: secs,
                    targetYawDegrees: curHeading,
                    recordVideoSeconds: secs,
                    label: label
                ))
            case "GIRAR", "TURN", "ROTATE", "YAW":
                curHeading = (curHeading + rawNumber).truncatingRemainder(dividingBy: 360.0)
                if curHeading < 0 { curHeading += 360.0 }
                let label = String(format: "Girar %.0f°", rawNumber)
                steps.append(RelativeStep(kind: .rotate, value: rawNumber, speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    hoverSeconds: 0.5,
                    targetYawDegrees: curHeading,
                    label: label
                ))
            case "ESPERAR", "HOVER", "WAIT":
                let label = String(format: "Esperar %.1fs", rawNumber)
                steps.append(RelativeStep(kind: .hover, value: max(0, rawNumber), speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    hoverSeconds: max(0, rawNumber),
                    targetYawDegrees: curHeading,
                    label: label
                ))
            case "SUBIR", "UP":
                curAlt = max(1.5, curAlt + value)
                let label = String(format: "Subir %.1fm", value)
                steps.append(RelativeStep(kind: .climb, value: max(0, value), speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    targetYawDegrees: curHeading,
                    label: label
                ))
            case "BAJAR", "DOWN":
                curAlt = max(1.5, curAlt - value)
                let label = String(format: "Bajar %.1fm", value)
                steps.append(RelativeStep(kind: .descend, value: max(0, value), speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    targetYawDegrees: curHeading,
                    label: label
                ))
            case "ADELANTE", "FORWARD":
                let (n, e) = project(distance: value, headingDeg: curHeading)
                let next = GeoMath.offsetCoordinate(lat: curLat, lon: curLon, northMeters: n, eastMeters: e)
                curLat = next.lat; curLon = next.lon
                let label = String(format: "Adelante %.1fm", value)
                steps.append(RelativeStep(kind: .forward, value: max(0, value), speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    targetYawDegrees: curHeading,
                    label: label
                ))
            case "ATRAS", "ATRÁS", "BACK":
                let (n, e) = project(distance: -value, headingDeg: curHeading)
                let next = GeoMath.offsetCoordinate(lat: curLat, lon: curLon, northMeters: n, eastMeters: e)
                curLat = next.lat; curLon = next.lon
                let label = String(format: "Atrás %.1fm", value)
                steps.append(RelativeStep(kind: .backward, value: max(0, value), speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    targetYawDegrees: curHeading,
                    label: label
                ))
            case "DERECHA", "RIGHT":
                let (n, e) = project(distance: value, headingDeg: curHeading + 90.0)
                let next = GeoMath.offsetCoordinate(lat: curLat, lon: curLon, northMeters: n, eastMeters: e)
                curLat = next.lat; curLon = next.lon
                let label = String(format: "Derecha %.1fm", value)
                steps.append(RelativeStep(kind: .right, value: max(0, value), speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    targetYawDegrees: curHeading,
                    label: label
                ))
            case "IZQUIERDA", "LEFT":
                let (n, e) = project(distance: value, headingDeg: curHeading - 90.0)
                let next = GeoMath.offsetCoordinate(lat: curLat, lon: curLon, northMeters: n, eastMeters: e)
                curLat = next.lat; curLon = next.lon
                let label = String(format: "Izquierda %.1fm", value)
                steps.append(RelativeStep(kind: .left, value: max(0, value), speedMs: curSpeed, label: label))
                waypoints.append(MissionWaypoint(
                    index: waypoints.count,
                    latitude: curLat,
                    longitude: curLon,
                    altitudeMeters: curAlt,
                    speedMs: curSpeed,
                    targetYawDegrees: curHeading,
                    label: label
                ))
            default:
                throw MissionParseError.invalidScriptLine(idx + 1, cleaned)
            }
        }

        guard !waypoints.isEmpty else {
            throw MissionParseError.noWaypointsFound
        }
        return MissionPlan(
            name: name,
            sourceFormat: "Script Relativo",
            waypoints: waypoints,
            relativeSteps: steps
        )
    }

    private static func project(distance: Double, headingDeg: Double) -> (north: Double, east: Double) {
        let rad = headingDeg * .pi / 180.0
        return (distance * cos(rad), distance * sin(rad))
    }

    private static func priority(for path: String) -> Int {
        let lower = path.lowercased()
        if lower.hasSuffix("waylines.wpml") { return 0 }
        if lower.hasSuffix("template.kml") { return 1 }
        if lower.hasSuffix(".wpml") { return 2 }
        if lower.hasSuffix(".kml") { return 3 }
        return 4
    }
}

// MARK: - KML / DJI WPML XMLParser Delegate

private final class KMLXMLDelegate: NSObject, XMLParserDelegate {
    var pointWaypoints = [MissionWaypoint]()
    var lineStringWaypoints = [MissionWaypoint]()
    var resolvedAltitudeMode: AltitudeReferenceMode = .unknown
    var rawAltitudeModeLabel: String?

    // Only reorder a complete, unambiguous set of WPML indices. Preserve KML document order.
    private var pointIndices: [Int] = []
    var orderedPoints: [MissionWaypoint] {
        guard pointIndices.count == pointWaypoints.count,
              Set(pointIndices).count == pointIndices.count else { return pointWaypoints }
        return zip(pointIndices, pointWaypoints).sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    private var placemarkIndex: Int?
    private var placemarkYaw: Double?
    private var placemarkPitch: Double?
    private var followWayline = false
    private var dataName: String?
    private var currentText = ""

    // Global defaults from DJI WPML missionConfig
    private var globalSpeed: Double = 2.5
    private var globalAltitude: Double = 15.0

    // Geometry & Placemark state
    private var inPlacemark = false
    private var inPoint = false
    private var inLineString = false
    private var inCameraView = false
    private var placemarkName = ""
    private var placemarkPointCoords = [(lon: Double, lat: Double, alt: Double?)]()
    private var placemarkLineCoords = [(lon: Double, lat: Double, alt: Double?)]()
    private var placemarkExecuteHeight: Double?
    private var placemarkUsedEllipsoidHeight = false
    private var placemarkSpeed: Double?
    private var placemarkHover: Double = 0

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = stripNamespace(elementName)
        currentText = ""

        switch name {
        case "Placemark":
            inPlacemark = true
            placemarkName = ""
            placemarkPointCoords = []
            placemarkLineCoords = []
            placemarkExecuteHeight = nil
            placemarkUsedEllipsoidHeight = false
            placemarkSpeed = nil
            placemarkHover = 0
            placemarkIndex = nil
            placemarkYaw = nil
            placemarkPitch = nil
            followWayline = false
        case "Data":
            dataName = attributeDict["name"]
        case "Point":
            inPoint = true
        case "LineString", "LinearRing", "Polygon":
            inLineString = true
        case "LookAt", "Camera":
            inCameraView = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        var name = stripNamespace(elementName)
        if name == "value", let dataName {
            switch dataName {
            case "pancho.waypointSpeed", "pancho.hoverTime", "pancho.waypointHeadingAngle", "pancho.gimbalPitchAngle":
                name = String(dataName.dropFirst("pancho.".count))
            default: break
            }
        }
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        switch name {
        case "altitudeMode", "heightMode":
            // Ignore `<LookAt><altitudeMode>` and `<Camera><altitudeMode>` (Google Earth camera metadata, not flight altitude)
            if !inCameraView, !text.isEmpty {
                rawAltitudeModeLabel = text
                let lower = text.lowercased()
                if lower == "absolute" || lower == "egm96" || lower == "wgs84" {
                    resolvedAltitudeMode = .absolute
                } else if lower == "relativetoground" || lower == "relativetostartpoint" || lower == "abovegroundlevel" || lower == "clamptoground" {
                    if resolvedAltitudeMode != .absolute {
                        resolvedAltitudeMode = .relative
                    }
                }
            }
        case "Data":
            dataName = nil
        case "index":
            if inPlacemark, let index = Int(text), index >= 0, index < Int.max { placemarkIndex = index }
        case "waypointHeadingMode":
            if inPlacemark { followWayline = text.lowercased() == "followwayline" }
        case "waypointHeadingAngle", "aircraftHeading":
            if inPlacemark, !inCameraView, let angle = Double(text), angle.isFinite {
                let yaw = angle.truncatingRemainder(dividingBy: 360)
                placemarkYaw = yaw < 0 ? yaw + 360 : yaw
            }
        case "gimbalPitchAngle", "gimbalPitchRotateAngle":
            if inPlacemark, !inCameraView, let angle = Double(text), angle.isFinite {
                placemarkPitch = max(-90, min(20, angle))
            }
        case "autoFlightSpeed":
            if let v = Double(text), v.isFinite, v > 0 { globalSpeed = v }
        case "globalHeight":
            if let v = Double(text), v.isFinite, v > 0 { globalAltitude = v }
        case "name":
            if inPlacemark, !text.isEmpty { placemarkName = text }
        case "executeHeight", "height":
            if inPlacemark, let v = Double(text), v.isFinite { placemarkExecuteHeight = v }
        case "ellipsoidHeight":
            if inPlacemark, let v = Double(text), v.isFinite {
                if placemarkExecuteHeight == nil {
                    placemarkExecuteHeight = v
                    placemarkUsedEllipsoidHeight = true
                }
            }
        case "waypointSpeed":
            if inPlacemark, let v = Double(text), v.isFinite, v > 0 { placemarkSpeed = v }
        case "hoverTime":
            if inPlacemark, let v = Double(text), v.isFinite, v >= 0 { placemarkHover = v }
        case "coordinates":
            let tuples = text.split(whereSeparator: { $0.isWhitespace })
            for tuple in tuples {
                let comps = tuple.split(separator: ",", omittingEmptySubsequences: false)
                guard comps.count >= 2,
                      let lon = Double(comps[0]),
                      let lat = Double(comps[1]), abs(lon) <= 180, abs(lat) <= 90 else {
                    parser.abortParsing()
                    return
                }
                let alt = comps.count >= 3 ? Double(comps[2]) : nil
                if comps.count >= 3, !comps[2].isEmpty, alt?.isFinite != true {
                    parser.abortParsing()
                    return
                }
                if inPlacemark {
                    if inPoint {
                        placemarkPointCoords.append((lon, lat, alt))
                    } else if inLineString {
                        placemarkLineCoords.append((lon, lat, alt))
                    } else {
                        placemarkLineCoords.append((lon, lat, alt))
                    }
                } else if inPoint {
                    pointWaypoints.append(MissionWaypoint(
                        index: pointWaypoints.count,
                        latitude: lat,
                        longitude: lon,
                        altitudeMeters: max(1.5, alt ?? globalAltitude),
                        speedMs: globalSpeed
                    ))
                } else {
                    lineStringWaypoints.append(MissionWaypoint(
                        index: lineStringWaypoints.count,
                        latitude: lat,
                        longitude: lon,
                        altitudeMeters: max(1.5, alt ?? globalAltitude),
                        speedMs: globalSpeed
                    ))
                }
            }
        case "Point":
            inPoint = false
        case "LineString", "LinearRing", "Polygon":
            inLineString = false
        case "LookAt", "Camera":
            inCameraView = false
        case "Placemark":
            if inPlacemark {
                if placemarkUsedEllipsoidHeight && resolvedAltitudeMode != .relative {
                    resolvedAltitudeMode = .absolute
                    rawAltitudeModeLabel = rawAltitudeModeLabel ?? "ellipsoidHeight"
                }
                let speed = max(0.5, min(8.0, placemarkSpeed ?? globalSpeed))
                for coord in placemarkPointCoords {
                    let coordAlt = (coord.alt ?? 0) > 0.01 ? coord.alt : nil
                    let alt = placemarkExecuteHeight ?? coordAlt ?? globalAltitude
                    let label = placemarkName.isEmpty ? "WP \((placemarkIndex ?? pointWaypoints.count) + 1)" : placemarkName
                    if let placemarkIndex { pointIndices.append(placemarkIndex) }
                    pointWaypoints.append(MissionWaypoint(
                        index: pointWaypoints.count,
                        latitude: coord.lat,
                        longitude: coord.lon,
                        altitudeMeters: max(1.5, alt),
                        speedMs: speed,
                        hoverSeconds: placemarkHover,
                        targetYawDegrees: followWayline ? nil : placemarkYaw,
                        gimbalPitchDegrees: placemarkPitch,
                        label: label
                    ))
                }
                for coord in placemarkLineCoords {
                    let coordAlt = (coord.alt ?? 0) > 0.01 ? coord.alt : nil
                    let alt = placemarkExecuteHeight ?? coordAlt ?? globalAltitude
                    let label = (placemarkLineCoords.count > 1 || placemarkName.isEmpty)
                        ? "WP \(lineStringWaypoints.count + 1)"
                        : placemarkName
                    lineStringWaypoints.append(MissionWaypoint(
                        index: lineStringWaypoints.count,
                        latitude: coord.lat,
                        longitude: coord.lon,
                        altitudeMeters: max(1.5, alt),
                        speedMs: speed,
                        hoverSeconds: placemarkHover,
                        targetYawDegrees: followWayline ? nil : placemarkYaw,
                        gimbalPitchDegrees: placemarkPitch,
                        label: label
                    ))
                }
                inPlacemark = false
            }
        default:
            break
        }
        currentText = ""
    }

    private func stripNamespace(_ name: String) -> String {
        if let colon = name.lastIndex(of: ":") {
            return String(name[name.index(after: colon)...])
        }
        return name
    }
}
