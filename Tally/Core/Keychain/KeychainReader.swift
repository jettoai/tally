import Foundation
import Security

/// Probes generic-password Keychain items for account discovery.
///
/// Probe only - nothing HERE reads a secret: usage is fetched through each provider's official CLI
/// (`ClaudeUsageCLI` / `CodexAppServerClient`), which handles its own credentials. The attribute
/// queries below return no secret data, so they never raise a macOS consent prompt either, and that
/// property is load-bearing for both callers (discovery runs every minute).
///
/// The one secret read lives separately: CLI MCP seeding merges grants. It does not expose token
/// values to this discovery helper.
enum KeychainReader {
    #if DEBUG
    /// The app target sets this at launch so a Keychain probe on the main thread traps in Debug
    /// builds (Sentry TALLY-C1: securityd IPC blocked the launch). The CLI never sets it.
    nonisolated(unsafe) static var forbidMainThread = false
    #endif

    private static func assertOffMain() {
        #if DEBUG
        if forbidMainThread { dispatchPrecondition(condition: .notOnQueue(.main)) }
        #endif
    }

    /// Existence probe by attributes only (no secret returned). Used for account discovery.
    static func exists(service: String, account: String? = nil) -> Bool {
        assertOffMain()
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let account { query[kSecAttrAccount as String] = account }

        let status = SecItemCopyMatching(query as CFDictionary, nil)
        // errSecInteractionNotAllowed = item exists but is locked; still "present".
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// When the item was last written, by attributes only - the same query as above with the
    /// modification date asked for, so still no secret and still no consent prompt.
    ///
    /// For telling "a login landed here" from "a credential was already here", which existence
    /// alone cannot answer for the Keychain-only Claude Code shape: a signed-in item and an item
    /// whose refresh token was revoked look identical from outside. Nil for an item that is not
    /// there, and for one macOS will not describe (a locked Keychain answers
    /// `errSecInteractionNotAllowed` with no attributes) - both read as "no news", so a caller
    /// comparing two readings learns nothing rather than learning something wrong.
    static func modifiedAt(service: String, account: String? = nil) -> Date? {
        assertOffMain()
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ]
        if let account { query[kSecAttrAccount as String] = account }

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let attributes = item as? [String: Any] else { return nil }
        return attributes[kSecAttrModificationDate as String] as? Date
    }
}
