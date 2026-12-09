import Foundation
import Network
import CoreLocation
#if !targetEnvironment(simulator)
import idevice
#endif

// Changes the phone's GPS location for every app, the same way desktop tools do over USB,
// but from the phone itself: a loopback VPN (LocalDevVPN) lets this app reach the phone's own
// developer services at 10.7.0.1, and a pairing file proves the app is trusted.
// Apple's developer tools (the Developer Disk Image) are downloaded and loaded by the app itself,
// so no cable or computer is needed after the pairing file has been made once.
//
// The call sequence follows the open-source StikDebug project (AGPL-3.0) and uses the
// idevice library (MIT) in Vendor/idevice.

enum GPSSimulationError: LocalizedError {
    case unsupported
    case noPairingFile
    case pairingFile(String)
    case wrongFile(String)
    case tunnel(String)
    case developerServices(String)
    case locationService(String)
    case download(String)
    case notActive

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return "Changing the GPS location only works on a real iPhone, not in the simulator."
        case .noPairingFile:
            return "No pairing file has been added yet. Open Setup and import one."
        case .pairingFile(let detail):
            if detail.localizedCaseInsensitiveContains("public_key") {
                return "This is the wrong kind of pairing file. iOS 27 needs a Remote Pairing (RPPairing) file, not a Lockdown one. Create it again and choose Remote pairing. (\(detail))"
            }
            return "The pairing file could not be read. Create a new one and import it again. (\(detail))"
        case .wrongFile(let detail):
            return "That file cannot be used. \(detail)"
        case .tunnel(let detail):
            return "Could not connect to the phone's developer service. Check that LocalDevVPN is connected, the phone is on Wi-Fi or in Airplane Mode (not on mobile data only), and the pairing file was made after your last passcode change or iOS update. (\(detail))"
        case .developerServices(let detail):
            return "Connected, but Apple's developer tools could not be loaded on the phone. Check that the phone has internet and that Developer Mode is on (Settings > Privacy & Security > Developer Mode), then try again. (\(detail))"
        case .locationService(let detail):
            return "The phone refused the location change. (\(detail))"
        case .download(let detail):
            return "The developer tools could not be downloaded. Check the internet connection and try again. (\(detail))"
        case .notActive:
            return "No simulated location is active."
        }
    }
}

/// Where the pairing file lives and how it gets there.
enum PairingFileStore {
    private static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Pairing", isDirectory: true)
    }

    static var url: URL { folder.appendingPathComponent("pairingFile.plist") }

    static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    static var importedDate: Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Copies a file picked with the document picker into the app's private storage.
    static func importFile(from source: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try store(Data(contentsOf: source))
    }

    /// Picks up a pairing file dropped into the app's Documents folder from a computer
    /// (for example with the desktop 3uTools file manager). Returns true if one was adopted.
    /// Throws when a candidate file is there but is not a pairing file.
    @discardableResult
    static func adoptFromDocuments() throws -> Bool {
        let manager = FileManager.default
        guard let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first,
              let files = try? manager.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return false
        }
        let extensions: Set<String> = ["plist", "mobiledevicepairing", "mobiledevicepair"]
        let candidates = files
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted {
                let first = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let second = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return first > second
            }
        guard let newest = candidates.first, let data = try? Data(contentsOf: newest) else { return false }
        do {
            try store(data)
        } catch GPSSimulationError.wrongFile(let detail) {
            throw GPSSimulationError.wrongFile("“\(newest.lastPathComponent)” in the Documents folder: \(detail)")
        }
        // The file holds connection credentials, so it should not stay in the shared folder.
        try? manager.removeItem(at: newest)
        return true
    }

    static func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Checks that the data is a Remote Pairing file before it is stored, and says what it is if not.
    static func validate(_ data: Data) throws {
        guard !data.isEmpty else {
            throw GPSSimulationError.wrongFile("The file is empty.")
        }
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = object as? [String: Any] else {
            let start = data.prefix(12).map { byte -> String in
                (32...126).contains(byte) ? String(UnicodeScalar(byte)) : "."
            }.joined()
            throw GPSSimulationError.wrongFile("It is not a pairing file at all (\(Format.bytes(Int64(data.count))), begins with “\(start)”). Pick the file that idevice_pair saved.")
        }
        if dictionary["public_key"] != nil, dictionary["private_key"] != nil, dictionary["identifier"] != nil {
            return
        }
        if dictionary["HostCertificate"] != nil || dictionary["DeviceCertificate"] != nil {
            throw GPSSimulationError.wrongFile("It is a Lockdown pairing file. iOS 27 needs the other kind: in idevice_pair choose Remote pairing (RPPairing), create it again and import that file.")
        }
        throw GPSSimulationError.wrongFile("It is a settings file, but not a pairing file (it has no pairing keys). Pick the file that idevice_pair saved.")
    }

    private static func store(_ data: Data) throws {
        try validate(data)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }
}

