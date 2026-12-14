import AVFoundation
import Compression
import XCTest
@testable import PanchoControl

final class VideoStreamDecoderTests: XCTestCase {
    // Two black frames (IDR + P) from x265, with both Annex-B start code lengths.
    // The smaller stream has two slices per picture. End with a suffix SEI as on the RC.
    private let hd = [UInt8](Data(base64Encoded: """
        AAAAAUABDAH//wFgAAADAJAAAAMAAAMAeJKAkAAAAAFCAQEBYAAAAwCQAAADAAADAHigA8CAEOWWSpJMrwFoCAAAAwAI
        AAADAPBAAAAAAUQBwXK0IkAAAAEoAa8IYPkqXP/7z+Vf9DU1hGQLYXZmAAADAAADAAADAAADAAADAAADAAADAAADAAAD
        AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
        AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
        AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
        AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
        AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
        AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
        AAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAADAAAD
        AAADAAADAAADAABjQAAAAAECAdAJfhDCBDD6nRQAAAMAAAMAAAMAAAMAAAMAAAMAFZA=
        """, options: .ignoreUnknownCharacters)!) + [0, 0, 0, 1, 0x50, 1, 0x80]

    private let sd = [UInt8](Data(base64Encoded: """
        AAAAAUABDAH//wFgAAADAJAAAAMAAAMAXZKAkAAAAAFCAQEBYAAAAwCQAAADAAADAF2gB4IAtFlkqSTK8BaAgAAAAwCA
        AAAPBAAAAAFEAcFytEJAAAABKAGvCBi6nGEI+Spc//vP5V/0NTWEZAthdmYAAAMAAAMAAATsqQ3IBujnSAAAAwAAAwAA
        AwAAtoCTDzTgAAADAAADAAADAAADAamHAAADAAADAAADAAADAAAFpAAAAwAAAwAAAwAAAwAAAwIKAAADAAADAAADAAAD
        AAAlYAAAASgBK08IGLqcYQj5Klz/+8/lX/Q1NYRkC2F2ZgAAAwAAAwAABOypDcgG6OdIAAADAAADAAADAAC2gJMPNOAA
        AAMAAAMAAAMAAAMBqYcAAAMAAAMAAAMAAAMAAAWkAAADAAADAAADAAADAAADAgoAAAMAAAMAAAMAAAMAAIyAAAAAAQIB
        0Al+EMIEDOaRwPqdFAsI9AxVsAAhYNNiAAZ8wwAA1YAAAAacAAAeEAAAAQIBVpAJfhDCBAzmkcD6nRQLCPQMVbAAIWDT
        YgAGfMMAANWAAAAGnAAFLA==
        """, options: .ignoreUnknownCharacters)!) + [0, 0, 0, 1, 0x50, 1, 0x80]

    @MainActor
    func testHEVCFollowsResolutionSwitchesAcrossFragmentedPackets() async throws {
        let decoder = VideoStreamDecoder()
        let layer = makeDisplayLayer()
        decoder.attach(layer: layer)
        decoder.feed([0xd3, 0xaf, 0x80]) // joined mid-frame
        for (bytes, resolution, count) in [(hd, "1920×1080", 2), (sd, "960×720", 4), (hd, "1920×1080", 6)] {
            for byte in bytes { decoder.feed([byte]) }
            try await waitForFrames(decoder, count)
            XCTAssertEqual(decoder.stats.resolution, resolution)
            XCTAssertEqual(decoder.stats.framesEnqueued, count)
        }
    }

    @MainActor
    func testHEVCFourByteStartCodesStillProduceOneSamplePerPicture() async throws {
        let decoder = VideoStreamDecoder()
        let layer = makeDisplayLayer()
        decoder.attach(layer: layer)
        var bytes = Data(sd)
        // Expand the three short prefixes of the two-slice IDR and P picture.
        for offset in [385, 211, 84] { bytes.insert(0, at: offset) }
        decoder.feed(Array(bytes))
        try await waitForFrames(decoder, 2)
        XCTAssertEqual(decoder.stats.framesEnqueued, 2)
    }

