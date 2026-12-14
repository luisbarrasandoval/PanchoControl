import SwiftUI
import UniformTypeIdentifiers

struct MissionsView: View {
    @Bindable var controller: PanchoController
    var onOpenFlight: () -> Void = {}
    private enum FileImportTarget {
        case loadMission
        case editKMZ
    }

    @State private var showFileImporter = false
    @State private var fileImportTarget: FileImportTarget = .loadMission
    @State private var editingKMZDocument: KMZEditableDocument?
    @State private var importErrorMessage: String?
    @State private var showScriptSheet = false
    @State private var showGridSheet = false
    @State private var showOrbitSheet = false
    @State private var showCableCamSheet = false
    @State private var renamingRoute: SavedRoute?
    @State private var renameText = ""

    // Grid Generator parameters
    @State private var gridWidth: Double = 40
    @State private var gridHeight: Double = 30
    @State private var gridAlt: Double = 20
    @State private var gridOverlap: Double = 70
    @State private var gridAutoPhoto = true

    // Orbit / Spiral Generator parameters
    @State private var orbitRadius: Double = 15
    @State private var orbitStartAlt: Double = 10
    @State private var orbitEndAlt: Double = 20
    @State private var orbitTurns: Double = 1.0
    @State private var orbitClockwise = true
    @State private var orbitAutoPhoto = false

    // Cable-Cam Generator parameters
    @State private var cableDistance: Double = 30
    @State private var cableHeading: Double = 0
    @State private var cableStartAlt: Double = 8
    @State private var cableEndAlt: Double = 15
    @State private var cableRoundTrip = true
    @State private var cableAutoPhoto = false
    @State private var scriptText = """
    VELOCIDAD 2.0
    SUBIR 5
    DERECHA 20
    GIRAR 90
    ADELANTE 20
    ESPERAR 2
    """

    private let allowedTypes: [UTType] = {
        var types: [UTType] = [.plainText, .xml, .zip]
        if let kmz = UTType(filenameExtension: "kmz") { types.append(kmz) }
        if let kml = UTType(filenameExtension: "kml") { types.append(kml) }
        if let wpml = UTType(filenameExtension: "wpml") { types.append(wpml) }
        return types
    }()