/// Which network the phone is on, as far as the developer connection is concerned.
///
/// The connection itself never leaves the phone (it goes through the loopback VPN), so the app
/// has no Wi-Fi requirement of its own. The limit is in iOS: its developer service is reported
/// not to accept connections while mobile data is the phone's active network.
enum GPSNetworkState: Equatable {
    case wifi
    case mobileDataOnly
    case noNetwork

    static func from(wifiAddress: String?, cellularAddress: String?) -> GPSNetworkState {
        if wifiAddress != nil { return .wifi }
        if cellularAddress != nil { return .mobileDataOnly }
        return .noNetwork
    }

    static var current: GPSNetworkState {
        from(wifiAddress: NetworkTools.wifiAddress(), cellularAddress: NetworkTools.cellularAddress())
    }

    var title: String {
        switch self {
        case .wifi: return "On Wi-Fi"
        case .mobileDataOnly: return "On mobile data only"
        case .noNetwork: return "No network (Airplane Mode or offline)"
        }
    }

    var detail: String {
        switch self {
        case .wifi:
            return "The connection to the phone's developer service works on Wi-Fi."
        case .mobileDataOnly:
            return "iOS is reported not to accept the developer connection while mobile data is the active network. This is a limit in iOS, not a setting in this app. If connecting fails: join any Wi-Fi, or turn on Airplane Mode (Wi-Fi can stay off) and try again."
        case .noNetwork:
            return "The connection stays inside the phone, so it can work with no network. Only downloading the developer tools, and loading them after a restart, needs the internet."
        }
    }

    /// Extra advice for a failed connection, or nil when the network is not the likely cause.
    var connectionAdvice: String? {
        self == .mobileDataOnly
            ? "The phone is on mobile data only, and iOS is reported not to accept this connection over mobile data. Join any Wi-Fi, or turn on Airplane Mode (Wi-Fi can stay off) with LocalDevVPN connected, then try again."
            : nil
    }
}

/// Apple's developer tools image, which the phone needs loaded before it accepts a simulated
/// location. It unloads at every restart. The files are downloaded once and kept on the phone,
/// so the app can load them again by itself, with no computer.
enum DeveloperImageStore {
    /// iOS 26.4 and later take the image as a "cryptex"; earlier versions as a personalized image.
    static func usesCryptex(major: Int, minor: Int) -> Bool {
        major > 26 || (major == 26 && minor >= 4)
    }

    static var usesCryptex: Bool {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return usesCryptex(major: version.majorVersion, minor: version.minorVersion)
    }

    static func fileNames(cryptex: Bool) -> [String] {
        let common = ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]
        return cryptex ? common + ["Image.dmg.cryptex_info", "Image.dmg.root_hash"] : common
    }

    /// The files come from the open-source DeveloperDiskImage collection, the same source StikDebug uses.
    static func downloadURL(for name: String, cryptex: Bool) -> URL {
        let set = cryptex ? "Xcode_iOS_DDI_Cryptex" : "Xcode_iOS_DDI_Personalized"
        return URL(string: "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages/\(set)/\(name)")!
    }

    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DeveloperImage", isDirectory: true)
    }

    static func folder(cryptex: Bool) -> URL {
        root.appendingPathComponent(cryptex ? "Cryptex" : "Personalized", isDirectory: true)
    }

    static var folder: URL { folder(cryptex: usesCryptex) }

    static var isDownloaded: Bool {
        let target = folder
        return fileNames(cryptex: usesCryptex).allSatisfy {
            FileManager.default.fileExists(atPath: target.appendingPathComponent($0).path)
        }
    }

    static func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Downloads whatever is missing. Blocks until done, so call it off the main thread.
    static func downloadIfNeeded(stage: (String) -> Void) throws {
        let cryptex = usesCryptex
        let manager = FileManager.default
        let target = folder(cryptex: cryptex)
        do {
            try manager.createDirectory(at: target, withIntermediateDirectories: true)
        } catch {
            throw GPSSimulationError.download(error.localizedDescription)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = root
        try? excluded.setResourceValues(values)

        let names = fileNames(cryptex: cryptex)
        for (index, name) in names.enumerated() {
            let destination = target.appendingPathComponent(name)
            if manager.fileExists(atPath: destination.path) { continue }
            stage("Downloading developer tools (\(index + 1) of \(names.count))…")
            try download(downloadURL(for: name, cryptex: cryptex), to: destination)
        }
    }

    private static func download(_ url: URL, to destination: URL) throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let done = DispatchSemaphore(value: 0)
        var failure: String?
        let task = URLSession.shared.downloadTask(with: request) { location, response, error in
            defer { done.signal() }
            if let error {
                failure = error.localizedDescription
                return
            }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let location else {
                failure = "The server answered \((response as? HTTPURLResponse)?.statusCode ?? 0) for \(url.lastPathComponent)."
                return
            }
            do {
                let size = (try FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value ?? 0
                guard size > 0 else {
                    failure = "\(url.lastPathComponent) arrived empty."
                    return
                }
                // The temporary file is deleted when this block returns, so it is moved now.
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: location, to: destination)
            } catch {
                failure = error.localizedDescription
            }
        }
        task.resume()
        done.wait()
        if let failure { throw GPSSimulationError.download(failure) }
    }
}