    @MainActor
    func testAutoDetectsH264WithMixedStartCodes() async throws {
        // x264 IDR and P frame, followed by an access unit delimiter.
        let bytes = [UInt8](Data(base64Encoded: """
            AAAAAWdkAA2stgoP2AiAAAADAIAAAB4HihVwAAAAAWjqw8siwAAAAWWIhAr//vZzfAprbbCVLgV292aj5dCS5fsQ
            YPrQABinQSc9Xzd3KigCQgAAUkPKw0EhpTiMjzdDgQAAAAFBmjsQn/3xAAAf4A==
            """, options: .ignoreUnknownCharacters)!)
        let decoder = VideoStreamDecoder()
        decoder.mode = .auto
        let layer = makeDisplayLayer()
        decoder.attach(layer: layer)
        decoder.feed(bytes + [0, 0, 1, 9, 0xf0])
        try await waitForFrames(decoder, 2)
        XCTAssertEqual(decoder.stats.detectedCodec, "H.264")
        XCTAssertEqual(decoder.stats.framesEnqueued, 2)
        if #available(iOS 17.4, *) {
            let deadline = ContinuousClock.now + .seconds(2)
            while !layer.isReadyForDisplay && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(layer.isReadyForDisplay)
        }
    }

    @MainActor
    func testVideoBacklogDoesNotBlockTransportAndResumesAtNextKeyframe() async throws {
        let decoder = VideoStreamDecoder()
        let layer = makeDisplayLayer()
        decoder.attach(layer: layer)
        let processing = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let returnedToReader = DispatchSemaphore(value: 0)
        let pauseOnce = LockedValue(true)
        decoder.setLogHandler { _ in
            if pauseOnce.withLock({ pause in defer { pause = false }; return pause }) {
                processing.signal()
                _ = resume.wait(timeout: .now() + 5)
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [hd] in
            decoder.feed(hd)
            returnedToReader.signal()
        }
        XCTAssertEqual(processing.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(returnedToReader.wait(timeout: .now() + 1), .success)
        // While the decoder is busy, overflow the backlog, then send a P frame
        // from the broken reference chain followed by a fresh IDR and P frame.
        let packet = [UInt8](repeating: 0xab, count: 4096)
        for _ in 0..<600 { decoder.feed(packet) }
        decoder.feed(Array(hd[634...]))
        decoder.feed(sd)
        resume.signal()
        try await waitForFrames(decoder, 4)
        XCTAssertEqual(decoder.stats.framesEnqueued, 4)
        XCTAssertEqual(decoder.stats.resolution, "960×720")
    }

    @MainActor
    func testLiveFramesReachRendererWhileMainQueueIsBusy() {
        let decoder = VideoStreamDecoder()
        let layer = makeDisplayLayer()
        decoder.attach(layer: layer)
        let processing = DispatchSemaphore(value: 0)
        decoder.setLogHandler { _ in processing.signal() }
        decoder.feed(hd)
        XCTAssertEqual(processing.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(decoder.stats.framesEnqueued, 2)
        XCTAssertEqual(layer.sampleBufferRenderer.status, .rendering)
    }

    @MainActor
    func testDisconnectDoesNotReplayOldKeyframeOnNewLayer() async throws {
        let controller = PanchoController()
        let transport = SimulatedDroneTransport(startLat: 0, startLon: 0, startAlt: 0)
        controller.attachTransport(transport)
        let decoder = controller.videoDecoder
        let oldLayer = makeDisplayLayer()
        decoder.attach(layer: oldLayer)
        decoder.feed(hd)
        try await waitForFrames(decoder, 2)
        XCTAssertEqual(decoder.stats.framesEnqueued, 2)
        controller.disconnectRC()
        XCTAssertEqual(decoder.stats, VideoStreamStats())
        controller.attachTransport(transport)
        defer { controller.disconnectRC() }
        let newLayer = makeDisplayLayer()
        decoder.attach(layer: newLayer)
        XCTAssertEqual(newLayer.sampleBufferRenderer.status, .unknown)
        decoder.feed(sd)
        try await waitForFrames(decoder, 2)
        XCTAssertEqual(newLayer.sampleBufferRenderer.status, .rendering)
        XCTAssertEqual(decoder.stats.resolution, "960×720")
    }

    @MainActor
    func testDisplayKeepsUpdatingThroughRepeatedFormatChanges() async throws {
        let decoder = VideoStreamDecoder()
        let layer = makeDisplayLayer()
        decoder.attach(layer: layer)
        let decodedWidth = LockedValue(0)
        decoder.setAIFrameTap(enabled: true) { buffer in
            decodedWidth.value = CVPixelBufferGetWidth(buffer)
        }
        for index in 0...14 {
            let fullSize = index.isMultiple(of: 2)
            let expected = fullSize ? 1920 : 960
            decoder.feed(fullSize ? hd : sd)
            let deadline = ContinuousClock.now + .seconds(2)
            let count = (index + 1) * 2
            while (decodedWidth.value != expected || decoder.stats.framesEnqueued < count) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(decodedWidth.value, expected)
            XCTAssertEqual(layer.sampleBufferRenderer.status, .rendering)
            if #available(iOS 17.4, *) {
                var metrics = await layer.sampleBufferRenderer.videoPerformanceMetrics
                while (metrics?.totalNumberOfFrames ?? 0) < count && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                    metrics = await layer.sampleBufferRenderer.videoPerformanceMetrics
                }
                XCTAssertTrue(layer.isReadyForDisplay)
                XCTAssertEqual(metrics?.totalNumberOfFrames, count)
                XCTAssertEqual(metrics?.numberOfCorruptedFrames, 0)
                XCTAssertEqual(metrics?.numberOfDroppedFrames, 0)
            }
        }
        XCTAssertEqual(decoder.stats.framesEnqueued, 30)
    }

    @MainActor
    private func makeDisplayLayer() -> AVSampleBufferDisplayLayer {
        let layer = AVSampleBufferDisplayLayer()
        // Keep the layer alive through asynchronous submission and drain it before teardown.
        addTeardownBlock { @MainActor in
            await withCheckedContinuation { done in
                layer.sampleBufferRenderer.flush(removingDisplayedImage: true) { done.resume() }
            }
        }
        return layer
    }

    @MainActor
    private func waitForFrames(_ decoder: VideoStreamDecoder, _ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while decoder.stats.framesEnqueued < count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

final class PanchoControlTests: XCTestCase {

    // MARK: - DUML, RCLink & Stick Packing

    func testDUMLRoundTripAndRCLinkStreamParser() {
        let frame = DUMLFrame(sender: 0x02, receiver: 0x03, cmdType: 0x40, cmdSet: 0x03, cmdId: 0x2A, payload: [0x01])
        let encoded = DUMLCodec.encode(frame, seq: 42)
        XCTAssertTrue(DUMLCodec.verifyCRC16(encoded))

        let wrapped = RCLinkEnvelope.wrap(encoded)
        var parser = DUMLStreamParser()
        // Feed garbage prefix + RCLink wrapped frame in two chunks
        let noisy = [UInt8]([0xAA, 0xBB, 0xCC]) + wrapped
        let split = noisy.count / 2
        let first = parser.feed(Array(noisy[..<split]))
        let second = parser.feed(Array(noisy[split...]))
        let all = first + second

        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.sender, 0x02)
        XCTAssertEqual(all.first?.receiver, 0x03)
        XCTAssertEqual(all.first?.sequence, 42)
        XCTAssertEqual(all.first?.cmdSet, 0x03)
        XCTAssertEqual(all.first?.cmdId, 0x2A)
        XCTAssertEqual(all.first?.payload, [0x01])
    }

    func testStick11BitPacking() {
        let payload = FlightControlPackets.stickPayload(
            roll: 1684,
            pitch: 364,
            throttle: 1024,
            yaw: 1354,
            counter: 0x123456
        )
        XCTAssertEqual(payload.count, 28)
        XCTAssertEqual(FlightControlPackets.readBits(payload, startBit: 24, width: 11), 1684)
        XCTAssertEqual(FlightControlPackets.readBits(payload, startBit: 35, width: 11), 364)
        XCTAssertEqual(FlightControlPackets.readBits(payload, startBit: 46, width: 11), 1024)
        XCTAssertEqual(FlightControlPackets.readBits(payload, startBit: 57, width: 11), 1354)
        XCTAssertEqual(payload[20], 0x56)
        XCTAssertEqual(payload[21], 0x34)
        XCTAssertEqual(payload[22], 0x12)
    }

    func testDiscreteCommandTunnel() {
        let inner = FlightControlPackets.discreteCommandFrame(.takeoff)
        let outer = FlightControlPackets.wrapTunnel(inner, innerSeq: 10, outerSeq: 0x0123)
        XCTAssertEqual(outer.sender, 0x3B)
        XCTAssertEqual(outer.receiver, 0xE9)
        XCTAssertEqual(outer.cmdSet, 0x51)
        XCTAssertEqual(outer.cmdId, 0x01)
        // Trailer echoes outerSeq in little-endian at trailer offset 5..6
        let trailerStart = outer.payload.count - 22
        XCTAssertEqual(outer.payload[trailerStart + 5], 0x23)
        XCTAssertEqual(outer.payload[trailerStart + 6], 0x01)
    }

    // MARK: - OSD Telemetry Decoding & GeoMath

    func testOsdGeneralDecoder() {
        var payload = [UInt8](repeating: 0, count: 31)
        let lonRad = (-70.6693) * Double.pi / 180.0
        let latRad = (-33.4489) * Double.pi / 180.0
        writeDoubleLE(&payload, offset: 0, value: lonRad)
        writeDoubleLE(&payload, offset: 8, value: latRad)
        writeInt16LE(&payload, offset: 16, value: 255)   // 25.5 m
        writeInt16LE(&payload, offset: 18, value: 30)    // 3.0 m/s
        writeInt16LE(&payload, offset: 20, value: 40)    // 4.0 m/s
        writeInt16LE(&payload, offset: 22, value: -5)    // -0.5 m/s
        writeInt16LE(&payload, offset: 24, value: 50)    // 5.0 deg
        writeInt16LE(&payload, offset: 26, value: -20)   // -2.0 deg
        writeInt16LE(&payload, offset: 28, value: 900)   // 90.0 deg (East)
        payload[30] = 0x06 // GPS Normal

        let decoded = OsdDecoder.decodeGeneral(payload)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded!.latitude, -33.4489, accuracy: 1e-6)
        XCTAssertEqual(decoded!.longitude, -70.6693, accuracy: 1e-6)
        XCTAssertEqual(decoded!.relativeAltitude, 25.5, accuracy: 0.01)
        XCTAssertEqual(decoded!.horizontalSpeedMs, 5.0, accuracy: 0.01)
        XCTAssertEqual(decoded!.yaw, 90.0, accuracy: 0.01)
        XCTAssertEqual(decoded!.flightModeName, "GPS Normal")
        XCTAssertTrue(decoded!.hasValidGPS)
    }

    func testGeoMathOffsetAndDistance() {
        let next = GeoMath.offsetCoordinate(lat: -33.4489, lon: -70.6693, northMeters: 0, eastMeters: 20)
        let dist = GeoMath.distanceMeters(fromLat: -33.4489, fromLon: -70.6693, toLat: next.lat, toLon: next.lon)
        let bearing = GeoMath.bearingDegrees(fromLat: -33.4489, fromLon: -70.6693, toLat: next.lat, toLon: next.lon)
        XCTAssertEqual(dist, 20.0, accuracy: 0.2)
        XCTAssertEqual(bearing, 90.0, accuracy: 0.5)
    }

    // MARK: - KMZ / KML & Relative Script Parsing

    func testParseDJIWPMLInsideKMZ() throws {
        let wpml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2" xmlns:wpml="http://www.dji.com/wpmz/1.0.2">
          <Document>
            <wpml:missionConfig>
              <wpml:autoFlightSpeed>3.0</wpml:autoFlightSpeed>
            </wpml:missionConfig>
            <Folder>
              <Placemark>
                <Point><coordinates>-70.6693,-33.4489</coordinates></Point>
                <wpml:executeHeight>18</wpml:executeHeight>
                <wpml:waypointSpeed>2.5</wpml:waypointSpeed>
              </Placemark>
              <Placemark>
                <Point><coordinates>-70.6690,-33.4489</coordinates></Point>
                <wpml:executeHeight>22</wpml:executeHeight>
              </Placemark>
            </Folder>
          </Document>
        </kml>
        """
        let kmzData = buildStoredZip(path: "wpmz/waylines.wpml", content: Data(wpml.utf8))
        let plan = try MissionParser.parseKMZ(data: kmzData, name: "TestKMZ")

        XCTAssertEqual(plan.waypoints.count, 2)
        XCTAssertEqual(plan.waypoints[0].latitude, -33.4489, accuracy: 1e-6)
        XCTAssertEqual(plan.waypoints[0].altitudeMeters, 18.0, accuracy: 0.01)
        XCTAssertEqual(plan.waypoints[0].speedMs, 2.5, accuracy: 0.01)
        XCTAssertEqual(plan.waypoints[1].altitudeMeters, 22.0, accuracy: 0.01)
        XCTAssertGreaterThan(plan.totalDistanceMeters, 20.0)
    }

    func testParseRelativeScriptAndGuidance() throws {
        let script = """
        DERECHA 20
        GIRAR 90
        ADELANTE 20
        """
        let plan = try MissionParser.parseRelativeScript(
            script,
            originLat: -33.4489,
            originLon: -70.6693,
            originAlt: 10.0,
            originHeading: 0.0
        )
        XCTAssertEqual(plan.waypoints.count, 3)

        // Drone facing North (yaw = 0), waypoint 0 is 20m East -> expects positive roll!
        let drone = DroneTelemetry(
            latitude: -33.4489,
            longitude: -70.6693,
            relativeAltitude: 10.0,
            vx: 0, vy: 0, vz: 0,
            pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06,
            flightModeName: "GPS Normal",
            timestamp: Date()
        )
        let out = WaypointGuidance.compute(telemetry: drone, waypoint: plan.waypoints[0], limits: SafetyLimits())
        XCTAssertFalse(out.reached)
        XCTAssertGreaterThan(out.stick.roll, 0.1)
        XCTAssertEqual(out.stick.pitch, 0.0, accuracy: 0.05)
    }

    func testWPMLHonorsWaypointOrderCameraAndSpeedAtCoincidentPoints() throws {
        let xml = """
        <kml xmlns:wpml="http://www.dji.com/wpmz/1.0.2"><Document>
          <wpml:autoFlightSpeed>3</wpml:autoFlightSpeed>
          <Placemark><wpml:index>1</wpml:index><Point><coordinates>-70,-33,12</coordinates></Point>
            <wpml:gimbalPitchRotateAngle>-65</wpml:gimbalPitchRotateAngle>
            <wpml:waypointHeadingAngle>75</wpml:waypointHeadingAngle></Placemark>
          <Placemark><wpml:index>0</wpml:index><Point><coordinates>-70,-33,12</coordinates></Point>
            <wpml:waypointSpeed>1.25</wpml:waypointSpeed>
            <wpml:gimbalPitchAngle>-30</wpml:gimbalPitchAngle>
            <wpml:waypointHeadingAngle>-10</wpml:waypointHeadingAngle></Placemark>
        </Document></kml>
        """
        let kmz = buildStoredZip(path: "wpmz/waylines.wpml", content: Data(xml.utf8))
        let plan = try MissionParser.parseKMZ(data: kmz)
        XCTAssertEqual(plan.waypoints.map(\.index), [0, 1])
        XCTAssertEqual(plan.waypoints.map(\.targetYawDegrees), [350, 75])
        XCTAssertEqual(plan.waypoints.map(\.gimbalPitchDegrees), [-30, -65])
        XCTAssertEqual(plan.waypoints.map(\.speedMs), [1.25, 3])
    }

    func testMissingCameraTargetsUseRouteGeometryAndInheritPitch() throws {
        let xml = """
        <kml><Placemark><LookAt><heading>210</heading><tilt>45</tilt></LookAt>
        <LineString><coordinates>-70,-33,10 -70,-33,15 -69.9999,-33,15 -69.9999,-32.9999,15</coordinates></LineString>
        </Placemark></kml>
        """
        var plan = try MissionParser.parseKML(data: Data(xml.utf8))
        plan.waypoints[1].gimbalPitchDegrees = -30
        plan.resolveCameraTargets()
        XCTAssertEqual(plan.waypoints.map(\.gimbalPitchDegrees), [0, -30, -30, -30])
        for wp in plan.waypoints.prefix(3) {
            XCTAssertEqual(try XCTUnwrap(wp.targetYawDegrees), 90, accuracy: 0.001)
        }
        XCTAssertEqual(try XCTUnwrap(plan.waypoints.last?.targetYawDegrees), 0, accuracy: 0.001)
        let resolved = plan
        plan.resolveCameraTargets()
        XCTAssertEqual(plan, resolved)
    }

    @MainActor
    func testFailedFileImportKeepsLastGoodMissionAndCanRetrySameFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).kml")
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = PanchoController()
        let xml = "<kml><Placemark><Point><coordinates>-70,-33,10</coordinates></Point></Placemark>"
        try Data((xml + "</kml>").utf8).write(to: url)
        XCTAssertTrue(controller.loadMission(from: url))
        let original = try XCTUnwrap(controller.mission)
        try Data((xml + "<Placemark>").utf8).write(to: url)
        XCTAssertFalse(controller.loadMission(from: url))
        XCTAssertNotNil(controller.lastMissionError)
        XCTAssertEqual(controller.mission, original)
        try Data((xml + "</kml>").utf8).write(to: url)
        XCTAssertTrue(controller.loadMission(from: url))
        XCTAssertNil(controller.lastMissionError)
        XCTAssertEqual(controller.mission?.waypoints.count, 1)
    }

    @MainActor
    func testGeofenceRejectionAndRelaunchAlwaysUseOriginalRoute() throws {
        let t = DroneTelemetry(
            latitude: -33, longitude: -70, relativeAltitude: 3,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 10,
            flightStateCode: 0x06, flightModeName: "GPS", timestamp: Date()
        )
        let points = [20.0, 45, 80, 175].enumerated().map { i, meters in
            let pos = GeoMath.offsetCoordinate(lat: t.latitude, lon: t.longitude, northMeters: meters, eastMeters: 0)
            return MissionWaypoint(index: i, latitude: pos.lat, longitude: pos.lon,
                                   altitudeMeters: 12, speedMs: 1.25, targetYawDegrees: 43)
        }
        let route = SavedRoute(id: UUID(), name: "Ruta", createdAt: Date(), sourceFormat: "Grabada", waypoints: points)
        let controller = PanchoController()
        controller.configureTestState(connected: true, telemetry: t, mission: nil)
        controller.safety.maxDistanceFromHomeMeters = 150
        controller.loadSavedRoute(route)
        let safety = controller.safety
        let options = MissionLaunchOptions(
            overrideAltitude: true, fixedAltitudeMeters: 25, overrideSpeed: true, fixedSpeedMs: 6,
            capturePhotoAtEveryWaypoint: true, finishAction: .land, entryMode: .customWaypoint, customStartIndex: 1
        )
        for _ in 0..<2 {
            controller.startMission(with: options)
            XCTAssertTrue(controller.lastMissionError?.contains("WP 4") == true)
            XCTAssertEqual(controller.mission, route.toMissionPlan())
            XCTAssertEqual(controller.safety, safety)
            XCTAssertEqual(controller.activeWaypointIndex, 0)
        }
        // Use an in-bounds route for a successful run and restart after STOP.
        var shorter = route
        shorter.waypoints.removeLast()
        controller.loadSavedRoute(shorter)
        controller.startMission(with: options)
        XCTAssertEqual(controller.activeWaypointIndex, 1)
        XCTAssertEqual(controller.mission?.waypoints[1].speedMs, 6)
        XCTAssertEqual(controller.approachWaypoint?.altitudeMeters, 25)
        controller.emergencyStop()
        XCTAssertEqual(controller.safety, safety)
        XCTAssertEqual(controller.mission, shorter.toMissionPlan())
        for _ in 0..<2 {
            controller.startMission(with: MissionLaunchOptions())
            XCTAssertEqual(controller.missionState, .running)
            XCTAssertEqual(controller.mission, shorter.toMissionPlan())
            XCTAssertEqual(controller.activeWaypointIndex, 0)
            XCTAssertEqual(controller.approachWaypoint?.altitudeMeters, 12)
            controller.emergencyStop()
        }
    }

    @MainActor
    func testRepeatedPlaybackSendsPitchAndIgnoresStaleStopAfterReload() async throws {
        let sim = SimulatedDroneTransport(startLat: -33, startLon: -70, startAlt: 10)
        let controller = PanchoController()
        controller.attachTransport(sim)
        defer { controller.disconnectRC() }
        sim.emitTelemetryFrame()
        for _ in 0..<50 where !controller.hasAdequateGPS {
            try await Task.sleep(for: .milliseconds(20))
        }
        let wp = MissionWaypoint(index: 0, latitude: -33, longitude: -70, altitudeMeters: 10,
                                 speedMs: 1.5, targetYawDegrees: 0, gimbalPitchDegrees: -30)
        let second = MissionWaypoint(index: 1, latitude: -32.9999, longitude: -70, altitudeMeters: 10,
                                     speedMs: 1.5, targetYawDegrees: 0, gimbalPitchDegrees: -60)
        let plan = MissionPlan(name: "Tilt", sourceFormat: "Grabada", waypoints: [wp, second])
        for run in 1...2 {
            controller.loadGeneratedMission(plan, saveToLibrary: false)
            controller.startMission()
            XCTAssertEqual(controller.missionState, .running)
            XCTAssertEqual(controller.activeWaypointIndex, 0)
            for _ in 0..<80 where controller.activeWaypointIndex != 1 {
                sim.emitTelemetryFrame()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(controller.activeWaypointIndex, 1)
            XCTAssertEqual(sim.gimbalCommands.value, Array(repeating: [-30.0, -60.0], count: run).flatMap { $0 })
            controller.emergencyStop()
        }
        controller.loadGeneratedMission(plan, saveToLibrary: false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(controller.missionState, .idle)
        XCTAssertEqual(controller.activeWaypointIndex, 0)
        XCTAssertNil(controller.lastMissionError)
        XCTAssertNil(controller.lastGuidance)
        XCTAssertEqual(controller.mission, plan)
    }

    func testLegacySavedRouteDefaultsAndAbsoluteAltitudeRoundTrip() throws {
        let legacy = """
        {"id":"D7D735E8-3BFD-4610-9875-650642B94731","name":"Old","createdAt":"2026-12-14T18:15:21Z",
         "sourceFormat":"Grabada","waypoints":[
           {"index":0,"latitude":-33.4,"longitude":-70.1,"altitudeMeters":8,"speedMs":1.5,"targetYawDegrees":215}
         ]}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var route = try decoder.decode(SavedRoute.self, from: Data(legacy.utf8))
        var plan = route.toMissionPlan()
        XCTAssertEqual(plan.altitudeMode, .relative)
        plan.resolveCameraTargets()
        XCTAssertEqual(plan.waypoints.first?.targetYawDegrees, 215)
        XCTAssertEqual(plan.waypoints.first?.gimbalPitchDegrees, 0)
        XCTAssertEqual(plan.waypoints.first?.speedMs, 1.5)

        route.altitudeMode = .absolute
        route.hasAbsoluteAltitudeWarning = true
        route.altitudeWarningMessage = "AMSL"
        let saved = try JSONDecoder().decode(SavedRoute.self, from: JSONEncoder().encode(route))
        XCTAssertTrue(saved.toMissionPlan().hasAbsoluteAltitudeWarning)
        XCTAssertEqual(saved.toMissionPlan().altitudeWarningMessage, "AMSL")
        let exported = try MissionParser.parseKML(data: Data(KMLExporter.generateKML(for: saved).utf8))
        XCTAssertTrue(exported.hasAbsoluteAltitudeWarning)
    }

    func testRouteRecorderStoreAndKMLExportRoundTrip() throws {
        var recorder = RouteRecorder()
        recorder.minHorizontalStepMeters = 3.0

        let p0 = DroneTelemetry(
            latitude: -33.4489, longitude: -70.6693, relativeAltitude: 8.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal", timestamp: Date()
        )
        recorder.start(initialTelemetry: p0)
        XCTAssertEqual(recorder.waypoints.count, 1)

        // Move 1m (below 3m threshold) -> should NOT record
        let cSmall = GeoMath.offsetCoordinate(lat: p0.latitude, lon: p0.longitude, northMeters: 1.0, eastMeters: 0)
        var pSmall = p0
        pSmall.latitude = cSmall.lat; pSmall.longitude = cSmall.lon
        XCTAssertFalse(recorder.sample(pSmall))

        // Move 10m East -> should record
        let cEast = GeoMath.offsetCoordinate(lat: p0.latitude, lon: p0.longitude, northMeters: 0, eastMeters: 10.0)
        var pEast = p0
        pEast.latitude = cEast.lat; pEast.longitude = cEast.lon
        XCTAssertTrue(recorder.sample(pEast))

        pEast.vx = 1.75
        XCTAssertTrue(recorder.sample(pEast, gimbalPitchDegrees: -45))
        pEast.yaw = -25
        XCTAssertTrue(recorder.sample(pEast, gimbalPitchDegrees: -45))
        let points = recorder.stop(finalTelemetry: pEast, gimbalPitchDegrees: -45)
        XCTAssertEqual(points.count, 4)

        // Persist in temp directory and reload
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = RouteStore(directoryURL: tmpDir)
        let saved = SavedRoute(id: UUID(), name: "Vuelo Patio", createdAt: Date(), sourceFormat: "Grabada", waypoints: points)
        try store.save(saved)

        let reloaded = store.loadAll()
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded.first?.name, "Vuelo Patio")
        XCTAssertEqual(reloaded.first?.waypoints, points)

        // Export to KML and parse it back with MissionParser!
        let kmlURL = try store.exportKML(saved)
        let parsedBack = try MissionParser.parseFile(at: kmlURL)
        XCTAssertEqual(parsedBack.waypoints.count, 4)
        XCTAssertEqual(parsedBack.waypoints.map(\.gimbalPitchDegrees), [0, 0, -45, -45])
        XCTAssertEqual(parsedBack.waypoints.last?.targetYawDegrees, 335)
        XCTAssertEqual(parsedBack.waypoints.last?.speedMs, 1.75)
        XCTAssertEqual(parsedBack.waypoints.first?.longitude, p0.longitude)
    }

    @MainActor
    func testLogExporterWritesHeaderAndEntries() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let exporter = LogExporter(directoryURL: tmpDir)
        let entries = [
            LogEntry(timestamp: Date(), category: .mfi, text: "Sesión MFi abierta"),
            LogEntry(timestamp: Date(), category: .osd, text: "GPS OK"),
        ]
        let url = try exporter.writeExportFile(
            entries: entries,
            transportName: "DJI RC-N3 [com.dji.logiclink]",
            framing: .rclink,
            stats: TransportStats(bytesRead: 1024, framesDecoded: 12, osdFramesDecoded: 5, bytesQueued: 64, bytesWritten: 64),
            telemetry: .empty,
            seenCommands: ["0x03/0x43": 5]
        )
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.contains("PanchoControl Diagnostic Log"))
        XCTAssertTrue(content.contains("0x03/0x43: 5"))
        XCTAssertTrue(content.contains("[MFI] Sesión MFi abierta"))
        XCTAssertTrue(content.contains("[OSD] GPS OK"))
    }

    func testRealNeo2BatteryAndRCPhysicalSticks() {
        // Real 0x0D/0x02 payload from DJI Neo 2 hardware log: 7.995V, 78%
        let batPayload: [UInt8] = [
            0x00, 0x3B, 0x1F, 0x00, 0x00, 0x65, 0xFD, 0xFF, 0xFF, 0x67, 0x06,
            0x00, 0x00, 0x01, 0x05, 0x00, 0x00, 0x75, 0x01, 0x02, 0x4E, 0x00,
        ]
        let bat = BatteryStatus.decode(batPayload)
        XCTAssertEqual(bat?.percent, 78)
        XCTAssertEqual(bat?.voltageV ?? 0, 7.995, accuracy: 0.01)

        // Real 0x06/0x05 resting RC-N3 sticks (all 1024 = 0x0400)
        let neutralRC: [UInt8] = [0x00, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x04]
        XCTAssertFalse(RCPhysicalSticks.decode(neutralRC)!.isDeflected())

        // Deflected stick (1200)
        let movedRC: [UInt8] = [0xB0, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00, 0x04]
        XCTAssertTrue(RCPhysicalSticks.decode(movedRC)!.isDeflected())
    }

    func testMode0x1FAndSatellitesDecoding() {
        var payload = [UInt8](repeating: 0, count: 40)
        payload[30] = 0x1F // Neo 2 Hover / Vision mode
        payload[36] = 14   // 14 GPS satellites
        let decoded = OsdDecoder.decodeGeneral(payload)
        XCTAssertEqual(decoded?.flightModeName, "Hover / Visión")
        XCTAssertEqual(decoded?.gpsSatellites, 14)
    }

    func testMissionGeneratorsGridOrbitAndCableCam() {
        let grid = MissionGenerators.generateMappingGrid(
            centerLat: -37.4620, centerLon: -72.3324,
            widthMeters: 40, heightMeters: 30,
            altitudeMeters: 20, overlapPercent: 70, autoPhoto: true
        )
        XCTAssertGreaterThanOrEqual(grid.waypoints.count, 9)
        XCTAssertTrue(grid.waypoints.allSatisfy(\.capturePhoto))

        let orbit = MissionGenerators.generateOrbit(
            poiLat: -37.4620, poiLon: -72.3324,
            radiusMeters: 15, startAltitudeMeters: 10, endAltitudeMeters: 22,
            turns: 1.0, clockwise: true
        )
        XCTAssertEqual(orbit.sourceFormat, "Espiral POI")
        XCTAssertEqual(orbit.waypoints.first?.altitudeMeters ?? 0, 10.0, accuracy: 0.1)
        XCTAssertEqual(orbit.waypoints.last?.altitudeMeters ?? 0, 22.0, accuracy: 0.1)
        // First point is due North -> yaw toward POI should be ~180 deg (South)
        XCTAssertEqual(orbit.waypoints.first?.targetYawDegrees ?? 0, 180.0, accuracy: 1.0)

        let cable = MissionGenerators.generateCableCam(
            startLat: -37.4620, startLon: -72.3324, startAlt: 8,
            endLat: -37.4617, endLon: -72.3324, endAlt: 18,
            segments: 5, roundTrip: true, capturePhotos: true
        )
        XCTAssertEqual(cable.waypoints.count, 12)
        XCTAssertTrue(cable.waypoints.allSatisfy(\.capturePhoto))
    }

    // MARK: - Safety & Control Patches Tests

    func testPDControllerDampsApproachingVelocity() {
        let originLat = -37.4620
        let originLon = -72.3324
        let targetCoord = GeoMath.offsetCoordinate(lat: originLat, lon: originLon, northMeters: 3.0, eastMeters: 0.0)
        let wp = MissionWaypoint(index: 0, latitude: targetCoord.lat, longitude: targetCoord.lon, altitudeMeters: 12.0, speedMs: 2.0)
        let limits = SafetyLimits()

        // Stationary drone facing North (yaw = 0), 3m South of waypoint, 2m below target altitude
        let stationary = DroneTelemetry(
            latitude: originLat, longitude: originLon, relativeAltitude: 10.0,
            vx: 0.0, vy: 0.0, vz: 0.0,
            pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal", timestamp: Date()
        )
        // Same position, but approaching rapidly North (vx = +4.0 m/s) and climbing fast (vz = -3.0 m/s -> vUp = +3.0 m/s)
        let fastApproach = DroneTelemetry(
            latitude: originLat, longitude: originLon, relativeAltitude: 10.0,
            vx: 4.0, vy: 0.0, vz: -3.0,
            pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal", timestamp: Date()
        )

        let outStationary = WaypointGuidance.compute(telemetry: stationary, waypoint: wp, limits: limits)
        let outFast = WaypointGuidance.compute(telemetry: fastApproach, waypoint: wp, limits: limits)

        XCTAssertGreaterThan(outStationary.stick.pitch, outFast.stick.pitch, "D-term must brake forward pitch when approaching fast")
        XCTAssertGreaterThan(outStationary.stick.throttle, outFast.stick.throttle, "D-term must brake upward throttle when climbing fast (vz < 0)")
    }

    @MainActor
    func testStartMissionRejectsGroundedDrone() {
        let controller = PanchoController()
        let wp = MissionWaypoint(index: 0, latitude: -37.4620, longitude: -72.3324, altitudeMeters: 15.0)
        let plan = MissionPlan(name: "Test", sourceFormat: "KML", waypoints: [wp])

        let groundedTelemetry = DroneTelemetry(
            latitude: -37.4620, longitude: -72.3324, relativeAltitude: 0.2,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal", timestamp: Date()
        )
        controller.configureTestState(connected: true, telemetry: groundedTelemetry, mission: plan)
        controller.startMission()

        XCTAssertEqual(controller.missionState, .idle)
        XCTAssertNotNil(controller.lastMissionError)
        XCTAssertTrue(controller.lastMissionError?.contains("0.5 m") == true)

        // Also reject airborne drone if flight state is not in [0x06, 0x11, 0x1F]
        var invalidModeTelemetry = groundedTelemetry
        invalidModeTelemetry.relativeAltitude = 5.0
        invalidModeTelemetry.flightStateCode = 0x00 // Manual
        invalidModeTelemetry.flightModeName = "Manual"
        controller.configureTestState(connected: true, telemetry: invalidModeTelemetry, mission: plan)
        controller.startMission()

        XCTAssertEqual(controller.missionState, .idle)
        XCTAssertNotNil(controller.lastMissionError)
    }

    func testKMLWithPointAndLineStringDoesNotDuplicateWaypoints() throws {
        let kml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2">
          <Document>
            <Placemark>
              <name>Trayectoria visual</name>
              <LineString>
                <altitudeMode>relativeToGround</altitudeMode>
                <coordinates>-72.3324,-37.4620,15 -72.3320,-37.4620,15</coordinates>
              </LineString>
            </Placemark>
            <Placemark>
              <name>WP 1</name>
              <Point>
                <altitudeMode>relativeToGround</altitudeMode>
                <coordinates>-72.3324,-37.4620,15</coordinates>
              </Point>
            </Placemark>
            <Placemark>
              <name>WP 1 duplicado consecutivo</name>
              <Point>
                <altitudeMode>relativeToGround</altitudeMode>
                <coordinates>-72.3324,-37.4620,15</coordinates>
              </Point>
            </Placemark>
            <Placemark>
              <name>WP 2</name>
              <Point>
                <altitudeMode>relativeToGround</altitudeMode>
                <coordinates>-72.3320,-37.4620,15</coordinates>
              </Point>
            </Placemark>
          </Document>
        </kml>
        """
        let plan = try MissionParser.parseKML(data: Data(kml.utf8), name: "NoDupes")
        XCTAssertEqual(plan.waypoints.count, 2, "Must use only <Point> waypoints and deduplicate consecutive duplicates")
        XCTAssertFalse(plan.hasAbsoluteAltitudeWarning)
    }

    @MainActor
    func testKMLAbsoluteAltitudeTriggersAMSLWarningAndBlocksStart() throws {
        let amslKML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2">
          <Document>
            <Placemark>
              <name>Cerro</name>
              <Point>
                <altitudeMode>absolute</altitudeMode>
                <coordinates>-72.3324,-37.4620,500</coordinates>
              </Point>
            </Placemark>
          </Document>
        </kml>
        """
        let plan = try MissionParser.parseKML(data: Data(amslKML.utf8), name: "AMSLTest")
        XCTAssertEqual(plan.altitudeMode, .absolute)
        XCTAssertTrue(plan.hasAbsoluteAltitudeWarning)
        XCTAssertNotNil(plan.altitudeWarningMessage)

        let controller = PanchoController()
        let airborne = DroneTelemetry(
            latitude: -37.4620, longitude: -72.3324, relativeAltitude: 5.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal", timestamp: Date()
        )
        controller.configureTestState(connected: true, telemetry: airborne, mission: plan)
        controller.startMission()
        XCTAssertEqual(controller.missionState, .idle, "AMSL mission must be blocked from starting")

        // Applying safe relative altitude clears the warning
        controller.applySafeRelativeAltitude(15.0)
        XCTAssertEqual(controller.mission?.hasAbsoluteAltitudeWarning, false)
        XCTAssertEqual(controller.mission?.waypoints.first?.altitudeMeters, 15.0)
    }

    @MainActor
    func testApplyLaunchOptionsOverridesAltitudeSpeedAndPhotos() {
        let controller = PanchoController()
        let wp1 = MissionWaypoint(index: 0, latitude: -37.4620, longitude: -72.3324, altitudeMeters: 500.0, speedMs: 4.0)
        let wp2 = MissionWaypoint(index: 1, latitude: -37.4618, longitude: -72.3324, altitudeMeters: 500.0, speedMs: 4.0)
        let plan = MissionPlan(
            name: "KMZ AMSL",
            sourceFormat: "KMZ",
            waypoints: [wp1, wp2],
            altitudeMode: .absolute,
            hasAbsoluteAltitudeWarning: true,
            altitudeWarningMessage: "AMSL"
        )
        controller.configureTestState(connected: true, telemetry: .empty, mission: plan)

        let opts = MissionLaunchOptions(
            overrideAltitude: true,
            fixedAltitudeMeters: 22.0,
            overrideSpeed: true,
            fixedSpeedMs: 1.5,
            capturePhotoAtEveryWaypoint: true,
            maxStickScale: 0.35,
            finishAction: .returnHome
        )
        controller.applyLaunchOptions(opts)

        XCTAssertEqual(controller.mission?.hasAbsoluteAltitudeWarning, false)
        XCTAssertEqual(controller.mission?.waypoints.map(\.altitudeMeters), [22.0, 22.0])
        XCTAssertEqual(controller.mission?.waypoints.map(\.speedMs), [1.5, 1.5])
        XCTAssertTrue(controller.mission?.waypoints.allSatisfy(\.capturePhoto) == true)
        XCTAssertEqual(controller.safety.maxStickScale, 0.35, accuracy: 0.001)
        XCTAssertEqual(controller.safety.finishAction, .returnHome)
    }

    // MARK: - Helpers

    private func writeInt16LE(_ b: inout [UInt8], offset: Int, value: Int16) {
        let u = UInt16(bitPattern: value)
        b[offset] = UInt8(u & 0xFF)
        b[offset + 1] = UInt8((u >> 8) & 0xFF)
    }

    private func writeDoubleLE(_ b: inout [UInt8], offset: Int, value: Double) {
        let bits = value.bitPattern
        for i in 0..<8 {
            b[offset + i] = UInt8((bits >> UInt64(i * 8)) & 0xFF)
        }
    }

    /// Builds a minimal valid Stored ZIP archive with one entry for testing ZipReader + KMZParser.
    private func buildStoredZip(path: String, content: Data) -> Data {
        let nameBytes = [UInt8](path.utf8)
        let contentBytes = [UInt8](content)
        var out = Data()

        // Local file header
        out.append(contentsOf: u32LE(0x0403_4B50))
        out.append(contentsOf: u16LE(20)) // version
        out.append(contentsOf: u16LE(0))  // flags
        out.append(contentsOf: u16LE(0))  // method: stored
        out.append(contentsOf: u16LE(0))  // mod time
        out.append(contentsOf: u16LE(0))  // mod date
        out.append(contentsOf: u32LE(0))  // crc32 (unused by reader)
        out.append(contentsOf: u32LE(UInt32(contentBytes.count)))
        out.append(contentsOf: u32LE(UInt32(contentBytes.count)))
        out.append(contentsOf: u16LE(UInt16(nameBytes.count)))
        out.append(contentsOf: u16LE(0))  // extra len
        out.append(contentsOf: nameBytes)
        out.append(contentsOf: contentBytes)

        let cdOffset = UInt32(out.count)
        // Central directory header
        out.append(contentsOf: u32LE(0x0201_4B50))
        out.append(contentsOf: u16LE(20)) // version made by
        out.append(contentsOf: u16LE(20)) // version needed
        out.append(contentsOf: u16LE(0))  // flags
        out.append(contentsOf: u16LE(0))  // method: stored
        out.append(contentsOf: u16LE(0))  // mod time
        out.append(contentsOf: u16LE(0))  // mod date
        out.append(contentsOf: u32LE(0))  // crc32
        out.append(contentsOf: u32LE(UInt32(contentBytes.count)))
        out.append(contentsOf: u32LE(UInt32(contentBytes.count)))
        out.append(contentsOf: u16LE(UInt16(nameBytes.count)))
        out.append(contentsOf: u16LE(0))  // extra
        out.append(contentsOf: u16LE(0))  // comment
        out.append(contentsOf: u16LE(0))  // disk
        out.append(contentsOf: u16LE(0))  // int attr
        out.append(contentsOf: u32LE(0))  // ext attr
        out.append(contentsOf: u32LE(0))  // local header offset
        out.append(contentsOf: nameBytes)

        let cdSize = UInt32(out.count) - cdOffset
        // End of central directory
        out.append(contentsOf: u32LE(0x0605_4B50))
        out.append(contentsOf: u16LE(0)) // disk
        out.append(contentsOf: u16LE(0)) // cd disk
        out.append(contentsOf: u16LE(1)) // entries on disk
        out.append(contentsOf: u16LE(1)) // total entries
        out.append(contentsOf: u32LE(cdSize))
        out.append(contentsOf: u32LE(cdOffset))
        out.append(contentsOf: u16LE(0)) // comment len
        return out
    }

    // MARK: - Visual Block Route Editor Tests

    func testRouteBlockCodecRoundTripAndPhotoScript() throws {
        let original: [RouteBlock] = [
            RouteBlock(type: .speed, value: 2.5),
            RouteBlock(type: .up, value: 6),
            RouteBlock(type: .forward, value: 15),
            RouteBlock(type: .photo),
            RouteBlock(type: .turnLeft, value: 90),
            RouteBlock(type: .right, value: 10),
            RouteBlock(type: .wait, value: 2.5),
            RouteBlock(type: .down, value: 3),
        ]

        let script = RouteBlockCodec.toScript(original)
        XCTAssertTrue(script.contains("GIRAR -90"))
        XCTAssertTrue(script.contains("FOTO"))

        let decoded = RouteBlockCodec.fromScript(script)
        XCTAssertEqual(decoded.count, original.count)
        for (a, b) in zip(original, decoded) {
            XCTAssertEqual(a.type, b.type)
            XCTAssertEqual(a.value, b.value, accuracy: 0.05)
        }

        let plan = try MissionParser.parseRelativeScript(
            script,
            name: "Bloques Test",
            originLat: -33.4489,
            originLon: -70.6693,
            originAlt: 5.0,
            originHeading: 0.0
        )
        XCTAssertEqual(plan.waypoints.filter(\.capturePhoto).count, 1)
        XCTAssertGreaterThan(plan.totalDistanceMeters, 24.0)
    }

    func testCentimeterMovementsRecordVideoAndIfDetectAIBlocks() throws {
        let blocks: [RouteBlock] = [
            RouteBlock(type: .up, value: 0.5, distanceUnit: .centimeters),
            RouteBlock(type: .forward, value: 0.5, distanceUnit: .centimeters),
            RouteBlock(type: .recordVideo, value: 8),
            RouteBlock(type: .ifDetectAI, value: 6, aiTarget: .person, aiAction: .markPinAndPhoto),
            RouteBlock(type: .photo),
        ]
        XCTAssertEqual(blocks[0].formattedValue, "50 cm")
        XCTAssertEqual(blocks[1].formattedValue, "50 cm")

        let script = RouteBlockCodec.toScript(blocks)
        XCTAssertTrue(script.contains("SUBIR 50CM"))
        XCTAssertTrue(script.contains("ADELANTE 50CM"))
        XCTAssertTrue(script.contains("GRABAR 8"))
        XCTAssertTrue(script.contains("SI_IA PERSONA PIN_FOTO 6"))

        let decoded = RouteBlockCodec.fromScript(script)
        XCTAssertEqual(decoded.count, 5)
        XCTAssertEqual(decoded[0].distanceUnit, .centimeters)
        XCTAssertEqual(decoded[0].value, 0.5, accuracy: 0.001)
        XCTAssertEqual(decoded[2].type, .recordVideo)
        XCTAssertEqual(decoded[2].value, 8.0, accuracy: 0.01)
        XCTAssertEqual(decoded[3].type, .ifDetectAI)
        XCTAssertEqual(decoded[3].aiTarget, .person)
        XCTAssertEqual(decoded[3].aiAction, .markPinAndPhoto)

        let plan = try MissionParser.parseRelativeScript(
            script,
            name: "Precision + IA",
            originLat: -37.4620,
            originLon: -72.3324,
            originAlt: 2.0,
            originHeading: 0.0
        )
        XCTAssertEqual(plan.totalDistanceMeters, 0.5, accuracy: 0.05)
        XCTAssertEqual(plan.waypoints[2].recordVideoSeconds, 8.0, accuracy: 0.01)
        XCTAssertEqual(plan.waypoints[3].aiTriggerTarget, "PERSONA")
        XCTAssertEqual(plan.waypoints[3].aiTriggerAction, "PIN_FOTO")
        XCTAssertEqual(plan.waypoints[3].aiScanSeconds, 6.0, accuracy: 0.01)
        XCTAssertEqual(plan.relativeSteps.count, 5)
    }

    func testLosslessKMZEditorPreservesUntouchedMetadataAndAuxiliaryZipFiles() throws {
        let wpml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2" xmlns:wpml="http://www.dji.com/wpmz/1.0.2">
          <Document>
            <wpml:missionConfig>
              <wpml:flyToWaylineMode>safely</wpml:flyToWaylineMode>
              <wpml:finishAction>goHome</wpml:finishAction>
            </wpml:missionConfig>
            <Folder>
              <Placemark>
                <name>WP 1</name>
                <Point><coordinates>-72.3324000,-37.4620000</coordinates></Point>
                <wpml:index>0</wpml:index>
                <wpml:executeHeight>20.0</wpml:executeHeight>
                <wpml:waypointSpeed>3.0</wpml:waypointSpeed>
                <wpml:actionGroup>
                  <wpml:actionGroupId>1</wpml:actionGroupId>
                  <wpml:action><wpml:actionActuatorFunc>takePhoto</wpml:actionActuatorFunc></wpml:action>
                </wpml:actionGroup>
              </Placemark>
              <Placemark>
                <name>WP 2</name>
                <Point><coordinates>-72.3320000,-37.4620000</coordinates></Point>
                <wpml:index>1</wpml:index>
                <wpml:executeHeight>25.0</wpml:executeHeight>
                <wpml:waypointSpeed>3.5</wpml:waypointSpeed>
                <wpml:gimbalPitchRotateAngle>-45.0</wpml:gimbalPitchRotateAngle>
                <ExtendedData><Data name="custom"><value>KEEP_ME</value></Data></ExtendedData>
              </Placemark>
            </Folder>
          </Document>
        </kml>
        """
        let extraBinary = Data([0x89, 0x50, 0x4E, 0x47, 0xDE, 0xAD, 0xBE, 0xEF])
        let archive = ZipWriter.createArchive(entries: [
            ZipReader.Entry(path: "wpmz/waylines.wpml", data: Data(wpml.utf8)),
            ZipReader.Entry(path: "wpmz/res/icon.png", data: extraBinary),
        ])

        var doc = try KMZEditableDocument.load(data: archive, fileName: "campo.kmz")
        XCTAssertEqual(doc.waypoints.count, 2)
        XCTAssertFalse(doc.hasAnyChanges)
        // Untouched XML must be byte-for-byte identical
        XCTAssertEqual(doc.serializePrimaryXML(), wpml)

        // Modify ONLY WP 2 altitude -> WP 1, actionGroup, gimbalPitch, ExtendedData, and icon.png must remain untouched
        doc.updateAltitude(id: doc.waypoints[1].id, meters: 32.5)
        XCTAssertEqual(doc.modifiedCount, 1)

        let exportedData = doc.exportData()
        let outEntries = try ZipReader.extractAll(from: exportedData)
        XCTAssertEqual(outEntries.count, 2)
        let outIcon = outEntries.first(where: { $0.path == "wpmz/res/icon.png" })?.data
        XCTAssertEqual(outIcon, extraBinary, "Auxiliary ZIP files must be preserved byte-for-byte")

        let outWPML = String(data: outEntries.first(where: { $0.path == "wpmz/waylines.wpml" })!.data, encoding: .utf8)!
        XCTAssertTrue(outWPML.contains("<wpml:actionActuatorFunc>takePhoto</wpml:actionActuatorFunc>"))
        XCTAssertTrue(outWPML.contains("<value>KEEP_ME</value>"))
        XCTAssertTrue(outWPML.contains("<wpml:gimbalPitchRotateAngle>-45.0</wpml:gimbalPitchRotateAngle>"))
        XCTAssertTrue(outWPML.contains("<wpml:executeHeight>32.50</wpml:executeHeight>"))
        XCTAssertTrue(outWPML.contains("<wpml:executeHeight>20.0</wpml:executeHeight>"), "Untouched WP 1 must not be reformatted")
    }

    func testSRTTelemetryWriterGimbalFrameAndFlightProfiles() throws {
        // 1. SRT telemetry sidecar generation
        let videoURL = FileManager.default.temporaryDirectory.appendingPathComponent("Neo2_Test_\(UUID().uuidString).mp4")
        let srt = SRTTelemetryWriter()
        srt.start(forVideoURL: videoURL)
        let telem = DroneTelemetry(
            latitude: -37.4620, longitude: -72.3324, relativeAltitude: 12.5,
            vx: 1.5, vy: 0.0, vz: 0.0, pitch: 0, roll: 0, yaw: 90,
            flightStateCode: 0x2B, flightModeName: "Vuelo Normal (Neo 2)",
            gpsSatellites: 16, batteryPercent: 68, timestamp: Date()
        )
        srt.append(telemetry: telem, distanceToHomeMeters: 22.0)
        let srtURL = srt.finish()
        XCTAssertNotNil(srtURL)
        let text = try String(contentsOf: srtURL!, encoding: .utf8)
        XCTAssertTrue(text.contains("00:00:00,000 -->"))
        XCTAssertTrue(text.contains("ALT: 12.5m"))
        XCTAssertTrue(text.contains("BAT: 68%"))
        XCTAssertTrue(text.contains("SAT: 16"))

        // 2. Gimbal Pitch DUML frame encoding (-45 deg -> -450 tenths LE)
        let gimbalFrame = FlightControlPackets.gimbalPitchFrame(degrees: -45.0)
        XCTAssertEqual(gimbalFrame.receiver, 0x04)
        XCTAssertEqual(gimbalFrame.cmdSet, 0x04)
        XCTAssertEqual(gimbalFrame.cmdId, 0x01)
        XCTAssertEqual(gimbalFrame.payload.count, 8)
        let pitchRaw = Int16(bitPattern: UInt16(gimbalFrame.payload[0]) | (UInt16(gimbalFrame.payload[1]) << 8))
        XCTAssertEqual(pitchRaw, -450)

        // 3. Flight profiles adjust PID wind gains
        var ctrl = FlightGuidanceController()
        ctrl.applyProfile(.indoorSmooth)
        let indoorI = ctrl.maxHorizIntegralStick
        ctrl.applyProfile(.windyOutdoor)
        XCTAssertGreaterThan(ctrl.maxHorizIntegralStick, indoorI)
        XCTAssertGreaterThan(ctrl.kiHoriz, 0.03)
    }

    func testGoogleEarthPolygonKMLIgnoresLookAtAbsoluteAndUsesSafeDefaultAltitude() throws {
        let googleEarthKML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2">
          <Document>
            <Placemark>
              <name>Polígono sin título</name>
              <LookAt>
                <longitude>-72.3329</longitude>
                <latitude>-37.4622</latitude>
                <altitude>142.0</altitude>
                <altitudeMode>absolute</altitudeMode>
              </LookAt>
              <Polygon>
                <outerBoundaryIs>
                  <LinearRing>
                    <coordinates>
                      -72.332198,-37.461969,0 -72.332568,-37.461518,0 -72.334273,-37.461873,0 -72.332198,-37.461969,0
                    </coordinates>
                  </LinearRing>
                </outerBoundaryIs>
              </Polygon>
            </Placemark>
          </Document>
        </kml>
        """
        let plan = try MissionParser.parseKML(data: Data(googleEarthKML.utf8), name: "Poligono")
        XCTAssertEqual(plan.waypoints.count, 4)
        XCTAssertFalse(plan.hasAbsoluteAltitudeWarning, "LookAt altitudeMode=absolute must not trigger AMSL warning")
        XCTAssertEqual(plan.waypoints[0].altitudeMeters, 15.0, accuracy: 0.01, "Google Earth 0m polygon vertices must default to safe 15m relative altitude")
        XCTAssertEqual(plan.waypoints[0].label, "WP 1")
    }

    func testRouteBlockSimulatorSquareGeometry() {
        let square: [RouteBlock] = [
            RouteBlock(type: .up, value: 10),
            RouteBlock(type: .forward, value: 20),
            RouteBlock(type: .turnRight, value: 90),
            RouteBlock(type: .forward, value: 20),
            RouteBlock(type: .turnRight, value: 90),
            RouteBlock(type: .forward, value: 20),
            RouteBlock(type: .turnRight, value: 90),
            RouteBlock(type: .forward, value: 20),
            RouteBlock(type: .photo),
        ]

        let sim = RouteBlockSimulator.simulate(square, startAltitude: 5.0)
        XCTAssertEqual(sim.totalDistanceMeters, 80.0, accuracy: 0.01)
        XCTAssertEqual(sim.maxAltitudeMeters, 15.0, accuracy: 0.01)
        XCTAssertEqual(sim.photoCount, 1)
        let last = sim.points.last!
        XCTAssertEqual(last.x, 0.0, accuracy: 0.01)
        XCTAssertEqual(last.y, 0.0, accuracy: 0.01)
    }

    // MARK: - Pre-Flight GPS, No-GPS Blocks & Off-Origin Tests

    @MainActor
    func testRelativeBlockMissionStartsWithoutGPSWhileGPSMissionBlocks() throws {
        let script = """
        SUBIR 3
        ADELANTE 5
        GIRAR 90
        ESPERAR 1
        """
        let blockPlan = try MissionParser.parseRelativeScript(
            script,
            name: "Bloques Indoor",
            originLat: -33.4489,
            originLon: -70.6693,
            originAlt: 2.0,
            originHeading: 0.0
        )
        XCTAssertTrue(blockPlan.supportsNoGPSExecution)
        XCTAssertEqual(blockPlan.relativeSteps.count, 4)

        let noGPSTelemetry = DroneTelemetry(
            latitude: 0.0, longitude: 0.0, relativeAltitude: 1.5,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x1F, flightModeName: "Hover / Visión",
            gpsSatellites: 0, timestamp: Date()
        )
        let controller = PanchoController()
        controller.configureTestState(connected: true, telemetry: noGPSTelemetry, mission: blockPlan)
        controller.startMission()

        XCTAssertEqual(controller.missionState, .running, "Relative block mission must run without GPS")
        XCTAssertTrue(controller.isRunningRelativeNoGPS)
        controller.emergencyStop(reason: "Test cleanup")

        // A GPS KML mission must be blocked without GPS AND blocked with < 8 satellites
        let gpsPlan = MissionPlan(
            name: "KMZ Outdoor",
            sourceFormat: "KMZ",
            waypoints: [MissionWaypoint(index: 0, latitude: -37.4620, longitude: -72.3324, altitudeMeters: 10.0)]
        )
        XCTAssertFalse(gpsPlan.supportsNoGPSExecution)
        controller.configureTestState(connected: true, telemetry: noGPSTelemetry, mission: gpsPlan)
        controller.startMission()
        XCTAssertEqual(controller.missionState, .idle, "GPS mission must be blocked without GPS")

        var weakGPSTelemetry = noGPSTelemetry
        weakGPSTelemetry.latitude = -37.4620
        weakGPSTelemetry.longitude = -72.3324
        weakGPSTelemetry.gpsSatellites = 5
        controller.configureTestState(connected: true, telemetry: weakGPSTelemetry, mission: gpsPlan)
        controller.startMission()
        XCTAssertEqual(controller.missionState, .idle, "GPS mission must be blocked with < 8 satellites")
        XCTAssertTrue(controller.lastMissionError?.contains("satélites") == true)
    }

    @MainActor
    func testOffOriginMissionBlockedAndRelocatedPreservesGeometry() {
        let wp1 = MissionWaypoint(index: 0, latitude: -37.4620, longitude: -72.3324, altitudeMeters: 15.0, label: "WP 1")
        let wp2Coord = GeoMath.offsetCoordinate(lat: wp1.latitude, lon: wp1.longitude, northMeters: 0.0, eastMeters: 25.0)
        let wp2 = MissionWaypoint(index: 1, latitude: wp2Coord.lat, longitude: wp2Coord.lon, altitudeMeters: 15.0, label: "WP 2")
        let plan = MissionPlan(name: "Lejana", sourceFormat: "KMZ", waypoints: [wp1, wp2])

        // Drone is ~300 m away from WP 1 (custom geofence = 150 m)
        let droneCoord = GeoMath.offsetCoordinate(lat: wp1.latitude, lon: wp1.longitude, northMeters: 300.0, eastMeters: 0.0)
        let droneTelemetry = DroneTelemetry(
            latitude: droneCoord.lat, longitude: droneCoord.lon, relativeAltitude: 10.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal",
            gpsSatellites: 14, timestamp: Date()
        )
        let controller = PanchoController()
        controller.configureTestState(connected: true, telemetry: droneTelemetry, mission: plan)
        controller.safety.maxDistanceFromHomeMeters = 150
        controller.startMission()

        XCTAssertEqual(controller.missionState, .idle, "Entry WP outside geofence must block mission start")
        XCTAssertTrue(controller.lastMissionError?.contains("geovalla") == true)

        // Relocate mission to drone position -> WP 1 aligns with drone, WP 2 stays 25 m East
        controller.relocateMissionToDrone()
        guard let relocated = controller.mission else {
            XCTFail("Mission should remain loaded after relocation")
            return
        }
        let distToWP1 = GeoMath.distanceMeters(
            fromLat: droneTelemetry.latitude, fromLon: droneTelemetry.longitude,
            toLat: relocated.waypoints[0].latitude, toLon: relocated.waypoints[0].longitude
        )
        let legDistance = GeoMath.distanceMeters(
            fromLat: relocated.waypoints[0].latitude, fromLon: relocated.waypoints[0].longitude,
            toLat: relocated.waypoints[1].latitude, toLon: relocated.waypoints[1].longitude
        )
        XCTAssertLessThan(distToWP1, 0.5)
        XCTAssertEqual(legDistance, 25.0, accuracy: 0.5)
    }

    @MainActor
    func testSafeClimbFirstApproachesVerticallyWithoutRenumberingRemoteEntry() {
        let droneLat = -37.4620
        let droneLon = -72.3324
        let targetCoord = GeoMath.offsetCoordinate(lat: droneLat, lon: droneLon, northMeters: 21.2, eastMeters: 21.2)
        let wp1 = MissionWaypoint(index: 0, latitude: targetCoord.lat, longitude: targetCoord.lon, altitudeMeters: 20.0, label: "WP 1")
        let plan = MissionPlan(name: "Approach Test", sourceFormat: "KMZ", waypoints: [wp1])

        let droneTelemetry = DroneTelemetry(
            latitude: droneLat, longitude: droneLon, relativeAltitude: 3.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal",
            gpsSatellites: 12, timestamp: Date()
        )
        let controller = PanchoController()
        controller.safeClimbFirstEnabled = true
        controller.configureTestState(connected: true, telemetry: droneTelemetry, mission: plan)
        controller.startMission()

        XCTAssertEqual(controller.missionState, .running)
        XCTAssertEqual(controller.mission, plan)
        XCTAssertEqual(controller.activeWaypointIndex, 0)
        XCTAssertEqual(controller.approachWaypoint?.label, "Ascenso seguro")
        XCTAssertEqual(controller.approachWaypoint?.altitudeMeters ?? 0, 20.0, accuracy: 0.1)
        let climbDist = GeoMath.distanceMeters(
            fromLat: droneLat, fromLon: droneLon,
            toLat: controller.approachWaypoint?.latitude ?? 0,
            toLon: controller.approachWaypoint?.longitude ?? 0
        )
        XCTAssertLessThan(climbDist, 0.5, "Climb-First waypoint must be directly above the drone's current GPS")
        controller.emergencyStop(reason: "Test cleanup")
    }

    @MainActor
    func testNearestEntryModeSelectsClosestWaypoint() {
        let wp1 = MissionWaypoint(index: 0, latitude: -37.4620, longitude: -72.3324, altitudeMeters: 15.0, label: "WP 1")
        let c2 = GeoMath.offsetCoordinate(lat: wp1.latitude, lon: wp1.longitude, northMeters: 0.0, eastMeters: 40.0)
        let wp2 = MissionWaypoint(index: 1, latitude: c2.lat, longitude: c2.lon, altitudeMeters: 15.0, label: "WP 2")
        let c3 = GeoMath.offsetCoordinate(lat: wp1.latitude, lon: wp1.longitude, northMeters: 0.0, eastMeters: 80.0)
        let wp3 = MissionWaypoint(index: 2, latitude: c3.lat, longitude: c3.lon, altitudeMeters: 15.0, label: "WP 3")
        let plan = MissionPlan(name: "Multi WP", sourceFormat: "KMZ", waypoints: [wp1, wp2, wp3])

        let nearWP2 = DroneTelemetry(
            latitude: c2.lat, longitude: c2.lon, relativeAltitude: 10.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal",
            gpsSatellites: 15, timestamp: Date()
        )
        let controller = PanchoController()
        controller.configureTestState(connected: true, telemetry: nearWP2, mission: plan)
        var opts = MissionLaunchOptions()
        opts.entryMode = .nearestWaypoint
        controller.applyLaunchOptions(opts)

        XCTAssertEqual(controller.activeWaypointIndex, 1, "Nearest entry mode must select WP 2 (index 1)")
    }

    // MARK: - Flight Core: PID Wind Anti-Windup, Pure Pursuit, Glitch Filter, Failsafes & SIL

    func testTelemetrySanityFilterRejectsGPSAndAltitudeGlitches() {
        var filter = TelemetrySanityFilter()
        let t0 = Date()
        let base = DroneTelemetry(
            latitude: -37.4620, longitude: -72.3324, relativeAltitude: 10.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal",
            gpsSatellites: 14, timestamp: t0
        )
        let r0 = filter.filter(base)
        XCTAssertFalse(r0.wasGlitch)

        // Inject a 120 m GPS teleport glitch 50 ms later
        let far = GeoMath.offsetCoordinate(lat: base.latitude, lon: base.longitude, northMeters: 120.0, eastMeters: 0.0)
        var gpsGlitch = base
        gpsGlitch.latitude = far.lat
        gpsGlitch.longitude = far.lon
        gpsGlitch.timestamp = t0.addingTimeInterval(0.05)

        let r1 = filter.filter(gpsGlitch)
        XCTAssertTrue(r1.wasGlitch, "120 m jump in 50 ms must be rejected as GPS glitch")
        XCTAssertEqual(r1.telemetry.latitude, base.latitude, accuracy: 1e-7)
        XCTAssertEqual(filter.rejectedGlitchCount, 1)

        // Inject a 20 m baro altitude spike 50 ms later
        var altGlitch = base
        altGlitch.relativeAltitude = 30.0
        altGlitch.timestamp = t0.addingTimeInterval(0.10)
        let r2 = filter.filter(altGlitch)
        XCTAssertTrue(r2.wasGlitch, "20 m altitude spike in 50 ms must be rejected")
        XCTAssertEqual(r2.telemetry.relativeAltitude, 10.0, accuracy: 0.01)

        // Re-reading the exact same timestamp at 20 Hz must NOT count as another glitch
        let r2Repeat = filter.filter(altGlitch)
        XCTAssertFalse(r2Repeat.wasGlitch)
        XCTAssertEqual(filter.rejectedGlitchCount, 2)
    }

    @MainActor
    func testNeo2FlightMode0x2BAllowsMissionStart() {
        let wp = MissionWaypoint(index: 0, latitude: -37.461974, longitude: -72.332318, altitudeMeters: 6.0)
        let plan = MissionPlan(name: "Grabada Neo 2", sourceFormat: "Grabada", waypoints: [wp])
        let neo2Hover = DroneTelemetry(
            latitude: -37.461974, longitude: -72.332318, relativeAltitude: 1.1,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 246,
            flightStateCode: 0x2B, flightModeName: "Vuelo Normal (Neo 2)",
            gpsSatellites: 16, batteryPercent: 43, timestamp: Date()
        )
        let controller = PanchoController()
        controller.configureTestState(connected: true, telemetry: neo2Hover, mission: plan)
        controller.startMission()
        XCTAssertEqual(controller.missionState, .running, "Neo 2 normal flight state 0x2B must allow mission start")
        controller.emergencyStop(reason: "Test cleanup")
    }

    func testFlightGuidanceControllerCompensatesWindAndTracksLineWithHysteresis() {
        var guidance = FlightGuidanceController()
        let startLat = -37.4620
        let startLon = -72.3324
        let wpPrev = MissionWaypoint(index: 0, latitude: startLat, longitude: startLon, altitudeMeters: 15.0)
        let targetCoord = GeoMath.offsetCoordinate(lat: startLat, lon: startLon, northMeters: 15.0, eastMeters: 0.0)
        let wpTarget = MissionWaypoint(index: 1, latitude: targetCoord.lat, longitude: targetCoord.lon, altitudeMeters: 15.0)

        var limits = SafetyLimits()
        limits.maxStickScale = 0.50
        limits.arrivalRadiusMeters = 1.5

        // Simulate closed-loop 20 Hz flight with constant 1.2 m/s South headwind and 0.6 m/s West crosswind
        var lat = startLat
        var lon = startLon
        var alt = 15.0
        var vx = 0.0
        var vy = 0.0
        var vz = 0.0
        let windN = -1.2
        let windE = -0.6
        var reached = false
        var maxStickStep = 0.0
        var prevStick = StickInput.neutral
        var maxAbsCrossTrack = 0.0

        for _ in 0..<320 { // up to 16 seconds at 20 Hz
            let telem = DroneTelemetry(
                latitude: lat, longitude: lon, relativeAltitude: alt,
                vx: vx, vy: vy, vz: vz, pitch: 0, roll: 0, yaw: 0,
                flightStateCode: 0x06, flightModeName: "GPS Normal",
                gpsSatellites: 14, timestamp: Date()
            )
            let out = guidance.step(telemetry: telem, target: wpTarget, previous: wpPrev, limits: limits, dt: 0.05)
            maxStickStep = max(maxStickStep, abs(out.smoothedStick.pitch - prevStick.pitch))
            maxAbsCrossTrack = max(maxAbsCrossTrack, abs(out.crossTrackErrorMeters))
            prevStick = out.smoothedStick

            if out.reached {
                reached = true
                break
            }

            // Simple first-order drone kinematics with inertia + constant wind
            let cmdVn = out.smoothedStick.pitch * 6.0 + windN
            let cmdVe = out.smoothedStick.roll * 6.0 + windE
            let cmdVd = -out.smoothedStick.throttle * 2.5
            vx += (cmdVn - vx) * 0.25
            vy += (cmdVe - vy) * 0.25
            vz += (cmdVd - vz) * 0.25
            let next = GeoMath.offsetCoordinate(lat: lat, lon: lon, northMeters: vx * 0.05, eastMeters: vy * 0.05)
            lat = next.lat
            lon = next.lon
            alt += (-vz) * 0.05
        }

        XCTAssertTrue(reached, "PID with wind anti-windup must converge and satisfy arrival dwell under constant wind")
        XCTAssertLessThanOrEqual(maxStickStep, guidance.maxHorizSlewPerTick + 0.001, "Slew-rate limiter must bound per-tick stick changes")
        XCTAssertLessThan(maxAbsCrossTrack, 3.0, "Pure Pursuit / Cross-Track must keep lateral drift bounded")
    }

    func testSafetySupervisorTieredFailsafes() {
        var sup = SafetySupervisor()
        let limits = SafetyLimits()
        let home = CLLocationCoordinate2D(latitude: -37.4620, longitude: -72.3324)
        let farFromHome = GeoMath.offsetCoordinate(lat: home.latitude, lon: home.longitude, northMeters: 40.0, eastMeters: 0.0)
        let t0 = Date()

        // 1. Transient GPS loss (< 2.5 s) -> pauseHover (does NOT abort mission)
        let lostGPS = DroneTelemetry(
            latitude: 0, longitude: 0, relativeAltitude: 10.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal",
            gpsSatellites: 2, batteryPercent: 60, timestamp: t0
        )
        let d1 = sup.evaluate(
            telemetry: lostGPS, safety: limits, homeCoordinate: home,
            isRunningRelativeNoGPS: false, physicalStickDeflected: false,
            initialFlightStateCode: 0x06, linkDisconnectedReason: nil, now: t0
        )
        if case .pauseHover = d1 {} else {
            XCTFail("Expected .pauseHover on brief GPS loss, got \(d1)")
        }

        // 2. Sustained GPS loss (>= 2.5 s) -> emergencyStop
        var lostGPSLater = lostGPS
        lostGPSLater.timestamp = t0.addingTimeInterval(3.0)
        let d2 = sup.evaluate(
            telemetry: lostGPSLater, safety: limits, homeCoordinate: home,
            isRunningRelativeNoGPS: false, physicalStickDeflected: false,
            initialFlightStateCode: 0x06, linkDisconnectedReason: nil, now: t0.addingTimeInterval(3.0)
        )
        if case .emergencyStop = d2 {} else {
            XCTFail("Expected .emergencyStop on sustained GPS loss, got \(d2)")
        }

        // 3. Critical battery (<= 15%) far from Home (> 15 m) -> native FC RTH
        sup.reset()
        let lowBatFar = DroneTelemetry(
            latitude: farFromHome.lat, longitude: farFromHome.lon, relativeAltitude: 15.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal",
            gpsSatellites: 14, batteryPercent: 14, timestamp: t0
        )
        let d3 = sup.evaluate(
            telemetry: lowBatFar, safety: limits, homeCoordinate: home,
            isRunningRelativeNoGPS: false, physicalStickDeflected: false,
            initialFlightStateCode: 0x06, linkDisconnectedReason: nil, now: t0
        )
        if case .nativeRTH = d3 {} else {
            XCTFail("Expected .nativeRTH on critical battery far from Home, got \(d3)")
        }

        // 4. Instant MFi disconnect callback -> emergencyStop
        let d4 = sup.evaluate(
            telemetry: lowBatFar, safety: limits, homeCoordinate: home,
            isRunningRelativeNoGPS: false, physicalStickDeflected: false,
            initialFlightStateCode: 0x06, linkDisconnectedReason: "Stream MFi cerrado", now: t0
        )
        if case .emergencyStop = d4 {} else {
            XCTFail("Expected immediate .emergencyStop on MFi disconnect, got \(d4)")
        }
    }

    func testKilometerLegLimitIsIndependentOfHomeRadiusAndSelectedEntry() {
        let lat = -33.0
        let lon = -70.0
        func waypoint(_ i: Int, _ north: Double) -> MissionWaypoint {
            let c = GeoMath.offsetCoordinate(lat: lat, lon: lon, northMeters: north, eastMeters: 0)
            return MissionWaypoint(index: i, latitude: c.lat, longitude: c.lon, altitudeMeters: 10)
        }
        let first = waypoint(0, -500)
        let drone = DroneTelemetry(
            latitude: first.latitude, longitude: first.longitude, relativeAltitude: 10,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS", batteryPercent: 100, timestamp: Date()
        )
        let home = waypoint(1, 500).coordinate
        var plan = MissionPlan(name: "1 km", sourceFormat: "KML", waypoints: [first, waypoint(1, 500)])
        let limits = SafetyLimits()
        XCTAssertEqual(limits.maxDistanceFromHomeMeters, 1_000)
        XCTAssertTrue(PreFlightValidator.validate(
            mission: plan, startIndex: 0, isConnected: true, telemetry: drone, safety: limits,
            physicalStickDeflected: false, homeCoordinate: home
        ).ok, "Exactly 1 km ending at Home should be allowed with enough battery")

        // Both points are just over 500 m from Home, but their separation is over 1 km.
        let middle = waypoint(0, 0).coordinate
        plan.waypoints[1] = waypoint(1, 501)
        var centered = drone
        centered.latitude = lat
        let blocked = PreFlightValidator.checkRoute(
            mission: plan, startIndex: 0, telemetry: centered, safety: limits,
            homeCoordinate: middle, relativeNoGPS: false
        )
        XCTAssertTrue(blocked.distanceFailure?.contains("WP 1 → WP 2") == true)
        let skipped = PreFlightValidator.checkRoute(
            mission: plan, startIndex: 1, telemetry: centered, safety: limits,
            homeCoordinate: middle, relativeNoGPS: false
        )
        XCTAssertNil(skipped.distanceFailure)
        XCTAssertEqual(skipped.requiredPercent, 76)
        XCTAssertNotNil(PreFlightValidator.checkRoute(
            mission: plan, startIndex: 1, telemetry: drone, safety: limits,
            homeCoordinate: middle, relativeNoGPS: false
        ).distanceFailure, "The approach from the aircraft is also limited to 1 km")
    }

    func testBatteryWarningsIncludeApproachReturnAndReserveWithoutCappingAt95() {
        var drone = DroneTelemetry(
            latitude: -33, longitude: -70, relativeAltitude: 10,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS", batteryPercent: 47, timestamp: Date()
        )
        var limits = SafetyLimits()
        limits.lowBatteryWarningPercent = 25
        func check(_ north: Double) -> RouteCheck {
            let c = GeoMath.offsetCoordinate(lat: drone.latitude, lon: drone.longitude, northMeters: north, eastMeters: 0)
            let wp = MissionWaypoint(index: 0, latitude: c.lat, longitude: c.lon, altitudeMeters: 10)
            let plan = MissionPlan(name: "Out and back", sourceFormat: "KML", waypoints: [wp])
            return PreFlightValidator.checkRoute(mission: plan, startIndex: 0, telemetry: drone,
                                                 safety: limits, homeCoordinate: nil, relativeNoGPS: false)
        }
        let low = check(200)
        XCTAssertEqual(low.requiredPercent, 48)
        XCTAssertTrue(low.batteryWarning?.contains("47%") == true)
        XCTAssertTrue(low.batteryWarning?.contains("48%") == true)
        drone.batteryPercent = 48
        XCTAssertNil(check(200).batteryWarning)
        drone.batteryPercent = 100
        let long = check(1_000)
        XCTAssertNil(long.distanceFailure)
        XCTAssertEqual(long.requiredPercent, 137)
        XCTAssertNotNil(long.batteryWarning)
        drone.batteryPercent = nil
        XCTAssertNil(check(200).availablePercent)
    }

    @MainActor
    func testBatteryConsentIsOptionalSingleUseAndPreservesLaunchOptions() throws {
        let drone = DroneTelemetry(
            latitude: -33, longitude: -70, relativeAltitude: 10,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS", batteryPercent: 35, timestamp: Date()
        )
        let first = MissionWaypoint(index: 0, latitude: -33, longitude: -70, altitudeMeters: 10)
        let position = GeoMath.offsetCoordinate(lat: -33, lon: -70, northMeters: 200, eastMeters: 0)
        let second = MissionWaypoint(index: 1, latitude: position.lat, longitude: position.lon, altitudeMeters: 10)
        let plan = MissionPlan(name: "Battery", sourceFormat: "KML", waypoints: [first, second])
        let controller = PanchoController()
        controller.configureTestState(connected: true, telemetry: drone, mission: plan)
        let originalLimits = controller.safety
        let options = MissionLaunchOptions(overrideSpeed: true, fixedSpeedMs: 1.5, finishAction: .land,
                                           entryMode: .customWaypoint, customStartIndex: 1)
        controller.startMission(with: options)
        let cancelled = try XCTUnwrap(controller.pendingBatteryLaunch)
        XCTAssertTrue(cancelled.message.contains("35%"))
        XCTAssertTrue(cancelled.message.contains("43%"))
        XCTAssertTrue(cancelled.message.contains("WP 2"))
        XCTAssertEqual(controller.missionState, .idle)
        XCTAssertNil(controller.lastMissionError)
        controller.cancelBatteryLaunch()
        XCTAssertNil(controller.pendingBatteryLaunch)
        XCTAssertEqual(controller.mission, plan)
        XCTAssertEqual(controller.safety, originalLimits)

        controller.startMission(with: options)
        let pending = try XCTUnwrap(controller.pendingBatteryLaunch)
        controller.confirmBatteryLaunch(id: cancelled.id)
        XCTAssertEqual(controller.missionState, .idle)
        controller.confirmBatteryLaunch(id: pending.id)
        XCTAssertNil(controller.pendingBatteryLaunch)
        XCTAssertEqual(controller.missionState, .running)
        XCTAssertEqual(controller.activeWaypointIndex, 1)
        XCTAssertEqual(controller.safety.finishAction, .land)
        XCTAssertEqual(controller.mission?.waypoints[1].speedMs, 1.5)
        controller.pauseMission()
        controller.confirmBatteryLaunch(id: pending.id)
        XCTAssertEqual(controller.missionState, .paused)
        controller.startMission()
        XCTAssertNotNil(controller.pendingBatteryLaunch)
        XCTAssertFalse(controller.missionState.isActive)
        controller.cancelBatteryLaunch()
    }

    @MainActor
    func testOverFullChargeWarningRevalidatesSafetyAndExpiresOnReload() throws {
        let drone = DroneTelemetry(
            latitude: -33, longitude: -70, relativeAltitude: 10,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS", batteryPercent: 100, timestamp: Date()
        )
        let c = GeoMath.offsetCoordinate(lat: -33, lon: -70, northMeters: 1_000, eastMeters: 0)
        let wp = MissionWaypoint(index: 0, latitude: c.lat, longitude: c.lon, altitudeMeters: 10)
        let plan = MissionPlan(name: "Long", sourceFormat: "KML", waypoints: [wp])
        let controller = PanchoController()
        controller.configureTestState(connected: true, telemetry: drone, mission: plan)
        controller.startMission()
        let first = try XCTUnwrap(controller.pendingBatteryLaunch)
        XCTAssertTrue(first.message.contains("132%"))
        controller.safety.maxDistanceFromHomeMeters = 150
        controller.confirmBatteryLaunch(id: first.id)
        XCTAssertEqual(controller.missionState, .idle)
        XCTAssertTrue(controller.lastMissionError?.contains("geovalla") == true)
        XCTAssertNil(controller.pendingBatteryLaunch)

        controller.safety.maxDistanceFromHomeMeters = 1_000
        controller.startMission()
        let beforeReload = try XCTUnwrap(controller.pendingBatteryLaunch)
        controller.loadGeneratedMission(plan, saveToLibrary: false)
        controller.confirmBatteryLaunch(id: beforeReload.id)
        XCTAssertEqual(controller.missionState, .idle)
        controller.startMission()
        let current = try XCTUnwrap(controller.pendingBatteryLaunch)
        controller.confirmBatteryLaunch(id: current.id)
        XCTAssertEqual(controller.missionState, .running)
        controller.emergencyStop()
    }

    @MainActor
    func testReturnHomeBatteryPromptPausesPriorRouteUntilPilotDecides() async throws {
        let drone = DroneTelemetry(
            latitude: -33, longitude: -70, relativeAltitude: 10,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS", batteryPercent: 18, timestamp: Date()
        )
        let wp = MissionWaypoint(index: 0, latitude: -33.0001, longitude: -70, altitudeMeters: 10)
        let plan = MissionPlan(name: "Prior", sourceFormat: "KML", waypoints: [wp])
        let controller = PanchoController()
        controller.configureTestState(connected: true, telemetry: drone, mission: plan)
        controller.startMission()
        let first = try XCTUnwrap(controller.pendingBatteryLaunch)
        controller.confirmBatteryLaunch(id: first.id)
        XCTAssertTrue(controller.missionState.isActive)
        controller.returnToHome()
        let returning = try XCTUnwrap(controller.pendingBatteryLaunch)
        XCTAssertEqual(controller.missionState, .paused)
        XCTAssertNotEqual(returning.id, first.id)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(controller.missionState, .paused)
        XCTAssertEqual(controller.pendingBatteryLaunch, returning)
        controller.confirmBatteryLaunch(id: returning.id)
        XCTAssertTrue(controller.missionState.isActive)
        XCTAssertEqual(controller.mission?.sourceFormat, "RTH")
        controller.emergencyStop()
    }

    func testNoGPSChecksCommandDistancesInsteadOfPreviewCoordinates() throws {
        let plan = try MissionParser.parseRelativeScript(
            "ADELANTE 1001", originLat: -33, originLon: -70
        )
        let result = PreFlightValidator.checkRoute(
            mission: plan, startIndex: 0, telemetry: .empty, safety: SafetyLimits(),
            homeCoordinate: nil, relativeNoGPS: true
        )
        XCTAssertNotNil(result.distanceFailure)
        XCTAssertEqual(result.requiredPercent, 76)
    }

    @MainActor
    func testInFlightRouteWarningAboveLowBatteryThreshold() async throws {
        let sim = SimulatedDroneTransport(startLat: -33, startLon: -70, startAlt: 10, batteryPercent: 80)
        let controller = PanchoController()
        controller.attachTransport(sim)
        defer { controller.disconnectRC() }
        sim.emitTelemetryFrame()
        for _ in 0..<50 where controller.telemetry.batteryPercent != 80 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let position = GeoMath.offsetCoordinate(lat: -33, lon: -70, northMeters: 200, eastMeters: 0)
        let wp = MissionWaypoint(index: 0, latitude: position.lat, longitude: position.lon, altitudeMeters: 10)
        let plan = MissionPlan(name: "Battery", sourceFormat: "KML", waypoints: [wp])
        controller.loadGeneratedMission(plan, saveToLibrary: false)
        controller.startMission()
        XCTAssertEqual(controller.missionState, .running)
        sim.setBatteryPercent(35)
        for _ in 0..<75 where controller.routeBatteryWarning == nil {
            sim.emitTelemetryFrame()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(controller.isLowBattery)
        XCTAssertTrue(controller.routeBatteryWarning?.contains("35%") == true)
        XCTAssertTrue(controller.routeBatteryWarning?.contains("43%") == true)
        XCTAssertEqual(controller.missionState, .running)
    }

    func testPreFlightValidatorChecksFullRouteGeofenceBatteryAndSticks() {
        let wp1 = MissionWaypoint(index: 0, latitude: -37.4620, longitude: -72.3324, altitudeMeters: 15.0, label: "WP 1")
        let farWP2Coord = GeoMath.offsetCoordinate(lat: wp1.latitude, lon: wp1.longitude, northMeters: 220.0, eastMeters: 0.0)
        let wp2 = MissionWaypoint(index: 1, latitude: farWP2Coord.lat, longitude: farWP2Coord.lon, altitudeMeters: 15.0, label: "WP 2")
        let plan = MissionPlan(name: "Geofence Full", sourceFormat: "KMZ", waypoints: [wp1, wp2])

        let base = DroneTelemetry(
            latitude: wp1.latitude, longitude: wp1.longitude, relativeAltitude: 5.0,
            vx: 0, vy: 0, vz: 0, pitch: 0, roll: 0, yaw: 0,
            flightStateCode: 0x06, flightModeName: "GPS Normal",
            gpsSatellites: 14, batteryPercent: 80, timestamp: Date()
        )
        var limits = SafetyLimits()
        limits.maxDistanceFromHomeMeters = 150

        // WP 1 is 0 m away, but WP 2 is 220 m away -> must be blocked pre-flight
        let resGeo = PreFlightValidator.validate(
            mission: plan, startIndex: 0, isConnected: true,
            telemetry: base, safety: limits, physicalStickDeflected: false
        )
        XCTAssertFalse(resGeo.ok)
        XCTAssertTrue(resGeo.failureReason?.contains("WP 2") == true)

        // Physical stick deflected -> blocked pre-flight
        let shortPlan = MissionPlan(name: "Short", sourceFormat: "KMZ", waypoints: [wp1])
        let resStick = PreFlightValidator.validate(
            mission: shortPlan, startIndex: 0, isConnected: true,
            telemetry: base, safety: limits, physicalStickDeflected: true
        )
        XCTAssertFalse(resStick.ok)
        XCTAssertTrue(resStick.failureReason?.contains("sticks físicos") == true)

        // Below the reserve, the estimate requires pilot acknowledgement.
        var lowBat = base
        lowBat.batteryPercent = 18
        let resBat = PreFlightValidator.validate(
            mission: shortPlan, startIndex: 0, isConnected: true,
            telemetry: lowBat, safety: limits, physicalStickDeflected: false
        )
        XCTAssertTrue(resBat.ok)
        XCTAssertNil(resBat.failureReason)
        XCTAssertTrue(resBat.batteryWarning?.contains("18%") == true)
    }

    @MainActor
    func testAppLifecycleBackgroundImmediatelyPausesMissionAndBlackboxRecordsCSV() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("PanchoBBTest_\(UUID().uuidString)")
        let bb = BlackboxRecorder(baseDirectory: tempDir)
        bb.startSession(missionName: "TestFlight")
        let t = DroneTelemetry(
            latitude: -37.4620, longitude: -72.3324, relativeAltitude: 10.0,
            vx: 1.0, vy: 0.0, vz: 0.0, pitch: 0, roll: 0, yaw: 90,
            flightStateCode: 0x06, flightModeName: "GPS Normal",
            gpsSatellites: 14, batteryPercent: 85, timestamp: Date()
        )
        bb.record(BlackboxSample(
            monotonicSeconds: ProcessInfo.processInfo.systemUptime,
            telemetry: t, waypointIndex: 0,
            horizontalDistanceMeters: 12.5, crossTrackErrorMeters: 0.4, altitudeErrorMeters: 0.2,
            computedStick: StickInput(roll: 0.1, pitch: 0.3, throttle: 0.0, yaw: 0.0),
            sentStick: StickInput(roll: 0.08, pitch: 0.08, throttle: 0.0, yaw: 0.0),
            failsafeCode: "OK", stateLabel: "En vuelo", glitchRejected: false
        ))
        bb.stopSession(waitForFlush: true)
        guard let url = bb.latestExportURL() else {
            XCTFail("Blackbox CSV URL should exist")
            return
        }
        let csv = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(csv.hasPrefix("mono_s,lat,lon,alt_m"))
        XCTAssertEqual(csv.split(separator: "\n").count, 2, "Header + 1 sample row")

        // Verify iOS lifecycle interruption immediately pauses an active mission
        let controller = PanchoController()
        let wp = MissionWaypoint(index: 0, latitude: -37.4620, longitude: -72.3324, altitudeMeters: 10.0)
        let plan = MissionPlan(name: "Lifecycle", sourceFormat: "KMZ", waypoints: [wp])
        controller.configureTestState(connected: true, telemetry: t, mission: plan)
        controller.startMission()
        XCTAssertEqual(controller.missionState, .running)

        controller.handleAppLifecycleInterruption(reason: "Test background")
        XCTAssertEqual(controller.missionState, .paused)
        XCTAssertEqual(controller.lastStickOutput, .neutral)
    }

    @MainActor
    func testSILFaultInjectionImmediateDisconnectAndPhysicalStickOverride() async throws {
        let sim = SimulatedDroneTransport(
            startLat: -37.4620, startLon: -72.3324, startAlt: 10.0, batteryPercent: 85
        )
        let controller = PanchoController()
        controller.attachTransport(sim)

        // Emit one OSD frame so telemetry is populated
        sim.emitTelemetryFrame()
        try await Task.sleep(for: .milliseconds(160))

        let targetCoord = GeoMath.offsetCoordinate(lat: -37.4620, lon: -72.3324, northMeters: 20.0, eastMeters: 0.0)
        let wp = MissionWaypoint(index: 0, latitude: targetCoord.lat, longitude: targetCoord.lon, altitudeMeters: 10.0)
        let plan = MissionPlan(name: "SIL Fault Test", sourceFormat: "KMZ", waypoints: [wp])
        controller.configureTestState(connected: true, telemetry: controller.telemetry, mission: plan)
        controller.startMission()
        XCTAssertEqual(controller.missionState, .running)

        // Fault 1: Physical RC-N3 stick deflection via real 0x06/0x05 DUML frame -> immediate emergencyStop
        sim.injectPhysicalStickDeflection()
        try await Task.sleep(for: .milliseconds(180))
        if case .emergencyStopped(let reason) = controller.missionState {
            XCTAssertTrue(reason.contains("Stick físico"), "Unexpected stop reason: \(reason)")
        } else {
            XCTFail("Expected emergencyStop on physical stick deflection, got \(controller.missionState)")
        }

        // Re-centering must allow a new launch without losing brief in-flight overrides.
        controller.startMission()
        XCTAssertTrue(controller.lastMissionError?.contains("sticks físicos") == true)
        sim.injectPhysicalStickDeflection(false)

        // Fault 2: Immediate MFi stream disconnect callback -> emergencyStop without waiting 1.2 s OSD timeout
        sim.emitTelemetryFrame()
        try await Task.sleep(for: .milliseconds(120))
        controller.startMission()
        XCTAssertEqual(controller.missionState, .running)

        let tBefore = Date()
        sim.simulateStreamDrop(reason: "Cable USB desconectado")
        try await Task.sleep(for: .milliseconds(150))
        let elapsed = Date().timeIntervalSince(tBefore)
        XCTAssertLessThan(elapsed, 0.5)
        if case .emergencyStopped(let reason) = controller.missionState {
            XCTAssertTrue(reason.contains("Cable USB"), "Unexpected stop reason: \(reason)")
        } else {
            XCTFail("Expected immediate emergencyStop on MFi drop, got \(controller.missionState)")
        }
        controller.disconnectRC()
    }

    private func u16LE(_ v: UInt16) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]
    }

    private func u32LE(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }
}

