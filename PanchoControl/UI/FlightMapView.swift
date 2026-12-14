import MapKit
import SwiftUI

struct FlightMapView: View {
    @Bindable var controller: PanchoController
    var onOpenMissions: () -> Void = {}
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var useHybridMap = true
    @State private var videoAsMainView = true
    @State private var showPiP = true
    @State private var showQuickRoutePicker = false
    @State private var showSaveRouteAlert = false
    @State private var showSaveDraftAlert = false
    @State private var showLaunchConfigSheet = false
    @State private var launchOptions = MissionLaunchOptions()
    @State private var showRTHConfirm = false
    @State private var pendingDiscreteAction: DiscreteFlightAction?
    @State private var newRouteName = ""
    // Dry-Run map preview animation state
    @State private var isDryRunActive = false
    @State private var dryRunCoord: CLLocationCoordinate2D?
    @State private var dryRunHeading: Double = 0
    @State private var dryRunStatusText: String = ""
    @State private var dryRunTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // 1. Persistent Live HEVC 1080p Video Surface + Live Vision AI Bounding Boxes
            ZStack {
                LiveVideoSurfaceView(decoder: controller.videoDecoder)

                if videoAsMainView && controller.aiVisionEnabled {
                    AIOverlayView(detections: controller.aiDetections) { normalizedPoint in
                        controller.tapToTrackOnVideo(normalizedPoint: normalizedPoint)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if !videoAsMainView {
                    pipBadge(icon: "video.fill", title: "Cámara HEVC")
                }
            }
            .frame(
                maxWidth: videoAsMainView ? .infinity : 188,
                maxHeight: videoAsMainView ? .infinity : 108
            )
            .clipShape(RoundedRectangle(cornerRadius: videoAsMainView ? 0 : 16, style: .continuous))
            .overlay {
                if !videoAsMainView {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(.white.opacity(0.25), lineWidth: 0.75)
                }
            }
            .shadow(color: videoAsMainView ? .clear : .black.opacity(0.45), radius: 10, y: 3)
            .padding(.leading, videoAsMainView ? 0 : 14)
            .padding(.bottom, videoAsMainView ? 0 : 18)
            .opacity(!videoAsMainView && !showPiP ? 0 : 1)
            .allowsHitTesting(videoAsMainView ? controller.aiVisionEnabled : showPiP)
            .onTapGesture {
                if !videoAsMainView {
                    videoAsMainView = true
                }
            }
            .zIndex(videoAsMainView ? 0 : 2)
            .ignoresSafeArea(edges: videoAsMainView ? .all : [])
            .transaction { $0.animation = nil }

            // 2. Persistent Apple Maps Layer (with Tap-to-Plan waypoints)
            MapReader { proxy in
                mapLayer
                    .allowsHitTesting(!videoAsMainView)
                    .onTapGesture { point in
                        if !videoAsMainView && controller.isPlanningOnMap,
                           let coord = proxy.convert(point, from: .local) {
                            controller.addDraftWaypoint(at: coord)
                        } else if videoAsMainView && showPiP {
                            videoAsMainView = false
                        }
                    }
            }
            .overlay(alignment: .topLeading) {
                if videoAsMainView {
                    pipBadge(icon: "map.fill", title: "Mapa")
                }
            }
            .frame(
                maxWidth: videoAsMainView ? 188 : .infinity,
                maxHeight: videoAsMainView ? 108 : .infinity
            )
            .clipShape(RoundedRectangle(cornerRadius: videoAsMainView ? 16 : 0, style: .continuous))
            .overlay {
                if videoAsMainView {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(.white.opacity(0.25), lineWidth: 0.75)
                }
            }
            .shadow(color: videoAsMainView ? .black.opacity(0.45) : .clear, radius: 10, y: 3)
            .padding(.leading, videoAsMainView ? 14 : 0)
            .padding(.bottom, videoAsMainView ? 18 : 0)
            .opacity(videoAsMainView && !showPiP ? 0 : 1)
            .zIndex(videoAsMainView ? 2 : 0)
            .ignoresSafeArea(edges: videoAsMainView ? [] : .all)
            .transaction { $0.animation = nil }

            // 3. RC-N3 Ergonomic Landscape HUD
            // Top-center stays completely clear for the RC-N3 spring clamp!
            // Left thumb = AI toggle, Photo, Video MP4, PiP.
            // Right thumb = STOP, Iniciar/Pausar, Despegar/Aterrizar, Grabar, RTH, Map tools.
            VStack(spacing: 8) {
                topTelemetryBar
                    .padding(.horizontal, 16)
                    .padding(.top, 20)

                // Interactive Map Planner bar sits cleanly at the top (never overlaps PiP or TabView!)
                if controller.isPlanningOnMap {
                    mapPlannerBar
                }

                if controller.isLowBattery || (controller.missionState.isActive && controller.routeBatteryWarning != nil) {
                    HStack(spacing: 6) {
                        Image(systemName: "battery.25percent")
                        Text(controller.isLowBattery
                            ? "Batería baja (\(controller.telemetry.batteryPercent ?? 0)%) — regresa a Home pronto"
                            : controller.routeBatteryWarning ?? "")
                            .font(.caption.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.red.opacity(0.9), in: Capsule())
                }

                if let cp = controller.resumeCheckpoint, !controller.missionState.isActive {
                    HStack(spacing: 8) {
                        Image(systemName: "battery.100percent.bolt")
                            .foregroundStyle(.yellow)
                        Text("Reanudar '\(cp.mission.name)' en WP \(cp.nextWaypointIndex + 1)/\(cp.mission.waypoints.count)")
                            .font(.caption.weight(.bold))
                        Button("Reanudar") {
                            controller.resumeFromCheckpoint()
                        }
                        .font(.caption.weight(.bold))
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(.orange)
                        Button {
                            controller.clearResumeCheckpoint()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                }

                if isDryRunActive {
                    HStack(spacing: 8) {
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(.cyan)
                        Text("Dry-Run: \(dryRunStatusText)")
                            .font(.caption.weight(.bold).monospacedDigit())
                        Button("Detener") {
                            stopDryRun()
                        }
                        .font(.caption.weight(.bold))
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                }

                if let toast = controller.lastCaptureToast {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }

                Spacer()

                // Quick-connect card (hidden while planning waypoints on the map so the map stays unobstructed)
                if !controller.isConnected && !controller.isPlanningOnMap {
                    VStack(spacing: 10) {
                        Image(systemName: "cable.connector")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.blue)
                        Text("Control RC-N3 desconectado")
                            .font(.headline)
                        Text("Conecta el iPhone al puerto USB superior del RC-N3 (tras abrir y cerrar DJI Fly).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            controller.connectRC()
                        } label: {
                            Label("Conectar RC-N3", systemImage: "bolt.horizontal.circle.fill")
                                .font(.subheadline.weight(.bold))
                                .padding(.horizontal, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                    }
                    .padding(16)
                    .frame(maxWidth: 320)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(.white.opacity(0.18), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
                }

                Spacer()

                HStack(alignment: .bottom, spacing: 10) {
                    // Left thumb strip (sits cleanly above the bottom-left PiP)
                    leftThumbMediaRail
                        .padding(.bottom, showPiP ? 124 : 0)

                    Spacer()

                    if !controller.isPlanningOnMap, let g = controller.lastGuidance, controller.missionState.isActive {
                        HStack(spacing: 10) {
                            Label(String(format: "%.1fm", g.horizontalDistanceMeters), systemImage: "scope")
                            Text(String(format: "ΔAlt %+.1fm", g.altitudeErrorMeters))
                            Text(String(format: "ΔYaw %+.0f°", g.yawErrorDegrees))
                        }
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                    }

                    // Right thumb flight & safety rail
                    rightControlRail
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 18)
            }
            .zIndex(3)
        }
        .onChange(of: controller.telemetry.timestamp) { _, _ in
            if controller.followDroneOnMap && !controller.isPlanningOnMap && controller.telemetry.hasValidGPS {
                cameraPosition = .region(MKCoordinateRegion(
                    center: controller.telemetry.coordinate,
                    latitudinalMeters: 120,
                    longitudinalMeters: 120
                ))
            }
        }
        .alert("Guardar Ghost Route / Ruta grabada", isPresented: $showSaveRouteAlert) {
            TextField("Nombre de la ruta", text: $newRouteName)
            Button("Guardar") {
                controller.stopAndSaveRecordedRoute(name: newRouteName)
                newRouteName = ""
            }
            Button("Descartar", role: .destructive) {
                controller.cancelRecordingRoute()
                newRouteName = ""
            }
            Button("Seguir grabando", role: .cancel) {}
        } message: {
            Text("Se grabaron \(controller.recordedWaypoints.count) waypoints. Quedará disponible en Misiones para replicarla.")
        }
        .alert("Guardar ruta del mapa", isPresented: $showSaveDraftAlert) {
            TextField("Nombre de la ruta", text: $newRouteName)
            Button("Guardar y Cargar") {
                controller.saveAndLoadDraftRoute(name: newRouteName)
                newRouteName = ""
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Se guardarán \(controller.draftWaypoints.count) waypoints en el Administrador de Rutas.")
        }
        .alert("¿Regresar a Home (RTH)?", isPresented: $showRTHConfirm) {
            Button("Volver a Home", role: .destructive) {
                controller.returnToHome()
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("El Neo 2 volará hacia el punto Home registrado manteniendo una altura mínima segura.")
        }
        .modifier(BatteryLaunchAlert(controller: controller, enabled: !showLaunchConfigSheet))
        .sheet(isPresented: $showLaunchConfigSheet) {
            MissionLaunchConfigSheet(controller: controller, options: $launchOptions)
        }
        .alert(
            "¿\(pendingDiscreteAction?.label ?? "Ejecutar") el Neo 2?",
            isPresented: Binding(
                get: { pendingDiscreteAction != nil },
                set: { if !$0 { pendingDiscreteAction = nil } }
            )
        ) {
            Button(pendingDiscreteAction?.label ?? "Confirmar", role: .destructive) {
                if let action = pendingDiscreteAction {
                    controller.sendDiscreteAction(action)
                }
                pendingDiscreteAction = nil
            }
            Button("Cancelar", role: .cancel) { pendingDiscreteAction = nil }
        } message: {
            Text("Asegúrate de tener espacio libre sobre el dron y el control RC-N3 a mano.")
        }
        .sheet(isPresented: $showQuickRoutePicker) {
            NavigationStack {
                List {
                    if let active = controller.mission {
                        Section("Ruta cargada actualmente") {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(active.name).font(.headline)
                                    Text("\(active.waypoints.count) WP · \(String(format: "%.0f m", active.totalDistanceMeters)) · \(active.sourceFormat)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    Section("Rutas guardadas (\(controller.savedRoutes.count))") {
                        if controller.savedRoutes.isEmpty {
                            Text("No tienes rutas guardadas todavía.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(controller.savedRoutes) { route in
                                Button {
                                    controller.loadSavedRoute(route)
                                    showQuickRoutePicker = false
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(route.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(.primary)
                                            Text("\(route.waypoints.count) WP · \(String(format: "%.0f m", route.totalDistanceMeters)) · \(route.sourceFormat)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text("Cargar")
                                            .font(.caption.weight(.bold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(.blue, in: Capsule())
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                        }
                    }

                    Section {
                        Button {
                            showQuickRoutePicker = false
                            onOpenMissions()
                        } label: {
                            Label("Importar KMZ o crear nueva ruta en Misiones...", systemImage: "folder.badge.plus")
                        }
                    }
                }
                .navigationTitle("Seleccionar Ruta")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cerrar") { showQuickRoutePicker = false }
                    }
                }
            }
        }
    }

    // MARK: - Top Telemetry Bar (Center stays clear for RC-N3 clamp!)

    private var topTelemetryBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(controller.approachWaypoint?.label ?? controller.missionState.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())

            HStack(spacing: 5) {
                Circle()
                    .fill(controller.isOsdFresh ? Color.green : Color.red)
                    .frame(width: 7, height: 7)
                Text(controller.isOsdFresh ? "OSD" : "Sin OSD")
                    .font(.caption2.weight(.semibold))
                if controller.videoStats.framesEnqueued > 0 {
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text(controller.videoStats.resolution.isEmpty ? "HEVC" : controller.videoStats.resolution)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())

            Button {
                showQuickRoutePicker = true
            } label: {
                if let mission = controller.mission {
                    HStack(spacing: 5) {
                        Image(systemName: mission.hasAbsoluteAltitudeWarning ? "exclamationmark.triangle.fill" : "point.topleft.down.to.point.bottomright.curvepath.fill")
                            .font(.caption2)
                            .foregroundStyle(mission.hasAbsoluteAltitudeWarning ? .orange : .blue)
                        Text(mission.name)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Text("· \(min(controller.activeWaypointIndex + 1, mission.waypoints.count))/\(mission.waypoints.count)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "map")
                            .font(.caption2)
                        Text("Sin ruta · Elegir")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.blue.opacity(0.85), in: Capsule())
                }
            }
            .foregroundStyle(.primary)

            // Leave wide open space in the center for the RC-N3 top clamp
            Spacer(minLength: 40)

            HStack(spacing: 10) {
                hudMetric(label: "ALT", value: String(format: "%.1fm", controller.telemetry.relativeAltitude))
                hudMetric(label: "VEL", value: String(format: "%.1fm/s", controller.telemetry.horizontalSpeedMs))
                hudMetric(label: "YAW", value: String(format: "%.0f°", controller.telemetry.heading360))
                if let dHome = controller.distanceToHomeMeters {
                    hudMetric(label: "HOME", value: String(format: "%.0fm", dHome))
                }
                if let sats = controller.telemetry.gpsSatellites, sats > 0 {
                    hudMetric(label: "SAT", value: "\(sats)", valueColor: sats >= 8 ? .green : .orange)
                }
                hudMetric(
                    label: "BAT",
                    value: controller.telemetry.batteryPercent.map { "\($0)%" } ?? "—",
                    valueColor: (controller.telemetry.batteryPercent ?? 100) <= 20 ? .red : .green
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
    }

    // MARK: - Left Thumb Rail (AI Vision Toggle, Pin, Photo, Video MP4)

    private var leftThumbMediaRail: some View {
        HStack(spacing: 6) {
            Button {
                controller.aiVisionEnabled.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: controller.aiVisionEnabled ? "eye.fill" : "eye.slash")
                    Text(controller.aiVisionEnabled ? "IA (\(controller.aiDetections.count))" : "IA")
                        .font(.caption.weight(.bold).monospacedDigit())
                }
                .padding(.horizontal, 10)
                .frame(height: 40)
                .background(controller.aiVisionEnabled ? Color.indigo : Color.clear, in: Capsule())
                .background(.ultraThinMaterial, in: Capsule())
            }
            .foregroundStyle(controller.aiVisionEnabled ? .white : .primary)

            if controller.aiVisionEnabled {
                Button {
                    controller.activeTrackEnabled.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: controller.activeTrackEnabled ? "scope" : "dot.scope")
                        Text(controller.activeTrackEnabled ? "Siguiendo" : "Seguir")
                            .font(.caption2.weight(.bold))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 40)
                    .background(controller.activeTrackEnabled ? Color.cyan : Color.clear, in: Capsule())
                    .background(.ultraThinMaterial, in: Capsule())
                }
                .foregroundStyle(controller.activeTrackEnabled ? .black : .primary)

                utilityButton(icon: "mappin.and.ellipse", tint: .cyan) {
                    controller.markAIPinAtDroneLocation()
                }
            }

            Menu {
                Button("Cámara Horizontal (0°)") { controller.setGimbalPitch(0) }
                Button("Inclinada -30°") { controller.setGimbalPitch(-30) }
                Button("Inclinada -45°") { controller.setGimbalPitch(-45) }
                Button("Cenital / Nadir (-90°)") { controller.setGimbalPitch(-90) }
            } label: {
                Text("\(Int(controller.gimbalPitchDegrees))°")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }

            utilityButton(icon: "camera.fill") {
                controller.captureSnapshot()
            }

            utilityButton(
                icon: controller.isRecordingVideo ? "stop.circle.fill" : "video.circle.fill",
                tint: controller.isRecordingVideo ? .red : .primary
            ) {
                controller.toggleVideoRecording()
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
    }

    // MARK: - Right Thumb Control Rail (Flight & Safety)

    private var rightControlRail: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(spacing: 6) {
                utilityButton(icon: "house.fill", tint: .orange) {
                    showRTHConfirm = true
                }
                if controller.mission != nil && !controller.missionState.isActive {
                    utilityButton(
                        icon: isDryRunActive ? "stop.fill" : "play.tv",
                        tint: isDryRunActive ? .cyan : .primary
                    ) {
                        if isDryRunActive {
                            stopDryRun()
                        } else {
                            startDryRun()
                        }
                    }
                }
                utilityButton(
                    icon: "pencil.and.outline",
                    tint: controller.isPlanningOnMap ? .blue : .primary
                ) {
                    withAnimation(.snappy) {
                        controller.isPlanningOnMap.toggle()
                        if controller.isPlanningOnMap {
                            videoAsMainView = false
                            controller.followDroneOnMap = false
                        }
                    }
                }
                utilityButton(
                    icon: controller.followDroneOnMap ? "location.fill" : "location",
                    tint: controller.followDroneOnMap ? .blue : .primary
                ) {
                    controller.followDroneOnMap.toggle()
                    if controller.followDroneOnMap { centerOnDrone() }
                }
                utilityButton(icon: useHybridMap ? "map" : "globe.americas.fill") {
                    useHybridMap.toggle()
                }
                utilityButton(icon: showPiP ? "pip.fill" : "pip") {
                    withAnimation(.snappy) { showPiP.toggle() }
                }
            }

            HStack(spacing: 8) {
                if controller.isRecordingRoute {
                    Button {
                        showSaveRouteAlert = true
                    } label: {
                        Label("Guardar (\(controller.recordedWaypoints.count))", systemImage: "record.circle.fill")
                            .font(.caption.weight(.bold))
                            .frame(height: 38)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(.red)

                    Button {
                        controller.markManualWaypoint()
                    } label: {
                        Label("Foto WP", systemImage: "camera.viewfinder")
                            .font(.caption.weight(.bold))
                            .frame(height: 38)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .background(.ultraThinMaterial, in: Capsule())
                } else {
                    let isAirborne = controller.telemetry.relativeAltitude >= 0.4
                    Button {
                        pendingDiscreteAction = isAirborne ? .land : .takeoff
                    } label: {
                        Label(
                            isAirborne ? "Aterrizar" : "Despegar",
                            systemImage: isAirborne ? "airplane.arrival" : "airplane.departure"
                        )
                        .font(.caption.weight(.semibold))
                        .frame(height: 38)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(isAirborne ? .orange : .green)

                    Button {
                        controller.startRecordingRoute()
                    } label: {
                        Label("Grabar", systemImage: "record.circle")
                            .font(.caption.weight(.semibold))
                            .frame(height: 38)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .background(.ultraThinMaterial, in: Capsule())
                }
            }

            HStack(spacing: 8) {
                Button {
                    if controller.missionState.isActive {
                        controller.pauseMission()
                    } else {
                        prepareLaunchOptions()
                        showLaunchConfigSheet = true
                    }
                } label: {
                    Label(
                        controller.missionState.isActive ? "Pausar" : "Iniciar",
                        systemImage: controller.missionState.isActive ? "pause.fill" : "play.fill"
                    )
                    .font(.subheadline.weight(.bold))
                    .frame(width: 112, height: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(controller.missionState.isActive ? .orange : .blue)
                .disabled(controller.mission == nil)

                Button {
                    controller.emergencyStop()
                } label: {
                    Label("STOP", systemImage: "stop.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(width: 112, height: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.red)
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
    }

    // MARK: - Map Layer

    private var mapLayer: some View {
        Map(position: $cameraPosition) {
            if let mission = controller.mission {
                let coords = mission.waypoints.map(\.coordinate)
                if coords.count >= 2 {
                    MapPolyline(coordinates: coords)
                        .stroke(.blue, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                }
                ForEach(mission.waypoints) { wp in
                    let isActive = wp.index == controller.activeWaypointIndex
                    Annotation(wp.label, coordinate: wp.coordinate) {
                        ZStack {
                            Circle()
                                .fill(isActive ? Color.blue : (wp.capturePhoto ? Color.indigo : Color(.systemBackground)))
                                .frame(width: 24, height: 24)
                            Circle()
                                .stroke(Color.blue, lineWidth: 2)
                                .frame(width: 24, height: 24)
                            Text("\(wp.index + 1)")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundStyle(isActive || wp.capturePhoto ? .white : .blue)
                        }
                    }
                }
            }

            if controller.draftWaypoints.count >= 2 {
                MapPolyline(coordinates: controller.draftWaypoints.map(\.coordinate))
                    .stroke(.orange, style: StrokeStyle(lineWidth: 3.5, dash: [6, 4]))
            }
            ForEach(controller.draftWaypoints) { wp in
                Annotation(wp.label, coordinate: wp.coordinate) {
                    ZStack {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 24, height: 24)
                        Text("\(wp.index + 1)")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                }
            }

            ForEach(Array(controller.aiPinnedCoordinates.enumerated()), id: \.offset) { idx, coord in
                Annotation("IA #\(idx + 1)", coordinate: coord) {
                    Image(systemName: "eye.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.cyan)
                        .shadow(color: .black, radius: 2)
                }
            }

            if controller.recordedWaypoints.count >= 2 {
                MapPolyline(coordinates: controller.recordedWaypoints.map(\.coordinate))
                    .stroke(.red, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            }
            ForEach(controller.recordedWaypoints) { wp in
                Annotation(wp.label, coordinate: wp.coordinate) {
                    Circle()
                        .fill(.red)
                        .frame(width: 9, height: 9)
                        .overlay(Circle().stroke(.white, lineWidth: 1.5))
                }
            }

            if controller.trailCoordinates.count >= 2 {
                MapPolyline(coordinates: controller.trailCoordinates)
                    .stroke(.mint.opacity(0.9), style: StrokeStyle(lineWidth: 2.5, dash: [5, 5]))
            }

            if isDryRunActive, let ghostCoord = dryRunCoord {
                Annotation("Dry-Run", coordinate: ghostCoord) {
                    ZStack {
                        Circle()
                            .fill(.cyan.opacity(0.28))
                            .frame(width: 38, height: 38)
                        Image(systemName: "airplane")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.cyan)
                            .rotationEffect(.degrees(dryRunHeading - 90))
                    }
                }
            }

            if controller.telemetry.hasValidGPS {
                Annotation("Neo 2", coordinate: controller.telemetry.coordinate) {
                    ZStack {
                        Circle()
                            .fill(.ultraThinMaterial)
                            .frame(width: 32, height: 32)
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.green)
                            .rotationEffect(.degrees(controller.telemetry.heading360))
                    }
                }
            }
        }
        .mapStyle(useHybridMap ? .hybrid(elevation: .flat) : .standard(elevation: .flat))
    }

    // MARK: - Helpers

    private func pipBadge(icon: String, title: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
            Text(title)
                .font(.system(size: 10, weight: .semibold))
            Spacer()
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 9, weight: .bold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial)
    }

    private var mapPlannerBar: some View {
        HStack(spacing: 8) {
            Text("Toca mapa · Alt \(Int(controller.draftAltitudeMeters))m")
                .font(.caption.weight(.semibold).monospacedDigit())

            Button {
                controller.draftAltitudeMeters = max(3, controller.draftAltitudeMeters - 5)
            } label: {
                Image(systemName: "minus.circle.fill")
            }
            Button {
                controller.draftAltitudeMeters = min(120, controller.draftAltitudeMeters + 5)
            } label: {
                Image(systemName: "plus.circle.fill")
            }
            Button {
                controller.removeLastDraftWaypoint()
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .disabled(controller.draftWaypoints.isEmpty)

            Button("Guardar (\(controller.draftWaypoints.count))") {
                showSaveDraftAlert = true
            }
            .font(.caption.weight(.bold))
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .disabled(controller.draftWaypoints.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func hudMetric(label: String, value: String, valueColor: Color = .primary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(valueColor)
        }
    }

    private func utilityButton(icon: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
        }
        .foregroundStyle(tint)
    }

    private var statusColor: Color {
        switch controller.missionState {
        case .idle: return .secondary
        case .running, .hovering: return .green
        case .paused: return .orange
        case .completed: return .blue
        case .emergencyStopped: return .red
        }
    }

    private func prepareLaunchOptions() {
        let mission = controller.loadedMission
        let defaultAlt = min(
            max(5.0, mission?.waypoints.first?.altitudeMeters ?? 15.0),
            controller.safety.maxAltitudeMeters
        )
        launchOptions = MissionLaunchOptions(
            overrideAltitude: mission?.hasAbsoluteAltitudeWarning ?? false,
            fixedAltitudeMeters: defaultAlt,
            overrideSpeed: false,
            fixedSpeedMs: min(6.0, max(0.5, mission?.waypoints.first?.speedMs ?? 2.0)),
            capturePhotoAtEveryWaypoint: false,
            maxStickScale: controller.safety.maxStickScale,
            finishAction: controller.safety.finishAction,
            entryMode: .firstWaypoint,
            customStartIndex: 0,
            safeClimbFirst: controller.safeClimbFirstEnabled
        )
    }

    private func centerOnDrone() {
        guard controller.telemetry.hasValidGPS else { return }
        withAnimation(.easeInOut(duration: 0.35)) {
            cameraPosition = .region(MKCoordinateRegion(
                center: controller.telemetry.coordinate,
                latitudinalMeters: 120,
                longitudinalMeters: 120
            ))
        }
    }

    private func startDryRun() {
        guard let mission = controller.mission, !mission.waypoints.isEmpty else { return }
        stopDryRun()
        withAnimation(.snappy) {
            videoAsMainView = false
            controller.followDroneOnMap = false
        }
        isDryRunActive = true
        let wps = mission.waypoints
        let first = wps[0]
        dryRunCoord = first.coordinate
        dryRunStatusText = "WP 1/\(wps.count) · Alt \(Int(first.altitudeMeters))m"
        cameraPosition = .region(MKCoordinateRegion(
            center: first.coordinate,
            latitudinalMeters: max(120, mission.totalDistanceMeters * 1.4),
            longitudinalMeters: max(120, mission.totalDistanceMeters * 1.4)
        ))

        dryRunTask = Task { @MainActor in
            for i in 0..<wps.count {
                if Task.isCancelled { break }
                let a = wps[i]
                dryRunCoord = a.coordinate
                dryRunStatusText = "WP \(i + 1)/\(wps.count) · Alt \(Int(a.altitudeMeters))m"
                if i + 1 < wps.count {
                    let b = wps[i + 1]
                    dryRunHeading = GeoMath.bearingDegrees(
                        fromLat: a.latitude, fromLon: a.longitude,
                        toLat: b.latitude, toLon: b.longitude
                    )
                    let steps = 16
                    for s in 1...steps {
                        if Task.isCancelled { break }
                        let t = Double(s) / Double(steps)
                        let lat = a.latitude + (b.latitude - a.latitude) * t
                        let lon = a.longitude + (b.longitude - a.longitude) * t
                        let alt = a.altitudeMeters + (b.altitudeMeters - a.altitudeMeters) * t
                        dryRunCoord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                        dryRunStatusText = "WP \(i + 1)→\(i + 2)/\(wps.count) · Alt \(Int(alt))m"
                        try? await Task.sleep(for: .milliseconds(70))
                    }
                } else {
                    try? await Task.sleep(for: .milliseconds(600))
                }
            }
            if !Task.isCancelled {
                dryRunStatusText = "Simulación completada"
                try? await Task.sleep(for: .milliseconds(900))
                stopDryRun()
            }
        }
    }

    private func stopDryRun() {
        dryRunTask?.cancel()
        dryRunTask = nil
        isDryRunActive = false
        dryRunCoord = nil
        dryRunStatusText = ""
    }
}

// MARK: - Live Vision AI Bounding Boxes Overlay

private struct AIOverlayView: View {
    let detections: [AIDetectionBox]
    let onTapNormalized: (CGPoint) -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { loc in
                        let nx = max(0, min(1, loc.x / max(1, geo.size.width)))
                        let ny = max(0, min(1, loc.y / max(1, geo.size.height)))
                        onTapNormalized(CGPoint(x: nx, y: ny))
                    }

                ForEach(detections) { box in
                    let w = box.rect.width * geo.size.width
                    let h = box.rect.height * geo.size.height
                    let x = box.rect.minX * geo.size.width
                    let y = box.rect.minY * geo.size.height
                    let color = boxColor(for: box.kind)

                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(color, lineWidth: box.kind == .tracked ? 2.5 : 2)
                            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))

                        Text(box.label)
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(color, in: Capsule())
                            .offset(y: -18)
                    }
                    .frame(width: max(20, w), height: max(20, h))
                    .position(x: x + w / 2, y: y + h / 2)
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private func boxColor(for kind: AIDetectionKind) -> Color {
        switch kind {
        case .person: return .green
        case .animal: return .yellow
        case .tracked: return .cyan
        }
    }
}

// MARK: - Pre-Flight Mission Launch Configuration Sheet

/// A checkpoint can be resumed from the map, while normal launches start inside the sheet.
private struct BatteryLaunchAlert: ViewModifier {
    let controller: PanchoController
    var enabled = true
    @State private var presented = false

    func body(content: Content) -> some View {
        content
            .onChange(of: controller.pendingBatteryLaunch?.id) { _, id in
                presented = enabled && id != nil
            }
            .alert("Batería estimada insuficiente", isPresented: $presented,
                   presenting: controller.pendingBatteryLaunch) { pending in
                Button("Cancelar", role: .cancel) { controller.cancelBatteryLaunch() }
                Button("Continuar", role: .destructive) { controller.confirmBatteryLaunch(id: pending.id) }
            } message: { pending in
                Text(pending.message)
            }
    }
}

private struct MissionLaunchConfigSheet: View {
    @Bindable var controller: PanchoController
    @Binding var options: MissionLaunchOptions
    @State private var launchError: String?
    @Environment(\.dismiss) private var dismiss

    private var isAirborne: Bool {
        controller.telemetry.relativeAltitude >= PanchoController.minimumAirborneAltitudeMeters
    }

    private var willRunRelativeNoGPS: Bool {
        !controller.hasAdequateGPS && (controller.loadedMission?.supportsNoGPSExecution ?? false)
    }

    private var resolvedEntryIndex: Int {
        guard let mission = controller.loadedMission else { return 0 }
        return controller.resolveEntryIndex(for: options, in: mission)
    }

    private var distanceToEntryMeters: Double? {
        controller.distanceToWaypoint(at: resolvedEntryIndex)
    }

    private var routeCheck: RouteCheck? {
        guard let mission = controller.loadedMission, controller.hasAdequateGPS || willRunRelativeNoGPS else { return nil }
        return PreFlightValidator.checkRoute(
            mission: mission, startIndex: willRunRelativeNoGPS ? 0 : resolvedEntryIndex,
            telemetry: controller.telemetry, safety: controller.safety,
            homeCoordinate: controller.homeCoordinate, relativeNoGPS: willRunRelativeNoGPS
        )
    }

    private var gpsStatusDetail: String {
        if !controller.telemetry.hasValidGPS {
            return "Sin GPS"
        }
        if let sats = controller.telemetry.gpsSatellites {
            return "\(sats) sat"
        }
        return "OK"
    }

    var body: some View {
        let check = routeCheck
        NavigationStack {
            Form {
                if let mission = controller.loadedMission {
                    Section("Resumen de ruta") {
                        LabeledContent("Misión", value: mission.name)
                        LabeledContent("Waypoints / Distancia", value: "\(mission.waypoints.count) WP · \(String(format: "%.0f m", mission.totalDistanceMeters))")
                        if let failure = check?.distanceFailure ?? launchError {
                            Label(failure, systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.red)
                        }
                        if let check {
                            LabeledContent("Batería estimada para la ruta", value: "\(check.requiredPercent)%")
                            Text(willRunRelativeNoGPS
                                 ? "Desplazamientos y \(check.reservePercent)% de reserva."
                                 : "Incluye aproximación, regreso a Home y \(check.reservePercent)% de reserva.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let warning = check.batteryWarning {
                                Label(warning, systemImage: "battery.25percent")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.red)
                            }
                        }
                        if controller.telemetry.batteryPercent == nil {
                            Label("Sin lectura de batería. Comprueba la carga antes de iniciar.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                        if willRunRelativeNoGPS {
                            Label("Sin GPS: se ejecutará en modo relativo por bloques (IMU + brújula).", systemImage: "gyroscope")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                        if mission.hasAbsoluteAltitudeWarning && !options.overrideAltitude {
                            Text(mission.altitudeWarningMessage ?? "⚠️ Altitud absoluta AMSL detectada. Activa 'Fijar altura constante' abajo.")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.red)
                        }
                    }

                    if !willRunRelativeNoGPS && !mission.waypoints.isEmpty {
                        Section("Punto de entrada y aproximación") {
                            Picker("Iniciar desde", selection: $options.entryMode) {
                                ForEach(MissionEntryMode.allCases) { mode in
                                    Text(mode.rawValue).tag(mode)
                                }
                            }
                            if options.entryMode == .customWaypoint && mission.waypoints.count > 1 {
                                Stepper(
                                    "Waypoint inicial: WP \(min(options.customStartIndex + 1, mission.waypoints.count)) de \(mission.waypoints.count)",
                                    value: $options.customStartIndex,
                                    in: 0...(mission.waypoints.count - 1)
                                )
                            }
                            Toggle(isOn: $options.safeClimbFirst) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Ascenso vertical seguro (Climb-First)")
                                    Text("Si el WP inicial está a > 5 m y más alto, sube primero en vertical.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("Altura de vuelo") {
                    Picker("Modo de altura", selection: $options.overrideAltitude) {
                        Text("Respetar altura de la ruta / KMZ").tag(false)
                        Text("Fijar altura constante").tag(true)
                    }
                    if options.overrideAltitude {
                        VStack(alignment: .leading, spacing: 4) {
                            LabeledContent("Altura fija", value: "\(Int(options.fixedAltitudeMeters)) m")
                            Slider(
                                value: $options.fixedAltitudeMeters,
                                in: 3...max(10, controller.safety.maxAltitudeMeters),
                                step: 1
                            )
                        }
                    }
                }

                Section("Velocidad y control") {
                    Picker("Modo de velocidad", selection: $options.overrideSpeed) {
                        Text("Respetar velocidad de la ruta").tag(false)
                        Text("Fijar velocidad constante").tag(true)
                    }
                    if options.overrideSpeed {
                        VStack(alignment: .leading, spacing: 4) {
                            LabeledContent("Velocidad", value: String(format: "%.1f m/s", options.fixedSpeedMs))
                            Slider(value: $options.fixedSpeedMs, in: 0.5...6.0, step: 0.5)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Potencia máx. de stick", value: "\(Int(options.maxStickScale * 100))%")
                        Slider(value: $options.maxStickScale, in: 0.15...0.80, step: 0.05)
                    }

                    Picker("Perfil de vuelo / viento", selection: $controller.safety.flightProfile) {
                        ForEach(FlightProfile.allCases) { profile in
                            Text(profile.rawValue).tag(profile)
                        }
                    }

                    Toggle("Alertas sonoras y vibración en vuelo", isOn: $controller.safety.audioAlertsEnabled)

                    Picker("Al terminar la misión", selection: $options.finishAction) {
                        ForEach(MissionFinishAction.allCases) { action in
                            Text(action.rawValue).tag(action)
                        }
                    }

                    Toggle("Capturar foto 1080p en cada waypoint", isOn: $options.capturePhotoAtEveryWaypoint)
                }

                Section("Checklist pre-vuelo") {
                    checkRow("RC-N3 conectado", ok: controller.isConnected)
                    if willRunRelativeNoGPS {
                        checkRow("Modo bloques sin GPS", ok: true, detail: "IMU/Brújula")
                    } else {
                        checkRow(
                            "GPS válido (≥ \(PanchoController.minimumGPSSatellites) sat)",
                            ok: controller.hasAdequateGPS,
                            detail: gpsStatusDetail
                        )
                    }
                    if !willRunRelativeNoGPS, let dist = distanceToEntryMeters {
                        let exceedsApproachLimit = SafetyLimits.exceedsLegLimit(dist)
                        let distColor: Color = exceedsApproachLimit ? .red : (dist > 50 ? .orange : .green)
                        HStack {
                            Image(systemName: exceedsApproachLimit ? "xmark.octagon.fill" : (dist > 50 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                                .foregroundStyle(distColor)
                            Text("Distancia a WP \(resolvedEntryIndex + 1)")
                            Spacer()
                            Text(String(format: "%.0f m (máx %.0f m)", dist, SafetyLimits.maxLegMeters))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(exceedsApproachLimit ? .red : .secondary)
                        }
                        if dist > 5.0 && controller.telemetry.hasValidGPS {
                            Button {
                                controller.relocateMissionToDrone()
                                options.entryMode = .firstWaypoint
                                options.customStartIndex = 0
                            } label: {
                                Label("Trasladar ruta a mi posición actual", systemImage: "location.viewfinder")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .tint(exceedsApproachLimit ? .red : .blue)
                        }
                    }
                    checkRow(
                        "Modo de vuelo válido",
                        ok: PreFlightValidator.validMissionFlightStates.contains(controller.telemetry.flightStateCode),
                        detail: controller.telemetry.flightModeName
                    )
                    if let check, let battery = check.availablePercent {
                        checkRow("Batería disponible", ok: check.batteryWarning == nil, detail: "\(battery)%")
                    }
                    checkRow(
                        "Dron en vuelo (≥ 0.5 m)",
                        ok: isAirborne,
                        detail: String(format: "%.1f m", controller.telemetry.relativeAltitude)
                    )
                }
            }
            .modifier(BatteryLaunchAlert(controller: controller))
            .onChange(of: controller.missionState.isActive) { _, active in
                if active { dismiss() }
            }
            .onChange(of: controller.lastMissionError) { _, error in launchError = error }
            .onChange(of: options) { launchError = nil }
            .onDisappear { controller.cancelBatteryLaunch() }
            .navigationTitle("Configurar Vuelo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Iniciar Vuelo") {
                        controller.startMission(with: options)
                        launchError = controller.lastMissionError
                    }
                    .disabled(check?.distanceFailure != nil)
                    .bold()
                    .tint(.blue)
                }
            }
        }
    }

    private func checkRow(_ title: String, ok: Bool, detail: String? = nil) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
            Text(title)
            Spacer()
            if let detail {
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}
