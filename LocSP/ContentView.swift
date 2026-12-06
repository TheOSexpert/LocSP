import SwiftUI
import MapKit
import UniformTypeIdentifiers

enum MovementMode: String, CaseIterable, Identifiable {
    case singlePoint = "Punto Fisso"
    case routeWalk = "Percorso A -> B"
    var id: String { rawValue }
}

enum TravelSpeed: Double, CaseIterable, Identifiable {
    case walk = 1.4      // ~5 km/h
    case run = 3.5       // ~12.6 km/h
    case drive = 13.8    // ~50 km/h
    
    var id: Double { rawValue }
    var label: String {
        switch self {
        case .walk: return "Camminata"
        case .run: return "Corsa"
        case .drive: return "Auto"
        }
    }
}

struct ContentView: View {
    @StateObject private var manager = LocationManager()
    @State private var cameraPosition: MapCameraPosition = .automatic
    
    // Coordinate Punto A (o punto singolo) e Punto B (destinazione percorso)
    @State private var pointA = CLLocationCoordinate2D(latitude: 40.6327, longitude: 17.9417)
    @State private var pointB = CLLocationCoordinate2D(latitude: 40.6380, longitude: 17.9450)
    @State private var routePolyline: MKPolyline?
    
    // Modalità e velocità
    @State private var mode: MovementMode = .singlePoint
    @State private var speed: TravelSpeed = .walk
    @State private var settingDestinationB = false
    
    // Barra di ricerca
    @State private var searchText = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var isSearching = false
    @State private var showFileImporter = false
    
