import Foundation
import CoreLocation
import Combine
import Network

enum LocSPError: LocalizedError {
    case invalidPairingFile
    case proxyConnectionFailed
    case rsdHandshakeFailed
    case locationServiceFailed
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidPairingFile:
            return "File di pairing non valido o illeggibile."
        case .proxyConnectionFailed:
            return "Connessione al tunnel fallita. Controlla LocalDevVPN e Wi-Fi!"
        case .rsdHandshakeFailed:
            return "Handshake RSD fallito."
        case .locationServiceFailed:
            return "Servizio LocationSimulation non raggiungibile (monta DDI)."
        case .commandFailed(let msg):
            return "Errore comando GPS: \(msg)"
        }
    }
}

@MainActor
final class LocationManager: ObservableObject {
    @Published var hasPairingFile = false
    @Published var isSimulating = false
    @Published var isWalkingRoute = false
    @Published var isBusy = false
    @Published var currentSimulatedCoordinate: CLLocationCoordinate2D?
    @Published var statusMessage = ""

    private var session: DVTLocationSession?
    private var walkTask: Task<Void, Never>?
    private let tunnelAddress = "10.7.0.2"

    private var pairingFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("pairingFile.plist")
    }

    init() {
        hasPairingFile = FileManager.default.fileExists(atPath: pairingFileURL.path)
        if let lastStep = UserDefaults.standard.string(forKey: "LocSP_LastStep"), !lastStep.isEmpty {
            statusMessage = "Ultimo step: \(lastStep)"
        }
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
            session?.close()
            session = nil
            hasPairingFile = true
            UserDefaults.standard.removeObject(forKey: "LocSP_LastStep")
            statusMessage = "Pairing file salvato."
        } catch {
            statusMessage = "Errore salvataggio: \(error.localizedDescription)"
        }
    }

    func startSimulation(lat: Double, lon: Double) {
        guard hasPairingFile, !isBusy else { return }
        isBusy = true
        statusMessage = "Connessione al tunnel..."

        Task {
            defer { self.isBusy = false }
            do {
                try await ensureSession()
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
        guard hasPairingFile, !isBusy else { return }
        isBusy = true

        Task {
            defer { self.isBusy = false }
            do {
                try await ensureSession()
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

    func startRouteWalk(coordinates: [CLLocationCoordinate2D], speedMetersPerSecond: Double) {
        guard hasPairingFile, !isBusy, coordinates.count >= 2 else { return }
        stopRouteWalk()
        isBusy = true
        statusMessage = "Avvio percorso..."

        Task {
            do {
                try await ensureSession()
                self.isBusy = false
                self.isSimulating = true
                self.isWalkingRoute = true

                walkTask = Task {
                    var index = 0
                    while !Task.isCancelled && index < coordinates.count {
                        let coord = coordinates[index]
                        guard let activeSession = self.session else { break }

                        do {
                            try await Task.detached(priority: .userInitiated) {
                                try activeSession.setLocation(latitude: coord.latitude, longitude: coord.longitude)
                            }.value
                            self.currentSimulatedCoordinate = coord
                            self.statusMessage = String(format: "In cammino: %.5f, %.5f", coord.latitude, coord.longitude)
                        } catch {
                            self.statusMessage = error.localizedDescription
                            break
                        }

                        if index + 1 < coordinates.count {
                            let next = coordinates[index + 1]
                            let loc1 = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                            let loc2 = CLLocation(latitude: next.latitude, longitude: next.longitude)
                            let dist = loc1.distance(from: loc2)
                            let delaySeconds = max(0.25, dist / max(speedMetersPerSecond, 0.5))
                            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                        }
                        index += 1
                    }
                    self.isWalkingRoute = false
                    if !Task.isCancelled {
                        self.statusMessage = "Percorso completato."
                    }
                }
            } catch {
                self.isBusy = false
                self.session?.close()
                self.session = nil
                self.isSimulating = false
                self.isWalkingRoute = false
                self.statusMessage = error.localizedDescription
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
        guard !isBusy else { return }
        isBusy = true

        Task {
            defer { self.isBusy = false }
            if let activeSession = self.session {
                try? await Task.detached(priority: .userInitiated) {
                    try activeSession.clearLocation()
                }.value
                activeSession.close()
                self.session = nil
            }
            self.isSimulating = false
            self.currentSimulatedCoordinate = nil
            self.statusMessage = "Simulazione GPS fermata."
        }
    }

    private func warmUpLocalNetwork(host: String, port: UInt16) async -> String? {
        await withCheckedContinuation { continuation in
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: port)!
            )
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let conn = NWConnection(to: endpoint, using: params)
            let queue = DispatchQueue(label: "locsp.nw.warmup")
            var resumed = false

            let finish: (String?) -> Void = { errMsg in
                guard !resumed else { return }
                resumed = true
                conn.cancel()
                continuation.resume(returning: errMsg)
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(nil)
                case .failed(let err):
                    finish("NW \(host): \(err.localizedDescription)")
                case .waiting(let err):
                    finish("NW wait \(host): \(err.localizedDescription)")
                default:
                    break
                }
            }

            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2.0) {
                finish(nil)
            }
        }
    }

    private func ensureSession() async throws {
        if session != nil { return }
        _ = await warmUpLocalNetwork(host: "10.7.0.2", port: 62078)
        let path = pairingFileURL.path
        let ip = tunnelAddress
        let newSession = try await Task.detached(priority: .userInitiated) {
            try DVTLocationSession(pairingPath: path, tunnelIP: ip)
        }.value
        self.session = newSession
    }
}

// MARK: - Sessione Persistente C-FFI (IDeviceSwift)
private final class DVTLocationSession: @unchecked Sendable {
    private var provider: OpaquePointer?
    private var proxyClient: OpaquePointer?
    private var adapterStream: OpaquePointer?
    private var rsdHandshake: OpaquePointer?
    private var remoteServer: OpaquePointer?
    private var locClient: OpaquePointer?

    private static func logStep(_ step: String) {
        UserDefaults.standard.set(step, forKey: "LocSP_LastStep")
        UserDefaults.standard.synchronize()
    }

    init(pairingPath: String, tunnelIP: String) throws {
        let candidateIPs = Array(NSOrderedSet(array: [tunnelIP, "10.7.0.2", "10.7.0.1"])) as! [String]
        var connectedProxy: OpaquePointer?
        var errors: [String] = []

        for ip in candidateIPs {
            Self.logStep("1. Read pairing for \(ip)")
            var currentPairing: OpaquePointer?
            let readErr = pairingPath.withCString { cPath in
                idevice_pairing_file_read(cPath, &currentPairing)
            }
            guard readErr == nil, let validPairing = currentPairing else {
                if let readErr { idevice_error_free(readErr) }
                Self.logStep("")
                throw LocSPError.invalidPairingFile
            }

            Self.logStep("2. TCP \(ip):62078")
            var currentProvider: OpaquePointer?
            var currentProxy: OpaquePointer?

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(62078).bigEndian
            inet_pton(AF_INET, ip, &addr.sin_addr)

            let provErr = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    "LocSP".withCString { labelPtr in
                        idevice_tcp_provider_new(sockPtr, validPairing, labelPtr, &currentProvider)
                    }
                }
            }

            guard provErr == nil, let validProvider = currentProvider else {
                if let provErr {
                    if let msgPtr = provErr.pointee.message {
                        errors.append("\(ip) prov: \(String(cString: msgPtr))")
                    }
                    idevice_error_free(provErr)
                }
                idevice_pairing_file_free(validPairing)
                continue
            }

            Self.logStep("3. Proxy connect \(ip):62078")
            let proxyErr = core_device_proxy_connect(validProvider, &currentProxy)
            if proxyErr == nil, let validProxy = currentProxy {
                self.provider = validProvider
                self.proxyClient = validProxy
                connectedProxy = validProxy
                break
            } else {
                if let proxyErr {
                    if let msgPtr = proxyErr.pointee.message {
                        errors.append("\(ip): \(String(cString: msgPtr))")
                    }
                    idevice_error_free(proxyErr)
                }
                idevice_provider_free(validProvider)
            }
        }

        guard let validProxy = connectedProxy else {
            close()
            Self.logStep("")
            throw LocSPError.commandFailed(errors.joined(separator: " | "))
        }

        Self.logStep("4. Create TCP adapter")
        if let err = core_device_proxy_create_tcp_adapter(validProxy, &adapterStream) {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "Errore adapter"
            idevice_error_free(err)
            close()
            Self.logStep("")
            throw LocSPError.commandFailed(msg)
        }
        guard let validAdapter = adapterStream else {
            close()
            Self.logStep("")
            throw LocSPError.rsdHandshakeFailed
        }

        Self.logStep("5. RSD handshake")
        if let err = rsd_handshake_new(validAdapter, &rsdHandshake) {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "Errore RSD"
            idevice_error_free(err)
            close()
            Self.logStep("")
            throw LocSPError.commandFailed(msg)
        }
        guard let validRsd = rsdHandshake else {
            close()
            Self.logStep("")
            throw LocSPError.rsdHandshakeFailed
        }

        Self.logStep("6. Remote server connect RSD")
        if let err = remote_server_connect_rsd(validAdapter, validRsd, &remoteServer) {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "Errore RemoteServer"
            idevice_error_free(err)
            close()
            Self.logStep("")
            throw LocSPError.commandFailed(msg)
        }
        guard let validServer = remoteServer else {
            close()
            Self.logStep("")
            throw LocSPError.locationServiceFailed
        }

        Self.logStep("7. Location simulation new")
        if let err = location_simulation_new(validServer, &locClient) {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "Errore LocationSimulation"
            idevice_error_free(err)
            close()
            Self.logStep("")
            throw LocSPError.commandFailed(msg)
        }
        guard locClient != nil else {
            close()
            Self.logStep("")
            throw LocSPError.locationServiceFailed
        }

        Self.logStep("")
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
    }
}