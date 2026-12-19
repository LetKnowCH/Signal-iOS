//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient

#if DEBUG
import Security

@MainActor
public enum LetKnowSVRBDiagnosticService {
    private static var isRunning = false
    private static var captureAttempted = false

    public static func run() async -> String {
        guard TSConstants.isUsingLetKnowService, case .staging = TSConstants.libSignalEnv else {
            return "SVRB diagnostic: LetKnow Stage only"
        }
        guard let action = LetKnowSVRBDiagnosticActionEnum.selected else {
            return report("Diagnostic isolation and exactly one action argument required; stopped")
        }
        guard !isRunning else { return "SVRB diagnostic already running" }
        isRunning = true
        defer { isRunning = false }

        switch action {
        case .checkPrerequisites, .acquireCredential:
            return await runCredentialDiagnostic()
        case .captureEvidence:
            break
        }
        guard !captureAttempted else { return report("Evidence capture already attempted in this process; stopped") }

        guard let cacheDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return report("Evidence capture directory unavailable; stopped before connection")
        }
        let captureURL = cacheDirectory.appendingPathComponent("letknow-svrb-client-handshake-start.bin")
        guard !FileManager.default.fileExists(atPath: captureURL.path) else {
            return report("Evidence capture already exists; stopped before connection")
        }

        let auth: LibSignalClient.Auth? = SSKEnvironment.shared.databaseStorageRef.read { tx in
            guard DependenciesBridge.shared.tsAccountManager.localIdentifiers(tx: tx) != nil else {
                return nil
            }
            return AuthCredentialStore().svrBAuthCredential(now: Date(), tx: tx)
        }
        guard let auth, !auth.username.isEmpty, !auth.password.isEmpty else {
            return report("No valid cached SVRB credential; stopped without refresh")
        }

        let host = "svrb.stage.letknow.info"
        let port = 8447
        guard let url = URL(string: "wss://svrb.stage.letknow.info:8447/v1/enclave") else {
            return report("Invalid diagnostic URL")
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false

        let delegate = LetKnowSVRBDiagnosticDelegate(host: host, port: port)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        var request = URLRequest(url: url)
        let basicAuth = Data("\(auth.username):\(auth.password)".utf8).base64EncodedString()
        request.setValue("Basic \(basicAuth)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 1_048_576

        var didTimeOut = false
        let timeout = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 12_000_000_000)
            } catch {
                return
            }
            didTimeOut = true
            session.invalidateAndCancel()
        }
        defer {
            timeout.cancel()
            task.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }

        captureAttempted = true
        Logger.info("[SVRB][Diagnostic] Valid cached credential; opening one socket")
        task.resume()
        do {
            switch try await task.receive() {
            case .data(let data):
                guard !didTimeOut else { return report("Deadline exceeded; evidence not saved") }
                guard !data.isEmpty, data.count <= 16_384 + 64 else {
                    return report("Evidence capture rejected; invalid binary message size")
                }
                do {
                    try data.write(to: captureURL, options: [.withoutOverwriting, .completeFileProtection])
                } catch {
                    return report("Evidence capture failed; stopped without retry")
                }
                return report("Evidence captured: \(data.count) bytes; attestation unverified")
            case .string(let text):
                return report("First text message: \(text.utf8.count) bytes; attestation unverified")
            @unknown default:
                return report("Unknown WebSocket message type")
            }
        } catch {
            if didTimeOut { return report("Deadline exceeded; connection cancelled") }
            if let response = task.response as? HTTPURLResponse {
                return report("Receive failed; HTTP status \(response.statusCode)")
            }
            let error = error as NSError
            if error.domain == NSURLErrorDomain {
                return report("Receive failed; URL error code \(error.code)")
            }
            return report("Receive failed; error code \(error.code)")
        }
    }

    private static func runCredentialDiagnostic() async -> String {
        do {
            let result = try await DependenciesBridge.shared.backupRequestManager.acquireLetKnowSVRBAuthForDiagnostic(
                logger: PrefixedLogger(prefix: "[SVRB][Diagnostic]"),
            )
            switch result {
            case .readyForAcquisition:
                return report("Credential prerequisites ready; no auth request performed")
            case .alreadyCached:
                return report("Valid SVRB credential already cached; no auth request performed")
            case .acquired:
                return report("SVRB credential acquired and cached; no evidence connection")
            case .prerequisitesNotMet:
                return report("Credential prerequisites not met; stopped without auth request")
            case .alreadyAttempted:
                return report("Credential request already attempted in this process; stopped")
            case .stateChanged:
                return report("Credential not stored; local state changed; stopped")
            }
        } catch {
            return report("Credential diagnostic stopped; no retry")
        }
    }

    private static func report(_ result: String) -> String {
        Logger.info("[SVRB][Diagnostic] \(result)")
        return result
    }
}

