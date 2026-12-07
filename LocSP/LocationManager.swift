import Foundation
import SwiftUI
import CoreLocation


enum LocSPError: LocalizedError {
    case missingPairingFile
    case invalidPairingFile
    case providerFailed
    case proxyConnectionFailed
    case rsdHandshakeFailed
    case locationServiceFailed
    case commandFailed(String)


    var errorDescription: String? {
        switch self {
        case .missingPairingFile:
            return "File di pairing mancante."
        case .invalidPairingFile:
            return "File di pairing non valido o corrotto."
        case .providerFailed:
            return "Impossibile creare il provider TCP su 10.7.0.1."
        case .proxyConnectionFailed:
            return "Connessione al tunnel fallita. Attiva la VPN di SideStore/StikDebug!"
        case .rsdHandshakeFailed:
            return "Handshake RSD con iOS fallito."
        case .locationServiceFailed:
            return "Servizio LocationSimulation non raggiungibile (attiva Modalità Sviluppatore)."
        case .commandFailed(let msg):
            return "Comando GPS fallito: \(msg)"
        }
    }
}

@MainActor
class LocationManager: ObservableObject {
    @Published var isSimulating = false
    @Published var isWalkingRoute = false
    @Published var hasPairingFile = false
    @Published var statusMessage = ""
    @Published var currentSimulatedCoordinate: CLLocationCoordinate2D?
    @Published var isBusy = false

    private let tunnelAddress = "10.7.0.1"
    private var walkTask: Task<Void, Never>?

