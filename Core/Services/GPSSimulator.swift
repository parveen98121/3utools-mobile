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
            return "The app does not need Wi-Fi and looks for the phone's service directly. iOS may still switch that service off on mobile data; “Run connection test” below shows whether it has."
        case .noNetwork:
            return "The connection stays inside the phone, so it can work with no network. Only downloading the developer tools, and loading them after a restart, needs the internet."
        }
    }

    /// Extra advice for a failed connection, or nil when the network is not the likely cause.
    var connectionAdvice: String? {
        self == .mobileDataOnly
            ? "The connection failed while the phone is on mobile data only. Open the antenna button and tap “Run connection test” to see exactly where it stops. If the test says iOS has switched the service off on mobile data, only Wi-Fi or Airplane Mode will work."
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

/// Tries a plain TCP connection, to learn whether anything is listening on a port.
enum PortProbe {
    enum Result: Equatable {
        case open
        case refused
        case timedOut
        case failed(Int32)

        var text: String {
            switch self {
            case .open: return "open"
            case .refused: return "refused (nothing is listening)"
            case .timedOut: return "no answer"
            case .failed(let code): return "failed (\(String(cString: strerror(code))), errno \(code))"
            }
        }
    }

    static func classify(_ code: Int32) -> Result {
        switch code {
        case 0: return .open
        case ECONNREFUSED: return .refused
        case ETIMEDOUT: return .timedOut
        default: return .failed(code)
        }
    }

    /// Blocks for at most `milliseconds`. Call it off the main thread.
    static func connect(host: String, port: UInt16, milliseconds: Int32 = 400) -> Result {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else { return .failed(EINVAL) }
        return connect(address: withUnsafeBytes(of: &address) { Data($0) }, milliseconds: milliseconds)
    }

    /// `address` holds a `sockaddr_in` or `sockaddr_in6`.
    static func connect(address: Data, milliseconds: Int32 = 400) -> Result {
        guard address.count >= 2, address.count <= MemoryLayout<sockaddr_storage>.size else { return .failed(EINVAL) }
        let family = Int32(address[address.startIndex + 1])
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .failed(errno) }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)

        let started = address.withUnsafeBytes { bytes in
            Darwin.connect(descriptor, bytes.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count))
        }
        if started == 0 { return .open }
        let startError = errno
        guard startError == EINPROGRESS else { return classify(startError) }

        var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&waiting, 1, milliseconds)
        if ready == 0 { return .timedOut }
        if ready < 0 { return .failed(errno) }

        var outcome: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &outcome, &length) == 0 else { return .failed(errno) }
        return classify(outcome)
    }
}

/// Decides which port to try for the phone's Remote Pairing service.
///
/// The port changes when the phone restarts. Bonjour announces it, but Bonjour is a local-network
/// lookup that finds nothing when the phone is on mobile data only. So the app does not depend on
/// it: it also remembers the port that worked last time and looks for the service directly.
enum RemotePairingPort {
    static let usual: UInt16 = 49152
    static let scanRange: ClosedRange<UInt16> = 49152...49407
    private static let savedKey = "remote-pairing-port"

    struct Candidate: Equatable {
        var port: UInt16
        var source: String
    }

    static var saved: UInt16? {
        let value = UserDefaults.standard.integer(forKey: savedKey)
        return (1...65535).contains(value) ? UInt16(value) : nil
    }

    static func save(_ port: UInt16) {
        UserDefaults.standard.set(Int(port), forKey: savedKey)
    }

    /// Ports that accept a connection in the range the service normally uses.
    /// Gives up early when the phone stops answering, so a dead tunnel does not take minutes.
    static func scan(limit: Int = 4, probe: (UInt16) -> PortProbe.Result) -> [UInt16] {
        var open: [UInt16] = []
        var unanswered = 0
        for port in scanRange {
            switch probe(port) {
            case .open:
                open.append(port)
                unanswered = 0
                if open.count >= limit { return open }
            case .timedOut:
                unanswered += 1
                if unanswered >= 3 { return open }
            default:
                unanswered = 0
            }
        }
        return open
    }

    /// The ports to try, best first. Never empty.
    static func candidates(discovered: UInt16?, saved: UInt16?, probe: (UInt16) -> PortProbe.Result) -> [Candidate] {
        var result: [Candidate] = []
        func add(_ port: UInt16, _ source: String) {
            if !result.contains(where: { $0.port == port }) {
                result.append(Candidate(port: port, source: source))
            }
        }

        if let discovered { add(discovered, "announced by the phone") }
        if let saved, saved != discovered, probe(saved) == .open { add(saved, "the port that worked last time") }
        if result.isEmpty {
            for port in scan(probe: probe) { add(port, "found by looking for the service") }
        }
        if result.isEmpty { add(saved ?? usual, "a guess, because nothing answered") }
        return result
    }

