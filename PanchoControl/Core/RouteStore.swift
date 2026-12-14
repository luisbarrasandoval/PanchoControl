import Foundation

// MARK: - Saved Route Model

struct SavedRoute: Sendable, Identifiable, Equatable, Codable {
    let id: UUID
    var name: String
    var createdAt: Date
    var sourceFormat: String
    var waypoints: [MissionWaypoint]
    var relativeSteps: [RelativeStep]?
    var altitudeMode: AltitudeReferenceMode?
    var hasAbsoluteAltitudeWarning: Bool?
    var altitudeWarningMessage: String?

    var totalDistanceMeters: Double {
        MissionPlan(name: name, sourceFormat: sourceFormat, waypoints: waypoints).totalDistanceMeters
    }

    func toMissionPlan() -> MissionPlan {
        MissionPlan(
            name: name,
            sourceFormat: sourceFormat,
            waypoints: waypoints,
            altitudeMode: altitudeMode ?? .relative,
            hasAbsoluteAltitudeWarning: hasAbsoluteAltitudeWarning ?? (altitudeMode == .absolute),
            altitudeWarningMessage: altitudeWarningMessage,
            relativeSteps: relativeSteps ?? []
        )
    }

    init(
        id: UUID,
        name: String,
        createdAt: Date,
        sourceFormat: String,
        waypoints: [MissionWaypoint],
        relativeSteps: [RelativeStep]? = nil,
        altitudeMode: AltitudeReferenceMode? = nil,
        hasAbsoluteAltitudeWarning: Bool? = nil,
        altitudeWarningMessage: String? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.sourceFormat = sourceFormat
        self.waypoints = waypoints
        self.relativeSteps = relativeSteps
        self.altitudeMode = altitudeMode
        self.hasAbsoluteAltitudeWarning = hasAbsoluteAltitudeWarning
        self.altitudeWarningMessage = altitudeWarningMessage
    }
}

// MARK: - Route Recorder (Smart GPS + Altitude Sampling)

struct RouteRecorder: Sendable {
    var minHorizontalStepMeters: Double = 2.5
    var minAltitudeDeltaMeters: Double = 1.5
    private(set) var isRecording = false
    private(set) var waypoints: [MissionWaypoint] = []

    var totalDistanceMeters: Double {
        MissionPlan(name: "", sourceFormat: "", waypoints: waypoints).totalDistanceMeters
    }

    mutating func start(initialTelemetry: DroneTelemetry?, gimbalPitchDegrees: Double = 0) {
        waypoints.removeAll()
        isRecording = true
        if let t = initialTelemetry, t.hasValidGPS {
            appendPoint(from: t, gimbalPitchDegrees: gimbalPitchDegrees, label: "Inicio")
        }
    }

    /// Samples current telemetry and appends a waypoint if the drone moved beyond thresholds.
    @discardableResult
    mutating func sample(_ telemetry: DroneTelemetry, gimbalPitchDegrees: Double = 0, force: Bool = false) -> Bool {
        guard isRecording, telemetry.hasValidGPS else { return false }

        if !force, !shouldAppend(telemetry, pitch: gimbalPitchDegrees, final: false) {
            return false
        }
        appendPoint(
            from: telemetry,
            gimbalPitchDegrees: gimbalPitchDegrees,
            label: force ? "Foto \(waypoints.count + 1)" : "WP \(waypoints.count + 1)",
            capturePhoto: force
        )
        return true
    }

    mutating func stop(finalTelemetry: DroneTelemetry?, gimbalPitchDegrees: Double = 0) -> [MissionWaypoint] {
        if isRecording, let t = finalTelemetry, t.hasValidGPS,
           shouldAppend(t, pitch: gimbalPitchDegrees, final: true) {
            appendPoint(from: t, gimbalPitchDegrees: gimbalPitchDegrees, label: "Fin")
        }
        isRecording = false
        return waypoints
    }

    mutating func cancel() {
        isRecording = false
        waypoints.removeAll()
    }