// MARK: - Software-In-The-Loop (SIL) Drone Transport for Fault Injection & Closed-Loop Tests

private final class SimulatedDroneTransport: DroneTransport, @unchecked Sendable {
    let name = "SIL-Neo2-Simulator"
    var framing: LinkFraming = .rclink
    var currentRoute: [UInt8] { RCLinkEnvelope.defaultRoute }

    private let openBox = LockedValue(false)
    private let statsBox = LockedValue(TransportStats())
    private let frameListenerBox = LockedValue<(@Sendable (DUMLResponse) -> Void)?>(nil)
    private let disconnectListenerBox = LockedValue<(@Sendable (String) -> Void)?>(nil)
    private let parserBox = LockedValue(DUMLStreamParser())

    private let stateLock = NSLock()
    private var lat: Double
    private var lon: Double
    private var alt: Double
    private var vx: Double = 0
    private var vy: Double = 0
    private var vz: Double = 0
    private var yawDeg: Double = 0
    private var sats: Int = 14
    private var batteryPct: Int
    let gimbalCommands = LockedValue<[Double]>([])
    private var receivedStickFrames: Int = 0
    private var receivedDiscreteActions: [UInt8] = []

    var isOpen: Bool { openBox.value }
    var stats: TransportStats { statsBox.value }

