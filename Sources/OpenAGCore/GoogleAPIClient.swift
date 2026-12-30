import Foundation

public enum GoogleAPIError: LocalizedError, Sendable {
    case httpError(status: Int, message: String)
    case forbidden(String)
    case unauthorized(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .httpError(let s, let m): return "HTTP \(s): \(m)"
        case .forbidden(let m): return "Forbidden (403): \(m)"
        case .unauthorized(let m): return "Unauthorized (401): \(m)"
        case .invalidResponse(let m): return "Invalid response: \(m)"
        }
    }
}

public struct ValidationInfo: Equatable, Sendable {
    public let message: String
    public let url: String?

    public init(message: String, url: String?) {
        self.message = message
        self.url = url
    }
}

public struct ProjectContextResult: Equatable, Sendable {
    public let projectId: String?
    public let subscriptionTier: String?
    public let tierDisplayName: String?
    public let isTrial: Bool
    public let validation: ValidationInfo?

    public init(
        projectId: String?,
        subscriptionTier: String?,
        tierDisplayName: String? = nil,
        isTrial: Bool = false,
        validation: ValidationInfo? = nil
    ) {
        self.projectId = projectId
        self.subscriptionTier = subscriptionTier
        self.tierDisplayName = tierDisplayName
        self.isTrial = isTrial
        self.validation = validation
    }
}

public struct GoogleOAuthClientCredentials: Codable, Equatable, Sendable {
    public let clientID: String
    public let clientSecret: String

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
    }

    public init(clientID: String, clientSecret: String) {
        self.clientID = clientID
        self.clientSecret = clientSecret
    }
}

public enum GoogleAPIClient {
    private static let credLock = NSLock()
    private nonisolated(unsafe) static var cachedCredentials: GoogleOAuthClientCredentials? = nil

