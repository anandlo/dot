import DotCore
import Foundation

/// The chat service a rewrite is asked of.
///
/// It is a protocol so a test can stream a rewrite from a fake: the runner's
/// job is the state machine around the stream, and the real factory is only the
/// settings-to-provider step the assistant already performs.
@MainActor
protocol RewriteProviderFactory {
    /// The assistant's block of the configuration.
    var assistant: AssistantConfiguration { get }
    /// Whether a key is stored for the chosen service, answered without
    /// decrypting it.
    func hasKey() -> Bool
    /// The model a rewrite is asked for.
    func model() -> String
    /// Explains a first key read for a user action. Test doubles answer without
    /// a prompt; the live factory asks the app's one presenter.
    func explainKeyAccess(
        for providerID: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) -> Bool
    /// Builds a provider with the rewrite's own sampling temperature.
    func makeProvider(temperature: Double) async throws -> any ChatProvider
}

extension RewriteProviderFactory {
    func explainKeyAccess(
        for providerID: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) -> Bool {
        completion(true)
        return false
    }
}

/// A rewrite whose first key read was left for the person to start.
enum RewriteAccessDeferredError: Error {
    case deferred
}

/// The live factory: the assistant's configuration, its key and its model.
struct AssistantRewriteProviderFactory: RewriteProviderFactory {
    /// The session cache every key read goes through.
    let credentials: CredentialCache
    /// The assistant's block of the configuration.
    let configuration: () -> AssistantConfiguration
    /// The one explanation a user action may owe before a key read.
    let accessRequest: @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Bool

    init(
        credentials: CredentialCache,
        configuration: @escaping () -> AssistantConfiguration,
        accessRequest: @escaping @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Bool = { _, completion in
            completion(true)
            return true
        }
    ) {
        self.credentials = credentials
        self.configuration = configuration
        self.accessRequest = accessRequest
    }

    var assistant: AssistantConfiguration { configuration() }

    func hasKey() -> Bool {
        // The same sanitized record the provider is built from: a hand-edited
        // blank id falls back to the build's default, and its key item is the
        // one the page and the offer have to agree on.
        AssistantCredentials.hasKey(for: assistant.chat.resolvedProviderID)
    }

    func model() -> String {
        AssistantProviderCatalogue.model(for: configuration().chat)
    }

    func explainKeyAccess(
        for providerID: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) -> Bool {
        accessRequest(providerID, completion)
    }

    func makeProvider(temperature: Double) async throws -> any ChatProvider {
        let chat = configuration().chat
        let providerID = chat.resolvedProviderID
        let row = AssistantProviderCatalogue.row(for: providerID)
        // A service on this Mac has no key, and reading one would ask the
        // person for a Keychain item they never made. A build whose first read
        // is still unexplained asks before it decrypts; Not Now leaves the
        // rewrite without a provider rather than putting a prompt on screen.
        let key: String?
        if row.requiresKey {
            let resolved: Bool = await withCheckedContinuation { continuation in
                let consumed = accessRequest(providerID) { allowed in
                    continuation.resume(returning: allowed)
                }
                if !consumed { continuation.resume(returning: true) }
            }
            guard resolved else { throw RewriteAccessDeferredError.deferred }
            key = await AssistantCredentials.resolvedKey(for: providerID, cache: credentials)
        } else {
            key = nil
        }
        return try AssistantProviderCatalogue.makeProvider(
            settings: chat,
            apiKey: key,
            temperature: temperature,
            // A rewrite is two sentences: a vendor whose row can turn its
            // reasoning off for one does.
            forRewrite: true
        )
    }
}
