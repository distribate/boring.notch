//
//  LocalSendClient.swift
//  boringNotch
//
//  LocalSend protocol v2 client (discovery, prepare-upload, upload, cancel).
//

import CryptoKit
import Foundation
import Security

// MARK: - Models

struct LocalSendDevice: Identifiable, Hashable, Sendable {
    let id: String
    let alias: String
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String
    let ip: String
    let port: Int
    let useHTTPS: Bool
    let version: String

    var detailText: String {
        if let model = deviceModel, !model.isEmpty, model.lowercased() != deviceType?.lowercased() {
            return model
        }
        switch deviceType?.lowercased() {
        case "mobile": return "Mobile"
        case "desktop": return "Desktop"
        case "web": return "Web"
        case "headless": return "Headless"
        case "server": return "Server"
        default: return "Device"
        }
    }
}

struct LocalSendFileInfo: Codable, Sendable {
    struct Metadata: Codable, Sendable {
        let modified: String?
        let accessed: String?

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(modified, forKey: .modified)
            try container.encodeIfPresent(accessed, forKey: .accessed)
        }
    }

    let id: String
    let fileName: String
    let size: Int64
    let fileType: String
    let sha256: String?
    let preview: String?
    let metadata: Metadata?
}

enum LocalSendPrepareOutcome: Sendable {
    case accepted(sessionId: String, tokens: [String: String])
    case nothingNeeded
}

enum LocalSendError: LocalizedError, Sendable {
    case pinRequired
    case declined
    case busy
    case tooManyAttempts
    case serverError(Int)
    case invalidResponse
    case connectionFailed(String)
    case foldersUnsupported
    case nothingToSend

    var errorDescription: String? {
        switch self {
        case .pinRequired: return "PIN required"
        case .declined: return "The transfer was declined on the receiving device."
        case .busy: return "The receiving device is busy with another transfer."
        case .tooManyAttempts: return "Too many attempts. The receiving device is temporarily blocking requests."
        case .serverError(let code): return "The receiving device returned an unexpected error (HTTP \(code))."
        case .invalidResponse: return "The receiving device sent an invalid response."
        case .connectionFailed(let detail): return "Could not communicate with the receiving device. \(detail)"
        case .foldersUnsupported: return "LocalSend can only send files, not folders. Drop the files inside the folder instead."
        case .nothingToSend: return "There are no files to send."
        }
    }
}

// MARK: - Wire DTOs

private struct LocalSendRegisterPayload: Codable {
    let alias: String
    let version: String
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String
    let port: Int
    let `protocol`: String
    let download: Bool
}

private struct LocalSendRegisterResponse: Codable {
    let alias: String
    let version: String?
    let deviceModel: String?
    let deviceType: String?
    let fingerprint: String?
    let port: Int?
    let `protocol`: String?
    let download: Bool?
}

private struct LocalSendPrepareRequest: Codable {
    let info: LocalSendRegisterPayload
    let files: [String: LocalSendFileInfo]
}

private struct LocalSendPrepareResponse: Codable {
    let sessionId: String
    let files: [String: String]
}

// MARK: - Self-signed client identity (mTLS)

/// LocalSend v2.2 devices (e.g. the iOS app) require mutual TLS: clients must
/// present a valid self-signed certificate whose SHA-256 fingerprint matches
/// the `fingerprint` claimed in the protocol payload. We generate a P-256
/// self-signed certificate once and persist it in Application Support.
final class LocalSendIdentity: @unchecked Sendable {
    static let shared = LocalSendIdentity()

    let identity: SecIdentity?
    let certificate: SecCertificate?
    let fingerprint: String

    private static let certificateName = "localsend-identity-cert.der"
    private static let privateKeyName = "localsend-identity-key.bin"