private enum LetKnowSVRBAttestationClassifierEnum {
    private static let maxEvidenceSize = 16_384

    static func classify(_ data: Data) -> String {
        guard data.count <= maxEvidenceSize + 64,
              let fields = protobuf(Array(data)),
              let evidence = bytes(fields[2]), !evidence.isEmpty,
              evidence.count <= maxEvidenceSize,
              fields.keys.allSatisfy({ $0 == 2 || $0 == 3 }),
              fields[3] == nil || bytes(fields[3]) != nil else {
            return describeEnvelope(data)
        }
        guard bytes(fields[3])?.isEmpty != false else {
            return "ClientHandshakeStart-shaped; endorsement present; format undetermined"
        }
        return classifyEvidence(evidence)
    }

    private static func describeEnvelope(_ data: Data) -> String {
        guard data.count <= maxEvidenceSize + 64 else { return "unrecognized envelope; size limit" }
        let input = Array(data)
        if cosePayload(input) != nil {
            return "direct COSE; \(classifyEvidence(input))"
        }
        let cborShape: String
        switch decodeCBOR(input) {
        case .array(let items)?: cborShape = "array(\(items.count))"
        case .map(let items)?: cborShape = "map(\(items.count))"
        case .tag(let tag, _)?: cborShape = tag == 18 ? "tag18" : "other tag"
        case .bytes(let value)?: cborShape = "bytes(\(value.count))"
        case .some: cborShape = "other"
        case .none: cborShape = "unrecognized"
        }
        guard let fields = protobuf(input) else {
            return "unrecognized envelope; protobuf parse rejected; CBOR: \(cborShape)"
        }
        if fields.count == 2, bytes(fields[1])?.count == 32,
           let evidence = bytes(fields[2]), cosePayload(evidence) != nil {
            return "protobuf fields=2 [1:bytes(32),2:bytes(\(evidence.count))]; field 2: "
                + classifyEvidence(evidence)
        }
        let shape = fields.keys.sorted().prefix(8).compactMap { field -> String? in
            let name = field <= 32 ? String(field) : "other"
            switch fields[field] {
            case .bytes(let value)?: return "\(name):bytes(\(value.count))"
            case .unsigned?: return "\(name):varint"
            case .fixed64?: return "\(name):fixed64"
            case .fixed32?: return "\(name):fixed32"
            default: return nil
            }
        }.joined(separator: ",")
        let candidates = fields.keys.sorted().filter { field in
            guard let value = bytes(fields[field]) else { return false }
            return cosePayload(value) != nil
        }
        let candidateShape = candidates.prefix(8).map { $0 <= 32 ? String($0) : "other" }.joined(separator: ",")
        return "unrecognized envelope; protobuf fields=\(fields.count) [\(shape)]; "
            + "COSE candidate fields=[\(candidateShape)]; CBOR: \(cborShape)"
    }

    private static func classifyEvidence(_ evidence: [UInt8]) -> String {
        guard let payload = cosePayload(evidence),
              case .map(let entries)? = decodeCBOR(payload) else {
            return "Nitro COSE shape not recognized"
        }
        var document: [String: ValueEnum] = [:]
        for (key, value) in entries {
            guard case .text(let name) = key, document[name] == nil else {
                return "COSE ES384-shaped; document unrecognized"
            }
            document[name] = value
        }
        guard case .text(let module)? = document["module_id"], !module.isEmpty,
              case .text("SHA384")? = document["digest"],
              case .unsigned(let timestamp)? = document["timestamp"], timestamp > 0,
              case .map(let pcrs)? = document["pcrs"], !pcrs.isEmpty,
              case .bytes(let certificate)? = document["certificate"], !certificate.isEmpty,
              case .array(let bundle)? = document["cabundle"], !bundle.isEmpty,
              case .bytes(let userData)? = document["user_data"] else {
            return "COSE ES384-shaped; Nitro recovery document not recognized"
        }
        guard let claims = protobuf(userData),
              claims.keys.allSatisfy({ $0 == 1 || $0 == 2 }),
              let key = bytes(claims[1]), key.count == 32, key.contains(where: { $0 != 0 }),
              let group = bytes(claims[2]), let config = protobuf(group),
              case .fixed64? = config[1],
              case .unsigned(let version)? = config[5] else {
            return "Nitro-document-shaped; recovery claims not recognized"
        }
        switch version {
        case 2, 3, 4:
            return "Nitro-recovery-shaped; claimed DB version: \(version)"
        default:
            return "Nitro-recovery-shaped; claimed DB version: unknown"
        }
    }

