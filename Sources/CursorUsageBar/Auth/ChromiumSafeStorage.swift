import CommonCrypto
import Darwin
import Foundation
import LocalAuthentication
import Security

// Modelled on CodexBar's `ChromiumSafeStorage`, `KeychainNoUIQuery` and its Cursor token handling
// (steipete/CodexBar, Sources/CodexBarCore/ChromiumSafeStorage.swift and Providers/Cursor/CursorAppAuth.swift).

/// Electron `safeStorage` on macOS (Chromium OSCrypt): "v10" + AES-128-CBC/PKCS7,
/// key = PBKDF2-SHA1(Keychain password, "saltysalt", 1003 rounds), IV = 16 spaces.
enum ChromiumSafeStorage {
    static let cursorPrefix = "cursor-safe-storage:v1:"
    static let keychainService = "Cursor Safe Storage"
    /// Pinned account names. CodexBar uses "Cursor"; current Cursor builds store "Cursor Key".
    static let keychainAccounts = ["Cursor Key", "Cursor"]

    /// Derived key, cached for this launch so a one-time "Allow" (vs "Always Allow") doesn't re-prompt
    /// on every refresh. Cleared if decryption fails, in case Cursor rotated its key.
    private static var cachedKey: Data?

    static func decryptCursorToken(_ stored: String, allowPrompt: Bool) throws -> String {
        guard let encrypted = Data(base64Encoded: String(stored.dropFirst(cursorPrefix.count))),
              isValidCiphertext(encrypted)
        else { throw CursorAuthError.decryptFailed }

        let key = try cachedKey ?? deriveKey(from: password(allowPrompt: allowPrompt))
        guard let plaintext = decrypt(encrypted, key: key),
              let token = String(data: plaintext, encoding: .utf8)
        else {
            cachedKey = nil
            throw CursorAuthError.decryptFailed
        }
        cachedKey = key
        return token
    }

    /// "v10" marker followed by at least one whole AES block.
    static func isValidCiphertext(_ data: Data) -> Bool {
        data.count > 3 && data.starts(with: Data("v10".utf8)) && (data.count - 3).isMultiple(of: kCCBlockSizeAES128)
    }

    // MARK: - Keychain

    /// Reads the Safe Storage password. Tries a no-UI read first; only if that needs interaction and
    /// `allowPrompt` is true does it ask macOS to show the dialog. A denial is recorded so background
    /// refreshes stop prompting (see `KeychainPromptGate`).
    static func password(allowPrompt: Bool) throws -> Data {
        for account in keychainAccounts {
            switch read(account: account, interactive: false) {
            case .success(let data): return data
            case .failure(errSecItemNotFound): continue
            case .failure(errSecInteractionNotAllowed), .failure(errSecAuthFailed):
                guard allowPrompt, KeychainPromptGate.mayPrompt else { throw CursorAuthError.keychainDenied }
                switch read(account: account, interactive: true) {
                case .success(let data):
                    KeychainPromptGate.recordAllowed()
                    return data
                case .failure(let status) where [errSecUserCanceled, errSecAuthFailed, errSecNoAccessForItem].contains(status):
                    KeychainPromptGate.recordDenied()
                    throw CursorAuthError.keychainDenied
                case .failure(let status):
                    throw CursorAuthError.keychainUnavailable(status)
                }
            case .failure(let status):
                throw CursorAuthError.keychainUnavailable(status)
            }
        }
        // No pinned account exists: Cursor's key isn't in this user's Keychain.
        throw CursorAuthError.keychainUnavailable(errSecItemNotFound)
    }

    private enum ReadResult {
        case success(Data)
        case failure(OSStatus)
    }

    private static func read(account: String, interactive: Bool) -> ReadResult {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        if !interactive { applyNoUI(to: &query) }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return .failure(status) }
        guard let data = item as? Data, !data.isEmpty else { return .failure(errSecDecode) }
        return .success(data)
    }

    /// Never show UI: `interactionNotAllowed` plus the legacy UI-fail policy, which some macOS
    /// configurations still need to suppress the Allow/Deny dialog.
    private static func applyNoUI(to query: inout [String: Any]) {
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query[kSecUseAuthenticationUI as String] = uiFailPolicy as CFString
    }

    /// `kSecUseAuthenticationUIFail`, resolved at runtime because it's deprecated at compile time.
    private static let uiFailPolicy: String = {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW) else {
            return "u_AuthUIF"
        }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "kSecUseAuthenticationUIFail") else { return "u_AuthUIF" }
        return (symbol.assumingMemoryBound(to: CFString?.self).pointee as String?) ?? "u_AuthUIF"
    }()

    // MARK: - Crypto

    static func deriveKey(from password: Data) -> Data {
        let salt = Data("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let keyLength = key.count
        _ = key.withUnsafeMutableBytes { keyBytes in
            password.withUnsafeBytes { passBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBytes.bindMemory(to: Int8.self).baseAddress, password.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                        keyBytes.bindMemory(to: UInt8.self).baseAddress, keyLength)
                }
            }
        }
        return key
    }

    static func decrypt(_ encrypted: Data, key: Data) -> Data? {
        guard isValidCiphertext(encrypted) else { return nil }
        let payload = Data(encrypted.dropFirst(3))
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: payload.count + kCCBlockSizeAES128)
        let outCapacity = out.count
        var outLength = 0
        let status = out.withUnsafeMutableBytes { outBytes in
            payload.withUnsafeBytes { payloadBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                payloadBytes.baseAddress, payload.count,
                                outBytes.baseAddress, outCapacity, &outLength)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLength
        return out
    }
}

/// Stops the app from re-prompting for Keychain access on every background refresh after the user
/// clicks Deny. A user action (↻, opening history) resets it, so they can try again.
enum KeychainPromptGate {
    private(set) static var deniedThisLaunch = false

    static var mayPrompt: Bool { !deniedThisLaunch }

    static func recordDenied() { deniedThisLaunch = true }
    static func recordAllowed() { deniedThisLaunch = false }

    /// Called when the user explicitly asks for data.
    static func userRequestedRetry() { deniedThisLaunch = false }
}
