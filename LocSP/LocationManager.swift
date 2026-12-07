import Foundation
import CoreLocation
import Combine
import Network

enum LocSPError: LocalizedError {
    case invalidPairingFile
    case locationServiceFailed
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidPairingFile:
            return "File di pairing non valido o illeggibile."
        case .locationServiceFailed:
            return "Servizio LocationSimulation non raggiungibile (verifica DDI / Developer Mode)."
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

    private var session: LockdownLocationSession?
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
        statusMessage = "Connessione a lockdownd..."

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

    private func warmUpLocalNetwork(host: String, port: UInt16) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: port)!
            )
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let conn = NWConnection(to: endpoint, using: params)
            let queue = DispatchQueue(label: "locsp.nw.warmup")
            var resumed = false

            let finish = {
                guard !resumed else { return }
                resumed = true
                conn.cancel()
                continuation.resume()
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed, .waiting:
                    finish()
                default:
                    break
                }
            }

            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1.5) {
                finish()
            }
        }
    }

    private func ensureSession() async throws {
        if session != nil { return }
        await warmUpLocalNetwork(host: tunnelAddress, port: 62078)
        let path = pairingFileURL.path
        let ip = tunnelAddress
        let newSession = try await Task.detached(priority: .userInitiated) {
            try LockdownLocationSession(pairingPath: path, tunnelIP: ip)
        }.value
        self.session = newSession
    }
}

// MARK: - Sessione Lockdown LocationSimulation C-FFI
private final class LockdownLocationSession: @unchecked Sendable {
    private var provider: OpaquePointer?
    private var locService: OpaquePointer?

    private static func logStep(_ step: String) {
        UserDefaults.standard.set(step, forKey: "LocSP_LastStep")
        UserDefaults.standard.synchronize()
    }

    init(pairingPath: String, tunnelIP: String) throws {
        let candidateIPs = Array(NSOrderedSet(array: [tunnelIP, "10.7.0.2", "10.7.0.1"])) as! [String]
        var connectedService: OpaquePointer?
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
            var currentService: OpaquePointer?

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

            Self.logStep("3. Lockdown simulate connect \(ip)")
            let svcErr = lockdown_location_simulation_connect(validProvider, &currentService)
            if svcErr == nil, let validSvc = currentService {
                self.provider = validProvider
                self.locService = validSvc
                connectedService = validSvc
                break
            } else {
                if let svcErr {
                    if let msgPtr = svcErr.pointee.message {
                        errors.append("\(ip): \(String(cString: msgPtr))")
                    }
                    idevice_error_free(svcErr)
                }
                idevice_provider_free(validProvider)
            }
        }

        guard connectedService != nil else {
            close()
            Self.logStep("")
            throw LocSPError.commandFailed(errors.joined(separator: " | "))
        }

        Self.logStep("")
    }

    func setLocation(latitude: Double, longitude: Double) throws {
        guard let validLoc = locService else { throw LocSPError.locationServiceFailed }
        let latStr = String(format: "%.6f", latitude)
        let lonStr = String(format: "%.6f", longitude)

        let err = latStr.withCString { latPtr in
            lonStr.withCString { lonPtr in
                lockdown_location_simulation_set(validLoc, latPtr, lonPtr)
            }
        }

        if let err {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "Errore sconosciuto"
            idevice_error_free(err)
            throw LocSPError.commandFailed(msg)
        }
    }

    func clearLocation() throws {
        guard let validLoc = locService else { throw LocSPError.locationServiceFailed }
        if let err = lockdown_location_simulation_clear(validLoc) {
            let msg = err.pointee.message.map { String(cString: $0) } ?? "Errore sconosciuto"
            idevice_error_free(err)
            throw LocSPError.commandFailed(msg)
        }
    }

    func close() {
        if let locService { lockdown_location_simulation_free(locService); self.locService = nil }
        if let provider { idevice_provider_free(provider); self.provider = nil }
    }
}