    private indirect enum ValueEnum {
        case unsigned(UInt64), negative(UInt64), bytes([UInt8]), text(String)
        case array([ValueEnum]), map([(ValueEnum, ValueEnum)]), tag(UInt64, ValueEnum)
        case simple, fixed64, fixed32
    }

    private static func bytes(_ value: ValueEnum?) -> [UInt8]? {
        guard case .bytes(let value)? = value else { return nil }
        return value
    }

    private static func cosePayload(_ evidence: [UInt8]) -> [UInt8]? {
        guard var value = decodeCBOR(evidence) else { return nil }
        if case .tag(18, let inner) = value { value = inner }
        guard case .array(let parts) = value, parts.count == 4,
              case .bytes(let header) = parts[0],
              case .map(let unprotected) = parts[1], unprotected.isEmpty,
              case .bytes(let payload) = parts[2], !payload.isEmpty,
              case .bytes(let signature) = parts[3], signature.count == 96,
              case .map(let protected)? = decodeCBOR(header), protected.count == 1,
              case .unsigned(1) = protected[0].0, case .negative(34) = protected[0].1 else {
            return nil
        }
        return payload
    }

    private static func decodeCBOR(_ input: [UInt8]) -> ValueEnum? {
        guard !input.isEmpty, input.count <= maxEvidenceSize else { return nil }
        var reader = ReaderModel(input: input)
        guard let value = reader.cbor(depth: 0), reader.isAtEnd else { return nil }
        return value
    }

    private static func protobuf(_ input: [UInt8]) -> [UInt64: ValueEnum]? {
        var reader = ReaderModel(input: input)
        var fields: [UInt64: ValueEnum] = [:]
        while !reader.isAtEnd {
            guard let tag = reader.varint(), tag >> 3 > 0, tag >> 3 <= 0x1FFF_FFFF,
                  fields.count < 32, fields[tag >> 3] == nil else { return nil }
            let value: ValueEnum
            switch tag & 7 {
            case 0:
                guard let number = reader.varint() else { return nil }
                value = .unsigned(number)
            case 1:
                guard reader.take(8) != nil else { return nil }
                value = .fixed64
            case 2:
                guard let count = reader.varint(), let data = reader.take(count) else { return nil }
                value = .bytes(data)
            case 5:
                guard reader.take(4) != nil else { return nil }
                value = .fixed32
            default:
                return nil
            }
            fields[tag >> 3] = value
        }
        return fields
    }

    private struct ReaderModel {
        let input: [UInt8]
        private var offset = 0
        var isAtEnd: Bool { offset == input.count }

        init(input: [UInt8]) { self.input = input }

        private mutating func byte() -> UInt8? {
            guard !isAtEnd else { return nil }
            defer { offset += 1 }
            return input[offset]
        }

        mutating func take(_ count: UInt64) -> [UInt8]? {
            guard count <= UInt64(input.count - offset) else { return nil }
            let end = offset + Int(count)
            defer { offset = end }
            return Array(input[offset..<end])
        }

        mutating func varint() -> UInt64? {
            var value: UInt64 = 0
            for index in 0..<10 {
                guard let next = byte(), index != 9 || next <= 1 else { return nil }
                value |= UInt64(next & 0x7F) << (index * 7)
                if next & 0x80 == 0 { return value }
            }
            return nil
        }

