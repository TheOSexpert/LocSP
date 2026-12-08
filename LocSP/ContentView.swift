import SwiftUI
import MapKit
import UniformTypeIdentifiers

enum SpoofMode: String, CaseIterable {
    case singlePoint = "Punto Fisso"
    case routeWalk = "Percorso"
}

enum TravelSpeed: String, CaseIterable {
    case walk = "Camminata (5 km/h)"
    case bike = "Bici (18 km/h)"
    case car = "Auto (50 km/h)"

    var metersPerSecond: Double {
        switch self {
        case .walk: return 1.4
        case .bike: return 5.0
        case .car: return 13.9
        }
    }
}

struct ContentView: View {
    @StateObject private var locationManager = LocationManager()
    @State private var cameraPosition: MapCameraPosition = .automatic

    // Modalità e coordinate
    @State private var spoofMode: SpoofMode = .singlePoint
    @State private var travelSpeed: TravelSpeed = .walk
    @State private var selectedCoordinate = CLLocationCoordinate2D(latitude: 41.9028, longitude: 12.4964)
    @State private var destinationCoordinate: CLLocationCoordinate2D?
    @State private var routePolyline: MKPolyline?
    @State private var routeCoordinates: [CLLocationCoordinate2D] = []

    // Ricerca luoghi
    @State private var searchText = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var isSearching = false

    // Importazione pairing file
    @State private var showingFileImporter = false

