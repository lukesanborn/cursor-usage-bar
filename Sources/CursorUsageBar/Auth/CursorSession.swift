import Foundation

// Modelled on CodexBar's `CursorAppAuthSession` / `CursorSessionIdentity`
// (steipete/CodexBar, Sources/CodexBarCore/Providers/Cursor/CursorAppAuth.swift).

enum CursorAuthError: LocalizedError, Equatable {
    case databaseNotFound
    case database(String)
    case notSignedIn
    case invalidToken(String)
    case sessionExpired
    case keychainDenied
    case keychainUnavailable(OSStatus)
    case decryptFailed

    var errorDescription: String? {
        switch self {
        case .databaseNotFound: return "Cursor isn't installed, or hasn't been opened yet."
        case .database(let msg): return "Couldn't read Cursor's login: \(msg)"
        case .notSignedIn: return "Sign in to Cursor to see your usage."
        case .invalidToken: return "Cursor's saved login couldn't be read. Sign in to Cursor again."
        case .sessionExpired: return "Your Cursor session has expired. Open Cursor to refresh it."
        case .keychainDenied: return "Keychain access was denied. Click ↻ and choose Always Allow."
        case .keychainUnavailable(let status): return "Couldn't read Cursor's key from Keychain (error \(status))."
        case .decryptFailed: return "Couldn't decrypt Cursor's saved login."
        }
    }
}

/// A validated Cursor session, built only from the JWT access token Cursor stores locally.
/// Nothing else (cached profile, Stripe IDs) is trusted for identity.
struct CursorSession: Equatable {
    /// Treat tokens expiring within this window as already expired, so a request can't race expiry.
    static let expiryLeeway: TimeInterval = 60

    let accessToken: String
    let userID: String
    let expiresAt: Date

    /// Validates the token: a JWT whose payload has a `sub` (user ID after the last "|", restricted to
    /// `[A-Za-z0-9._-]` so it can't inject into the Cookie header) and an `exp`, not expiring within
    /// `expiryLeeway` of `now`.
    init(accessToken raw: String, now: Date = Date()) throws {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw CursorAuthError.notSignedIn }

        let payload = try Self.payload(jwt: token)
        // The user ID is what follows the last "|" ("auth0|user_123" → "user_123"). Unlike splitting with
        // empty pieces omitted, "auth0|" yields "" (rejected), not the provider name "auth0".
        guard let subject = payload["sub"] as? String,
              let userID = subject.components(separatedBy: "|").last?.trimmingCharacters(in: .whitespaces),
              !userID.isEmpty
        else { throw CursorAuthError.invalidToken("missing user ID") }

        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard userID.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }) else {
            throw CursorAuthError.invalidToken("invalid user ID")
        }
        // The token itself also goes into the header; JWTs are base64url plus dots.
        let tokenAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard token.unicodeScalars.allSatisfy({ $0.isASCII && tokenAllowed.contains($0) }) else {
            throw CursorAuthError.invalidToken("invalid token characters")
        }

        guard let exp = payload["exp"] as? NSNumber else { throw CursorAuthError.invalidToken("missing expiration") }
        let expiresAt = Date(timeIntervalSince1970: exp.doubleValue)
        guard expiresAt.timeIntervalSince(now) > Self.expiryLeeway else { throw CursorAuthError.sessionExpired }

        self.accessToken = token
        self.userID = userID
        self.expiresAt = expiresAt
    }

    /// Cookie accepted by cursor.com's dashboard API.
    var cookieHeader: String {
        "WorkosCursorSessionToken=\(userID)%3A%3A\(accessToken)"
    }

    /// Decodes (does not verify) a JWT payload. Signature verification is cursor.com's job; we only
    /// need the claims to build the cookie and to know when the token expires.
    static func payload(jwt: String) throws -> [String: Any] {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { throw CursorAuthError.invalidToken("not a JWT") }

        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)

        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw CursorAuthError.invalidToken("invalid payload") }
        return json
    }
}

enum CursorAuth {
    /// Loads and validates the session Cursor.app stores locally. Read-only: never writes, refreshes,
    /// or persists the token.
    ///
    /// `allowKeychainPrompt`: whether macOS may show the Keychain dialog if needed. Background refreshes
    /// pass `false` after the user has denied access once (see `KeychainPromptGate`).
    static func loadSession(allowKeychainPrompt: Bool) throws -> CursorSession {
        guard let stored = try CursorAppAuthStore().accessToken() else { throw CursorAuthError.notSignedIn }
        let token: String
        if stored.hasPrefix(ChromiumSafeStorage.cursorPrefix) {
            token = try ChromiumSafeStorage.decryptCursorToken(stored, allowPrompt: allowKeychainPrompt)
        } else if stored.hasPrefix("cursor-safe-storage:") {
            // An unknown future encryption version: never fall back to treating it as plaintext.
            throw CursorAuthError.decryptFailed
        } else {
            token = stored
        }
        return try CursorSession(accessToken: token)
    }
}