    public static var oauthClientCacheURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("oauth_client.json")
    }

    /// Resolves Google OAuth desktop client credentials from environment, local cache, or installed `agy` binary.
    public static func resolveClientCredentials() -> GoogleOAuthClientCredentials? {
        credLock.lock()
        if let cached = cachedCredentials {
            credLock.unlock()
            return cached
        }
        credLock.unlock()

        // 1. Environment variables
        let env = ProcessInfo.processInfo.environment
        if let id = env["OPENAG_OAUTH_CLIENT_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let sec = env["OPENAG_OAUTH_CLIENT_SECRET"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty, !sec.isEmpty {
            let creds = GoogleOAuthClientCredentials(clientID: id, clientSecret: sec)
            cacheCredentials(creds, persist: false)
            return creds
        }

        // 2. Local persisted cache (~/Library/Application Support/OpenAGManager/oauth_client.json)
        if let data = try? Data(contentsOf: oauthClientCacheURL),
           let creds = try? JSONDecoder().decode(GoogleOAuthClientCredentials.self, from: data),
           creds.clientID.range(of: #"^[a-zA-Z0-9_-]+\.apps\.googleusercontent\.com\z"#, options: .regularExpression) != nil,
           creds.clientSecret.range(of: #"^[a-zA-Z0-9_-]+\z"#, options: .regularExpression) != nil {
            cacheCredentials(creds, persist: false)
            return creds
        }

        // 3. Auto-discover from locally installed `agy` CLI binary
        if let agyPath = SystemOps.discoverPath(for: .agy, customPath: nil),
           let discovered = discoverOAuthCredentialsFromBinary(at: agyPath) {
            cacheCredentials(discovered, persist: true)
            return discovered
        }

        return nil
    }

    public static var clientID: String {
        resolveClientCredentials()?.clientID ?? ""
    }

    public static var clientSecret: String {
        resolveClientCredentials()?.clientSecret ?? ""
    }

    private static func cacheCredentials(_ creds: GoogleOAuthClientCredentials, persist: Bool) {
        credLock.lock()
        cachedCredentials = creds
        credLock.unlock()
        if persist {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(creds) {
                try? SystemOps.atomicReplace(path: oauthClientCacheURL.path, data: data, mode: 0o600)
            }
        }
    }

    /// Scans a locally installed `agy` binary for its embedded desktop OAuth client ID and secret.
    public static func discoverOAuthCredentialsFromBinary(at path: String) -> GoogleOAuthClientCredentials? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else {
            return nil
        }
        let idAnchor = Array("1071006060591-".utf8)
        let idSuffix = ".apps.googleusercontent.com"
        let secAnchor = Array("GOCSPX-K58F".utf8)

        let idOffsets = BinaryScanner.findMatches(in: data, anchor: idAnchor, anchorOffset: 0, patternLength: idAnchor.count) { _, _ in true }
        var foundID: String? = nil
        for off in idOffsets {
            let end = min(data.count, off + 96)
            if let slice = String(data: data[off..<end], encoding: .isoLatin1),
               let suffixRange = slice.range(of: idSuffix) {
                let candidate = String(slice[..<suffixRange.upperBound])
                if candidate.count >= 40 && candidate.count <= 90,
                   candidate.dropLast(idSuffix.count).allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
                    foundID = candidate
                    break
                }
            }
        }

        let secOffsets = BinaryScanner.findMatches(in: data, anchor: secAnchor, anchorOffset: 0, patternLength: 35) { _, _ in true }
        var foundSec: String? = nil
        for off in secOffsets {
            let end = min(data.count, off + 35)
            if end - off == 35,
               let candidate = String(data: data[off..<end], encoding: .ascii),
               candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) {
                foundSec = candidate
                break
            }
        }

        guard let foundID, let foundSec else { return nil }
        return GoogleOAuthClientCredentials(clientID: foundID, clientSecret: foundSec)
    }

    public static let scopes: [String] = [
        "openid",
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile",
        "https://www.googleapis.com/auth/cclog",
        "https://www.googleapis.com/auth/experimentsandconfigs",
        "https://www.googleapis.com/auth/aicode"
    ]

    public static let cliUserAgent = "antigravity/cli/2.0.3 darwin/arm64"
    public static let hubUserAgent = "antigravity/hub/2.17.0 (aidev_client; os_type=darwin; arch=arm64)"

    private static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let userInfoURL = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!

    private static let loadProjectEndpoints: [URL] = [
        URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!,
        URL(string: "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:loadCodeAssist")!,
        URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    ]

    private static let fetchModelsEndpoints: [URL] = [
        URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")!,
        URL(string: "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:fetchAvailableModels")!,
        URL(string: "https://cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")!
    ]

    private static let quotaSummaryEndpoints: [URL] = [
        URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!,
        URL(string: "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:retrieveUserQuotaSummary")!,
        URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    ]

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        return URLSession(configuration: cfg)
    }()

    // MARK: - OAuth URL & Token Operations

    public static func buildAuthURL(redirectURI: String, state: String) -> URL? {
        guard let creds = resolveClientCredentials(), !creds.clientID.isEmpty else {
            return nil
        }
        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: creds.clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: state)
        ]
        return comps.url
    }

    public static func exchangeCode(_ code: String, redirectURI: String) async throws -> OAuthTokenData {
        guard let creds = resolveClientCredentials() else {
            throw GoogleAPIError.invalidResponse("Google OAuth client not found — install agy CLI or set OPENAG_OAUTH_CLIENT_ID / OPENAG_OAUTH_CLIENT_SECRET")
        }
        let body = formEncode([
            "code": code,
            "client_id": creds.clientID,
            "client_secret": creds.clientSecret,
            "redirect_uri": redirectURI,
            "grant_type": "authorization_code"
        ])
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(body.utf8)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw GoogleAPIError.invalidResponse("No HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw GoogleAPIError.httpError(status: http.statusCode, message: sanitizeHTTPErrorBody(data, status: http.statusCode))
        }
        return try parseTokenResponse(data, fallbackRefreshToken: nil)
    }

    public static func refreshAccessToken(refreshToken: String) async throws -> OAuthTokenData {
        guard let creds = resolveClientCredentials() else {
            throw GoogleAPIError.invalidResponse("Google OAuth client not found — install agy CLI or set OPENAG_OAUTH_CLIENT_ID / OPENAG_OAUTH_CLIENT_SECRET")
        }
        let body = formEncode([
            "client_id": creds.clientID,
            "client_secret": creds.clientSecret,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token"
        ])
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(body.utf8)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw GoogleAPIError.invalidResponse("No HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let clean = sanitizeHTTPErrorBody(data, status: http.statusCode)
            if !isHTMLResponseBody(data),
               (http.statusCode == 401 && parseGoogleJSONError(data) != nil)
                || (http.statusCode == 400 && isOAuthPermanentGrantError(data)) {
                throw GoogleAPIError.unauthorized(clean)
            }
            throw GoogleAPIError.httpError(status: http.statusCode, message: clean)
        }
        return try parseTokenResponse(data, fallbackRefreshToken: refreshToken)
    }

    public static func fetchUserInfo(accessToken: String) async throws -> (email: String, name: String?) {
        var req = URLRequest(url: userInfoURL)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw GoogleAPIError.httpError(status: status, message: "userinfo failed")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = obj["email"] as? String, !email.isEmpty else {
            throw GoogleAPIError.invalidResponse("email missing from userinfo")
        }
        return (email, obj["name"] as? String)
    }

    // MARK: - Error Classification & Sanitization

    public static func isHTMLResponseBody(_ data: Data) -> Bool {
        let prefix = data.prefix(512)
        guard let text = String(data: prefix, encoding: .utf8) ?? String(data: prefix, encoding: .isoLatin1) else {
            return false
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("<!doctype html")
            || trimmed.hasPrefix("<html")
            || trimmed.hasPrefix("<head")
            || trimmed.hasPrefix("<body")
            || trimmed.contains("<html")
            || trimmed.contains("</html>")
    }

    public static func parseGoogleJSONError(_ data: Data) -> (status: String?, message: String)? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let errObj = obj["error"] as? [String: Any] {
            let status = (errObj["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = (errObj["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let msg, !msg.isEmpty {
                return (status, String(msg.prefix(200)))
            }
            if let status, !status.isEmpty {
                return (status, status)
            }
        }
        if let errStr = obj["error"] as? String, !errStr.isEmpty {
            let desc = (obj["error_description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let combined = (desc?.isEmpty == false) ? "\(errStr): \(desc!)" : errStr
            return (errStr, String(combined.prefix(200)))
        }
        return nil
    }

    private static func isOAuthPermanentGrantError(_ data: Data) -> Bool {
        guard let code = parseGoogleJSONError(data)?.status?.lowercased() else { return false }
        return ["invalid_grant", "invalid_client", "unauthorized_client"].contains(code)
    }

    public static func sanitizeHTTPErrorBody(_ data: Data, status: Int) -> String {
        if let parsed = parseGoogleJSONError(data) {
            return parsed.message
        }
        if isHTMLResponseBody(data) {
            return "HTML error page (HTTP \(status)) — check VPN/network"
        }
        let raw = (String(data: data, encoding: .utf8) ?? "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "Empty error response (HTTP \(status))" }
        return String(raw.prefix(180))
    }

    // MARK: - Quota Fetching

    public static func fetchQuota(accessToken: String, preserving existing: AccountQuota? = nil) async throws -> AccountQuota {
        // 1. Project context & subscription tier (best-effort)
        let projectCtx = await fetchProjectContext(accessToken: accessToken)
        let resolvedTier = projectCtx.subscriptionTier ?? existing?.subscriptionTier
        let resolvedTierDisplay = projectCtx.subscriptionTier != nil
            ? projectCtx.tierDisplayName
            : (projectCtx.tierDisplayName ?? existing?.tierDisplayName)
        let resolvedIsTrial: Bool? = projectCtx.subscriptionTier != nil
            ? projectCtx.isTrial
            : (existing?.isTrial ?? (projectCtx.isTrial ? true : nil))
        let seedProjectId = projectCtx.projectId ?? existing?.projectId

        // 2. fetchAvailableModels
        var effectiveProjectId: String?

        var models: [ModelQuota] = []
        var productionForbiddenReason: String?
        var productionTransientError: Error?
        var sandboxError: Error?
        var succeeded = false

        for endpoint in fetchModelsEndpoints {
            let isSandbox = endpoint.host?.hasSuffix(".sandbox.googleapis.com") == true
            var lastError: Error?
            var payloadDict: [String: Any] = [:]
            if let pid = seedProjectId, !pid.isEmpty { payloadDict["project"] = pid }
            var attempt = 0
            var transientRetried = false
            while attempt < 3 {
                attempt += 1
                lastError = nil
                do {
                    let (status, data) = try await postJSON(url: endpoint, body: payloadDict, accessToken: accessToken, userAgent: cliUserAgent)
                    if status == 403 {
                        if !isSandbox, let v = parseValidationError(data) {
                            return AccountQuota(
                                models: [],
                                quotaGroups: [],
                                subscriptionTier: resolvedTier,
                                tierDisplayName: resolvedTierDisplay,
                                isTrial: resolvedIsTrial,
                                projectId: payloadDict["project"] as? String,
                                isForbidden: true,
                                forbiddenReason: v.message,
                                validationRequired: true,
                                validationURL: v.url,
                                validationMessage: v.message,
                                lastUpdated: Int64(Date().timeIntervalSince1970)
                            )
                        }
                        if payloadDict["project"] != nil {
                            payloadDict.removeValue(forKey: "project")
                            continue
                        }
                        // Only treat structured Google API JSON 403s as account-level Forbidden;
                        // HTML 403 pages (GFE geo/VPN/WAF/captive portal) are transient gateway errors
                        // and must NEVER wipe cached quotas or permanently mark the account forbidden.
                        if !isSandbox, !isHTMLResponseBody(data), let jsonErr = parseGoogleJSONError(data) {
                            productionForbiddenReason = jsonErr.message
                        } else {
                            lastError = GoogleAPIError.httpError(status: 403, message: sanitizeHTTPErrorBody(data, status: 403))
                        }
                        break
                    }
                    if status == 401 {
                        if isSandbox || isHTMLResponseBody(data) || parseGoogleJSONError(data) == nil {
                            lastError = GoogleAPIError.httpError(status: 401, message: sanitizeHTTPErrorBody(data, status: 401))
                            break
                        }
                        throw GoogleAPIError.unauthorized("Access token rejected by quota API")
                    }
                    if (200..<300).contains(status) {
                        guard let catalog = parseModelCatalog(data) else {
                            lastError = GoogleAPIError.invalidResponse("Malformed model catalog")
                            break
                        }
                        effectiveProjectId = payloadDict["project"] as? String
                        models = catalog
                        succeeded = true
                        break
                    }
                    lastError = GoogleAPIError.httpError(status: status, message: sanitizeHTTPErrorBody(data, status: status))
                    if (status == 429 || status >= 500) && !transientRetried {
                        transientRetried = true
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        continue
                    }
                    break
                } catch let e as GoogleAPIError {
                    if case .unauthorized = e { throw e }
                    lastError = e
                    break
                } catch {
                    lastError = error
                    break
                }
            }
            if succeeded { break }
            if let lastError {
                if isSandbox { sandboxError = lastError }
                else { productionTransientError = lastError }
            }
        }

        if !succeeded {
            if let forbiddenReason = productionForbiddenReason, productionTransientError == nil {
                return AccountQuota(
                    models: [],
                    quotaGroups: [],
                    subscriptionTier: resolvedTier,
                    tierDisplayName: resolvedTierDisplay,
                    isTrial: resolvedIsTrial,
                    projectId: effectiveProjectId,
                    isForbidden: true,
                    forbiddenReason: forbiddenReason,
                    validationRequired: projectCtx.validation != nil,
                    validationURL: projectCtx.validation?.url,
                    validationMessage: projectCtx.validation?.message,
                    lastUpdated: Int64(Date().timeIntervalSince1970)
                )
            }
            if let error = productionTransientError ?? sandboxError { throw error }
            throw GoogleAPIError.invalidResponse("All quota endpoints failed")
        }

        // 3. retrieveUserQuotaSummary (Hub UA — returns Gemini 4 / Claude groups AND detects VALIDATION_REQUIRED!)
        let summaryResult = await fetchQuotaSummary(accessToken: accessToken, projectId: effectiveProjectId)
        let validation = summaryResult.validation ?? projectCtx.validation
        // If retrieveUserQuotaSummary transiently failed (groups == nil), preserve cached 5h/7d groups
        // instead of dropping dual-window buckets back to flat per-model bars.
        let resolvedGroups: [QuotaGroup]
        if let freshGroups = summaryResult.groups {
            resolvedGroups = freshGroups
        } else if validation == nil, let existingGroups = existing?.quotaGroups, !existingGroups.isEmpty {
            resolvedGroups = existingGroups
        } else {
            resolvedGroups = []
        }

        return AccountQuota(
            models: models,
            quotaGroups: resolvedGroups,
            subscriptionTier: resolvedTier,
            tierDisplayName: resolvedTierDisplay,
            isTrial: resolvedIsTrial,
            projectId: effectiveProjectId,
            isForbidden: false,
            forbiddenReason: nil,
            validationRequired: validation != nil,
            validationURL: validation?.url,
            validationMessage: validation?.message,
            lastUpdated: Int64(Date().timeIntervalSince1970),
            refreshID: UUID(),
            groupsFetched: summaryResult.groups != nil && validation == nil
        )
    }

    private static func fetchProjectContext(accessToken: String) async -> ProjectContextResult {
        let body: [String: Any] = [
            "metadata": [
                "ideType": "ANTIGRAVITY"
            ]
        ]
        for endpoint in loadProjectEndpoints {
            if let (status, data) = try? await postJSON(url: endpoint, body: body, accessToken: accessToken, userAgent: cliUserAgent),
               (200..<300).contains(status),
               (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) != nil {
                let context = parseLoadCodeAssist(data)
                if endpoint.host?.hasSuffix(".sandbox.googleapis.com") == true, context.validation != nil { continue }
                return context
            }
        }
        return ProjectContextResult(projectId: nil, subscriptionTier: nil)
    }

    private static func fetchQuotaSummary(accessToken: String, projectId: String?) async -> (groups: [QuotaGroup]?, validation: ValidationInfo?) {
        var sawValid2xxJSON = false
        for endpoint in quotaSummaryEndpoints {
            var body: [String: Any] = [:]
            if let projectId, !projectId.isEmpty { body["project"] = projectId }
            var transientRetried = false
            for _ in 0..<3 {
                guard let (status, data) = try? await postJSON(url: endpoint, body: body, accessToken: accessToken, userAgent: hubUserAgent) else {
                    break
                }
                if status == 403 {
                    if endpoint.host?.hasSuffix(".sandbox.googleapis.com") != true, let v = parseValidationError(data) {
                        return ([], v)
                    }
                    if body["project"] != nil {
                        body.removeValue(forKey: "project")
                        continue
                    }
                    break
                }
                if (200..<300).contains(status) {
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       ProxyTranslators.upstreamError(obj) == nil, let groups = obj["groups"] as? [[String: Any]] {
                        let parsed = parseQuotaSummary(data)
                        if !parsed.isEmpty { return (parsed, nil) }
                        if groups.isEmpty { sawValid2xxJSON = true }
                    }
                    break
                }
                if (status == 429 || status >= 500) && !transientRetried {
                    transientRetried = true
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    continue
                }
                break
            }
        }
        return (sawValid2xxJSON ? [] : nil, nil)
    }

    private static func postJSON(
        url: URL,
        body: [String: Any],
        accessToken: String,
        userAgent: String
    ) async throws -> (Int, Data) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (status, data)
    }

    private static func formEncode(_ params: [String: String]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }

    // MARK: - Pure Parsers (unit-tested)

    public static func parseTokenResponse(_ data: Data, fallbackRefreshToken: String?) throws -> OAuthTokenData {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = obj["access_token"] as? String, !accessToken.isEmpty else {
            throw GoogleAPIError.invalidResponse("access_token missing")
        }
        let rawRefresh = (obj["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let refreshToken = (rawRefresh?.isEmpty == false ? rawRefresh : nil) ?? fallbackRefreshToken ?? ""
        guard !refreshToken.isEmpty else {
            throw GoogleAPIError.invalidResponse("refresh_token missing")
        }
        var expiresIn = 3600
        if let raw = obj["expires_in"] {
            guard let seconds = raw as? NSNumber, CFGetTypeID(seconds) != CFBooleanGetTypeID(),
                  let value = Int(exactly: seconds.doubleValue), (1...Int(Int32.max)).contains(value) else {
                throw GoogleAPIError.invalidResponse("Invalid expires_in")
            }
            expiresIn = value
        }
        let expiryTs = Int64(Date().timeIntervalSince1970) + Int64(expiresIn)
        let tokenType = (obj["token_type"] as? String) ?? "Bearer"
        let idToken = obj["id_token"] as? String
        return OAuthTokenData(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresIn: expiresIn,
            expiryTimestamp: expiryTs,
            tokenType: tokenType,
            idToken: idToken
        )
    }

    public static func normalizeTrustedGoogleValidationURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048,
              let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "https",
              let host = comps.host?.lowercased(),
              host == "accounts.google.com",
              comps.user == nil,
              comps.password == nil,
              comps.port == nil,
              let url = comps.url else {
            return nil
        }
        return url.absoluteString
    }

    public static func parseValidationError(_ data: Data) -> ValidationInfo? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let errObj = obj["error"] as? [String: Any] else {
            return nil
        }
        let topMessage = (errObj["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let details = errObj["details"] as? [[String: Any]] {
            for detail in details {
                let reason = (detail["reason"] as? String)?.uppercased() ?? ""
                let meta = detail["metadata"] as? [String: Any]
                let rawURL = (meta?["validation_url"] as? String) ?? (meta?["validationUrl"] as? String)
                let trustedURL = normalizeTrustedGoogleValidationURL(rawURL)
                if reason == "VALIDATION_REQUIRED" || trustedURL != nil {
                    let msg = (meta?["validation_error_message"] as? String)
                        ?? topMessage
                        ?? "Verify your account to continue."
                    return ValidationInfo(message: msg, url: trustedURL)
                }
            }
        }
        if let topMessage, topMessage.lowercased().contains("verify your account") {
            return ValidationInfo(message: topMessage, url: nil)
        }
        return nil
    }

    public static func parseLoadCodeAssist(_ data: Data) -> ProjectContextResult {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ProjectContextResult(projectId: nil, subscriptionTier: nil)
        }
        var projectId: String? = nil
        if let pid = obj["cloudaicompanionProject"] as? String, !pid.isEmpty {
            projectId = pid
        } else if let pObj = obj["cloudaicompanionProject"] as? [String: Any],
                  let pid = pObj["id"] as? String, !pid.isEmpty {
            projectId = pid
        }

        var tier: String? = nil
        var tierDisplayName: String? = nil
        var isTrial = false

        if let paid = obj["paidTier"] as? [String: Any] {
            let id = (paid["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (paid["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = (paid["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id, !id.isEmpty { tier = id }
            if let name, !name.isEmpty {
                tierDisplayName = name
            } else if let desc, !desc.isEmpty {
                tierDisplayName = desc
            }
            let checkStr = "\(id ?? "") \(name ?? "") \(desc ?? "")".lowercased()
            if checkStr.contains("trial") {
                isTrial = true
            }
        }
        if tier == nil && tierDisplayName == nil, let cur = obj["currentTier"] as? [String: Any] {
            let id = (cur["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (cur["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = (cur["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id, !id.isEmpty { tier = id }
            if let name, !name.isEmpty {
                tierDisplayName = name
            } else if let desc, !desc.isEmpty {
                tierDisplayName = desc
            }
            let checkStr = "\(id ?? "") \(name ?? "") \(desc ?? "")".lowercased()
            if checkStr.contains("trial") {
                isTrial = true
            }
        }

        var validation: ValidationInfo? = nil
        if let ineligible = obj["ineligibleTiers"] as? [[String: Any]] {
            for item in ineligible {
                let code = (item["reasonCode"] as? String)?.uppercased() ?? ""
                let rawURL = (item["validationUrl"] as? String) ?? (item["validation_url"] as? String)
                let trustedURL = normalizeTrustedGoogleValidationURL(rawURL)
                if code == "VALIDATION_REQUIRED" || trustedURL != nil {
                    let msg = (item["reasonMessage"] as? String) ?? "Verification required"
                    validation = ValidationInfo(message: msg, url: trustedURL)
                    break
                }
            }
        }

        return ProjectContextResult(
            projectId: projectId,
            subscriptionTier: tier,
            tierDisplayName: tierDisplayName,
            isTrial: isTrial,
            validation: validation
        )
    }

    public static func parseFetchAvailableModels(_ data: Data) -> [ModelQuota] {
        parseModelCatalog(data) ?? []
    }

    /// nil means unusable, not an authoritative empty catalog. Never replace cached models with it.
    public static func parseModelCatalog(_ data: Data) -> [ModelQuota]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              ProxyTranslators.upstreamError(obj) == nil,
              let modelsMap = obj["models"] as? [String: Any] else { return nil }
        if modelsMap.isEmpty { return [] }

        // 1. Build variant -> (familyId, cleanDisplayName) map from groupedModels if available
        var variantToFamily: [String: (id: String, displayName: String)] = [:]
        if let grouped = obj["groupedModels"] as? [String: Any] {
            for (familyId, value) in grouped {
                guard let gInfo = value as? [String: Any] else { continue }
                let displayName = (gInfo["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let gName = displayName.isEmpty ? familyId : displayName
                variantToFamily[familyId.lowercased()] = (familyId, gName)
                if let levels = gInfo["supportedThinkingLevels"] as? [[String: Any]] {
                    for lvl in levels {
                        if let suffix = lvl["thinkingSuffix"] as? String, !suffix.isEmpty {
                            variantToFamily["\(familyId)-\(suffix)".lowercased()] = (familyId, gName)
                        }
                    }
                }
            }
        }

        // 2. Determine which model IDs are active/usable
        var candidateIds: [String] = []
        if let sorts = obj["agentModelSorts"] as? [[String: Any]] {
            for sortObj in sorts {
                if let groups = sortObj["groups"] as? [[String: Any]] {
                    for g in groups {
                        if let ids = g["modelIds"] as? [String] {
                            candidateIds.append(contentsOf: ids)
                        }
                    }
                }
            }
            if let cmdIds = obj["commandModelIds"] as? [String] {
                candidateIds.append(contentsOf: cmdIds)
            }
        }

        let usingExplicitList = !candidateIds.isEmpty
        if !usingExplicitList {
            candidateIds = modelsMap.keys.sorted()
        }

        // 3. Filter non-working/disabled/internal models and collapse thinking variants
        var byFamily: [String: ModelQuota] = [:]
        var seenIDs = Set<String>()
        var displayNameToFamilyKey: [String: String] = [:]

        for rawId in candidateIds where seenIDs.insert(rawId).inserted {
            guard !rawId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let lower = rawId.lowercased()
            if lower.hasSuffix("-disabled") || lower.contains("-disabled-") { continue }
            guard let info = modelsMap[rawId] as? [String: Any],
                  let qInfo = info["quotaInfo"] as? [String: Any] else {
                continue
            }
            guard qInfo["resetTime"] == nil || qInfo["resetTime"] is String else { continue }
            let reset = (qInfo["resetTime"] as? String) ?? ""
            guard reset.isEmpty || QuotaFormatting.parseISO8601(reset) != nil else { continue }
            let fraction: Double
            if let rawFrac = qInfo["remainingFraction"] {
                guard let num = rawFrac as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
                    continue
                }
                fraction = num.doubleValue
                guard (0...1).contains(fraction) else { continue }
            } else if !reset.isEmpty {
                // Proto3 JSON omits default scalar 0.0: a quotaInfo with resetTime but no remainingFraction means 0% remaining.
                fraction = 0.0
            } else {
                continue
            }

            if !usingExplicitList {
                let tracked = lower.hasPrefix("gemini") || lower.hasPrefix("claude") || lower.hasPrefix("gpt")
                guard tracked else { continue }
                if lower.hasPrefix("tab_") || lower.contains("-tiered") || lower.contains("-sonar") { continue }
                if lower.hasPrefix("gemini-2.5-") { continue }
                if (info["isInternal"] as? Bool) == true || (info["deprecated"] as? Bool) == true { continue }
                guard let disp = info["displayName"] as? String, !disp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
            }

            let pct = Int(floor(max(0.0, min(1.0, fraction)) * 100.0 + 1e-9))

            let canonicalId: String
            let canonicalName: String
            if let mapped = variantToFamily[lower] {
                canonicalId = mapped.id
                canonicalName = mapped.displayName
            } else {
                canonicalId = stripThinkingSuffix(rawId)
                let rawDisp = (info["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                canonicalName = rawDisp.isEmpty ? canonicalId : stripThinkingParenthetical(rawDisp)
            }

            let dispKey = canonicalName.lowercased()
            let familyKey = displayNameToFamilyKey[dispKey] ?? canonicalId.lowercased()
            if var existing = byFamily[familyKey] {
                if existing.variants == nil {
                    existing.variants = [.init(percentage: existing.percentage, resetTime: existing.resetTime)]
                }
                existing.variants?.append(.init(percentage: pct, resetTime: reset))
                // The compatibility fields describe the limiting variant. No known reset is
                // more restrictive than any finite reset when two variants tie.
                if pct < existing.percentage || (pct == existing.percentage &&
                    (QuotaFormatting.parseISO8601(reset) ?? .distantFuture) >
                    (QuotaFormatting.parseISO8601(existing.resetTime) ?? .distantFuture)) {
                    existing.percentage = pct
                    existing.resetTime = reset
                }
                byFamily[familyKey] = existing
            } else {
                displayNameToFamilyKey[dispKey] = familyKey
                byFamily[familyKey] = ModelQuota(
                    name: canonicalId,
                    displayName: canonicalName,
                    percentage: pct,
                    resetTime: reset
                )
            }
        }

        guard !byFamily.isEmpty else { return nil }
        return ModelQuota.sortedForDisplay(Array(byFamily.values))
    }

    private static func stripThinkingSuffix(_ modelId: String) -> String {
        for suffix in ["-xhigh", "-high", "-medium", "-low"] {
            if modelId.lowercased().hasSuffix(suffix) {
                return String(modelId.dropLast(suffix.count))
            }
        }
        return modelId
    }

    private static func stripThinkingParenthetical(_ name: String) -> String {
        for suffix in [" (XHigh)", " (Extra High)", " (High)", " (Medium)", " (Low)"] {
            if name.lowercased().hasSuffix(suffix.lowercased()) {
                return String(name.dropLast(suffix.count))
            }
        }
        return name
    }

    public static func parseQuotaSummary(_ data: Data) -> [QuotaGroup] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawGroups = obj["groups"] as? [[String: Any]] else {
            return []
        }

        var groups: [QuotaGroup] = []
        for g in rawGroups {
            let displayName = (g["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !displayName.isEmpty else { continue }
            let desc = g["description"] as? String
            var buckets: [QuotaBucket] = []
            if let rawBuckets = g["buckets"] as? [[String: Any]] {
                for b in rawBuckets {
                    let bucketId = (b["bucketId"] as? String) ?? ""
                    let window = (b["window"] as? String) ?? ""
                    let resetTime = (b["resetTime"] as? String) ?? ""
                    let frac: Double
                    if let rawFrac = b["remainingFraction"] {
                        guard let num = rawFrac as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { continue }
                        frac = num.doubleValue
                        guard (0...1).contains(frac) else { continue }
                    } else if !bucketId.isEmpty || !window.isEmpty || !resetTime.isEmpty {
                        // Proto3 JSON omits 0.0 scalar defaults; a depleted bucket still carries window/bucketId/resetTime.
                        frac = 0.0
                    } else {
                        continue
                    }
                    let bDisp = b["displayName"] as? String
                    buckets.append(QuotaBucket(
                        bucketId: bucketId,
                        window: window,
                        remainingFraction: frac,
                        resetTime: resetTime,
                        displayName: bDisp
                    ))
                }
            }
            if !buckets.isEmpty {
                groups.append(QuotaGroup(displayName: displayName, description: desc, buckets: buckets))
            }
        }
        return groups
    }

    // MARK: - Quota Window Warm-Up (minimal "hi" ping with cheapest model)

    public enum WarmUpScope: String, Sendable {
        case all
        case geminiOnly
        case claudeOnly
    }

    public struct WarmUpTarget: Equatable, Sendable {
        public let groupLabel: String
        public let candidateModels: [String]

        public init(groupLabel: String, candidateModels: [String]) {
            self.groupLabel = groupLabel
            self.candidateModels = candidateModels
        }
    }

    public struct WarmUpResult: Sendable {
        public let pingedModels: [String]
        public let errors: [String]

        public var succeeded: Bool { !pingedModels.isEmpty }
    }

    private static let generateEndpoints: [URL] = [
        URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:generateContent")!,
        URL(string: "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:generateContent")!
    ]

    public static func accountSupportsClaude(_ account: ManagedAccount) -> Bool {
        if let q = account.quota {
            if q.quotaGroups.contains(where: { $0.displayName.lowercased().contains("claude") }) {
                return true
            }
            if q.models.contains(where: { $0.name.lowercased().contains("claude") }) {
                return true
            }
        }
        return false
    }

    /// Selects the cheapest model(s) needed to start the 5h quota window(s) for an account.
    public static func warmUpTargets(for account: ManagedAccount, scope: WarmUpScope = .all) -> [WarmUpTarget] {
        let gemini = WarmUpTarget(
            groupLabel: "Gemini",
            candidateModels: ["gemini-4-hydrogen-low", "gemini-helium-low", "gemini-4-carbon-low", "gemini-4-neon-low", "gemini-3-flash"]
        )
        let claude = WarmUpTarget(
            groupLabel: "Claude",
            candidateModels: ["claude-sonnet-5-5-low", "claude-sonnet-5-5-high"]
        )

        switch scope {
        case .geminiOnly:
            return [gemini]
        case .claudeOnly:
            return [claude]
        case .all:
            if accountSupportsClaude(account) {
                return [gemini, claude]
            }
            return [gemini]
        }
    }

    public static func buildWarmUpPayload(model: String, projectId: String?) -> [String: Any] {
        let trimmedProj = projectId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effProject = trimmedProj.isEmpty ? "rising-fact-p41fc" : trimmedProj
        return [
            "project": effProject,
            "model": model,
            "request": [
                "contents": [
                    [
                        "role": "user",
                        "parts": [["text": "hi"]]
                    ]
                ],
                "generationConfig": [
                    "maxOutputTokens": 1,
                    "temperature": 0
                ]
            ]
        ]
    }

    public static func isGenerationResponse(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              ProxyTranslators.upstreamError(root) == nil else { return false }
        let response = root["response"] as? [String: Any] ?? root
        guard let candidates = response["candidates"] as? [[String: Any]], !candidates.isEmpty else { return false }
        guard !candidates.contains(where: { ProxyTranslators.upstreamError($0) != nil }) else { return false }
        return candidates.contains { candidate in
            if ProxyTranslators.antigravityTerminalReason(["candidates": [candidate]]) != nil { return true }
            let content = candidate["content"] as? [String: Any]
            let parts = content?["parts"] as? [[String: Any]] ?? []
            return parts.contains { part in
                let name = (part["functionCall"] as? [String: Any])?["name"] as? String
                let data = (part["inlineData"] as? [String: Any])?["data"] as? String
                return (part["text"] as? String)?.isEmpty == false ||
                    name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || data?.isEmpty == false
            }
        }
    }

    public static func warmUpAccount(
        accessToken: String,
        projectId: String?,
        targets: [WarmUpTarget]
    ) async -> WarmUpResult {
        var pinged: [String] = []
        var errors: [String] = []

        for target in targets {
            var groupOK = false
            var lastErr = "No response"

            outer: for model in target.candidateModels {
                let envelope = buildWarmUpPayload(model: model, projectId: projectId)
                guard let body = try? JSONSerialization.data(withJSONObject: envelope) else {
                    lastErr = "Failed to encode payload"
                    continue
                }

                for endpoint in generateEndpoints {
                    var req = URLRequest(url: endpoint)
                    req.httpMethod = "POST"
                    req.timeoutInterval = 30
                    req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue(cliUserAgent, forHTTPHeaderField: "User-Agent")
                    req.httpBody = body

                    do {
                        let (data, resp) = try await session.data(for: req)
                        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        if (200..<300).contains(status) {
                            guard isGenerationResponse(data) else {
                                lastErr = "\(model): Invalid generation response"
                                continue
                            }
                            pinged.append(model)
                            groupOK = true
                            break outer
                        }
                        let snippet = sanitizeHTTPErrorBody(data, status: status)
                        lastErr = "\(model) HTTP \(status): \(snippet)"
                        if status == 401 {
                            break outer
                        }
                        if status == 403 {
                            if parseValidationError(data) != nil {
                                break outer
                            }
                            if parseGoogleJSONError(data) != nil {
                                // Structured model-level 403 -> try next candidate model
                                break
                            }
                            // Non-JSON/HTML 403 -> try next endpoint
                            continue
                        }
                        if status == 429 {
                            // Try next candidate model instead of aborting the whole group
                            break
                        }
                    } catch {
                        lastErr = "\(model): \(error.localizedDescription)"
                    }
                }
            }

            if !groupOK {
                errors.append("\(target.groupLabel): \(lastErr)")
            }
        }

        return WarmUpResult(pingedModels: pinged, errors: errors)
    }
}