    static func candidates() -> [Candidate] {
        candidates(discovered: RemotePairingPortFinder.discover(), saved: saved) {
            PortProbe.connect(address: vpnAddress(port: $0))
        }
    }
}

/// One place the phone's Remote Pairing service might be reached.
struct RemotePairingDestination: Equatable {
    var label: String
    /// A `sockaddr_in` or `sockaddr_in6`, as bytes.
    var address: Data
    var port: UInt16
    var viaVPN: Bool
}

/// LocalDevVPN sends anything addressed to its "Device IP" back into the phone, so the phone can
/// reach its own developer service as if from another device. The Device IP is a setting in
/// LocalDevVPN (10.7.0.1 by default; older versions left other values behind), so the app does
/// not assume it: it opens a test socket of its own and sees which address reaches it.
enum VPNLoop {
    static let defaultPeer = "10.7.0.1"
    static let candidates = ["10.7.0.1", "10.7.0.0", "10.7.0.2", "10.7.1.0", "10.7.1.2"]

    struct Attempt: Equatable {
        var address: String
        var result: PortProbe.Result
    }

    struct Check: Equatable {
        var attempts: [Attempt]
        /// Set when the app could not open its own test socket.
        var listenerError: String?

        /// The first address that looped back to the phone.
        var working: String? { attempts.first { $0.result == .open }?.address }

        var text: String {
            if let listenerError { return "The test socket could not be opened: \(listenerError)" }
            return attempts.map { "\($0.address) \($0.result.text)" }.joined(separator: "; ")
        }
    }

    private static let lock = NSLock()
    private static var storedPeer = defaultPeer

    /// The address currently used to reach the phone through LocalDevVPN.
    static var peer: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedPeer
        }
        set {
            lock.lock()
            storedPeer = newValue
            lock.unlock()
        }
    }

    /// LocalDevVPN's own interface: a tunnel interface with a 10.7.x.x address.
    static func interface(in addresses: [String: String]) -> (name: String, address: String)? {
        addresses.filter { $0.key.hasPrefix("utun") && $0.value.hasPrefix("10.7.") }
            .sorted { $0.key < $1.key }
            .first
            .map { (name: $0.key, address: $0.value) }
    }

    static var isConnected: Bool { interface(in: NetworkTools.localAddresses()) != nil }

    /// The candidate addresses in the order to try them, leaving out the tunnel's own address,
    /// which is local and would not go through the loop.
    static func order(excluding own: String?) -> [String] {
        candidates.filter { $0 != own }
    }

    /// Opens a test socket in the app and tries to reach it through each candidate address.
    /// Blocks for a few seconds at most. Call it off the main thread.
    static func check() -> Check {
        guard let listener = openListener() else {
            return Check(attempts: [], listenerError: String(cString: strerror(errno)))
        }
        defer { close(listener.descriptor) }
        let own = interface(in: NetworkTools.localAddresses())?.address
        var attempts: [Attempt] = []
        for address in order(excluding: own) {
            let result = PortProbe.connect(host: address, port: listener.port, milliseconds: 700)
            attempts.append(Attempt(address: address, result: result))
            if result == .open { break }
        }
        return Check(attempts: attempts, listenerError: nil)
    }

    /// Runs the check and remembers the address that worked.
    @discardableResult
    static func refresh() -> Check {
        let result = check()
        if let working = result.working { peer = working }
        return result
    }

    private static func openListener() -> (descriptor: Int32, port: UInt16)? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, size) }
        }
        guard bound == 0, Darwin.listen(descriptor, 8) == 0 else {
            let code = errno
            close(descriptor)
            errno = code
            return nil
        }
        var actual = sockaddr_in()
        var length = size
        let named = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else {
            let code = errno
            close(descriptor)
            errno = code
            return nil
        }
        return (descriptor, UInt16(bigEndian: actual.sin_port))
    }
}

extension RemotePairingPort {
    /// The phone's own address as seen through LocalDevVPN.
    static func vpnAddress(port: UInt16) -> Data {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        _ = VPNLoop.peer.withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
        return withUnsafeBytes(of: &address) { Data($0) }
    }

