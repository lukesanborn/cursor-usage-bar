import CommonCrypto
import Foundation
import SQLite3
import XCTest
@testable import CursorUsageBar

// Security-relevant behaviour of the auth layer. Mirrors the cases CodexBar covers in
// CursorAppAuthEncodingTests / CursorAppAuthEncryptionTests / CursorAppAuthRegressionTests.

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func makeJWT(_ claims: [String: Any]) -> String {
    let header = base64URL(try! JSONSerialization.data(withJSONObject: ["alg": "HS256", "typ": "JWT"]))
    let payload = base64URL(try! JSONSerialization.data(withJSONObject: claims))
    return "\(header).\(payload).c2lnbmF0dXJl"
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)

final class CursorSessionTests: XCTestCase {
    func testValidTokenBuildsCookieFromSubject() throws {
        let token = makeJWT(["sub": "auth0|user_01ABC", "exp": now.timeIntervalSince1970 + 3600])
        let session = try CursorSession(accessToken: token, now: now)
        XCTAssertEqual(session.userID, "user_01ABC")
        XCTAssertEqual(session.cookieHeader, "WorkosCursorSessionToken=user_01ABC%3A%3A\(token)")
    }

    func testSubjectWithoutPipeIsUsedAsIs() throws {
        let token = makeJWT(["sub": "user_01ABC", "exp": now.timeIntervalSince1970 + 3600])
        XCTAssertEqual(try CursorSession(accessToken: token, now: now).userID, "user_01ABC")
    }

    func testRejectsUserIDThatCouldInjectIntoCookieHeader() {
        for sub in ["auth0|user;evil=1", "auth0|user\r\nX-Injected: 1", "auth0|us er", "auth0|ユーザー", "auth0|"] {
            let token = makeJWT(["sub": sub, "exp": now.timeIntervalSince1970 + 3600])
            XCTAssertThrowsError(try CursorSession(accessToken: token, now: now), sub) { error in
                guard case CursorAuthError.invalidToken = error else { return XCTFail("\(sub): \(error)") }
            }
        }
    }

    func testRejectsTokenWithHeaderBreakingCharacters() {
        let token = makeJWT(["sub": "auth0|user_1", "exp": now.timeIntervalSince1970 + 3600]) + ";evil=1"
        XCTAssertThrowsError(try CursorSession(accessToken: token, now: now))
    }

    func testRequiresExpiration() {
        let token = makeJWT(["sub": "auth0|user_1"])
        XCTAssertThrowsError(try CursorSession(accessToken: token, now: now)) { error in
            XCTAssertEqual(error as? CursorAuthError, .invalidToken("missing expiration"))
        }
    }

    func testExpiredAndAboutToExpireTokensAreRejected() {
        for offset in [-10.0, 0, 30, 60] {
            let token = makeJWT(["sub": "auth0|user_1", "exp": now.timeIntervalSince1970 + offset])
            XCTAssertThrowsError(try CursorSession(accessToken: token, now: now), "exp offset \(offset)") { error in
                XCTAssertEqual(error as? CursorAuthError, .sessionExpired)
            }
        }
        let token = makeJWT(["sub": "auth0|user_1", "exp": now.timeIntervalSince1970 + 61])
        XCTAssertNoThrow(try CursorSession(accessToken: token, now: now))
    }

    func testRejectsNonJWTAndEmpty() {
        XCTAssertThrowsError(try CursorSession(accessToken: "not-a-jwt", now: now))
        XCTAssertThrowsError(try CursorSession(accessToken: "a.%%%.c", now: now))
        XCTAssertThrowsError(try CursorSession(accessToken: "   ", now: now)) { error in
            XCTAssertEqual(error as? CursorAuthError, .notSignedIn)
        }
    }
}

final class ChromiumSafeStorageTests: XCTestCase {
    private func encrypt(_ plaintext: Data, key: Data) -> Data {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: plaintext.count + kCCBlockSizeAES128)
        let capacity = out.count
        var length = 0
        _ = out.withUnsafeMutableBytes { o in plaintext.withUnsafeBytes { p in key.withUnsafeBytes { k in iv.withUnsafeBytes { i in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    k.baseAddress, key.count, i.baseAddress, p.baseAddress, plaintext.count, o.baseAddress, capacity, &length)
        } } } }
        out.count = length
        return Data("v10".utf8) + out
    }

    func testRoundTripWithDerivedKey() {
        let key = ChromiumSafeStorage.deriveKey(from: Data("hunter2-safe-storage".utf8))
        XCTAssertEqual(key.count, kCCKeySizeAES128)
        let token = makeJWT(["sub": "auth0|user_1", "exp": 2_000_000_000])
        let encrypted = encrypt(Data(token.utf8), key: key)
        XCTAssertTrue(ChromiumSafeStorage.isValidCiphertext(encrypted))
        XCTAssertEqual(ChromiumSafeStorage.decrypt(encrypted, key: key).flatMap { String(data: $0, encoding: .utf8) }, token)
    }

    func testWrongKeyDoesNotYieldTheToken() {
        let token = Data(makeJWT(["sub": "auth0|user_1", "exp": 2_000_000_000]).utf8)
        let encrypted = encrypt(token, key: ChromiumSafeStorage.deriveKey(from: Data("right".utf8)))
        let decrypted = ChromiumSafeStorage.decrypt(encrypted, key: ChromiumSafeStorage.deriveKey(from: Data("wrong".utf8)))
        XCTAssertNotEqual(decrypted, token)
    }

    func testCiphertextValidation() {
        XCTAssertFalse(ChromiumSafeStorage.isValidCiphertext(Data()))
        XCTAssertFalse(ChromiumSafeStorage.isValidCiphertext(Data("v10".utf8)))
        XCTAssertFalse(ChromiumSafeStorage.isValidCiphertext(Data("v11".utf8) + Data(count: 16)))
        XCTAssertFalse(ChromiumSafeStorage.isValidCiphertext(Data("v10".utf8) + Data(count: 15)))
        XCTAssertTrue(ChromiumSafeStorage.isValidCiphertext(Data("v10".utf8) + Data(count: 32)))
    }

    func testDerivationMatchesChromiumOSCrypt() {
        // PBKDF2-HMAC-SHA1("peanuts", "saltysalt", 1003 rounds, 16 bytes). Reference value from an
        // independent implementation: python3 -c "import hashlib; print(hashlib.pbkdf2_hmac('sha1',
        // b'peanuts', b'saltysalt', 1003, 16).hex())"
        let key = ChromiumSafeStorage.deriveKey(from: Data("peanuts".utf8))
        XCTAssertEqual(key.map { String(format: "%02x", $0) }.joined(), "d9a09d499b4e1b7461f28e67972c6dbd")
    }

    func testUnknownSafeStorageVersionNeverFallsBackToPlaintext() throws {
        let db = try TempStateDB(value: .text("cursor-safe-storage:v2:AAAA"))
        let stored = try CursorAppAuthStore(dbPath: db.path).accessToken()
        XCTAssertEqual(stored, "cursor-safe-storage:v2:AAAA")
        XCTAssertTrue(stored!.hasPrefix("cursor-safe-storage:") && !stored!.hasPrefix(ChromiumSafeStorage.cursorPrefix))
    }
}

