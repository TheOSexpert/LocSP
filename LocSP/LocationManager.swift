import Foundation
import CoreLocation
import Combine
import Minimuxer

enum LocSPError: LocalizedError {
    case invalidPairingFile
    case minimuxerFailed(String)
    case pythonInitFailed(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidPairingFile:
            return "File di pairing non valido o illeggibile."
        case .minimuxerFailed(let detail):
            return "Errore Minimuxer: \(detail)"
        case .pythonInitFailed(let detail):
            return "Errore Python: \(detail)"
        case .commandFailed(let msg):
            return "Errore GPS: \(msg)"
        }
    }
}

private final class LocSPConnectionBindingState: @unchecked Sendable {
    private let lock = NSLock()
    var mode: DeviceConnectionMode = .localVPN
    // Match SideStore: an empty override lets Minimuxer discover the VPN peer.
    var overridePeerIp: String = UserDefaults.standard.string(forKey: "TunnelOverridePeerIp") ?? ""
    var remoteServerIp: String = UserDefaults.standard.string(forKey: "RemoteServerIp") ?? "10.7.0.1"
    var tunnelIfaceIp: String?
    var tunnelIfaceSubnetMask: String?
    var tunnelPeerIp: String?
    var tunnelPeerSubnetMask: String?
    var tunnelPeerReachable: Bool = false
    var overrideTunnelPeerReachable: Bool = false
    var remoteReachable: Bool = false

    func resolvedPeerIP() -> String? {
        lock.withLock {
            let override = overridePeerIp.trimmingCharacters(in: .whitespacesAndNewlines)
            if !override.isEmpty, overrideTunnelPeerReachable {
                return override
            }
            if tunnelPeerReachable {
                return tunnelPeerIp
            }
            return nil
        }
    }