    var body: some View {
        ZStack(alignment: .bottom) {
            MapReader { proxy in
                Map(position: $cameraPosition) {
                    Annotation("Partenza / Posizione", coordinate: selectedCoordinate) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.title)
                            .foregroundColor(.red)
                            .background(Circle().fill(.white))
                    }

                    if spoofMode == .routeWalk, let dest = destinationCoordinate {
                        Annotation("Destinazione", coordinate: dest) {
                            Image(systemName: "flag.checkered.circle.fill")
                                .font(.title)
                                .foregroundColor(.green)
                                .background(Circle().fill(.white))
                        }
                    }

                    if let simCoord = locationManager.currentSimulatedCoordinate, locationManager.isWalkingRoute {
                        Annotation("Posizione Attuale", coordinate: simCoord) {
                            Circle()
                                .fill(.blue)
                                .frame(width: 16, height: 16)
                                .overlay(Circle().stroke(.white, lineWidth: 2))
                        }
                    }

                    if spoofMode == .routeWalk, let polyline = routePolyline {
                        MapPolyline(polyline)
                            .stroke(.blue, lineWidth: 5)
                    }
                }
                .onTapGesture { position in
                    hideKeyboard()
                    if let coord = proxy.convert(position, from: .local) {
                        if spoofMode == .singlePoint {
                            selectedCoordinate = coord
                            if locationManager.isSimulating {
                                locationManager.updateLocation(lat: coord.latitude, lon: coord.longitude)
                            }
                        } else {
                            destinationCoordinate = coord
                            calculateRoute()
                        }
                    }
                }
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                searchBarView
                Spacer()
                controlPanelView
            }
        }
        .sheet(isPresented: $showingFileImporter) {
            PairingDocumentPicker { url in
            locationManager.savePairingFile(from: url)
            }
        }
    }

    // MARK: - Barra di Ricerca
    private var searchBarView: some View {
        VStack(spacing: 6) {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField(
                    spoofMode == .singlePoint ? "Cerca luogo o indirizzo..." : "Cerca destinazione percorso...",
                    text: $searchText
                )
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .onSubmit {
                    performSearch()
                }

                if !searchText.isEmpty {
                    Button(action: {
                        searchText = ""
                        searchResults = []
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(12)
            .background(.ultraThinMaterial)
            .cornerRadius(14)
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)

            if !searchResults.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(searchResults.enumerated()), id: \.offset) { _, item in
                            Button(action: {
                                selectSearchResult(item)
                            }) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name ?? "Luogo")
                                        .font(.subheadline)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.primary)
                                    if let subtitle = item.placemark.title {
                                        Text(subtitle)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 10)
                                .padding(.horizontal, 12)
                            }
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 180)
                .background(.ultraThinMaterial)
                .cornerRadius(12)
                .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    // MARK: - Pannello Controlli Inferiore
    private var controlPanelView: some View {
        VStack(spacing: 12) {
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(locationManager.hasPairingFile ? Color.green : Color.orange)
                        .frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(locationManager.hasPairingFile ? "RemotePairing OK" : "RemotePairing mancante")
                            .font(.caption)
                            .fontWeight(.medium)
                        Text(locationManager.hasLockdownPairingFile ? "Lockdown importato (opzionale)" : "Lockdown opzionale")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                Button(action: { showingFileImporter = true }) {
                    Label("Importa plist", systemImage: "doc.badge.plus")
                        .font(.caption)
                        .fontWeight(.semibold)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Text("Per il GPS importa il plist RemotePairing. Il Lockdown plist è separato e non serve per avviare la simulazione.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Picker("Modalità", selection: $spoofMode) {
                ForEach(SpoofMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: spoofMode) { _, newMode in
                if newMode == .singlePoint {
                    locationManager.stopRouteWalk()
                }
            }

            if spoofMode == .routeWalk {
                Picker("Velocità", selection: $travelSpeed) {
                    ForEach(TravelSpeed.allCases, id: \.self) { speed in
                        Text(speed.rawValue).tag(speed)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(spacing: 2) {
                Text(String(format: "Partenza: %.5f, %.5f", selectedCoordinate.latitude, selectedCoordinate.longitude))
                    .font(.caption2.monospaced())
                    .foregroundColor(.secondary)
                if spoofMode == .routeWalk, let dest = destinationCoordinate {
                    Text(String(format: "Destinazione: %.5f, %.5f", dest.latitude, dest.longitude))
                        .font(.caption2.monospaced())
                        .foregroundColor(.green)
                }
            }

            HStack(spacing: 12) {
                Button(action: {
                    if spoofMode == .singlePoint {
                        locationManager.startSimulation(lat: selectedCoordinate.latitude, lon: selectedCoordinate.longitude)
                    } else {
                        locationManager.startRouteWalk(coordinates: routeCoordinates, speedMetersPerSecond: travelSpeed.metersPerSecond)
                    }
                }) {
                    Text(primaryButtonTitle)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!locationManager.hasPairingFile || locationManager.isBusy || (spoofMode == .routeWalk && routeCoordinates.isEmpty))
                
                if locationManager.isSimulating || locationManager.isWalkingRoute {
                    Button(action: {
                        locationManager.stopSimulation()
                    }) {
                        Text("Stop")
                            .fontWeight(.semibold)
                            .padding(.vertical, 12)
                            .padding(.horizontal, 16)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }

            if !locationManager.statusMessage.isEmpty {
                Text(locationManager.statusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .background(.ultraThinMaterial)
        .cornerRadius(20)
        .padding(.horizontal)
        .padding(.bottom, 10)
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }

    private var primaryButtonTitle: String {
        if spoofMode == .singlePoint {
            return locationManager.isSimulating ? "Aggiorna Posizione" : "Simula Posizione"
        } else {
            return locationManager.isWalkingRoute ? "In Cammino..." : "Avvia Percorso"
        }
    }

    // MARK: - Funzioni Ricerca e Calcolo Percorso
    private func performSearch() {
        guard !searchText.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = searchText
        let search = MKLocalSearch(request: request)
        search.start { response, _ in
            self.searchResults = response?.mapItems ?? []
        }
    }

    private func selectSearchResult(_ item: MKMapItem) {
        let coord = item.placemark.coordinate
        searchResults = []
        searchText = item.name ?? ""
        hideKeyboard()

        if spoofMode == .singlePoint {
            selectedCoordinate = coord
            cameraPosition = .region(MKCoordinateRegion(center: coord, span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)))
            if locationManager.isSimulating {
                locationManager.updateLocation(lat: coord.latitude, lon: coord.longitude)
            }
        } else {
            destinationCoordinate = coord
            calculateRoute()
        }
    }

    private func calculateRoute() {
        guard let dest = destinationCoordinate else { return }
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: selectedCoordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: dest))
        request.transportType = .walking

        let directions = MKDirections(request: request)
        directions.calculate { response, _ in
            guard let route = response?.routes.first else { return }
            self.routePolyline = route.polyline
            self.routeCoordinates = route.polyline.coordinates
            self.cameraPosition = .rect(route.polyline.boundingMapRect.insetBy(dx: -500, dy: -500))
        }
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

extension MKPolyline {
    var coordinates: [CLLocationCoordinate2D] {
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: pointCount)
        getCoordinates(&coords, range: NSRange(location: 0, length: pointCount))
        return coords
    }
}

struct PairingDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.data, .propertyList, .xml, .plainText]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void

        init(onPick: @escaping (URL) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            }
        }
    }
}