    /// Where to try connecting, best first. Never empty.
    static func destinations(announcement: RemotePairingAnnouncement?, saved: UInt16?,
                             probe: (Data) -> PortProbe.Result) -> [RemotePairingDestination] {
        candidates(discovered: announcement?.port, saved: saved) { probe(vpnAddress(port: $0)) }
            .map { RemotePairingDestination(label: "through LocalDevVPN at \(VPNLoop.peer), port \($0.port) (\($0.source))",
                                            address: vpnAddress(port: $0.port), port: $0.port, viaVPN: true) }
    }

    static func destinations() -> [RemotePairingDestination] {
        VPNLoop.refresh()
        return destinations(announcement: RemotePairingPortFinder.announcement(), saved: saved) {
            PortProbe.connect(address: $0)
        }
    }
}

/// One line of the connection test.
struct GPSTestStep: Identifiable, Equatable {
    var title: String
    /// True for passed, false for failed, nil for information or a skipped step.
    var passed: Bool?
    var detail: String

    var id: String { title }

    var text: String {
        let mark = passed == true ? "PASS" : (passed == false ? "FAIL" : "INFO")
        return "[\(mark)] \(title): \(detail)"
    }
}

struct GPSTestReport: Equatable {
    var steps: [GPSTestStep]
    var conclusion: String

    var text: String {
        (steps.map(\.text) + ["", "Result: \(conclusion)"]).joined(separator: "\n")
    }
}

/// Checks every step of the connection to the phone's developer service and records the exact
/// reason for each failure. It does not change the phone's location.
enum GPSConnectionTest {
    /// Blocks for up to a minute. Call it off the main thread.
    static func run() -> GPSTestReport {
        var steps: [GPSTestStep] = []
        let addresses = NetworkTools.localAddresses()
        let network = GPSNetworkState.from(wifiAddress: addresses["en0"], cellularAddress: addresses["pdp_ip0"])
        let vpn = VPNLoop.interface(in: addresses)
        let interfaces = addresses.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")

        steps.append(GPSTestStep(title: "1. Network", passed: network == .noNetwork ? nil : true,
                                 detail: "\(network.title). Interfaces: \(interfaces.isEmpty ? "none" : interfaces)"))
        steps.append(GPSTestStep(title: "2. LocalDevVPN tunnel", passed: vpn != nil,
                                 detail: vpn.map { "Connected (\($0.name), tunnel address \($0.address))." }
                                     ?? "Not connected: no tunnel interface has a 10.7.x.x address. Open LocalDevVPN and tap Connect."))

        // The app reaches a socket of its own through the VPN. This shows whether the loop
        // works on this network, separately from whether iOS's services accept connections.
        let loop = VPNLoop.refresh()
        steps.append(GPSTestStep(title: "3. Loop through LocalDevVPN (app's own test socket)", passed: loop.working != nil,
                                 detail: loop.working.map { "Traffic sent to \($0) comes back to the phone. [\(loop.text)]" }
                                     ?? "Nothing sent through LocalDevVPN came back to the phone. [\(loop.text)]"))
        let peer = VPNLoop.peer

        let announcement = RemotePairingPortFinder.announcement()
        if let announcement {
            steps.append(GPSTestStep(title: "4. Device service announcement", passed: true,
                                     detail: "Port \(announcement.port), address \(announcement.host), seen on \(announcement.interfaces.isEmpty ? "no named interface" : announcement.interfaces.joined(separator: ", "))."))
        } else {
            steps.append(GPSTestStep(title: "4. Device service announcement", passed: false,
                                     detail: "Nothing announced within 5 s. Saved port: \(RemotePairingPort.saved.map { String($0) } ?? "none")."))
        }

        // The port to examine: the announced one, else the saved one, else whatever answers in the usual range.
        var port = announcement?.port ?? RemotePairingPort.saved
        if port == nil {
            port = RemotePairingPort.scan(limit: 1) { PortProbe.connect(address: RemotePairingPort.vpnAddress(port: $0)) }.first
        }
        let examined = port ?? RemotePairingPort.usual

        let service = PortProbe.connect(address: RemotePairingPort.vpnAddress(port: examined), milliseconds: 3000)
        steps.append(GPSTestStep(title: "5. Socket to the service (port \(examined)) through LocalDevVPN", passed: service == .open,
                                 detail: "TCP \(peer):\(examined): \(service.text)."))

        let lockdown = PortProbe.connect(address: RemotePairingPort.vpnAddress(port: 62078), milliseconds: 3000)
        steps.append(GPSTestStep(title: "6. Socket to the phone's older pairing port through LocalDevVPN", passed: lockdown == .open ? true : nil,
                                 detail: "TCP \(peer):62078: \(lockdown.text)."))

        if let announcement, let address = announcement.address {
            let direct = PortProbe.connect(address: address, milliseconds: 3000)
            steps.append(GPSTestStep(title: "7. Socket to the service without the VPN", passed: nil,
                                     detail: "TCP \(announcement.host):\(announcement.port): \(direct.text). For information only: the service is running, but iOS closes pairing attempts that come from the phone's own address, which is why the loop through LocalDevVPN is needed."))
        } else {
            steps.append(GPSTestStep(title: "7. Socket to the service without the VPN", passed: nil,
                                     detail: "Skipped: the phone announced no usable address."))
        }

        steps.append(GPSTestStep(title: "8. Pairing file", passed: PairingFileStore.exists,
                                 detail: PairingFileStore.exists ? "Imported." : "Not imported yet."))

        var reachable: [RemotePairingDestination] = []
        if service == .open {
            reachable.append(RemotePairingDestination(label: "through LocalDevVPN at \(peer)", address: RemotePairingPort.vpnAddress(port: examined),
                                                      port: examined, viaVPN: true))
        }
        let secure = GPSSimulatorEngine.shared.diagnose(reachable)
        steps.append(contentsOf: secure)

        let secureStep = secure.first { $0.title.hasPrefix("9.") }
        let result = conclusion(vpnInterface: vpn != nil, loopPeer: loop.working, port: examined, service: service,
                                lockdown: lockdown, secureWorked: secureStep?.passed, secureDetail: secureStep?.detail ?? "",
                                network: network)
        return GPSTestReport(steps: steps, conclusion: result)
    }

