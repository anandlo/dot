import XCTest

@testable import DotCore

/// The decision is made from values only, so the whole table can be held still.
final class CredentialAccessGateTests: XCTestCase {
    private let provider = "openai"
    private let running = "abcdef0123456789"

    func testEveryDecisionInputHasOneAnswer() {
        let cases: [(name: String, inputs: CredentialAccessInputs, expected: CredentialAccessDecision)] = [
            (
                "stored for this provider, matching build",
                inputs(stored: [provider], recorded: running),
                .readSilently
            ),
            (
                "stored for another provider only",
                inputs(stored: ["groq"], recorded: running),
                .noKeyStored
            ),
            (
                "nothing stored",
                inputs(stored: [], recorded: running),
                .noKeyStored
            ),
            (
                "already resolved in the session",
                inputs(stored: [provider], recorded: "0000000000000000", resolved: [provider]),
                .readSilently
            ),
            (
                "marker missing",
                inputs(stored: [provider], recorded: nil),
                .explainFirst
            ),
            (
                "marker names another build",
                inputs(stored: [provider], recorded: "0000000000000000"),
                .explainFirst
            ),
            (
                "running build unknown",
                inputs(stored: [provider], recorded: running, running: nil),
                .explainFirst
            ),
            (
                "last read denied or failed",
                inputs(stored: [provider], recorded: running, failed: true),
                .explainFirst
            ),
        ]
        let gate = CredentialAccessGate()
        for item in cases {
            XCTAssertEqual(gate.decide(item.inputs), item.expected, item.name)
        }
    }

    func testTheDecisionUsesTheSessionCachePassedIn() {
        let cache = CredentialCache(reader: { _ in .key("a-key") }, logsReads: false)
        let gate = CredentialAccessGate()
        XCTAssertEqual(
            gate.decide(
                providerID: provider,
                storedProviderIDs: [provider, "groq"],
                cache: cache,
                runningSignature: running,
                recordedSignature: running
            ),
            .readSilently
        )
        let resolved = expectation(description: "read")
        let id = provider
        Task.detached {
            _ = await cache.resolved(for: id)
            resolved.fulfill()
        }
        wait(for: [resolved], timeout: 2)
        XCTAssertEqual(
            gate.decide(
                providerID: provider,
                storedProviderIDs: [provider],
                cache: cache,
                runningSignature: "0000000000000000",
                recordedSignature: running
            ),
            .readSilently
        )
    }

    func testTheMarkerIsOwnerOnlyAndUsesNeutralFieldNames() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = AccessSignatureStore(directory: folder, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        _ = try store.write(signature: running.uppercased())
        let data = try Data(contentsOf: store.url)
        let text = String(decoding: data, as: UTF8.self).lowercased()
        for forbidden in ["apikey", "api_key", "secret", "token", "password", "credential"] {
            XCTAssertFalse(text.contains(forbidden), "the marker field names \(forbidden)")
        }
        XCTAssertEqual(SecureFile.permissions(of: store.url), 0o600)
        XCTAssertEqual(store.read()?.signature, running)
        XCTAssertEqual(store.read()?.observedAt, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testAnySuccessfulSharedReadRecordsTheCurrentBuild() {
        let signature = running
        let recorded = SignatureRecorder()
        let recorder = CredentialReadRecorder(
            signature: { signature },
            record: { recorded.add($0) }
        )
        let found = CredentialCache.resolve(
            providerID: provider,
            read: { _ in "a-key" },
            hasKey: { _ in true },
            recorder: recorder
        )
        XCTAssertEqual(found, .key("a-key"))
        XCTAssertEqual(recorded.snapshot, [running])

        let absent = CredentialCache.resolve(
            providerID: provider,
            read: { _ in nil },
            hasKey: { _ in false },
            recorder: recorder
        )
        XCTAssertEqual(absent, .missing)
        XCTAssertEqual(recorded.snapshot, [running], "a read that found no key recorded a build")
    }

    func testADeferredAssistantCheckIsNeutral() {
        XCTAssertEqual(AssistantConnectionEvent.checkDeferred.applied(to: .connected), .notChecked)
        XCTAssertEqual(AssistantConnectionState.notChecked.title, "Not checked")
        XCTAssertEqual(
            AssistantConnectionState.notChecked.detail,
            "Check the key to confirm it works."
        )
    }

    func testTheRunningSignatureIsLowercaseHexWhenTheBinaryHasOne() {
        guard let signature = CodeIdentity.read() else { return }
        XCTAssertEqual(signature, signature.lowercased())
        XCTAssertFalse(signature.isEmpty)
        XCTAssertTrue(signature.allSatisfy { $0.isHexDigit })
    }

    private func inputs(
        stored: Set<String>,
        recorded: String?,
        resolved: Set<String> = [],
        running: String? = "abcdef0123456789",
        failed: Bool = false
    ) -> CredentialAccessInputs {
        CredentialAccessInputs(
            providerID: provider,
            storedProviderIDs: stored,
            resolvedProviderIDs: resolved,
            runningSignature: running,
            recordedSignature: recorded,
            lastReadFailed: failed
        )
    }

    private func tempFolder() throws -> URL {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-access-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

private final class SignatureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func add(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