    private init() {
        if let loaded = Self.loadOrCreate() {
            identity = loaded.identity
            certificate = loaded.certificate
            fingerprint = loaded.fingerprint
        } else {
            identity = nil
            certificate = nil
            // Fallback for older HTTP-only devices if generation ever fails.
            let key = "localSendClientFingerprint"
            if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
                fingerprint = existing
            } else {
                let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
                UserDefaults.standard.set(generated, forKey: key)
                fingerprint = generated
            }
        }
    }

    private static var directory: URL {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("BoringNotch", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func loadOrCreate() -> (identity: SecIdentity, certificate: SecCertificate, fingerprint: String)? {
        let certURL = directory.appendingPathComponent(certificateName)
        let keyURL = directory.appendingPathComponent(privateKeyName)

        if let certData = try? Data(contentsOf: certURL),
           let keyData = try? Data(contentsOf: keyURL),
           let cert = SecCertificateCreateWithData(nil, certData as CFData),
           let key = SecKeyCreateWithData(
               keyData as CFData,
               [
                   kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                   kSecAttrKeyClass: kSecAttrKeyClassPrivate,
                   kSecAttrKeySizeInBits: 256
               ] as CFDictionary,
               nil
           ),
           let loadedIdentity = SecIdentityCreate(nil, cert, key) {
            let fp = SHA256.hash(data: certData).map { String(format: "%02X", $0) }.joined()
            return (loadedIdentity, cert, fp)
        }

        guard let created = generate() else { return nil }
        try? created.certData.write(to: certURL, options: .atomic)
        try? created.keyData.write(to: keyURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        return (created.identity, created.certificate, created.fingerprint)
    }

    private static func generate() -> (identity: SecIdentity, certificate: SecCertificate, certData: Data, keyData: Data, fingerprint: String)? {
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecAttrIsPermanent: false
        ]
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let publicData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              let privateData = SecKeyCopyExternalRepresentation(privateKey, &error) as Data? else {
            return nil
        }

        // SubjectPublicKeyInfo for an uncompressed P-256 point.
        let ecPublicKeyOID: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]
        let prime256v1OID: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
        let ecdsaSHA256OID: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]
        let algorithm = lsDER(0x30, lsDEROID(ecPublicKeyOID) + lsDEROID(prime256v1OID))
        let spki = lsDER(0x30, algorithm + lsDER(0x03, Data([0x00]) + publicData))
        let name = lsDERName("LocalSend User")

        var serial = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial)
        serial[0] &= 0x7F

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        let notBefore = lsDER(0x17, Data(formatter.string(from: Date(timeIntervalSinceNow: -86400)).utf8))
        let notAfter = lsDER(0x17, Data(formatter.string(from: Date(timeIntervalSinceNow: 86400 * 365 * 10)).utf8))

        var tbsContent = Data()
        tbsContent += lsDER(0xA0, lsDERInt(2)) // v3
        tbsContent += lsDERPositiveInteger(serial)
        tbsContent += lsDER(0x30, lsDEROID(ecdsaSHA256OID))
        tbsContent += name
        tbsContent += lsDER(0x30, notBefore + notAfter)
        tbsContent += name
        tbsContent += spki
        let tbs = lsDER(0x30, tbsContent)

        guard let signature = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &error) as Data? else {
            return nil
        }
        let certData = lsDER(0x30, tbs + lsDER(0x30, lsDEROID(ecdsaSHA256OID)) + lsDER(0x03, Data([0x00]) + signature))
        guard let certificate = SecCertificateCreateWithData(nil, certData as CFData),
              let identity = SecIdentityCreate(nil, certificate, privateKey) else {
            return nil
        }
        let fingerprint = SHA256.hash(data: certData).map { String(format: "%02X", $0) }.joined()
        return (identity, certificate, certData, privateData, fingerprint)
    }
}

private func lsDERLength(_ length: Int) -> Data {
    if length < 0x80 { return Data([UInt8(length)]) }
    var bytes: [UInt8] = []
    var value = length
    while value > 0 {
        bytes.insert(UInt8(value & 0xFF), at: 0)
        value >>= 8
    }
    return Data([0x80 | UInt8(bytes.count)] + bytes)
}

private func lsDER(_ tag: UInt8, _ content: Data) -> Data {
    Data([tag]) + lsDERLength(content.count) + content
}

private func lsDERInt(_ value: Int) -> Data {
    var bytes: [UInt8] = []
    var remaining = value
    if remaining == 0 {
        bytes = [0]
    } else {
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
    }
    return lsDER(0x02, Data(bytes))
}

private func lsDERPositiveInteger(_ bytes: [UInt8]) -> Data {
    var value = bytes
    while value.count > 1 && value.first == 0 { value.removeFirst() }
    if let first = value.first, first & 0x80 != 0 { value.insert(0, at: 0) }
    return lsDER(0x02, Data(value))
}