    init(startLat: Double, startLon: Double, startAlt: Double, batteryPercent: Int = 85) {
        self.lat = startLat
        self.lon = startLon
        self.alt = startAlt
        self.batteryPct = batteryPercent
    }

    func setFrameListener(_ listener: (@Sendable (DUMLResponse) -> Void)?) {
        frameListenerBox.value = listener
    }

    func setDisconnectListener(_ listener: (@Sendable (String) -> Void)?) {
        disconnectListenerBox.value = listener
    }

    func start() {
        openBox.value = true
    }

    func close() {
        openBox.value = false
    }

    @discardableResult
    func write(_ bytes: [UInt8]) -> Bool {
        guard openBox.value else { return false }
        statsBox.withLock {
            $0.bytesQueued += bytes.count
            $0.bytesWritten += bytes.count
        }
        let responses = parserBox.withLock { $0.feed(bytes) }
        for resp in responses {
            if resp.cmdSet == 0x04 && resp.cmdId == 0x01, resp.payload.count >= 2 {
                let pitch = UInt16(resp.payload[0]) | UInt16(resp.payload[1]) << 8
                gimbalCommands.withLock { $0.append(Double(Int16(bitPattern: pitch)) / 10) }
            } else if resp.cmdSet == 0x01 && resp.cmdId == 0x0A {
                stateLock.lock()
                receivedStickFrames += 1
                stateLock.unlock()
            } else if resp.cmdSet == 0x03 && resp.cmdId == 0x2A, let act = resp.payload.first {
                stateLock.lock()
                receivedDiscreteActions.append(act)
                stateLock.unlock()
            }
        }
        return true
    }

