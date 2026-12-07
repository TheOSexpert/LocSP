import Foundation
import CoreLocation
import Combine
import Network
import Python

enum LocSPError: LocalizedError {
    case invalidPairingFile
    case pythonInitFailed
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidPairingFile:
            return "File di pairing non valido o illeggibile."
        case .pythonInitFailed:
            return "Errore inizializzazione runtime Python."
        case .commandFailed(let msg):
            return "Errore GPS: \(msg)"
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

    private var walkTask: Task<Void, Never>?

    private var pairingFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("pairingFile.plist")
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

    func startSimulation(lat: Double, lon: Double) {
        guard hasPairingFile, !isBusy else { return }
        isBusy = true
        statusMessage = "Connessione via pymobiledevice3..."

        Task {
            defer { self.isBusy = false }
            let path = pairingFileURL.path
            do {
                await warmUpLocalNetwork(host: "10.7.0.2", port: 62078)
                try await PythonGPSBridge.shared.setLocation(pairingPath: path, lat: lat, lon: lon)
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
            let path = pairingFileURL.path
            do {
                try await PythonGPSBridge.shared.setLocation(pairingPath: path, lat: lat, lon: lon)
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
            let path = pairingFileURL.path
            await warmUpLocalNetwork(host: "10.7.0.2", port: 62078)
            self.isBusy = false
            self.isSimulating = true
            self.isWalkingRoute = true

            walkTask = Task {
                var index = 0
                while !Task.isCancelled && index < coordinates.count {
                    let coord = coordinates[index]
                    do {
                        try await PythonGPSBridge.shared.setLocation(
                            pairingPath: path,
                            lat: coord.latitude,
                            lon: coord.longitude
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
            queue.asyncAfter(deadline: .now() + 1.0) {
                finish()
            }
        }
    }
}

// MARK: - Bridge CPython Thread-Safe
final class PythonGPSBridge: @unchecked Sendable {
    static let shared = PythonGPSBridge()
    private let queue = DispatchQueue(label: "locsp.python.runtime")
    private var isInitialized = false
    private var bridgeModule: UnsafeMutablePointer<PyObject>?

    private init() {}

    private func initializeIfNeeded() throws {
        if isInitialized { return }

        guard let resourcePath = Bundle.main.resourcePath else {
            throw LocSPError.pythonInitFailed
        }

        let pythonBundle = "\(resourcePath)/PythonBundle"
        let stdlib = "\(pythonBundle)/python3.11"
        let sitePackages = "\(pythonBundle)/site-packages"
        let pythonPath = "\(stdlib):\(sitePackages):\(resourcePath)"

        setenv("PYTHONHOME", pythonBundle, 1)
        setenv("PYTHONPATH", pythonPath, 1)
        setenv("PYTHONDONTWRITEBYTECODE", "1", 1)

        Py_Initialize()

        guard let modName = PyUnicode_FromString("gps_bridge") else {
            throw LocSPError.pythonInitFailed
        }
        defer { Py_DecRef(modName) }

        guard let module = PyImport_Import(modName) else {
            PyErr_Print()
            throw LocSPError.pythonInitFailed
        }

        self.bridgeModule = module
        self.isInitialized = true
    }

    func setLocation(pairingPath: String, lat: Double, lon: Double) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.initializeIfNeeded()
                    guard let module = self.bridgeModule,
                          let funcObj = PyObject_GetAttrString(module, "set_location") else {
                        throw LocSPError.pythonInitFailed
                    }
                    defer { Py_DecRef(funcObj) }

                    let args = PyTuple_New(3)
                    defer { Py_DecRef(args) }

                    PyTuple_SetItem(args, 0, PyUnicode_FromString(pairingPath))
                    PyTuple_SetItem(args, 1, PyFloat_FromDouble(lat))
                    PyTuple_SetItem(args, 2, PyFloat_FromDouble(lon))

                    guard let res = PyObject_CallObject(funcObj, args) else {
                        PyErr_Print()
                        throw LocSPError.commandFailed("Eccezione interna Python")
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