    var body: some View {
        ZStack {
            // 1. MAPPA INTERATTIVA
            MapReader { proxy in
                Map(position: $cameraPosition) {
                    Marker(mode == .singlePoint ? "Target GPS" : "Partenza (A)", coordinate: pointA)
                        .tint(.red)
                    
                    if mode == .routeWalk {
                        Marker("Destinazione (B)", coordinate: pointB)
                            .tint(.green)
                        
                        if let current = manager.currentSimulatedCoordinate {
                            Annotation("Posizione Attuale", coordinate: current) {
                                Circle()
                                    .fill(Color.blue)
                                    .frame(width: 16, height: 16)
                                    .overlay(Circle().stroke(Color.white, lineWidth: 3))
                                    .shadow(radius: 4)
                            }
                        }
                        
                        if let routePolyline {
                            MapPolyline(routePolyline)
                                .stroke(.blue, lineWidth: 5)
                        }
                    }
                }
                .onTapGesture { position in
                    guard let coordinate = proxy.convert(position, from: .local) else { return }
                    hideKeyboard()
                    
                    if mode == .singlePoint {
                        pointA = coordinate
                        if manager.isSimulating {
                            manager.updateLocation(lat: coordinate.latitude, lon: coordinate.longitude)
                        }
                    } else {
                        if settingDestinationB {
                            pointB = coordinate
                        } else {
                            pointA = coordinate
                        }
                        calculateRoute()
                    }
                }
            }
            .ignoresSafeArea()
            
            // 2. OVERLAY SUPERIORE (BARRA DI RICERCA) & INFERIORE (PANNELLO CONTROLLI)
            VStack {
                searchBarView
                Spacer()
                controlPanelView
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.data, .propertyList, .item],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                manager.savePairingFile(from: url)
            }
        }
        .onChange(of: mode) { _, newMode in
            if newMode == .routeWalk {
                calculateRoute()
            } else {
                manager.stopRouteWalk()
            }
        }
    }
    
    // MARK: - Barra di Ricerca MKLocalSearch
    private var searchBarView: some View {
        VStack(spacing: 4) {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("Cerca città, via o luogo...", text: $searchText)
                    .textFieldStyle(.plain)
                    .submitLabel(.search)
                    .onSubmit { performSearch() }
                    .onChange(of: searchText) { _, newValue in
                        if newValue.count >= 3 {
                            performSearch()
                        } else if newValue.isEmpty {
                            searchResults = []
                        }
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
            .shadow(color: .black.opacity(0.1), radius: 5, y: 2)
            
            if !searchResults.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(searchResults.enumerated()), id: \.offset) { _, item in
                            Button(action: { selectSearchResult(item) }) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name ?? "Luogo")
                                        .font(.subheadline.bold())
                                        .foregroundColor(.primary)
                                    if let title = item.placemark.title {
                                        Text(title)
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
                .frame(maxHeight: 200)
                .background(.ultraThinMaterial)
                .cornerRadius(14)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }
    
    // MARK: - Pannello Controlli Inferiore
    private var controlPanelView: some View {
        VStack(spacing: 12) {
            // Riga Pairing e Coordinate
            HStack {
                let activeCoord = (mode == .routeWalk && settingDestinationB) ? pointB : pointA
                Text(String(format: "%.5f, %.5f", activeCoord.latitude, activeCoord.longitude))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                Spacer()
                Button(manager.hasPairingFile ? "Pairing OK" : "Importa Pairing") {
                    showFileImporter = true
                }
                .font(.caption.bold())
                .foregroundColor(manager.hasPairingFile ? .green : .orange)
            }
            
            // Selettore Modalità (Punto Fisso vs Percorso A -> B)
            Picker("Modalità", selection: $mode) {
                ForEach(MovementMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            
            // Controlli extra se siamo in modalità Percorso
            if mode == .routeWalk {
                HStack {
                    Picker("Pin da spostare", selection: $settingDestinationB) {
                        Text("Sposta A").tag(false)
                        Text("Sposta B").tag(true)
                    }
                    .pickerStyle(.segmented)
                    
                    Picker("Velocità", selection: $speed) {
                        ForEach(TravelSpeed.allCases) { s in
                            Text(s.label).tag(s)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            
            // Pulsanti Principali Avvio / Stop
            HStack(spacing: 12) {
                Button(action: {
                    if mode == .singlePoint {
                        manager.startSimulation(lat: pointA.latitude, lon: pointA.longitude)
                    } else {
                        let coords = routePolyline?.coordinates ?? [pointA, pointB]
                        manager.startRouteWalk(coordinates: coords, speedMetersPerSecond: speed.rawValue)
                    }
                }) {
                    Text(primaryButtonTitle)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(manager.isWalkingRoute ? Color.orange : Color.blue)
                        .foregroundColor(.white)
                        .cornerRadius(12)
                }
                
                if manager.isSimulating || manager.isWalkingRoute {
                    Button(action: {
                        manager.stopSimulation()
                    }) {
                        Text("Ripristina")
                            .fontWeight(.semibold)
                            .padding(.vertical, 12)
                            .padding(.horizontal, 16)
                            .background(Color.red)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                    }
                }
            }
            
            if !manager.statusMessage.isEmpty {
                Text(manager.statusMessage)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .background(.ultraThinMaterial)
        .cornerRadius(20)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
    
    private var primaryButtonTitle: String {
        if mode == .singlePoint {
            return manager.isSimulating ? "Aggiorna Punto" : "Simula Posizione"
        } else {
            return manager.isWalkingRoute ? "In movimento..." : "Avvia Percorso"
        }
    }
    
    // MARK: - Funzioni Ricerca e Calcolo Percorso
    private func performSearch() {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = searchText
        let search = MKLocalSearch(request: request)
        search.start { response, _ in
            guard let items = response?.mapItems else { return }
            self.searchResults = Array(items.prefix(5))
        }
    }
    
    private func selectSearchResult(_ item: MKMapItem) {
        let coord = item.placemark.coordinate
        searchText = item.name ?? ""
        searchResults = []
        hideKeyboard()
        
        if mode == .routeWalk && settingDestinationB {
            pointB = coord
            calculateRoute()
        } else {
            pointA = coord
            if mode == .routeWalk {
                calculateRoute()
            } else if manager.isSimulating {
                manager.updateLocation(lat: coord.latitude, lon: coord.longitude)
            }
        }
        
        withAnimation {
            cameraPosition = .region(MKCoordinateRegion(
                center: coord,
                span: MKCoordinateSpan(latitudeDelta: 0.015, longitudeDelta: 0.015)
            ))
        }
    }
    
    private func calculateRoute() {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: pointA))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: pointB))
        request.transportType = .walking
        
        let directions = MKDirections(request: request)
        directions.calculate { response, _ in
            if let route = response?.routes.first {
                self.routePolyline = route.polyline
            } else {
                // Fallback linea retta se non ci sono strade pedonali
                self.routePolyline = MKPolyline(coordinates: [pointA, pointB], count: 2)
            }
        }
    }
    
    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

// Estensione per estrarre l'array di coordinate da MKPolyline
extension MKPolyline {
    var coordinates: [CLLocationCoordinate2D] {
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: pointCount)
        getCoordinates(&coords, range: NSRange(location: 0, length: pointCount))
        return coords
    }
}