private func lsDEROID(_ content: [UInt8]) -> Data {
    lsDER(0x06, Data(content))
}

private func lsDERName(_ commonName: String) -> Data {
    let attribute = lsDER(0x30, lsDEROID([0x55, 0x04, 0x03]) + lsDER(0x0C, Data(commonName.utf8)))
    return lsDER(0x30, lsDER(0x31, attribute))
}

// MARK: - TLS delegate

private final class LocalSendSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let pinnedFingerprint: String?
    private let onProgress: (@Sendable (Int64, Int64) -> Void)?

    init(pinnedFingerprint: String?, onProgress: (@Sendable (Int64, Int64) -> Void)? = nil) {
        self.pinnedFingerprint = pinnedFingerprint
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod

        if method == NSURLAuthenticationMethodClientCertificate {
            let identityInfo = LocalSendIdentity.shared
            if let identity = identityInfo.identity, let certificate = identityInfo.certificate {
                let credential = URLCredential(identity: identity, certificates: [certificate], persistence: .none)
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
            return
        }

        guard method == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if let pinned = pinnedFingerprint, Self.isSHA256Hex(pinned) {
            if let actual = Self.certificateFingerprint(for: trust), actual.caseInsensitiveCompare(pinned) == .orderedSame {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                // The peer presented a certificate that does not match the fingerprint
                // discovered on the LAN. Refuse to talk to it.
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }

        // LocalSend uses self-signed certificates. Trust is established via the
        // device fingerprint from discovery (pinning above); during the initial
        // discovery probe there is nothing to pin yet.
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress?(totalBytesSent, totalBytesExpectedToSend)
    }

    static func isSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }

    static func certificateFingerprint(for trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined()
    }
}

// MARK: - Client

final class LocalSendClient: @unchecked Sendable {
    static let defaultPort = 53317

    let port: Int

    init(port: Int = LocalSendClient.defaultPort) {
        self.port = port
        _ = LocalSendIdentity.shared
    }

    // MARK: Sender identity

    private var senderFingerprint: String {
        LocalSendIdentity.shared.fingerprint
    }

    private var senderAlias: String {
        if let name = Host.current().localizedName, !name.isEmpty {
            return name
        }
        return "Boring Notch"
    }

    private func registerPayload(protocol protocolName: String = "https") -> LocalSendRegisterPayload {
        LocalSendRegisterPayload(
            alias: senderAlias,
            version: "2.2",
            deviceModel: "macOS",
            deviceType: "desktop",
            fingerprint: senderFingerprint,
            port: port,
            protocol: protocolName,
            download: false
        )
    }

    // MARK: Session factory

    private func makeSession(
        timeout: TimeInterval,
        resourceTimeout: TimeInterval? = nil,
        delegate: LocalSendSessionDelegate
    ) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = resourceTimeout ?? timeout
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    // MARK: Discovery

    /// Finds LocalSend devices on the local network by probing the local IPv4 subnets
    /// with `POST /api/localsend/v2/register` (LocalSend "legacy" discovery).
    func discoverDevices(timeout: TimeInterval = 0.5, includeOwnAddresses: Bool = false) async -> [LocalSendDevice] {
        let targets = Self.localIPv4Targets(includeOwnAddresses: includeOwnAddresses)
        guard !targets.isEmpty else { return [] }

        let payload = registerPayload()
        let delegate = LocalSendSessionDelegate(pinnedFingerprint: nil)
        let session = makeSession(timeout: timeout, resourceTimeout: timeout + 1.0, delegate: delegate)
        defer { session.finishTasksAndInvalidate() }

        var discovered: [LocalSendDevice] = []
        let batchSize = 128

        for start in stride(from: 0, to: targets.count, by: batchSize) {
            let batch = Array(targets[start..<min(start + batchSize, targets.count)])
            let batchResults = await withTaskGroup(of: LocalSendDevice?.self) { group -> [LocalSendDevice] in
                for target in batch {
                    group.addTask {
                        await self.probe(target: target, payload: payload, session: session, timeout: timeout)
                    }
                }
                var devices: [LocalSendDevice] = []
                for await device in group {
                    if let device { devices.append(device) }
                }
                return devices
            }
            discovered.append(contentsOf: batchResults)
        }

        // De-duplicate (same device may answer on several addresses).
        var unique: [String: LocalSendDevice] = [:]
        for device in discovered {
            let key = device.fingerprint.isEmpty ? "\(device.ip):\(device.port)" : device.fingerprint.uppercased()
            if unique[key] == nil {
                unique[key] = device
            }
        }

        return unique.values.sorted {
            $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending
        }
    }