/// Finds the port of the phone's Remote Pairing service, which changes between restarts.
final class RemotePairingPortFinder {
    static let fallbackPort: UInt16 = 49152

    private let queue = DispatchQueue(label: "remote-pairing-port")
    private let done = DispatchSemaphore(value: 0)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var port: UInt16?
    private var finished = false
    private var picked = false
    private var pickedLoopback = false

    /// Blocks for up to `timeout` seconds. Call it off the main thread.
    static func find(timeout: TimeInterval = 5) -> UInt16 {
        let finder = RemotePairingPortFinder()
        finder.queue.async { finder.start() }
        _ = finder.done.wait(timeout: .now() + timeout)
        return finder.queue.sync {
            finder.finish()
            return finder.port ?? fallbackPort
        }
    }

    private func start() {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: parameters)
        self.browser = browser

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished else { return }
            var choice: (endpoint: NWEndpoint, loopback: Bool)?
            for result in results {
                guard case .service = result.endpoint else { continue }
                let loopback = result.interfaces.contains { $0.name.hasPrefix("lo") }
                if loopback {
                    choice = (result.endpoint, true)
                    break
                }
                if choice == nil { choice = (result.endpoint, false) }
            }
            // Prefer the phone's own (loopback) service over other devices on the network.
            guard let choice, !self.picked || (!self.pickedLoopback && choice.loopback) else { return }
            self.picked = true
            self.pickedLoopback = choice.loopback
            self.connect(to: choice.endpoint, using: parameters)
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.finish() }
        }
        browser.start(queue: queue)
    }

    private func connect(to endpoint: NWEndpoint, using parameters: NWParameters) {
        connection?.cancel()
        let connection = NWConnection(to: endpoint, using: parameters)
        self.connection = connection
        connection.pathUpdateHandler = { [weak self, weak connection] path in
            guard let self, let connection, self.connection === connection, !self.finished else { return }
            if path.status == .satisfied { self.record(from: connection) }
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection, !self.finished else { return }
            switch state {
            case .ready, .waiting:
                self.record(from: connection)
            case .failed:
                self.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func record(from connection: NWConnection) {
        guard let endpoint = connection.currentPath?.remoteEndpoint,
              case .hostPort(_, let found) = endpoint, found.rawValue != 0 else { return }
        port = found.rawValue
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        browser?.cancel()
        connection?.cancel()
        done.signal()
    }
}

/// Talks to the phone's developer services. All work happens on one serial queue.
final class GPSSimulatorEngine {
    static let shared = GPSSimulatorEngine()
    static let deviceAddress = "10.7.0.1"

    private let queue = DispatchQueue(label: "gps-simulator", qos: .userInitiated)

    #if !targetEnvironment(simulator)
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    private var remoteServer: OpaquePointer?
    private var simulation: OpaquePointer?
    #endif

    private init() {}

    /// Sets the simulated location, connecting first if needed.
    /// `stage` is called with a short description of each slow step, on a background thread.
    func set(latitude: Double, longitude: Double, stage: @escaping (String) -> Void = { _ in }) async throws {
        try await run { try self.setSync(latitude: latitude, longitude: longitude, stage: stage) }
    }

    /// Returns the phone to its real location and closes the connection.
    func clear() async throws {
        try await run { try self.clearSync() }
    }

    private func run(_ work: @escaping () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try work()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    #if targetEnvironment(simulator)

    private func setSync(latitude: Double, longitude: Double, stage: (String) -> Void) throws {
        throw GPSSimulationError.unsupported
    }

    private func clearSync() throws {
        throw GPSSimulationError.unsupported
    }

    #else

    /// Reads the message out of a library error and frees it.
    private static func describe(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let code = error.pointee.code
        let text = error.pointee.message.map { String(cString: $0) } ?? "no detail"
        idevice_error_free(error)
        return "code \(code): \(text)"
    }

    private func setSync(latitude: Double, longitude: Double, stage: (String) -> Void) throws {
        // Reuse the open connection when there is one.
        if let simulation {
            if let error = location_simulation_set(simulation, latitude, longitude) {
                _ = Self.describe(error)
                teardown()
            } else {
                return
            }
        }

        guard PairingFileStore.exists else { throw GPSSimulationError.noPairingFile }

        // The developer tools are fetched before connecting, so the connection does not sit idle
        // during a long download. A failure only matters if the tools turn out not to be loaded.
        var toolsError: Error?
        do {
            try DeveloperImageStore.downloadIfNeeded(stage: stage)
        } catch {
            toolsError = error
        }

        stage("Connecting to the phone…")
        try openTunnel()

        if (try? developerImageLoaded()) == true {
            toolsError = nil
        } else {
            if toolsError == nil {
                do {
                    stage("Loading developer tools…")
                    try loadDeveloperImage()
                } catch {
                    toolsError = error
                }
            }
            // The phone lists its services when the connection opens, so newly loaded
            // tools only show up on a fresh connection.
            teardown()
            Thread.sleep(forTimeInterval: 1)
            stage("Connecting to the phone…")
            try openTunnel()
        }

        stage("Setting the location…")
        var newServer: OpaquePointer?
        if let error = remote_server_connect_rsd(adapter, handshake, &newServer) {
            let detail = Self.describe(error)
            teardown()
            if let known = toolsError as? GPSSimulationError, case .download = known { throw known }
            throw GPSSimulationError.developerServices(toolsError?.localizedDescription ?? detail)
        }
        remoteServer = newServer

        var newSimulation: OpaquePointer?
        if let error = location_simulation_new(remoteServer, &newSimulation) {
            let detail = Self.describe(error)
            teardown()
            throw GPSSimulationError.locationService(detail)
        }
        simulation = newSimulation
        // The location client now owns the server connection.
        remoteServer = nil

        if let error = location_simulation_set(simulation, latitude, longitude) {
            let detail = Self.describe(error)
            teardown()
            throw GPSSimulationError.locationService(detail)
        }
    }

    /// Whether Apple's developer tools are already loaded (they stay loaded until the phone restarts).
    private func developerImageLoaded() throws -> Bool {
        if DeveloperImageStore.usesCryptex {
            var installed: UnsafeMutablePointer<InstalledCryptexC>?
            if let error = cryptexd_installed_ddi(adapter, handshake, &installed) {
                _ = Self.describe(error)
            } else if installed != nil {
                cryptexd_free_installed_cryptex(installed)
                return true
            }
        }

        var client: OpaquePointer?
        if let error = image_mounter_connect_rsd(adapter, handshake, &client) {
            throw GPSSimulationError.developerServices(Self.describe(error))
        }
        defer { image_mounter_free(client) }

        var devices: UnsafeMutablePointer<plist_t?>?
        var count = 0
        if let error = image_mounter_copy_devices(client, &devices, &count) {
            throw GPSSimulationError.developerServices(Self.describe(error))
        }
        if let devices {
            idevice_plist_array_free(devices, UInt(count))
        }
        return count > 0
    }

    /// Loads the downloaded developer tools onto the phone. Apple signs the image for this
    /// phone during the call, so it needs the internet.
    private func loadDeveloperImage() throws {
        let folder = DeveloperImageStore.folder

        if DeveloperImageStore.usesCryptex {
            var assets: OpaquePointer?
            if let error = folder.path.withCString({ cryptex1_assets_load($0, &assets) }) {
                throw GPSSimulationError.developerServices(Self.describe(error))
            }
            guard let assets else { throw GPSSimulationError.developerServices("the tools could not be read") }
            defer { cryptex1_assets_free(assets) }
            if let error = cryptexd_install_ddi(adapter, handshake, assets, nil) {
                throw GPSSimulationError.developerServices(Self.describe(error))
            }
            return
        }

        let image: Data
        let trustCache: Data
        let manifest: Data
        do {
            image = try Data(contentsOf: folder.appendingPathComponent("Image.dmg"), options: .mappedIfSafe)
            trustCache = try Data(contentsOf: folder.appendingPathComponent("Image.dmg.trustcache"))
            manifest = try Data(contentsOf: folder.appendingPathComponent("BuildManifest.plist"))
        } catch {
            throw GPSSimulationError.developerServices(error.localizedDescription)
        }

        // The image is signed for one phone, identified by its chip number.
        var lockdown: OpaquePointer?
        if let error = lockdownd_connect_rsd(adapter, handshake, &lockdown) {
            throw GPSSimulationError.developerServices(Self.describe(error))
        }
        var chipValue: plist_t?
        let chipError = lockdownd_get_value(lockdown, "UniqueChipID", nil, &chipValue)
        lockdownd_client_free(lockdown)
        if let chipError {
            throw GPSSimulationError.developerServices(Self.describe(chipError))
        }
        var chipID: UInt64 = 0
        if let chipValue {
            plist_get_uint_val(chipValue, &chipID)
            plist_free(chipValue)
        }
        guard chipID != 0 else {
            throw GPSSimulationError.developerServices("the phone did not report its chip number")
        }

        var client: OpaquePointer?
        if let error = image_mounter_connect_rsd(adapter, handshake, &client) {
            throw GPSSimulationError.developerServices(Self.describe(error))
        }
        defer { image_mounter_free(client) }

        let mountError = image.withUnsafeBytes { imageBytes in
            trustCache.withUnsafeBytes { trustBytes in
                manifest.withUnsafeBytes { manifestBytes in
                    image_mounter_mount_personalized_rsd(
                        client, adapter, handshake,
                        imageBytes.bindMemory(to: UInt8.self).baseAddress, image.count,
                        trustBytes.bindMemory(to: UInt8.self).baseAddress, trustCache.count,
                        manifestBytes.bindMemory(to: UInt8.self).baseAddress, manifest.count,
                        nil, chipID)
                }
            }
        }
        if let mountError {
            throw GPSSimulationError.developerServices(Self.describe(mountError))
        }
    }

    /// Opens the encrypted connection to the phone's own developer service.
    private func openTunnel() throws {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(RemotePairingPortFinder.find()).bigEndian
        guard Self.deviceAddress.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
            throw GPSSimulationError.tunnel("invalid device address")
        }

        var pairing: OpaquePointer?
        if let error = PairingFileStore.url.path.withCString({ rp_pairing_file_read($0, &pairing) }) {
            throw GPSSimulationError.pairingFile(Self.describe(error))
        }
        guard let pairing else { throw GPSSimulationError.pairingFile("nothing was read") }
        defer { rp_pairing_file_free(pairing) }

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        let tunnelError = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                tunnel_create_rppairing($0, socklen_t(MemoryLayout<sockaddr_in>.stride),
                                        "3uToolsMobile", pairing, nil, nil,
                                        &newAdapter, &newHandshake)
            }
        }
        adapter = newAdapter
        handshake = newHandshake
        if let tunnelError {
            let detail = Self.describe(tunnelError)
            teardown()
            throw GPSSimulationError.tunnel(detail)
        }
        guard adapter != nil, handshake != nil else {
            teardown()
            throw GPSSimulationError.tunnel("the connection opened without its handles")
        }
    }

    private func clearSync() throws {
        guard let simulation else { throw GPSSimulationError.notActive }
        let error = location_simulation_clear(simulation)
        teardown()
        if let error {
            throw GPSSimulationError.locationService(Self.describe(error))
        }
    }

    private func teardown() {
        if let simulation {
            location_simulation_free(simulation)
            self.simulation = nil
        }
        if let remoteServer {
            remote_server_free(remoteServer)
            self.remoteServer = nil
        }
        if let handshake {
            rsd_handshake_free(handshake)
            self.handshake = nil
        }
        if let adapter {
            adapter_free(adapter)
            self.adapter = nil
        }
    }

    #endif
}

/// Keeps the app running while it is in the background, so the connection that holds the
/// simulated location stays open. iOS allows this for apps that are receiving location updates.
final class BackgroundKeepAlive: NSObject, CLLocationManagerDelegate {
    static let shared = BackgroundKeepAlive()

    private let manager = CLLocationManager()
    private var running = false

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = CLLocationDistanceMax
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        guard !running else { return }
        running = true
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
    }

    func stop() {
        guard running else { return }
        running = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if running { manager.startUpdatingLocation() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // A failed fix does not matter; the manager only has to be running.
    }
}
