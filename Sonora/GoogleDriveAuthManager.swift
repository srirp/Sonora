import Foundation
import Observation
import AuthenticationServices
import CryptoKit
import UIKit

// MARK: - Extensions

extension DateFormatter {
    static let iso8601Full: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
}

extension Data {
    func base64URLEncodedString() -> String {
        return base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Presentation context provider for ASWebAuthenticationSession
final class AuthPresentationProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // Return the key window's window scene
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let window = windowScene.windows.first(where: { $0.isKeyWindow }) else {
            return UIWindow()
        }
        return window
    }
}

/// Manages Google OAuth 2.0 authentication for Drive API
@MainActor
@Observable
final class GoogleDriveAuthManager {
    static let shared = GoogleDriveAuthManager()

    // MARK: - Configuration
    // TODO: Replace with your actual Google OAuth credentials from Google Cloud Console
    // See: https://console.cloud.google.com/apis/credentials
    // NOTE: For iOS OAuth clients, there is NO client secret - PKCE handles security
    /// Set per person in Config/Shared.xcconfig (or Config/Local.xcconfig) and injected through Info.plist.
    private let clientID = Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String ?? ""
    private let clientSecret: String? = nil  // iOS clients don't have a secret
    private var callbackScheme: String { Self.reversedScheme(for: clientID) }
    private var redirectURI: String { "\(callbackScheme):/oauth2redirect" }

    /// Google's iOS redirect scheme is the client ID reversed: "123-abc.apps.googleusercontent.com"
    /// becomes "com.googleusercontent.apps.123-abc".
    nonisolated static func reversedScheme(for clientID: String) -> String {
        let suffix = ".apps.googleusercontent.com"
        let prefix = clientID.hasSuffix(suffix) ? String(clientID.dropLast(suffix.count)) : clientID
        return "com.googleusercontent.apps.\(prefix)"
    }

    /// False when the build has no Google client ID (see README, "Run Sonora on your own iPhone").
    var isConfigured: Bool {
        !clientID.isEmpty && !clientID.contains("$(") && !clientID.contains("YOUR_") && !clientID.hasPrefix("123456789012")
    }

    private let scopes = [
        "https://www.googleapis.com/auth/drive.readonly",
        "https://www.googleapis.com/auth/drive.file",
        "https://www.googleapis.com/auth/userinfo.email"
    ].joined(separator: " ")

    private let tokenURL = "https://oauth2.googleapis.com/token"
    private let authURL = "https://accounts.google.com/o/oauth2/v2/auth"

    // MARK: - Keychain Keys
    private let accessTokenKey = "google_drive_access_token"
    private let refreshTokenKey = "google_drive_refresh_token"
    private let tokenExpiryKey = "google_drive_token_expiry"

    // MARK: - Published State
    var isSignedIn: Bool = false
    var isAuthenticating: Bool = false
    var errorMessage: String?
    var userEmail: String?

    private var authSession: ASWebAuthenticationSession?
    /// PKCE secret for the sign-in in progress. Kept in memory only, never written to disk.
    private var pkceVerifier: String?
    private let presentationProvider = AuthPresentationProvider()

    private init() {
        // Check for existing valid tokens on launch
        Task {
            await checkExistingAuth()
        }
    }

    // MARK: - Public Methods

    /// Start OAuth flow using ASWebAuthenticationSession
    func signIn() async {
        guard !isAuthenticating else { return }
        guard isConfigured else {
            errorMessage = "Google sign-in isn't set up for this build. Add your Google client ID in Config/Local.xcconfig (see the README)."
            return
        }
        isAuthenticating = true
        errorMessage = nil

        let state = UUID().uuidString
        let codeVerifier = generateCodeVerifier()
        let codeChallenge = generateCodeChallenge(from: codeVerifier)

        // Save code verifier for token exchange
        pkceVerifier = codeVerifier

        var components = URLComponents(string: authURL)!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]

        guard let authURL = components.url else {
            errorMessage = "Failed to create authorization URL"
            isAuthenticating = false
            return
        }