    private func probe(
        target: String,
        payload: LocalSendRegisterPayload,
        session: URLSession,
        timeout: TimeInterval
    ) async -> LocalSendDevice? {
        let https = await probe(target: target, scheme: "https", payload: payload, session: session, timeout: timeout)
        if let device = https.device {
            return device
        }

        // Only fall back to HTTP when the HTTPS attempt failed during the TLS
        // handshake (an older LocalSend device with encryption disabled).
        if let error = https.error as? URLError {
            switch error.code {
            case .secureConnectionFailed,
                 .serverCertificateHasBadDate,
                 .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid,
                 .clientCertificateRejected,
                 .clientCertificateRequired:
                let http = await probe(target: target, scheme: "http", payload: payload, session: session, timeout: timeout)
                return http.device
            default:
                break
            }
        }
        return nil
    }

    private func probe(
        target: String,
        scheme: String,
        payload: LocalSendRegisterPayload,
        session: URLSession,
        timeout: TimeInterval
    ) async -> (device: LocalSendDevice?, error: Error?) {
        var components = URLComponents()
        components.scheme = scheme
        components.host = target
        components.port = port
        components.path = "/api/localsend/v2/register"

        guard let url = components.url else { return (nil, nil) }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONEncoder().encode(payload)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return (nil, nil)
            }
            let info = try JSONDecoder().decode(LocalSendRegisterResponse.self, from: data)
            guard !info.alias.isEmpty else { return (nil, nil) }