    var body: some View {
        NavigationStack {
            List {
                // Active mission card
                if let mission = controller.mission {
                    Section("Misión activa") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                iconBadge("flag.checkered", color: .blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mission.name)
                                        .font(.headline)
                                    Text("\(mission.waypoints.count) waypoints · \(String(format: "%.0f m", mission.totalDistanceMeters)) · \(mission.sourceFormat)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }

                            HStack(spacing: 8) {
                                Button {
                                    onOpenFlight()
                                } label: {
                                    Label("Ir a Vuelo", systemImage: "location.north.circle.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)

                                Button {
                                    controller.saveCurrentMissionToLibrary()
                                } label: {
                                    Label("Guardar", systemImage: "tray.and.arrow.down")
                                        .font(.subheadline.weight(.medium))
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                            }

                            if mission.hasAbsoluteAltitudeWarning {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(mission.altitudeWarningMessage ?? "Altitud absoluta AMSL detectada.")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.red)
                                    Button {
                                        controller.applySafeRelativeAltitude(min(15.0, controller.safety.maxAltitudeMeters))
                                    } label: {
                                        Label("Aplicar altura relativa segura (15 m)", systemImage: "shield.checkered")
                                            .font(.caption.weight(.bold))
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .buttonBorderShape(.capsule)
                                    .tint(.orange)
                                }
                                .padding(10)
                                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        .padding(.vertical, 4)

                        DisclosureGroup("Ver \(mission.waypoints.count) waypoints") {
                            ForEach(mission.waypoints) { wp in
                                HStack {
                                    Text("\(wp.index + 1)")
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 22)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(wp.label)
                                            .font(.subheadline)
                                        Text(String(format: "%.5f, %.5f", wp.latitude, wp.longitude))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(String(format: "%.0fm", wp.altitudeMeters))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                // Route Manager
                Section("Administrador de Rutas") {
                    if controller.savedRoutes.isEmpty {
                        ContentUnavailableView(
                            "Sin rutas guardadas",
                            systemImage: "map",
                            description: Text("Graba un vuelo manual en Vuelo o importa un archivo KMZ para replicarlo cuando quieras.")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(controller.savedRoutes) { route in
                            HStack(spacing: 12) {
                                iconBadge(
                                    route.sourceFormat == "Grabada" ? "record.circle.fill" : "doc.zipper",
                                    color: route.sourceFormat == "Grabada" ? .red : .blue
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(route.name)
                                            .font(.body.weight(.medium))
                                        let photoCount = route.waypoints.filter(\.capturePhoto).count
                                        if photoCount > 0 {
                                            Label("\(photoCount)", systemImage: "camera.fill")
                                                .font(.caption2.weight(.bold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.indigo.opacity(0.22), in: Capsule())
                                                .foregroundStyle(.indigo)
                                        }
                                    }
                                    Text(String(format: "%d WP · %.0f m · %@ · %@",
                                                route.waypoints.count,
                                                route.totalDistanceMeters,
                                                route.sourceFormat,
                                                route.createdAt.formatted(date: .abbreviated, time: .shortened)))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                let isCurrentlyLoaded = controller.loadedMission == route.toMissionPlan()

                                Button {
                                    controller.loadSavedRoute(route)
                                    onOpenFlight()
                                } label: {
                                    Label(
                                        isCurrentlyLoaded ? "Cargada" : "Cargar",
                                        systemImage: isCurrentlyLoaded ? "checkmark.circle.fill" : "play.fill"
                                    )
                                    .font(.caption.weight(.bold))
                                }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                                .tint(isCurrentlyLoaded ? .green : .blue)

                                ShareLink(
                                    item: KMLExporter.generateKML(for: route),
                                    subject: Text(route.name)
                                ) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.body)
                                }
                                .buttonStyle(.borderless)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    controller.deleteSavedRoute(id: route.id)
                                } label: {
                                    Label("Eliminar", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    renamingRoute = route
                                    renameText = route.name
                                } label: {
                                    Label("Renombrar", systemImage: "pencil")
                                }
                                .tint(.orange)
                            }
                        }
                    }
                }

                // Procedural Mission Generators (Enterprise / Cinema / Timelapse)
                Section("Generadores Inteligentes") {
                    Button {
                        showGridSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            iconBadge("square.grid.3x3.fill", color: .teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Mapeo Automático en Grilla")
                                    .foregroundStyle(.primary)
                                Text("Fotogrametría en zigzag con fotos 1080p automáticas")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        showOrbitSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            iconBadge("circle.dashed.inset.filled", color: .purple)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Órbita / Espiral Cinemática POI")
                                    .foregroundStyle(.primary)
                                Text("Rodea un punto mirando siempre al centro")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        showCableCamSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            iconBadge("video.badge.waveform.fill", color: .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Cable-Cam a medida (A → B)")
                                    .foregroundStyle(.primary)
                                Text("Riel suave con cambio de altura e ida/vuelta")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Import & Script Creator
                Section("Importar / Comandos") {
                    Button {
                        fileImportTarget = .loadMission
                        showFileImporter = true
                    } label: {
                        HStack(spacing: 12) {
                            iconBadge("folder.fill", color: .blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Importar KMZ / KML / WPML")
                                    .foregroundStyle(.primary)
                                Text("Desde Archivos del iPhone o iCloud Drive")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        fileImportTarget = .editKMZ
                        showFileImporter = true
                    } label: {
                        HStack(spacing: 12) {
                            iconBadge("slider.horizontal.below.square.and.square.filled", color: .teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Editor KMZ / KML sin pérdida")
                                    .foregroundStyle(.primary)
                                Text("Modifica waypoints conservando todos los metadatos WPML y archivos ZIP")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        showScriptSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            iconBadge("puzzlepiece.extension.fill", color: .indigo)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Editor visual de ruta (Bloques)")
                                    .foregroundStyle(.primary)
                                Text("Arma comandos tipo Scratch con vista previa 2D")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Safety Limits
                Section("Límites de seguridad y comportamiento") {
                    Picker("Al terminar la misión", selection: $controller.safety.finishAction) {
                        ForEach(MissionFinishAction.allCases) { action in
                            Text(action.rawValue).tag(action)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Alerta batería baja", value: "\(controller.safety.lowBatteryWarningPercent)%")
                        Slider(
                            value: Binding(
                                get: { Double(controller.safety.lowBatteryWarningPercent) },
                                set: { controller.safety.lowBatteryWarningPercent = Int($0) }
                            ),
                            in: 15...40,
                            step: 5
                        )
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Potencia máx. de stick", value: "\(Int(controller.safety.maxStickScale * 100))%")
                        Slider(value: $controller.safety.maxStickScale, in: 0.15...0.80, step: 0.05)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Altura máxima", value: String(format: "%.0f m", controller.safety.maxAltitudeMeters))
                        Slider(value: $controller.safety.maxAltitudeMeters, in: 5...120, step: 5)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Geovalla desde Home", value: String(format: "%.0f m", controller.safety.maxDistanceFromHomeMeters))
                        Slider(value: $controller.safety.maxDistanceFromHomeMeters, in: 20...1_000, step: 10)
                        Text("Distancia máxima entre waypoints: 1 km.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Misiones")
            .fullScreenCover(isPresented: $showScriptSheet) {
                BlockRouteEditorView(
                    controller: controller,
                    scriptText: $scriptText
                )
            }
            .fullScreenCover(isPresented: Binding(
                get: { editingKMZDocument != nil },
                set: { if !$0 { editingKMZDocument = nil } }
            )) {
                if let doc = editingKMZDocument {
                    KMZEditorView(
                        controller: controller,
                        document: doc,
                        onLoadAndFly: onOpenFlight
                    )
                }
            }
            .sheet(isPresented: $showGridSheet) {
                NavigationStack {
                    Form {
                        Section("Área de escaneo (centrada en el dron)") {
                            LabeledContent("Ancho", value: "\(Int(gridWidth)) m")
                            Slider(value: $gridWidth, in: 15...200, step: 5)
                            LabeledContent("Largo", value: "\(Int(gridHeight)) m")
                            Slider(value: $gridHeight, in: 15...200, step: 5)
                            LabeledContent("Altura", value: "\(Int(gridAlt)) m")
                            Slider(value: $gridAlt, in: 8...100, step: 2)
                            LabeledContent("Solape (Overlap)", value: "\(Int(gridOverlap))%")
                            Slider(value: $gridOverlap, in: 40...85, step: 5)
                            Toggle("Disparar foto 1080p en cada punto", isOn: $gridAutoPhoto)
                        }
                    }
                    .navigationTitle("Grilla de Mapeo")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancelar") { showGridSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Generar") {
                                let lat = controller.telemetry.hasValidGPS ? controller.telemetry.latitude : -37.4620
                                let lon = controller.telemetry.hasValidGPS ? controller.telemetry.longitude : -72.3324
                                let plan = MissionGenerators.generateMappingGrid(
                                    name: "Grilla \(Int(gridWidth))x\(Int(gridHeight))m",
                                    centerLat: lat,
                                    centerLon: lon,
                                    widthMeters: gridWidth,
                                    heightMeters: gridHeight,
                                    altitudeMeters: gridAlt,
                                    overlapPercent: gridOverlap,
                                    headingDegrees: controller.telemetry.heading360,
                                    autoPhoto: gridAutoPhoto
                                )
                                controller.loadGeneratedMission(plan)
                                showGridSheet = false
                            }
                            .bold()
                        }
                    }
                }
            }
            .sheet(isPresented: $showOrbitSheet) {
                NavigationStack {
                    Form {
                        Section("Órbita / Espiral alrededor de tu ubicación") {
                            LabeledContent("Radio", value: "\(Int(orbitRadius)) m")
                            Slider(value: $orbitRadius, in: 5...80, step: 1)
                            LabeledContent("Altura inicial", value: "\(Int(orbitStartAlt)) m")
                            Slider(value: $orbitStartAlt, in: 3...80, step: 1)
                            LabeledContent("Altura final (Espiral)", value: "\(Int(orbitEndAlt)) m")
                            Slider(value: $orbitEndAlt, in: 3...80, step: 1)
                            LabeledContent("Vueltas", value: String(format: "%.1f", orbitTurns))
                            Slider(value: $orbitTurns, in: 0.5...3.0, step: 0.5)
                            Toggle("Sentido horario", isOn: $orbitClockwise)
                            Toggle("Foto en cada waypoint (Ghost/3D)", isOn: $orbitAutoPhoto)
                        }
                    }
                    .navigationTitle("Órbita / Espiral POI")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancelar") { showOrbitSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Generar") {
                                let lat = controller.telemetry.hasValidGPS ? controller.telemetry.latitude : -37.4620
                                let lon = controller.telemetry.hasValidGPS ? controller.telemetry.longitude : -72.3324
                                let plan = MissionGenerators.generateOrbit(
                                    name: "Órbita R\(Int(orbitRadius))m",
                                    poiLat: lat,
                                    poiLon: lon,
                                    radiusMeters: orbitRadius,
                                    startAltitudeMeters: orbitStartAlt,
                                    endAltitudeMeters: orbitEndAlt,
                                    turns: orbitTurns,
                                    clockwise: orbitClockwise,
                                    capturePhotos: orbitAutoPhoto
                                )
                                controller.loadGeneratedMission(plan)
                                showOrbitSheet = false
                            }
                            .bold()
                        }
                    }
                }
            }
            .sheet(isPresented: $showCableCamSheet) {
                NavigationStack {
                    Form {
                        Section("Trayectoria lineal A → B") {
                            LabeledContent("Distancia", value: "\(Int(cableDistance)) m")
                            Slider(value: $cableDistance, in: 10...150, step: 5)
                            LabeledContent("Rumbo", value: "\(Int(cableHeading))°")
                            Slider(value: $cableHeading, in: 0...355, step: 5)
                            LabeledContent("Altura inicio (A)", value: "\(Int(cableStartAlt)) m")
                            Slider(value: $cableStartAlt, in: 3...80, step: 1)
                            LabeledContent("Altura fin (B)", value: "\(Int(cableEndAlt)) m")
                            Slider(value: $cableEndAlt, in: 3...80, step: 1)
                            Toggle("Ida y vuelta", isOn: $cableRoundTrip)
                            Toggle("Foto en cada tramo (Timelapse)", isOn: $cableAutoPhoto)
                        }
                    }
                    .navigationTitle("Cable-Cam")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancelar") { showCableCamSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Generar") {
                                let lat = controller.telemetry.hasValidGPS ? controller.telemetry.latitude : -37.4620
                                let lon = controller.telemetry.hasValidGPS ? controller.telemetry.longitude : -72.3324
                                let rad = cableHeading * .pi / 180.0
                                let endCoord = GeoMath.offsetCoordinate(
                                    lat: lat, lon: lon,
                                    northMeters: cableDistance * cos(rad),
                                    eastMeters: cableDistance * sin(rad)
                                )
                                let plan = MissionGenerators.generateCableCam(
                                    name: "Cable-Cam \(Int(cableDistance))m",
                                    startLat: lat, startLon: lon, startAlt: cableStartAlt,
                                    endLat: endCoord.lat, endLon: endCoord.lon, endAlt: cableEndAlt,
                                    roundTrip: cableRoundTrip,
                                    capturePhotos: cableAutoPhoto
                                )
                                controller.loadGeneratedMission(plan)
                                showCableCamSheet = false
                            }
                            .bold()
                        }
                    }
                }
            }
            .alert("Renombrar ruta", isPresented: Binding(
                get: { renamingRoute != nil },
                set: { if !$0 { renamingRoute = nil } }
            )) {
                TextField("Nuevo nombre", text: $renameText)
                Button("Guardar") {
                    if let route = renamingRoute {
                        controller.renameSavedRoute(id: route.id, newName: renameText)
                    }
                    renamingRoute = nil
                }
                Button("Cancelar", role: .cancel) { renamingRoute = nil }
            }
            .alert("Error al abrir archivo", isPresented: Binding(
                get: { importErrorMessage != nil },
                set: { if !$0 { importErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importErrorMessage ?? "")
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: allowedTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    switch fileImportTarget {
                    case .loadMission:
                        if !controller.loadMission(from: url), let message = controller.lastMissionError {
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                importErrorMessage = message
                            }
                        }
                    case .editKMZ:
                        do {
                            let doc = try KMZEditableDocument.load(from: url)
                            // Wait for UIDocumentPickerViewController to finish dismissing before presenting fullScreenCover
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                editingKMZDocument = doc
                            }
                        } catch {
                            let msg = error.localizedDescription
                            controller.log("Error abriendo KMZ en editor: \(msg)", category: .mission)
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                importErrorMessage = msg
                            }
                        }
                    }
                case .failure(let error):
                    let msg = error.localizedDescription
                    controller.log("Error en selector de archivos: \(msg)", category: .mission)
                    importErrorMessage = msg
                }
            }
        }
    }

    private func iconBadge(_ systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(color, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