        mutating func cbor(depth: Int) -> ValueEnum? {
            guard depth < 16, let initial = byte() else { return nil }
            let additional = initial & 31
            let argument: UInt64
            switch additional {
            case 0...23:
                argument = UInt64(additional)
            case 24...27:
                guard let data = take(UInt64(1 << Int(additional - 24))) else { return nil }
                argument = data.reduce(0) { ($0 << 8) | UInt64($1) }
            default:
                return nil // Deliberately classify definite-length CBOR only.
            }
            switch initial >> 5 {
            case 0: return .unsigned(argument)
            case 1: return .negative(argument)
            case 2: return take(argument).map(ValueEnum.bytes)
            case 3:
                guard let data = take(argument), let text = String(bytes: data, encoding: .utf8) else { return nil }
                return .text(text)
            case 4:
                guard argument <= 256 else { return nil }
                var values: [ValueEnum] = []
                for _ in 0..<Int(argument) {
                    guard let value = cbor(depth: depth + 1) else { return nil }
                    values.append(value)
                }
                return .array(values)
            case 5:
                guard argument <= 256 else { return nil }
                var values: [(ValueEnum, ValueEnum)] = []
                for _ in 0..<Int(argument) {
                    guard let key = cbor(depth: depth + 1), let value = cbor(depth: depth + 1) else { return nil }
                    values.append((key, value))
                }
                return .map(values)
            case 6:
                guard let value = cbor(depth: depth + 1) else { return nil }
                return .tag(argument, value)
            case 7:
                return .simple
            default:
                return nil
            }
        }
    }
}

private final class LetKnowSVRBDiagnosticDelegate: NSObject, URLSessionWebSocketDelegate {
    private let host: String
    private let port: Int

