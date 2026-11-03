import Foundation

// Modelled on CodexBar's `ProviderHTTPClient` / `ProviderHTTPRedirectGuardDelegate`
// (steipete/CodexBar, Sources/CodexBarCore/ProviderHTTPClient.swift).

/// The only HTTP client that carries the Cursor session cookie.
/// - Ephemeral: no shared cookie jar, URL cache, or credential storage on disk.
/// - Never sets cookies from responses; the Cookie header is always the one we pass.
/// - Follows redirects only to the same HTTPS origin, so the cookie can't leak to another host.
enum CursorHTTPClient {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(Self.guardedRedirect(originalURL: task.originalRequest?.url, redirect: request))
        }

        /// Allows a redirect only from HTTPS to HTTPS on the same host and port; otherwise stops
        /// (the caller then sees the 3xx response, not the other host's).
        static func guardedRedirect(originalURL: URL?, redirect request: URLRequest) -> URLRequest? {
            guard let original = originalURL, let target = request.url,
                  original.scheme?.lowercased() == "https", target.scheme?.lowercased() == "https",
                  original.host?.lowercased() == target.host?.lowercased(),
                  (original.port ?? 443) == (target.port ?? 443)
            else { return nil }
            return request
        }
    }
}