final class CursorAppAuthStoreTests: XCTestCase {
    func testReadsTextValue() throws {
        let db = try TempStateDB(value: .text("eyJ.abc.def"))
        XCTAssertEqual(try CursorAppAuthStore(dbPath: db.path).accessToken(), "eyJ.abc.def")
    }

    func testReadsUTF16LEBlobValue() throws {
        let db = try TempStateDB(value: .blob("eyJ.abc.def".data(using: .utf16LittleEndian)!))
        XCTAssertEqual(try CursorAppAuthStore(dbPath: db.path).accessToken(), "eyJ.abc.def")
    }

    func testReadsUTF8BlobValue() throws {
        let db = try TempStateDB(value: .blob(Data("eyJ.abc.def".utf8)))
        XCTAssertEqual(try CursorAppAuthStore(dbPath: db.path).accessToken(), "eyJ.abc.def")
    }

    func testMissingRowMeansNotSignedIn() throws {
        let db = try TempStateDB(value: nil)
        XCTAssertNil(try CursorAppAuthStore(dbPath: db.path).accessToken())
    }

    func testMissingDatabase() {
        XCTAssertThrowsError(try CursorAppAuthStore(dbPath: "/nonexistent/state.vscdb").accessToken()) { error in
            XCTAssertEqual(error as? CursorAuthError, .databaseNotFound)
        }
    }

    func testOpensReadOnly() throws {
        let db = try TempStateDB(value: .text("x.y.z"))
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: db.path)
        XCTAssertEqual(try CursorAppAuthStore(dbPath: db.path).accessToken(), "x.y.z")
    }
}

final class CursorHTTPClientTests: XCTestCase {
    private func redirect(_ from: String, _ to: String) -> URLRequest? {
        CursorHTTPClient.RedirectGuard.guardedRedirect(originalURL: URL(string: from), redirect: URLRequest(url: URL(string: to)!))
    }

    func testAllowsSameOriginHTTPSRedirect() {
        XCTAssertNotNil(redirect("https://cursor.com/api/usage-summary", "https://cursor.com/api/other"))
        XCTAssertNotNil(redirect("https://cursor.com/a", "https://CURSOR.com:443/b"))
    }

    func testBlocksCrossOriginOrDowngradeRedirects() {
        XCTAssertNil(redirect("https://cursor.com/a", "https://evil.example/a"))
        XCTAssertNil(redirect("https://cursor.com/a", "https://www.cursor.com/a"))
        XCTAssertNil(redirect("https://cursor.com/a", "http://cursor.com/a"))
        XCTAssertNil(redirect("https://cursor.com/a", "https://cursor.com:8443/a"))
        XCTAssertNil(redirect("http://cursor.com/a", "http://cursor.com/b"))
    }

    func testSessionNeverStoresCookiesOrCaches() {
        let config = CursorHTTPClient.session.configuration
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.urlCredentialStorage)
    }

    func testStatusHandling() {
        func status(_ code: Int) -> UsageAPIError? {
            let response = HTTPURLResponse(url: URL(string: "https://cursor.com")!, statusCode: code, httpVersion: nil, headerFields: nil)!
            do { try UsageAPIError.validate(response); return nil } catch { return error as? UsageAPIError }
        }
        XCTAssertNil(status(200))
        XCTAssertEqual(status(401), .notLoggedIn)
        XCTAssertEqual(status(403), .forbidden)
        XCTAssertEqual(status(500), .http(500))
        XCTAssertEqual(status(302), .http(302))
    }
}

/// A throwaway VS Code-style state DB with an ItemTable.
private final class TempStateDB {
    enum Value { case text(String), blob(Data) }
    let path: String

    init(value: Value?) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cub-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("state.vscdb").path
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw NSError(domain: "sqlite", code: 1) }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);", nil, nil, nil)
        guard let value else { return }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', ?);", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case .text(let s): sqlite3_bind_text(stmt, 1, s, -1, transient)
        case .blob(let d): _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32(d.count), transient) }
        }
        sqlite3_step(stmt)
    }

    deinit { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
}