    /// Names the step where the connection stops, from the facts collected.
    static func conclusion(vpnInterface: Bool, loopPeer: String?, port: UInt16, service: PortProbe.Result,
                           lockdown: PortProbe.Result, secureWorked: Bool?, secureDetail: String,
                           network: GPSNetworkState) -> String {
        if secureWorked == true {
            return "The connection works on this network. “Set for all apps” should work now."
        }
        if service == .open {
            return "The phone's service accepts the connection through LocalDevVPN, but the secure pairing step fails: \(secureDetail) The pairing file is the likely cause; make a new one with idevice_pair and import it."
        }
        if !vpnInterface {
            return "LocalDevVPN is not connected, so the app has no route to the phone's service. Open LocalDevVPN and tap Connect, then test again."
        }
        let where_ = network == .mobileDataOnly ? "while the phone is on mobile data" : "on this network"
        guard let loopPeer else {
            return "LocalDevVPN is connected, but nothing sent through it comes back to the phone \(where_), not even to this app's own test socket. The stop is inside LocalDevVPN, before any iOS service is involved. In LocalDevVPN's settings set Device IP to 10.7.0.1/32 (its default), reconnect it \(where_) and test again."
        }
        return "The loop through LocalDevVPN works \(where_): this app reached its own test socket through \(loopPeer). The phone also announces the developer service on port \(port). But iOS refuses connections to that service through the same loop (\(service.text))\(lockdown == .open ? "" : ", and to its older pairing port as well"). So the refusal comes from iOS itself \(where_), not from this app, the pairing file or LocalDevVPN. It will connect on Wi-Fi or in Airplane Mode."
    }
}

/// What the phone announced about its Remote Pairing service.
struct RemotePairingAnnouncement {
    var port: UInt16
    /// The address the announcement resolved to, as text.
    var host: String
    /// The network interfaces the announcement was seen on.
    var interfaces: [String]
    /// The resolved address as a socket address, when it is a plain IP address.
    var address: Data?
}

/// Finds the port of the phone's Remote Pairing service, which changes between restarts.
final class RemotePairingPortFinder {

    private let queue = DispatchQueue(label: "remote-pairing-port")
    private let done = DispatchSemaphore(value: 0)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var found: RemotePairingAnnouncement?
    private var interfaces: [String] = []
    private var finished = false
    private var picked = false
    private var pickedLoopback = false

    /// Blocks for up to `timeout` seconds. Call it off the main thread.
    /// Returns nil when nothing was announced.
    static func announcement(timeout: TimeInterval = 5) -> RemotePairingAnnouncement? {
        let finder = RemotePairingPortFinder()
        finder.queue.async { finder.start() }
        _ = finder.done.wait(timeout: .now() + timeout)
        return finder.queue.sync {
            finder.finish()
            return finder.found
        }
    }