    @discardableResult
    func writeLatestStick(_ bytes: [UInt8]) -> Bool {
        write(bytes)
    }

    func setBatteryPercent(_ percent: Int) {
        stateLock.lock()
        batteryPct = percent
        stateLock.unlock()
    }

    func emitTelemetryFrame() {
        stateLock.lock()
        let curLat = lat
        let curLon = lon
        let curAlt = alt
        let curVx = vx
        let curVy = vy
        let curVz = vz
        let curYaw = yawDeg
        let curSats = sats
        let curBat = batteryPct
        stateLock.unlock()

        // Build real 50-byte OSD General payload (0x03/0x43)
        var osd = [UInt8](repeating: 0, count: 50)
        writeDoubleLE(&osd, offset: 0, value: curLon * .pi / 180.0)
        writeDoubleLE(&osd, offset: 8, value: curLat * .pi / 180.0)
        writeInt16LE(&osd, offset: 16, value: Int16((curAlt * 10.0).rounded()))
        writeInt16LE(&osd, offset: 18, value: Int16((curVx * 10.0).rounded()))
        writeInt16LE(&osd, offset: 20, value: Int16((curVy * 10.0).rounded()))
        writeInt16LE(&osd, offset: 22, value: Int16((curVz * 10.0).rounded()))
        writeInt16LE(&osd, offset: 28, value: Int16((curYaw * 10.0).rounded()))
        osd[30] = 0x06 // GPS Normal
        osd[36] = UInt8(max(0, min(255, curSats)))

        let osdRaw = DUMLCodec.encode(DUMLFrame(
            sender: 0x03, receiver: 0x02, cmdType: 0x00,
            cmdSet: OsdDecoder.flycSet, cmdId: OsdDecoder.osdGeneralId, payload: osd
        ), seq: 1)
        if let osdResp = DUMLResponse(rawFrame: osdRaw) {
            frameListenerBox.value?(osdResp)
        }

        // Emit Smart Battery (0x0D/0x02)
        var batPayload = [UInt8](repeating: 0, count: 24)
        let mv: UInt16 = 8200
        batPayload[1] = UInt8(mv & 0xFF)
        batPayload[2] = UInt8((mv >> 8) & 0xFF)
        batPayload[20] = UInt8(max(0, min(100, curBat)))
        let batRaw = DUMLCodec.encode(DUMLFrame(
            sender: 0x0D, receiver: 0x02, cmdType: 0x00,
            cmdSet: 0x0D, cmdId: 0x02, payload: batPayload
        ), seq: 2)
        if let batResp = DUMLResponse(rawFrame: batRaw) {
            frameListenerBox.value?(batResp)
        }
    }