    init(host: String, port: Int) {
        self.host = host
        self.port = port
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void,
    ) {
        evaluate(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void,
    ) {
        evaluate(challenge, completionHandler: completionHandler)
    }

    private func evaluate(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void,
    ) {
        let space = challenge.protectionSpace
        guard
            space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            space.host == host,
            space.port == port,
            let trust = space.serverTrust,
            SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
            HttpSecurityPolicy.signalCaPinned.evaluate(serverTrust: trust, domain: host)
        else {
            Logger.info("[SVRB][Diagnostic] Authentication challenge rejected")
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        Logger.info("[SVRB][Diagnostic] TLS verification succeeded")
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void,
    ) {
        Logger.info("[SVRB][Diagnostic] Redirect refused")
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?,
    ) {
        Logger.info("[SVRB][Diagnostic] WebSocket opened")
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?,
    ) {
        Logger.info("[SVRB][Diagnostic] WebSocket closed: \(closeCode.rawValue)")
    }
}
#endif

public class AuthCredentialStore {
    private let callLinkAuthCredentialStore: KeyValueStore
    private let groupAuthCredentialStore: KeyValueStore
    private let backupMessagesAuthCredentialStore: KeyValueStore
    private let backupMediaAuthCredentialStore: KeyValueStore
    private let svrBAuthCredentialStore: KeyValueStore

    public init() {
        self.callLinkAuthCredentialStore = KeyValueStore(collection: "CallLinkAuthCredential")
        self.groupAuthCredentialStore = KeyValueStore(collection: "GroupsV2Impl.authCredentialStoreStore")
        self.backupMessagesAuthCredentialStore = KeyValueStore(collection: "BackupAuthCredential")
        self.backupMediaAuthCredentialStore = KeyValueStore(collection: "MediaAuthCredential")
        self.svrBAuthCredentialStore = KeyValueStore(collection: "SVR🐝AuthCredential")
    }

    private static func callLinkAuthCredentialKey(for redemptionTime: UInt64) -> String {
        return "\(redemptionTime)"
    }

    private static func groupAuthCredentialKey(for redemptionTime: UInt64) -> String {
        return "ACWP_\(redemptionTime)"
    }

    private static func backupAuthCredentialKey(for redemptionTime: UInt64) -> String {
        return "\(redemptionTime)"
    }

    // MARK: -

    func callLinkAuthCredential(
        for redemptionTime: UInt64,
        tx: DBReadTransaction,
    ) throws -> LibSignalClient.CallLinkAuthCredential? {
        return try callLinkAuthCredentialStore.getData(
            Self.callLinkAuthCredentialKey(for: redemptionTime),
            transaction: tx,
        ).map {
            return try LibSignalClient.CallLinkAuthCredential(contents: $0)
        }
    }

    func setCallLinkAuthCredential(
        _ credential: LibSignalClient.CallLinkAuthCredential,
        for redemptionTime: UInt64,
        tx: DBWriteTransaction,
    ) {
        callLinkAuthCredentialStore.setData(
            credential.serialize(),
            key: Self.callLinkAuthCredentialKey(for: redemptionTime),
            transaction: tx,
        )
    }

    func removeAllCallLinkAuthCredentials(tx: DBWriteTransaction) {
        callLinkAuthCredentialStore.removeAll(transaction: tx)
    }

    // MARK: -

    func groupAuthCredential(
        for redemptionTime: UInt64,
        tx: DBReadTransaction,
    ) throws -> AuthCredentialWithPni? {
        return try groupAuthCredentialStore.getData(
            Self.groupAuthCredentialKey(for: redemptionTime),
            transaction: tx,
        ).map {
            return try AuthCredentialWithPni(contents: $0)
        }
    }

    func setGroupAuthCredential(
        _ credential: AuthCredentialWithPni,
        for redemptionTime: UInt64,
        tx: DBWriteTransaction,
    ) {
        groupAuthCredentialStore.setData(
            credential.serialize(),
            key: Self.groupAuthCredentialKey(for: redemptionTime),
            transaction: tx,
        )
    }

    func removeAllGroupAuthCredentials(tx: DBWriteTransaction) {
        groupAuthCredentialStore.removeAll(transaction: tx)
    }

    // MARK: -

    func backupAuthCredential(
        for credentialType: BackupAuthCredentialType,
        redemptionTime: UInt64,
        tx: DBReadTransaction,
    ) -> BackupAuthCredential? {
        let store: KeyValueStore = switch credentialType {
        case .media: backupMediaAuthCredentialStore
        case .messages: backupMessagesAuthCredentialStore
        }

        do {
            return try store.getData(
                Self.backupAuthCredentialKey(for: redemptionTime),
                transaction: tx,
            ).map {
                return try BackupAuthCredential(contents: $0)
            }
        } catch {
            Logger.warn("Invalid backup credential format")
            return nil
        }
    }

    func setBackupAuthCredential(
        _ credential: BackupAuthCredential,
        for credentialType: BackupAuthCredentialType,
        redemptionTime: UInt64,
        tx: DBWriteTransaction,
    ) {
        let store: KeyValueStore = switch credentialType {
        case .media: backupMediaAuthCredentialStore
        case .messages: backupMessagesAuthCredentialStore
        }

        store.setData(
            credential.serialize(),
            key: Self.backupAuthCredentialKey(for: redemptionTime),
            transaction: tx,
        )
    }

    static let svrBAuthCredentialExpirationTime: TimeInterval = .day - .hour
    static let svrBAuthCredentialExpiryDateKey = "svr🐝AuthCredentialTimestampKey"
    static let svrBAuthCredentialUsernameKey = "svr🐝AuthCredentialUsernameKey"
    static let svrBAuthCredentialPasswordKey = "svr🐝AuthCredentialPasswordKey"

    func svrBAuthCredential(
        now: Date,
        tx: DBReadTransaction,
    ) -> LibSignalClient.Auth? {
        guard
            let username = svrBAuthCredentialStore.getString(Self.svrBAuthCredentialUsernameKey, transaction: tx),
            let password = svrBAuthCredentialStore.getString(Self.svrBAuthCredentialPasswordKey, transaction: tx),
            let expiryDate = svrBAuthCredentialStore.getDate(Self.svrBAuthCredentialExpiryDateKey, transaction: tx)
        else {
            return nil
        }
        guard expiryDate > now else {
            return nil
        }
        return Auth(
            username: username,
            password: password,
        )
    }

    func setSVRBAuthCredential(
        _ credential: LibSignalClient.Auth?,
        now: Date,
        tx: DBWriteTransaction,
    ) {
        guard let credential else {
            svrBAuthCredentialStore.removeAll(transaction: tx)
            return
        }
        svrBAuthCredentialStore.setString(credential.username, key: Self.svrBAuthCredentialUsernameKey, transaction: tx)
        svrBAuthCredentialStore.setString(credential.password, key: Self.svrBAuthCredentialPasswordKey, transaction: tx)
        svrBAuthCredentialStore.setDate(
            now.addingTimeInterval(Self.svrBAuthCredentialExpirationTime),
            key: Self.svrBAuthCredentialExpiryDateKey,
            transaction: tx,
        )
    }

    func removeAllBackupAuthCredentials(ofType credentialType: BackupAuthCredentialType, tx: DBWriteTransaction) {
        let store: KeyValueStore = switch credentialType {
        case .media: backupMediaAuthCredentialStore
        case .messages: backupMessagesAuthCredentialStore
        }

        store.removeAll(transaction: tx)

        switch credentialType {
        case .media:
            break
        case .messages:
            svrBAuthCredentialStore.removeAll(transaction: tx)
        }
    }

    public func removeAllBackupAuthCredentials(tx: DBWriteTransaction) {
        for credentialType in BackupAuthCredentialType.allCases {
            removeAllBackupAuthCredentials(ofType: credentialType, tx: tx)
        }
    }
}