    static func discover(timeout: TimeInterval = 5) -> UInt16? {
        announcement(timeout: timeout)?.port
    }

    /// Turns a resolved address into the bytes a socket call needs.
    static func socketAddress(host: NWEndpoint.Host, port: UInt16) -> Data? {
        switch host {
        case .ipv4(let value):
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            let raw = value.rawValue
            guard raw.count == 4 else { return nil }
            withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: raw) }
            return withUnsafeBytes(of: &address) { Data($0) }
        case .ipv6(let value):
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(port).bigEndian
            let raw = value.rawValue
            guard raw.count == 16 else { return nil }
            withUnsafeMutableBytes(of: &address.sin6_addr) { $0.copyBytes(from: raw) }
            if let interface = value.interface {
                address.sin6_scope_id = UInt32(interface.index)
            }
            return withUnsafeBytes(of: &address) { Data($0) }
        default:
            return nil
        }
    }

    private func start() {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: parameters)
        self.browser = browser

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished else { return }
            var choice: (endpoint: NWEndpoint, loopback: Bool, interfaces: [String])?
            for result in results {
                guard case .service = result.endpoint else { continue }
                let names = result.interfaces.map(\.name)
                let loopback = names.contains { $0.hasPrefix("lo") }
                if loopback {
                    choice = (result.endpoint, true, names)
                    break
                }
                if choice == nil { choice = (result.endpoint, false, names) }
            }
            // Prefer the phone's own (loopback) service over other devices on the network.
            guard let choice, !self.picked || (!self.pickedLoopback && choice.loopback) else { return }
            self.picked = true
            self.pickedLoopback = choice.loopback
            self.interfaces = choice.interfaces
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
              case .hostPort(let host, let port) = endpoint, port.rawValue != 0 else { return }
        found = RemotePairingAnnouncement(port: port.rawValue, host: "\(host)", interfaces: interfaces,
                                          address: Self.socketAddress(host: host, port: port.rawValue))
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
    static var deviceAddress: String { VPNLoop.peer }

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

    func diagnose(_ destinations: [RemotePairingDestination]) -> [GPSTestStep] {
        [GPSTestStep(title: "9. Secure connection (pairing)", passed: nil, detail: "Only runs on a real iPhone."),
         GPSTestStep(title: "10. Virtual Location service", passed: nil, detail: "Only runs on a real iPhone.")]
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
        var pairing: OpaquePointer?
        if let error = PairingFileStore.url.path.withCString({ rp_pairing_file_read($0, &pairing) }) {
            throw GPSSimulationError.pairingFile(Self.describe(error))
        }
        guard let pairing else { throw GPSSimulationError.pairingFile("nothing was read") }
        defer { rp_pairing_file_free(pairing) }

        // Each route to the service is tried until one works: first through LocalDevVPN,
        // then the address the phone itself announced.
        var failure = "no route to try"
        var failedPort = RemotePairingPort.usual
        for destination in RemotePairingPort.destinations() {
            let tunnel = Self.createTunnel(to: destination.address, pairing: pairing)
            if let error = tunnel.error {
                // The first route's error is the one reported; later ones are fallbacks.
                if failure == "no route to try" {
                    failure = "\(error); \(destination.label)"
                    failedPort = destination.port
                }
                continue
            }
            adapter = tunnel.adapter
            handshake = tunnel.handshake
            if destination.viaVPN { RemotePairingPort.save(destination.port) }
            return
        }
        throw GPSSimulationError.tunnel("\(failure). \(Self.evidence(port: failedPort))")
    }

    /// Opens the secure connection to one address. Returns the handles, or the reason it failed.
    private static func createTunnel(to address: Data, pairing: OpaquePointer)
        -> (adapter: OpaquePointer?, handshake: OpaquePointer?, error: String?) {
        guard address.count <= MemoryLayout<sockaddr_storage>.size else { return (nil, nil, "invalid address") }
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { _ = address.copyBytes(to: $0) }

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        let tunnelError = withUnsafePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                tunnel_create_rppairing($0, socklen_t(address.count),
                                        "3uToolsMobile", pairing, nil, nil,
                                        &newAdapter, &newHandshake)
            }
        }
        if tunnelError == nil, newAdapter != nil, newHandshake != nil {
            return (newAdapter, newHandshake, nil)
        }
        let detail = tunnelError.map { describe($0) } ?? "the connection opened without its handles"
        if let newHandshake { rsd_handshake_free(newHandshake) }
        if let newAdapter { adapter_free(newAdapter) }
        return (nil, nil, detail)
    }

    /// Plain socket facts that show where a failed connection stopped.
    private static func evidence(port: UInt16) -> String {
        let vpn = VPNLoop.isConnected
        let service = PortProbe.connect(address: RemotePairingPort.vpnAddress(port: port), milliseconds: 2000)
        let routing = PortProbe.connect(address: RemotePairingPort.vpnAddress(port: 62078), milliseconds: 2000)
        let loop = VPNLoop.check()
        let loopText = loop.working.map { "works through \($0)" } ?? "FAILS (\(loop.text))"
        return "Checks: LocalDevVPN \(vpn ? "connected" : "NOT connected"); loop to this app's own test socket \(loopText); socket to \(deviceAddress):\(port) \(service.text); socket to \(deviceAddress):62078 \(routing.text)"
    }

    /// The last steps of the connection test: the secure connection, the developer tools and the
    /// location service. Nothing is changed on the phone.
    func diagnose(_ destinations: [RemotePairingDestination]) -> [GPSTestStep] {
        queue.sync { () -> [GPSTestStep] in
            let secureTitle = "9. Secure connection (pairing)"
            let serviceTitle = "10. Virtual Location service"
            if simulation != nil {
                return [GPSTestStep(title: secureTitle, passed: true, detail: "A location is active right now, so the connection is working."),
                        GPSTestStep(title: serviceTitle, passed: true, detail: "Running.")]
            }
            guard PairingFileStore.exists else {
                return [GPSTestStep(title: secureTitle, passed: nil, detail: "Skipped: no pairing file."),
                        GPSTestStep(title: serviceTitle, passed: nil, detail: "Skipped.")]
            }
            guard !destinations.isEmpty else {
                return [GPSTestStep(title: secureTitle, passed: nil, detail: "Skipped: the service did not accept a socket in step 5, so there is nothing to pair with."),
                        GPSTestStep(title: serviceTitle, passed: nil, detail: "Skipped.")]
            }

            var pairing: OpaquePointer?
            if let error = PairingFileStore.url.path.withCString({ rp_pairing_file_read($0, &pairing) }) {
                return [GPSTestStep(title: secureTitle, passed: false, detail: "The pairing file could not be read: \(Self.describe(error))."),
                        GPSTestStep(title: serviceTitle, passed: nil, detail: "Skipped.")]
            }
            guard let pairing else {
                return [GPSTestStep(title: secureTitle, passed: false, detail: "The pairing file is empty."),
                        GPSTestStep(title: serviceTitle, passed: nil, detail: "Skipped.")]
            }
            defer { rp_pairing_file_free(pairing) }

            var failures: [String] = []
            for destination in destinations {
                let tunnel = Self.createTunnel(to: destination.address, pairing: pairing)
                if let error = tunnel.error {
                    failures.append("\(destination.label): \(error)")
                    continue
                }
                adapter = tunnel.adapter
                handshake = tunnel.handshake
                defer { teardown() }

                var steps = [GPSTestStep(title: secureTitle, passed: true, detail: "Paired \(destination.label).")]
                let tools = (try? developerImageLoaded()) == true
                var server: OpaquePointer?
                if let error = remote_server_connect_rsd(adapter, handshake, &server) {
                    let detail = Self.describe(error)
                    steps.append(GPSTestStep(title: serviceTitle, passed: tools ? false : nil,
                                             detail: tools ? "Developer tools are loaded, but the service did not start: \(detail)."
                                                           : "Developer tools are not loaded yet (normal after a restart). “Set for all apps” loads them; that needs the internet. (\(detail))"))
                    return steps
                }
                var test: OpaquePointer?
                if let error = location_simulation_new(server, &test) {
                    steps.append(GPSTestStep(title: serviceTitle, passed: false, detail: "The location service refused to start: \(Self.describe(error))."))
                    remote_server_free(server)
                    return steps
                }
                location_simulation_free(test)
                steps.append(GPSTestStep(title: serviceTitle, passed: true, detail: "Started and stopped without changing the location."))
                return steps
            }
            return [GPSTestStep(title: secureTitle, passed: false, detail: failures.joined(separator: " | ")),
                    GPSTestStep(title: serviceTitle, passed: nil, detail: "Skipped.")]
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