    func injectPhysicalStickDeflection(_ deflected: Bool = true) {
        // 0x06/0x05 with channel 0 deflected to 1400 (center = 1024)
        var payload = [UInt8](repeating: 0, count: 8)
        let ch: [UInt16] = [deflected ? 1400 : 1024, 1024, 1024, 1024]
        for i in 0..<4 {
            payload[i * 2] = UInt8(ch[i] & 0xFF)
            payload[i * 2 + 1] = UInt8((ch[i] >> 8) & 0xFF)
        }
        let raw = DUMLCodec.encode(DUMLFrame(
            sender: 0x06, receiver: 0x02, cmdType: 0x00,
            cmdSet: 0x06, cmdId: 0x05, payload: payload
        ), seq: 3)
        if let resp = DUMLResponse(rawFrame: raw) {
            frameListenerBox.value?(resp)
        }
    }

    func simulateStreamDrop(reason: String) {
        openBox.value = false
        disconnectListenerBox.value?(reason)
    }

    private func writeInt16LE(_ b: inout [UInt8], offset: Int, value: Int16) {
        let u = UInt16(bitPattern: value)
        b[offset] = UInt8(u & 0xFF)
        b[offset + 1] = UInt8((u >> 8) & 0xFF)
    }

    private func writeDoubleLE(_ b: inout [UInt8], offset: Int, value: Double) {
        let bits = value.bitPattern
        for i in 0..<8 {
            b[offset + i] = UInt8((bits >> UInt64(i * 8)) & 0xFF)
        }
    }
}