    private func shouldAppend(_ telemetry: DroneTelemetry, pitch: Double, final: Bool) -> Bool {
        guard let last = waypoints.last else { return true }
        let distance = GeoMath.distanceMeters(
            fromLat: last.latitude, fromLon: last.longitude,
            toLat: telemetry.latitude, toLon: telemetry.longitude
        )
        let altitudeChange = abs(telemetry.relativeAltitude - last.altitudeMeters)
        let turn = GeoMath.wrapAngle180(telemetry.heading360 - (last.targetYawDegrees ?? telemetry.heading360))
        return distance >= (final ? 0.5 : minHorizontalStepMeters)
            || altitudeChange >= (final ? 0.5 : minAltitudeDeltaMeters)
            || abs(turn) >= (final ? 8 : 15)
            || pitch != last.gimbalPitchDegrees
    }

    private mutating func appendPoint(from telemetry: DroneTelemetry, gimbalPitchDegrees: Double, label: String, capturePhoto: Bool = false) {
        let speed = max(1.0, min(6.0, telemetry.horizontalSpeedMs > 0.4 ? telemetry.horizontalSpeedMs : 2.0))
        waypoints.append(MissionWaypoint(
            index: waypoints.count,
            latitude: telemetry.latitude,
            longitude: telemetry.longitude,
            altitudeMeters: max(1.5, telemetry.relativeAltitude),
            speedMs: speed,
            hoverSeconds: capturePhoto ? 1.0 : 0.0,
            targetYawDegrees: telemetry.heading360,
            gimbalPitchDegrees: gimbalPitchDegrees,
            capturePhoto: capturePhoto,
            label: label
        ))
    }
}

// MARK: - KML Exporter

enum KMLExporter {
    static func generateKML(for route: SavedRoute) -> String {
        let escapedName = xmlEscape(route.name)
        var placemarks = ""
        var lineCoords = [String]()

        let mode = route.altitudeMode == .absolute || route.hasAbsoluteAltitudeWarning == true
            ? "absolute" : "relativeToGround"
        for wp in route.waypoints {
            let coordStr = "\(wp.longitude),\(wp.latitude),\(wp.altitudeMeters)"
            let fields: [(String, Double?)] = [
                ("waypointSpeed", wp.speedMs), ("hoverTime", wp.hoverSeconds),
                ("waypointHeadingAngle", wp.targetYawDegrees), ("gimbalPitchAngle", wp.gimbalPitchDegrees)
            ]
            let metadata = fields.compactMap { name, value in
                value.map { "<Data name=\"pancho.\(name)\"><value>\($0)</value></Data>" }
            }.joined()
            lineCoords.append(coordStr)
            placemarks += """
                <Placemark>
                  <name>\(xmlEscape(wp.label))</name>
                  <ExtendedData>\(metadata)</ExtendedData>
                  <Point>
                    <altitudeMode>\(mode)</altitudeMode>
                    <coordinates>\(coordStr)</coordinates>
                  </Point>
                </Placemark>

            """
        }

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2">
          <Document>
            <name>\(escapedName)</name>
            <Placemark>
              <name>Trayectoria - \(escapedName)</name>
              <LineString>
                <altitudeMode>\(mode)</altitudeMode>
                <coordinates>\(lineCoords.joined(separator: " "))</coordinates>
              </LineString>
            </Placemark>
        \(placemarks)  </Document>
        </kml>
        """
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - Persistent Route Store (Documents/PanchoRoutes)

final class RouteStore: Sendable {
    private let directoryURL: URL

    init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.directoryURL = docs.appendingPathComponent("PanchoRoutes", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.directoryURL, withIntermediateDirectories: true)
    }

    func loadAll() -> [SavedRoute] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files
            .filter { $0.pathExtension.lowercased() == "json" }
            .compactMap { url -> SavedRoute? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(SavedRoute.self, from: data)
            }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    func save(_ route: SavedRoute) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(route)
        let fileURL = directoryURL.appendingPathComponent("\(route.id.uuidString).json")
        try data.write(to: fileURL, options: .atomic)
    }

    func delete(id: UUID) throws {
        let fileURL = directoryURL.appendingPathComponent("\(id.uuidString).json")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }

    func exportKML(_ route: SavedRoute) throws -> URL {
        let exportsDir = directoryURL.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportsDir, withIntermediateDirectories: true)
        let safeName = route.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = (safeName.isEmpty ? "ruta" : safeName) + ".kml"
        let outURL = exportsDir.appendingPathComponent(filename)
        let kml = KMLExporter.generateKML(for: route)
        try Data(kml.utf8).write(to: outURL, options: .atomic)
        return outURL
    }
}