    func makeBinding() -> ConnectionConfigBinding {
        ConnectionConfigBinding(
            setTunnelIfaceIp: { [weak self] val in
                self?.lock.withLock { self?.tunnelIfaceIp = val }
            },
            setTunnelPeerIp: { [weak self] val in
                self?.lock.withLock { self?.tunnelPeerIp = val }
            },
            setTunnelPeerSubnetMask: { [weak self] val in
                self?.lock.withLock { self?.tunnelPeerSubnetMask = val }
            },
            setTunnelPeerReachable: { [weak self] val in
                self?.lock.withLock { self?.tunnelPeerReachable = val }
            },
            setTunnelIfaceSubnetMask: { [weak self] val in
                self?.lock.withLock { self?.tunnelIfaceSubnetMask = val }
            },
            getRemoteServerIp: { [weak self] in
                self?.lock.withLock { self?.remoteServerIp ?? "" } ?? ""
            },
            setRemoteReachable: { [weak self] val in
                self?.lock.withLock { self?.remoteReachable = val }
            },
            getOverrideTunnelPeerIp: { [weak self] in
                self?.lock.withLock { self?.overridePeerIp ?? "" } ?? ""
            },
            setOverrideTunnelPeerReachable: { [weak self] val in
                self?.lock.withLock { self?.overrideTunnelPeerReachable = val }
            },
            getConnectionMode: { [weak self] in
                self?.lock.withLock { self?.mode ?? .localVPN } ?? .localVPN
            },
            resolveServicePort: { servicePort in
                if servicePort.port != 0 {
                    return servicePort
                }
                return ServicePort(protocolType: servicePort.protocolType, port: servicePort.protocolType.defaultPort)
            }
        )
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

    private var walkTask: Task<Void, Never>?
    private let bindingState = LocSPConnectionBindingState()
    private var minimuxerStarted = false
    private var activeGPSEndpoint: (host: String, port: UInt16)?

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    // Minimuxer e il bridge GPS devono usare il record RemotePairing, non Lockdown.
    private var remotePairingFileURL: URL {
        documentsURL.appendingPathComponent("PairingFile_RemoteRP.plist")
    }

    private var lockdownPairingFileURL: URL {
        documentsURL.appendingPathComponent("PairingFile_Lockdown.plist")
    }

    @Published var hasLockdownPairingFile = false

    init() {
        hasPairingFile = FileManager.default.fileExists(atPath: remotePairingFileURL.path)
        hasLockdownPairingFile = FileManager.default.fileExists(atPath: lockdownPairingFileURL.path)
        Minimuxer.shared.set(MinimuxerParams(backend: .idevice))
    }

    func savePairingFile(from sourceURL: URL) {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing { sourceURL.stopAccessingSecurityScopedResource() }
        }

        do {
            let data = try Data(contentsOf: sourceURL)
            guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                throw LocSPError.invalidPairingFile
            }
            let keys = Set(plist.keys)
            let remoteKeys: Set<String> = ["private_key", "public_key", "identifier"]
            let lockdownKeys: Set<String> = ["WiFiMACAddress", "SystemBUID", "RootPrivateKey", "HostPrivateKey", "HostID", "RootCertificate", "UDID", "EscrowBag", "HostCertificate", "DeviceCertificate"]
            let isRemote = remoteKeys.isSubset(of: keys)
            let isLockdown = lockdownKeys.isSubset(of: keys)

            guard isRemote || isLockdown else { throw LocSPError.invalidPairingFile }
            guard !(isRemote && isLockdown) else {
                throw LocSPError.commandFailed("Il file contiene entrambi i protocolli. Importa separatamente il plist RemotePairing e quello Lockdown.")
            }

            // Normalizza anche i plist binari in XML UTF-8: Minimuxer e Python
            // leggono lo stesso contenuto senza dipendere dal formato originale.
            let normalizedData = try PropertyListSerialization.data(
                fromPropertyList: plist,
                format: .xml,
                options: 0
            )
            let destination = isRemote ? remotePairingFileURL : lockdownPairingFileURL
            try normalizedData.write(to: destination, options: .atomic)
            minimuxerStarted = false
            if isRemote {
                hasPairingFile = true
                statusMessage = "RemotePairing importato. È il file necessario per il GPS."
            } else {
                hasLockdownPairingFile = true
                statusMessage = "Lockdown importato. Per avviare il GPS serve anche RemotePairing."
            }
        } catch {
            statusMessage = "Importazione pairing fallita: \(error.localizedDescription)"
        }
    }

    private func ensureMinimuxerReady(pairingPath: String) async throws -> (host: String, port: UInt16) {
        guard let pairingContent = try? String(contentsOfFile: pairingPath, encoding: .utf8),
              !pairingContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LocSPError.invalidPairingFile
        }
        guard let plistData = pairingContent.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              Set(["private_key", "public_key", "identifier"]).isSubset(of: Set(plist.keys)) else {
            throw LocSPError.commandFailed("Manca il pairing RemotePairing. Importa il plist che contiene private_key, public_key e identifier (non il Lockdown plist).")
        }

        await Minimuxer.shared.core.bindConnectionConfig(bindingState.makeBinding())

        if !minimuxerStarted {
            let docsPath = documentsURL.path
            do {
                try await Minimuxer.shared.core.start(
                    pairingFile: pairingContent,
                    mountPath: docsPath,
                    preferred: .rppairing
                )
                minimuxerStarted = true
            } catch let mmError as MinimuxerError {
                throw LocSPError.minimuxerFailed(Minimuxer.shared.core.describeError(mmError))
            } catch {
                throw LocSPError.minimuxerFailed(error.localizedDescription)
            }
        }

        // Same readiness gate used by SideStore: do not start the GPS bridge
        // unless Minimuxer confirms that the VPN peer and pairing are usable.
        // Give Network.framework a short window to publish the VPN path after start().
        var readinessFailure = "Minimuxer non risulta pronto."
        for attempt in 0..<8 {
            await Minimuxer.shared.network.refreshEndpoint()
            switch await Minimuxer.shared.core.isReady(withNetworkCheck: true) {
            case .success(true):
                guard let peerIP = bindingState.resolvedPeerIP(), !peerIP.isEmpty else {
                    throw LocSPError.minimuxerFailed(
                        "Minimuxer è pronto ma non ha fornito un IP peer utilizzabile."
                    )
                }
                let remotePairingPort = Minimuxer.shared.gateway.servicePort
                guard remotePairingPort > 0 else {
                    throw LocSPError.minimuxerFailed("Porta RemotePairing non valida.")
                }
                return (peerIP, remotePairingPort)
            case .success(false):
                readinessFailure = "Minimuxer non risulta pronto."
            case .failure(let error):
                readinessFailure = Minimuxer.shared.core.describeError(error)
            }

            if attempt < 7 {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        throw LocSPError.minimuxerFailed(readinessFailure)
    }

    func startSimulation(lat: Double, lon: Double) {
        guard hasPairingFile, !isBusy else { return }
        isBusy = true
        statusMessage = "Verifica connessione Minimuxer e avvio GPS..."

        Task {
            defer { self.isBusy = false }
            let path = remotePairingFileURL.path
            do {
                let endpoint = try await ensureMinimuxerReady(pairingPath: path)
                try await PythonGPSBridge.shared.setLocation(
                    pairingPath: path, lat: lat, lon: lon,
                    host: endpoint.host, port: endpoint.port
                )
                self.isSimulating = true
                self.currentSimulatedCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                self.statusMessage = String(format: "GPS attivo: %.5f, %.5f", lat, lon)
            } catch {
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
            let path = remotePairingFileURL.path
            do {
                let endpoint = try await ensureMinimuxerReady(pairingPath: path)
                try await PythonGPSBridge.shared.setLocation(
                    pairingPath: path, lat: lat, lon: lon,
                    host: endpoint.host, port: endpoint.port
                )
                self.isSimulating = true
                self.currentSimulatedCoordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                self.statusMessage = String(format: "GPS attivo: %.5f, %.5f", lat, lon)
            } catch {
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
            let path = remotePairingFileURL.path
            do {
                let endpoint = try await ensureMinimuxerReady(pairingPath: path)
                self.activeGPSEndpoint = endpoint
            } catch {
                self.isBusy = false
                self.statusMessage = error.localizedDescription
                return
            }

            self.isBusy = false
            self.isSimulating = true
            self.isWalkingRoute = true
            guard let endpoint = self.activeGPSEndpoint else {
                self.isWalkingRoute = false
                self.isSimulating = false
                self.statusMessage = "Endpoint GPS non disponibile."
                return
            }

            walkTask = Task {
                var index = 0
                while !Task.isCancelled && index < coordinates.count {
                    let coord = coordinates[index]
                    do {
                        try await PythonGPSBridge.shared.setLocation(
                            pairingPath: path,
                            lat: coord.latitude,
                            lon: coord.longitude,
                            host: endpoint.host,
                            port: endpoint.port
                        )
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
            try? await PythonGPSBridge.shared.clearLocation()
            if minimuxerStarted {
                try? await Minimuxer.shared.core.stop()
                minimuxerStarted = false
            }
            self.isSimulating = false
            self.currentSimulatedCoordinate = nil
            self.statusMessage = "Simulazione GPS fermata."
        }
    }

}

// MARK: - Bridge CPython con PyConfig (Python 3.13+ / iOS / LiveContainer safe)
final class PythonGPSBridge: @unchecked Sendable {
    static let shared = PythonGPSBridge()
    private let queue = DispatchQueue(label: "locsp.python.runtime")
    private var isInitialized = false
    private var bridgeModule: UnsafeMutablePointer<PyObject>?

    private init() {}

    private func resolveStdlibPath(in pythonBundle: String, fileManager fm: FileManager) -> String {
        let preferred = "\(pythonBundle)/python3.13"
        if fm.fileExists(atPath: "\(preferred)/encodings") {
            return preferred
        }
        if let entries = try? fm.contentsOfDirectory(atPath: pythonBundle),
           let detected = entries.first(where: { $0.hasPrefix("python3.") && fm.fileExists(atPath: "\(pythonBundle)/\($0)/encodings") }) {
            return "\(pythonBundle)/\(detected)"
        }
        return preferred
    }

    private func initializeIfNeeded() throws {
        if isInitialized { return }

        guard let resourcePath = Bundle.main.resourcePath else {
            throw LocSPError.pythonInitFailed("Bundle resourcePath nil")
        }

        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        let frameworksPath = Bundle.main.privateFrameworksPath ?? "\(Bundle.main.bundlePath)/Frameworks"
        let pythonBundle = "\(resourcePath)/PythonBundle"
        let fm = FileManager.default
        let stdlib = resolveStdlibPath(in: pythonBundle, fileManager: fm)
        let libDynload = "\(stdlib)/lib-dynload"
        let sitePackages = "\(pythonBundle)/site-packages"

        guard fm.fileExists(atPath: "\(stdlib)/encodings") else {
            let sub = (try? fm.contentsOfDirectory(atPath: pythonBundle))?.prefix(8).joined(separator: ",") ?? "vuota"
            throw LocSPError.pythonInitFailed("encodings mancante in \(stdlib) (PythonBundle: \(sub))")
        }

        let tmpDir = NSTemporaryDirectory()
        setenv("TMPDIR", tmpDir, 1)
        setenv("HOME", tmpDir, 1)
        setenv("PYTHONDONTWRITEBYTECODE", "1", 1)

        var config = PyConfig()
        PyConfig_InitIsolatedConfig(&config)
        config.install_signal_handlers = 0
        config.write_bytecode = 0
        config.user_site_directory = 0
        config.use_environment = 0
        config.module_search_paths_set = 1

        config.home = pythonBundle.withCString { Py_DecodeLocale($0, nil) }
        for path in [docsDir, frameworksPath, stdlib, libDynload, sitePackages, resourcePath] {
            _ = path.withCString { PyWideStringList_Append(&config.module_search_paths, Py_DecodeLocale($0, nil)) }
        }

        let status = Py_InitializeFromConfig(&config)
        PyConfig_Clear(&config)

        if PyStatus_Exception(status) != 0 {
            let errMsg = status.err_msg.map { String(cString: $0) } ?? "Py_InitializeFromConfig fallito"
            throw LocSPError.pythonInitFailed(errMsg)
        }

        guard let modName = PyUnicode_FromString("gps_bridge") else {
            throw LocSPError.pythonInitFailed("PyUnicode gps_bridge nil")
        }
        defer { Py_DecRef(modName) }

        guard let module = PyImport_Import(modName) else {
            let pyErr = fetchPythonError()
            throw LocSPError.pythonInitFailed("Import gps_bridge: \(pyErr)")
        }

        self.bridgeModule = module
        self.isInitialized = true
    }

    private func fetchPythonError() -> String {
        guard PyErr_Occurred() != nil else { return "errore sconosciuto" }
        var pType: UnsafeMutablePointer<PyObject>?
        var pValue: UnsafeMutablePointer<PyObject>?
        var pTrace: UnsafeMutablePointer<PyObject>?
        PyErr_Fetch(&pType, &pValue, &pTrace)
        PyErr_NormalizeException(&pType, &pValue, &pTrace)

        var desc = "Eccezione Python"
        if let val = pValue, let strObj = PyObject_Str(val), let cStr = PyUnicode_AsUTF8(strObj) {
            desc = String(cString: cStr)
            Py_DecRef(strObj)
        }
        if let pType { Py_DecRef(pType) }
        if let pValue { Py_DecRef(pValue) }
        if let pTrace { Py_DecRef(pTrace) }
        return desc
    }

    func setLocation(
        pairingPath: String,
        lat: Double,
        lon: Double,
        host: String,
        port: UInt16
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.initializeIfNeeded()
                    guard let module = self.bridgeModule,
                          let funcObj = PyObject_GetAttrString(module, "set_location") else {
                        throw LocSPError.pythonInitFailed("set_location non trovata")
                    }
                    defer { Py_DecRef(funcObj) }

                    guard let args = PyTuple_New(5),
                          let arg0 = PyUnicode_FromString(pairingPath),
                          let arg1 = PyFloat_FromDouble(lat),
                          let arg2 = PyFloat_FromDouble(lon),
                          let arg3 = PyUnicode_FromString(host),
                          let arg4 = PyLong_FromLong(Int(port)) else {
                        throw LocSPError.pythonInitFailed("Errore creazione argomenti")
                    }
                    defer { Py_DecRef(args) }

                    PyTuple_SetItem(args, 0, arg0)
                    PyTuple_SetItem(args, 1, arg1)
                    PyTuple_SetItem(args, 2, arg2)
                    PyTuple_SetItem(args, 3, arg3)
                    PyTuple_SetItem(args, 4, arg4)

                    guard let res = PyObject_CallObject(funcObj, args) else {
                        let pyErr = self.fetchPythonError()
                        throw LocSPError.commandFailed(pyErr)
                    }
                    defer { Py_DecRef(res) }

                    if let cStr = PyUnicode_AsUTF8(res) {
                        let output = String(cString: cStr)
                        if output == "OK" {
                            continuation.resume()
                        } else {
                            continuation.resume(throwing: LocSPError.commandFailed(output))
                        }
                    } else {
                        continuation.resume(throwing: LocSPError.commandFailed("Risposta Python non valida"))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func clearLocation() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.initializeIfNeeded()
                    guard let module = self.bridgeModule,
                          let funcObj = PyObject_GetAttrString(module, "clear_location") else {
                        continuation.resume()
                        return
                    }
                    defer { Py_DecRef(funcObj) }

                    if let res = PyObject_CallObject(funcObj, nil) {
                        Py_DecRef(res)
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}