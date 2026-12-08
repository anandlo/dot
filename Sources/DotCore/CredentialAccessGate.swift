import Foundation
import Security

/// Whether a keyed action may read the saved keys without an explanation.
public enum CredentialAccessDecision: String, Equatable, Sendable {
    case readSilently
    case explainFirst
    case noKeyStored
}

/// Everything the decision needs, kept as values so every combination is testable.
public struct CredentialAccessInputs: Equatable, Sendable {
    public var providerID: String
    public var storedProviderIDs: Set<String>
    public var resolvedProviderIDs: Set<String>
    public var runningSignature: String?
    public var recordedSignature: String?
    public var lastReadFailed: Bool

    public init(
        providerID: String,
        storedProviderIDs: Set<String>,
        resolvedProviderIDs: Set<String>,
        runningSignature: String?,
        recordedSignature: String?,
        lastReadFailed: Bool
    ) {
        self.providerID = providerID
        self.storedProviderIDs = storedProviderIDs
        self.resolvedProviderIDs = resolvedProviderIDs
        self.runningSignature = runningSignature
        self.recordedSignature = recordedSignature
        self.lastReadFailed = lastReadFailed
    }
}

/// Decides whether the first keyed action of a build has to explain the system prompt.
public struct CredentialAccessGate: Sendable {
    public init() {}

    public func decide(_ inputs: CredentialAccessInputs) -> CredentialAccessDecision {
        guard inputs.storedProviderIDs.contains(inputs.providerID) else { return .noKeyStored }
        if inputs.resolvedProviderIDs.contains(inputs.providerID) { return .readSilently }
        guard let running = inputs.runningSignature?.lowercased(),
              let recorded = inputs.recordedSignature?.lowercased(),
              running == recorded,
              !inputs.lastReadFailed
        else { return .explainFirst }
        return .readSilently
    }

    public func decide(
        providerID: String,
        storedProviderIDs: Set<String>,
        cache: CredentialCache,
        runningSignature: String?,
        recordedSignature: String?,
        lastReadFailed: Bool? = nil
    ) -> CredentialAccessDecision {
        var resolved: Set<String> = []
        for id in storedProviderIDs where cache.isResolved(id) { resolved.insert(id) }
        return decide(CredentialAccessInputs(
            providerID: providerID,
            storedProviderIDs: storedProviderIDs,
            resolvedProviderIDs: resolved,
            runningSignature: runningSignature,
            recordedSignature: recordedSignature,
            lastReadFailed: lastReadFailed ?? cache.readFailed(providerID)
        ))
    }
}

/// The unique hash securityd uses as a self-signed build's Keychain partition.
public enum CodeIdentity {
    public typealias Reader = @Sendable () -> String?

    /// Reads `kSecCodeInfoUnique` for the running code as lowercase hex.
    public static let read: Reader = {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode
        else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(), &info) == errSecSuccess else { return nil }
        guard let dictionary = info as? [String: Any],
              let data = dictionary[kSecCodeInfoUnique as String] as? Data
        else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }
}

/// The build that last finished a real key read, and when.
///
/// The field names describe what the file records without naming what it protects.
public struct AccessSignatureRecord: Codable, Equatable, Sendable {
    public var signature: String
    public var observedAt: Date

    public init(signature: String, observedAt: Date) {
        self.signature = signature.lowercased()
        self.observedAt = observedAt
    }
}

/// The attributes-only record of a successful read, stored with owner-only permissions.
public struct AccessSignatureStore: Sendable {
    public let url: URL
    private let now: @Sendable () -> Date

    public init(directory: URL? = nil, now: @Sendable @escaping () -> Date = Date.init) {
        let folder = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Dot", isDirectory: true)
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support/Dot", isDirectory: true)
        self.url = folder.appendingPathComponent("access-signature.json", isDirectory: false)
        self.now = now
    }

    public func read() -> AccessSignatureRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AccessSignatureRecord.self, from: data)
    }

    // The marker means this build completed a read; an Allow-once build can be prompted unexplained next launch.
    @discardableResult
    public func write(signature: String) throws -> URL {
        let record = AccessSignatureRecord(signature: signature, observedAt: now())
        let data = try JSONEncoder().encode(record)
        try SecureFile.write(data, to: url)
        return url
    }
}

/// Why a read did not produce a key, for a log line that names no secret.
public enum CredentialAccessFailure: String, Equatable, Sendable {
    case denied
    case unavailable
    case failed

    public init(_ error: Error) {
        switch error {
        case CredentialError.denied: self = .denied
        case CredentialError.unavailable: self = .unavailable
        default: self = .failed
        }
    }
}

/// What the last read of one provider did, without carrying any key text.
public struct CredentialAccessObservation: Equatable, Sendable {
    public var found: Bool
    public var missing: Bool
    public var failure: CredentialAccessFailure?

    public init(found: Bool, missing: Bool, failure: CredentialAccessFailure?) {
        self.found = found
        self.missing = missing
        self.failure = failure
    }
}

/// Keeps the outcome of a decrypting read available to the action that explained it.
public final class CredentialAccessJournal: @unchecked Sendable {
    public static let shared = CredentialAccessJournal()

    private let lock = NSLock()
    private var observations: [String: CredentialAccessObservation] = [:]

    public init() {}

    public func record(
        providerID: String,
        found: Bool,
        missing: Bool,
        failure: CredentialAccessFailure?
    ) {
        lock.lock()
        observations[providerID] = CredentialAccessObservation(
            found: found,
            missing: missing,
            failure: failure
        )
        lock.unlock()
    }

    public func observation(for providerID: String) -> CredentialAccessObservation? {
        lock.lock()
        defer { lock.unlock() }
        return observations[providerID]
    }
}

/// The words of the explanation, shared by the alert and the test that pins them.
public enum CredentialAccessNotice {
    public static let messageText = "Allow Dot to read its saved API keys"
    public static let informativeText = "macOS may ask for your keychain password before Dot can use your saved API keys. Type it only into the macOS dialog. Choose Always Allow so macOS remembers this version of Dot. Allow lets Dot read the keys this time only."
    public static let continueTitle = "Continue"
    public static let deferTitle = "Not Now"
}