        await withCheckedContinuation { continuation in
            authSession = ASWebAuthenticationSession(url: authURL, callbackURLScheme: callbackScheme) { [weak self] callbackURL, error in
                Task { @MainActor [weak self] in
                    self?.handleAuthCallback(callbackURL: callbackURL, error: error, expectedState: state)
                    continuation.resume()
                }
            }
            authSession?.prefersEphemeralWebBrowserSession = true
            authSession?.presentationContextProvider = presentationProvider
            authSession?.start()
        }
    }

    /// Sign out and clear stored tokens
    func signOut() async {
        do {
            try KeychainHelper.shared.delete(forKey: accessTokenKey)
            try KeychainHelper.shared.delete(forKey: refreshTokenKey)
            try KeychainHelper.shared.delete(forKey: tokenExpiryKey)
            pkceVerifier = nil
        } catch {
            debugLog("Error clearing tokens: \(error)")
        }
        isSignedIn = false
        userEmail = nil
    }

    /// Get valid access token (refreshes if needed)
    func getValidAccessToken() async throws -> String {
        // Check if current token is still valid
        if let expiryData = try? KeychainHelper.shared.load(forKey: tokenExpiryKey),
           let expiryString = String(data: expiryData, encoding: .utf8),
           let expiry = DateFormatter.iso8601Full.date(from: expiryString),
           expiry > Date() {
            // Token still valid
            return try KeychainHelper.shared.loadString(forKey: accessTokenKey)
        }

        // Need to refresh
        return try await refreshAccessToken()
    }

    // MARK: - Private Methods

    /// Signed in as long as a refresh token is stored. Only Google actually rejecting that token
    /// (revoked / expired) signs the user out; no signal at launch must not.
    private func checkExistingAuth() async {
        guard let refreshToken = try? KeychainHelper.shared.loadString(forKey: refreshTokenKey),
              !refreshToken.isEmpty else {
            isSignedIn = false
            return
        }
        isSignedIn = true
        do {
            _ = try await refreshAccessToken()
        } catch GoogleDriveService.DriveError.unauthorized {
            await signOut()
        } catch {
            debugLog("DEBUG Auth: token refresh failed at launch, staying signed in: \(error.localizedDescription)")
        }
    }

    private func handleAuthCallback(callbackURL: URL?, error: Error?, expectedState: String) {
        defer { isAuthenticating = false }

        debugLog("DEBUG: handleAuthCallback called")
        debugLog("DEBUG: error = \(error?.localizedDescription ?? "nil")")

        if let error = error {
            errorMessage = "Authentication cancelled or failed: \(error.localizedDescription)"
            debugLog("DEBUG: Auth error: \(error)")
            return
        }

        guard let callbackURL = callbackURL else {
            errorMessage = "No callback URL received"
            debugLog("DEBUG: No callback URL")
            return
        }

        let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)

        guard let queryItems = components?.queryItems else {
            errorMessage = "Invalid callback URL"
            return
        }

        // Verify state
        let state = queryItems.first { $0.name == "state" }?.value
        guard state == expectedState else {
            errorMessage = "Invalid state parameter"
            return
        }

        // Check for error
        if let oauthError = queryItems.first(where: { $0.name == "error" })?.value {
            errorMessage = "OAuth error: \(oauthError)"
            debugLog("DEBUG: OAuth error: \(oauthError)")
            return
        }

        // Get authorization code
        guard let code = queryItems.first(where: { $0.name == "code" })?.value else {
            errorMessage = "No authorization code received"
            debugLog("DEBUG: No code in callback")
            return
        }

        debugLog("DEBUG: Got authorization code, exchanging...")
        // Exchange code for tokens
        Task {
            do {
                try await exchangeCodeForTokens(code: code)
                isSignedIn = true
                await fetchUserEmail()
            } catch {
                errorMessage = "Token exchange failed: \(error.localizedDescription)"
                debugLog("DEBUG: Token exchange error: \(error)")
            }
        }
    }

    private func exchangeCodeForTokens(code: String) async throws {
        guard let codeVerifier = pkceVerifier else {
            throw AuthError.missingCodeVerifier
        }

        var components = URLComponents(string: tokenURL)!
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code_verifier", value: codeVerifier)
        ]

        // Only include client_secret if provided (for Web apps)
        if let secret = clientSecret {
            queryItems.append(URLQueryItem(name: "client_secret", value: secret))
        }

        components.queryItems = queryItems


        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await URLSession.shared.data(for: request)

        if let httpResponse = response as? HTTPURLResponse {
            debugLog("DEBUG: Token response status: \(httpResponse.statusCode)")
            if httpResponse.statusCode != 200 {
            }
        }

        // Handle potential error responses from Google
        if let errorMessage = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
            throw AuthError.exchangeFailed(errorMessage.error)
        }

        let tokenResponse = try JSONDecoder().decode(TokenResponse.self, from: data)

        try storeTokens(tokenResponse)
        pkceVerifier = nil
    }

    /// Waits for a connection instead of failing at once on a weak signal.
    private static let tokenSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config)
    }()

    private func refreshAccessToken() async throws -> String {
        let refreshToken = try KeychainHelper.shared.loadString(forKey: refreshTokenKey)

        var components = URLComponents(string: tokenURL)!
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "grant_type", value: "refresh_token")
        ]

        // Only include client_secret if provided (for Web apps)
        if let secret = clientSecret {
            queryItems.append(URLQueryItem(name: "client_secret", value: secret))
        }

        components.queryItems = queryItems

        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let (data, urlResponse) = try await Self.tokenSession.data(for: request)
        if let http = urlResponse as? HTTPURLResponse, http.statusCode != 200 {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            if code == "invalid_grant" { throw GoogleDriveService.DriveError.unauthorized }
            throw GoogleDriveService.DriveError.serverError(http.statusCode)
        }
        let response = try JSONDecoder().decode(TokenResponse.self, from: data)

        // Google may not return a new refresh token
        var tokensToStore = response
        if tokensToStore.refreshToken == nil {
            tokensToStore.refreshToken = refreshToken
        }

        try storeTokens(tokensToStore)
        return response.accessToken
    }

    private func storeTokens(_ response: TokenResponse) throws {
        try KeychainHelper.shared.saveString(response.accessToken, forKey: accessTokenKey)

        if let refreshToken = response.refreshToken {
            try KeychainHelper.shared.saveString(refreshToken, forKey: refreshTokenKey)
        }

        // Calculate expiry (subtract 5 minutes for safety)
        if let expiresIn = response.expiresIn {
            let expiry = Date().addingTimeInterval(TimeInterval(expiresIn - 300))
            let formatter = DateFormatter.iso8601Full
            try KeychainHelper.shared.saveString(formatter.string(from: expiry), forKey: tokenExpiryKey)
        }
    }

    private func fetchUserEmail() async {
        do {
            let token = try await getValidAccessToken()
            var request = URLRequest(url: URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let (data, _) = try await URLSession.shared.data(for: request)
            let userInfo = try JSONDecoder().decode(UserInfo.self, from: data)
            userEmail = userInfo.email
        } catch {
            debugLog("Failed to fetch user email: \(error)")
        }
    }

    // MARK: - PKCE Helpers

    private func generateCodeVerifier() -> String {
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        return Data(bytes).base64URLEncodedString()
    }

    private func generateCodeChallenge(from verifier: String) -> String {
        let data = Data(verifier.utf8)
        let hash = SHA256.hash(data: data)
        return Data(hash).base64URLEncodedString()
    }

    // MARK: - Response Models

    private struct TokenResponse: Codable {
        let accessToken: String
        let tokenType: String
        let expiresIn: Int?
        var refreshToken: String?
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case tokenType = "token_type"
            case expiresIn = "expires_in"
            case refreshToken = "refresh_token"
            case scope
        }
    }

    private struct UserInfo: Codable {
        let email: String?
        let name: String?
        let picture: String?
    }

    private struct ErrorResponse: Codable {
        let error: String
        let errorDescription: String?

        enum CodingKeys: String, CodingKey {
            case error
            case errorDescription = "error_description"
        }
    }

    enum AuthError: LocalizedError {
        case missingCodeVerifier
        case invalidResponse
        case exchangeFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingCodeVerifier: return "Missing code verifier"
            case .invalidResponse: return "Invalid response"
            case .exchangeFailed(let detail): return "Token exchange failed (\(detail)). Check that the OAuth client is an iOS client and the redirect URI matches."
            }
        }
    }
}