            let fingerprint = info.fingerprint ?? ""
            let device = LocalSendDevice(
                id: fingerprint.isEmpty ? "\(target):\(port)" : fingerprint,
                alias: info.alias,
                deviceModel: info.deviceModel,
                deviceType: info.deviceType,
                fingerprint: fingerprint,
                ip: target,
                port: port,
                useHTTPS: scheme == "https",
                version: info.version ?? "2.0"
            )
            return (device, nil)
        } catch {
            return (nil, error)
        }
    }

    // MARK: Prepare upload

    func prepareUpload(device: LocalSendDevice, files: [LocalSendFileInfo], pin: String?) async throws -> LocalSendPrepareOutcome {
        var components = URLComponents()
        components.scheme = device.useHTTPS ? "https" : "http"
        components.host = device.ip
        components.port = device.port
        components.path = "/api/localsend/v2/prepare-upload"
        if let pin, !pin.isEmpty {
            components.queryItems = [URLQueryItem(name: "pin", value: pin)]
        }
        guard let url = components.url else { throw LocalSendError.invalidResponse }

        var dictionary: [String: LocalSendFileInfo] = [:]
        for file in files {
            dictionary[file.id] = file
        }
        let body = LocalSendPrepareRequest(
            info: registerPayload(protocol: device.useHTTPS ? "https" : "http"),
            files: dictionary
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // The receiver shows a confirmation dialog on its side; give the user time to accept.
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(body)

        let delegate = LocalSendSessionDelegate(pinnedFingerprint: device.useHTTPS ? device.fingerprint : nil)
        let session = makeSession(timeout: 300, resourceTimeout: 360, delegate: delegate)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw LocalSendError.invalidResponse }

            switch http.statusCode {
            case 200:
                let decoded = try JSONDecoder().decode(LocalSendPrepareResponse.self, from: data)
                return .accepted(sessionId: decoded.sessionId, tokens: decoded.files)
            case 204:
                return .nothingNeeded
            case 401:
                throw LocalSendError.pinRequired
            case 403:
                throw LocalSendError.declined
            case 409:
                throw LocalSendError.busy
            case 429:
                throw LocalSendError.tooManyAttempts
            default:
                throw LocalSendError.serverError(http.statusCode)
            }
        } catch let error as LocalSendError {
            throw error
        } catch let error as URLError {
            throw LocalSendError.connectionFailed(error.localizedDescription)
        } catch {
            throw LocalSendError.invalidResponse
        }
    }

    // MARK: Upload

    func uploadFile(
        device: LocalSendDevice,
        sessionId: String,
        fileId: String,
        token: String,
        fileURL: URL,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        var components = URLComponents()
        components.scheme = device.useHTTPS ? "https" : "http"
        components.host = device.ip
        components.port = device.port
        components.path = "/api/localsend/v2/upload"
        components.queryItems = [
            URLQueryItem(name: "sessionId", value: sessionId),
            URLQueryItem(name: "fileId", value: fileId),
            URLQueryItem(name: "token", value: token)
        ]
        guard let url = components.url else { throw LocalSendError.invalidResponse }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let delegate = LocalSendSessionDelegate(
            pinnedFingerprint: device.useHTTPS ? device.fingerprint : nil,
            onProgress: onProgress
        )
        let session = makeSession(timeout: 60, resourceTimeout: 86_400, delegate: delegate)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (_, response) = try await session.upload(for: request, fromFile: fileURL)
            guard let http = response as? HTTPURLResponse else { throw LocalSendError.invalidResponse }
            switch http.statusCode {
            case 200, 204:
                return
            case 403:
                throw LocalSendError.declined
            case 409:
                throw LocalSendError.busy
            case 422:
                throw LocalSendError.serverError(422)
            default:
                throw LocalSendError.serverError(http.statusCode)
            }
        } catch let error as LocalSendError {
            throw error
        } catch let error as URLError {
            throw LocalSendError.connectionFailed(error.localizedDescription)
        } catch {
            throw LocalSendError.connectionFailed(error.localizedDescription)
        }
    }

    // MARK: Cancel

    func cancel(device: LocalSendDevice, sessionId: String) async {
        var components = URLComponents()
        components.scheme = device.useHTTPS ? "https" : "http"
        components.host = device.ip
        components.port = device.port
        components.path = "/api/localsend/v2/cancel"
        components.queryItems = [URLQueryItem(name: "sessionId", value: sessionId)]
        guard let url = components.url else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5

        let delegate = LocalSendSessionDelegate(pinnedFingerprint: device.useHTTPS ? device.fingerprint : nil)
        let session = makeSession(timeout: 5, resourceTimeout: 6, delegate: delegate)
        defer { session.finishTasksAndInvalidate() }

        _ = try? await session.data(for: request)
    }

    // MARK: Local network enumeration

    /// Returns candidate IPv4 addresses on all broadcast-capable interfaces.
    static func localIPv4Targets(includeOwnAddresses: Bool) -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var ownAddresses = Set<String>()
        var candidates = Set<String>()

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let interface = pointer.pointee
            defer { cursor = interface.ifa_next }

            let flags = Int32(interface.ifa_flags)
            guard let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  (flags & IFF_BROADCAST) != 0,
                  let netmask = interface.ifa_netmask else {
                continue
            }

            let addressValue = UInt32(bigEndian: address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
            let maskValue = UInt32(bigEndian: netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
            guard maskValue != 0 else { continue }

            let ownIP = Self.string(fromIPv4: addressValue)
            ownAddresses.insert(ownIP)

            if ownIP.hasPrefix("169.254.") || ownIP.hasPrefix("127.") {
                continue
            }

            let network = addressValue & maskValue
            let broadcast = network | ~maskValue
            let hostCount = Int(broadcast) - Int(network) - 1

            if hostCount > 1022 {
                // Very large subnet (e.g. /16): only scan the /24 around our address.
                let subnet = addressValue & 0xFFFFFF00
                for offset in UInt32(1)...UInt32(254) {
                    candidates.insert(Self.string(fromIPv4: subnet + offset))
                }
            } else if hostCount >= 0 {
                var host = network &+ 1
                var scanned = 0
                while host < broadcast && scanned < 1022 {
                    candidates.insert(Self.string(fromIPv4: host))
                    host = host &+ 1
                    scanned += 1
                }
            }
        }

        if !includeOwnAddresses {
            candidates.subtract(ownAddresses)
        }
        return candidates.sorted()
    }

    private static func string(fromIPv4 value: UInt32) -> String {
        "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }
}