    private var pairingFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("pairingFile.plist")
    }

    init() {
        hasPairingFile = FileManager.default.fileExists(atPath: pairingFileURL.path)
    }

    func savePairingFile(from sourceURL: URL) {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            if FileManager.default.fileExists(atPath: pairingFileURL.path) {
                try FileManager.default.removeItem(at: pairingFileURL)
            }
            try FileManager.default.copyItem(at: sourceURL, to: pairingFileURL)
            hasPairingFile = true
            statusMessage = "Pairing file salvato."
        } catch {
            statusMessage = "Errore salvataggio: \(error.localizedDescription)"
        }
    }

    // MARK: - Punto Fisso
    func startSimulation(lat: Double, lon: Double) {
        guard hasPairingFile, !isBusy else { return }
        isBusy = true
        statusMessage = "Connessione al tunnel..."

        Task {
            defer {
                Task { @MainActor in self.isBusy = false }
            }
            do {
                if session == nil {
                    let path = pairingFileURL.path
                    let ip = tunnelAddress
                    let newSession = try await Task.detached(priority: .userInitiated) {
                        try DVTLocationSession(pairingPath: path, tunnelIP: ip)
                    }.value
                    self.session = newSession
                }

                guard let activeSession = self.session else { return }
                try await Task.detached(priority: .userInitiated) {
                    try activeSession.setLocation(latitude: lat, longitude: lon)
                }.value

                self.isSimulating = true
                self.currentSimulatedCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                self.statusMessage = String(format: "GPS attivo: %.5f, %.5f", lat, lon)
            } catch {
                self.session?.close()
                self.session = nil
                self.isSimulating = false
                self.statusMessage = error.localizedDescription
            }
        }
    }

    func updateLocation(lat: Double, lon: Double) {
        statusMessage = "Invio coordinate..."
        let path = pairingFileURL.path
        let ip = tunnelAddress

        Task.detached(priority: .userInitiated) {
            do {
                try Self.executeSingleCommand(
                    pairingPath: path,
                    tunnelIP: ip,
                    action: .set(latitude: lat, longitude: lon)
                )
                await MainActor.run {
                    self.isSimulating = true
                    self.currentSimulatedCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                    self.statusMessage = "GPS attivo: \(String(format: "%.5f, %.5f", lat, lon))"
                }
            } catch {
                await MainActor.run {
                    self.statusMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Camminata / Percorso Interpolato
    func startRouteWalk(coordinates: [CLLocationCoordinate2D], speedMetersPerSecond: Double) {
        guard hasPairingFile else {
            statusMessage = "Importa prima il file di pairing!"
            return
        }
        guard coordinates.count >= 2 else {
            statusMessage = "Seleziona due punti validi per il percorso."
            return
        }

        stopRouteWalk()
        isWalkingRoute = true
        isSimulating = true
        statusMessage = "Avvio percorso in corso..."

        let path = pairingFileURL.path
        let ip = tunnelAddress

        walkTask = Task.detached(priority: .userInitiated) {
            do {
                // Genera i punti intermedi ogni 1 secondo in base alla velocità scelta
                let interpolatedPoints = Self.interpolateRoute(coordinates: coordinates, stepMeters: speedMetersPerSecond)
                
                // Apri una sessione persistente verso il tunnel
                let session = try DVTLocationSession(pairingPath: path, tunnelIP: ip)
                defer { session.close() }

                for (index, point) in interpolatedPoints.enumerated() {
                    if Task.isCancelled { break }
                    
                    try session.setLocation(latitude: point.latitude, longitude: point.longitude)
                    
                    await MainActor.run {
                        self.currentSimulatedCoordinate = point
                        let progress = Int((Double(index + 1) / Double(interpolatedPoints.count)) * 100)
                        self.statusMessage = "Percorso: \(progress)% (\(String(format: "%.5f, %.5f", point.latitude, point.longitude)))"
                    }
                    
                    try await Task.sleep(nanoseconds: 1_000_000_000) // 1 secondo
                }

                await MainActor.run {
                    self.isWalkingRoute = false
                    if !Task.isCancelled {
                        self.statusMessage = "Destinazione raggiunta!"
                    }
                }
            } catch {
                await MainActor.run {
                    self.isWalkingRoute = false
                    self.statusMessage = error.localizedDescription
                }
            }
        }
    }

    func stopRouteWalk() {
        walkTask?.cancel()
        walkTask = nil
        isWalkingRoute = false
    }

    func stopSimulation() {
        stopRouteWalk()
        statusMessage = "Ripristino GPS reale..."
        let path = pairingFileURL.path
        let ip = tunnelAddress

        Task.detached(priority: .userInitiated) {
            do {
                try Self.executeSingleCommand(
                    pairingPath: path,
                    tunnelIP: ip,
                    action: .clear
                )
                await MainActor.run {
                    self.isSimulating = false
                    self.currentSimulatedCoordinate = nil
                    self.statusMessage = "Posizione reale ripristinata."
                }
            } catch {
                await MainActor.run {
                    self.statusMessage = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Interpolazione Geografica (Haversine)
    nonisolated private static func interpolateRoute(coordinates: [CLLocationCoordinate2D], stepMeters: Double) -> [CLLocationCoordinate2D] {
        var result: [CLLocationCoordinate2D] = []
        guard let first = coordinates.first else { return result }
        result.append(first)

        for i in 0..<(coordinates.count - 1) {
            let start = CLLocation(latitude: coordinates[i].latitude, longitude: coordinates[i].longitude)
            let end = CLLocation(latitude: coordinates[i + 1].latitude, longitude: coordinates[i + 1].longitude)
            let distance = start.distance(from: end)
            
            guard distance > 0 else { continue }
            let steps = max(1, Int(distance / stepMeters))
            
            for step in 1...steps {
                let fraction = Double(step) / Double(steps)
                let lat = coordinates[i].latitude + (coordinates[i + 1].latitude - coordinates[i].latitude) * fraction
                let lon = coordinates[i].longitude + (coordinates[i + 1].longitude - coordinates[i].longitude) * fraction
                result.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        }
        return result
    }

    // MARK: - Wrapper Singolo Comando
    private enum GPSAction {
        case set(latitude: Double, longitude: Double)
        case clear
    }

    nonisolated private static func executeSingleCommand(pairingPath: String, tunnelIP: String, action: GPSAction) throws {
        let session = try DVTLocationSession(pairingPath: pairingPath, tunnelIP: tunnelIP)
        defer { session.close() }
        
        switch action {
        case .set(let lat, let lon):
            try session.setLocation(latitude: lat, longitude: lon)
        case .clear:
            try session.clearLocation()
        }
    }
}

// MARK: - Sessione Persistente C-FFI (IDeviceSwift)
private final class DVTLocationSession {
    private var pairingFile: OpaquePointer?
    private var provider: OpaquePointer?
    private var proxyClient: OpaquePointer?
    private var adapterStream: OpaquePointer?
    private var rsdHandshake: OpaquePointer?
    private var remoteServer: OpaquePointer?
    private var locClient: OpaquePointer?

    init(pairingPath: String, tunnelIP: String) throws {
        guard idevice_pairing_file_read(pairingPath, &pairingFile) == nil, let validPairing = pairingFile else {
            throw LocSPError.invalidPairingFile
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        inet_pton(AF_INET, tunnelIP, &addr.sin_addr)

        let provErr = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                idevice_tcp_provider_new(sockPtr, validPairing, "LocSP", &provider)
            }
        }
        guard provErr == nil, let validProvider = provider else {
            close()
            throw LocSPError.providerFailed
        }

        guard core_device_proxy_connect(validProvider, &proxyClient) == nil, let validProxy = proxyClient else {
            close()
            throw LocSPError.proxyConnectionFailed
        }

        guard core_device_proxy_create_tcp_adapter(validProxy, &adapterStream) == nil, let validAdapter = adapterStream else {
            close()
            throw LocSPError.rsdHandshakeFailed
        }

        guard rsd_handshake_new(validAdapter, &rsdHandshake) == nil, let validRsd = rsdHandshake else {
            close()
            throw LocSPError.rsdHandshakeFailed
        }

        guard remote_server_connect_rsd(validAdapter, validRsd, &remoteServer) == nil, let validServer = remoteServer else {
            close()
            throw LocSPError.locationServiceFailed
        }

        guard location_simulation_new(validServer, &locClient) == nil, locClient != nil else {
            close()
            throw LocSPError.locationServiceFailed
        }
    }

    func setLocation(latitude: Double, longitude: Double) throws {
        guard let validLocClient = locClient else { throw LocSPError.locationServiceFailed }
        if let err = location_simulation_set(validLocClient, latitude, longitude) {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "Errore sconosciuto"
            idevice_error_free(err)
            throw LocSPError.commandFailed(msg)
        }
    }

    func clearLocation() throws {
        guard let validLocClient = locClient else { throw LocSPError.locationServiceFailed }
        if let err = location_simulation_clear(validLocClient) {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "Errore sconosciuto"
            idevice_error_free(err)
            throw LocSPError.commandFailed(msg)
        }
    }

    func close() {
        if let locClient { location_simulation_free(locClient); self.locClient = nil }
        if let remoteServer { remote_server_free(remoteServer); self.remoteServer = nil }
        if let rsdHandshake { rsd_handshake_free(rsdHandshake); self.rsdHandshake = nil }
        if let adapterStream { adapter_free(adapterStream); self.adapterStream = nil }
        if let proxyClient { core_device_proxy_free(proxyClient); self.proxyClient = nil }
        if let provider { idevice_provider_free(provider); self.provider = nil }
        if let pairingFile { idevice_pairing_file_free(pairingFile); self.pairingFile = nil }
    }
}