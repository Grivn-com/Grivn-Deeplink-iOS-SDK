//
//  ApiService.swift
//  DynamicLinks
//

import Foundation

/// Base API response type (backend may return only `data` without `code`/`message`).
internal struct BaseApiResponse<T: Decodable>: Decodable {
    let code: Int?
    let message: String?
    let data: T?
}

/// Request payload for creating a deeplink.
internal struct DeeplinkCreateRequest: Encodable {
    let projectId: String
    let name: String
    let link: String
    // Android Parameters
    let apn: String?
    let afl: String?
    let amv: String?
    // iOS Parameters
    let ifl: String?
    let ipfl: String?
    let isi: String?
    let imv: String?
    let efr: Bool?
    // Other Platform
    let ofl: String?
    // Social Meta Tags
    let st: String?
    let sd: String?
    let si: String?
    // Analytics (UTM)
    let utm_source: String?
    let utm_medium: String?
    let utm_campaign: String?
    let utm_content: String?
    let utm_term: String?
    // iTunes Connect
    let at: String?
    let ct: String?
    let mt: String?
    let pt: String?
    // Path mode (GRIVN-2): "SHORT" | "UNGUESSABLE"; nil => backend default
    let pathMode: String?
}

/// Request payload for resolving a short link.
internal struct ExchangeShortLinkRequest: Encodable {
    let requestedLink: String
}

/// Request payload for retrieving a deferred deeplink.
/// The server combines these with the request IP to find a recent click.
internal struct DeferredDeeplinkRequest: Encodable {
    let user_agent: String
    let language: String?
}

/// Response payload for a deferred deeplink.
internal struct DeferredDeeplinkResponse: Decodable {
    let found: Bool
    let link_data: [String: AnyCodable]?
    // WF-2 #20: which matcher produced the result ("fingerprint" on iOS; Android
    // may also report "install_referrer"). Optional — older backends omit it.
    let match_tier: String?
}

/// Request payload for batching analytics events.
/// @unchecked Sendable: params contain only JSON-primitive values.
internal struct EventBatchRequest: Encodable, @unchecked Sendable {
    let projectId: String
    let deviceId: String
    let deviceType: String
    let osVersion: String
    let appVersion: String
    let sdkVersion: String
    let events: [EventItemRequest]

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case deviceId = "device_id"
        case deviceType = "device_type"
        case osVersion = "os_version"
        case appVersion = "app_version"
        case sdkVersion = "sdk_version"
        case events
    }
}

/// Single analytics event within a batch.
/// @unchecked Sendable: params contain only JSON-primitive values.
internal struct EventItemRequest: Encodable, @unchecked Sendable {
    let eventName: String
    let params: [String: Any]?
    let timestamp: TimeInterval?
    let deeplinkId: String
    let userId: String

    enum CodingKeys: String, CodingKey {
        case eventName = "event_name"
        case params
        case timestamp
        case deeplinkId = "deeplink_id"
        case userId = "user_id"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(eventName, forKey: .eventName)
        try container.encodeIfPresent(timestamp, forKey: .timestamp)
        try container.encode(deeplinkId, forKey: .deeplinkId)
        try container.encode(userId, forKey: .userId)
        if let params = params {
            try container.encode(params.mapValues { AnyCodable($0) }, forKey: .params)
        }
    }
}

/// Response payload for a batched event submission.
internal struct EventBatchResponse: Decodable {
    let accepted: Int
}

/// Helper wrapper used to decode arbitrary JSON values.
internal struct AnyCodable: Codable {
    let value: Any
    
    init(_ value: Any) {
        self.value = value
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        
        if container.decodeNil() {
            value = NSNull()
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unable to decode value")
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        
        switch value {
        case is NSNull:
            try container.encodeNil()
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: [], debugDescription: "Unable to encode value"))
        }
    }
}

/// API service used by the SDK.
/// Authentication is done via the `X-API-Key` header.
///
/// Nothing it sends or receives is written to disk: requests carry the API key,
/// and responses carry links and their destinations.
internal final class ApiService: Sendable {

    /// Every path that versions before 1.5.1 called (`confirm-install` until 1.3.1).
    private static let pathsCachedByOldVersions = [
        "/api/v1/deeplinks",
        "/api/v1/deeplinks/exchangeShortLink",
        "/api/v1/analytics/deferred",
        "/api/v1/analytics/confirm-install",
        "/api/v1/events",
    ]
    private static let oldResponsesRemovedKey = "grivn_old_cached_responses_removed"

    private let baseUrl: String
    private let secretKey: String
    internal let session: URLSession

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        return decoder
    }()

    /// - Parameter configuration: the session's base configuration; tests pass
    ///   one whose `protocolClasses` answer the requests. Not `.default`: it
    ///   writes requests and responses to the app's shared disk cache.
    init(
        baseUrl: String,
        secretKey: String,
        timeout: TimeInterval = 30,
        configuration: URLSessionConfiguration = .ephemeral
    ) {
        self.baseUrl = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl
        self.secretKey = secretKey

        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        self.session = URLSession(configuration: configuration)
    }

    /// Deletes what versions before 1.5.1 left in `caches`, the app's shared URL
    /// caches: requests and responses with links, destinations and the API key.
    /// The app's own entries stay. Call it at every launch; once a launch finds
    /// nothing left, later calls return at once.
    func removeResponsesCachedByOldVersions(from caches: [URLCache], defaults: UserDefaults) {
        if defaults.bool(forKey: Self.oldResponsesRemovedKey) { return }
        var foundAny = false
        for path in Self.pathsCachedByOldVersions {
            guard let url = URL(string: baseUrl + path) else { continue }
            // The cache finds an entry only by a request with the same method and no body.
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            for cache in caches where cache.cachedResponse(for: request) != nil {
                cache.removeCachedResponse(for: request)
                foundAny = true
            }
        }
        // Not done yet if anything was found: the system deletes from disk a little later,
        // so an app killed right after this still has the entries at the next launch.
        if !foundAny { defaults.set(true, forKey: Self.oldResponsesRemovedKey) }
    }
    
    /// Creates a short link from the given components.
    func shortenUrl(
        projectId: String,
        components: DynamicLinkComponents
    ) async throws -> DynamicLinkShortenResponse {
        let url = URL(string: "\(baseUrl)/api/v1/deeplinks")!
        
        let body = DeeplinkCreateRequest(
            projectId: projectId,
            name: components.link.absoluteString,
            link: components.link.absoluteString,
            // Android Parameters
            apn: components.androidParameters?.packageName,
            afl: components.androidParameters?.fallbackURL?.absoluteString,
            amv: components.androidParameters?.minimumVersion != nil ? String(components.androidParameters!.minimumVersion) : nil,
            // iOS Parameters
            ifl: components.iOSParameters.fallbackURL?.absoluteString,
            ipfl: components.iOSParameters.iPadFallbackURL?.absoluteString,
            isi: components.iOSParameters.appStoreID,
            imv: components.iOSParameters.minimumAppVersion,
            efr: nil,
            // Other Platform
            ofl: components.otherPlatformParameters?.fallbackURL?.absoluteString,
            // Social Meta Tags
            st: components.socialMetaTagParameters?.title,
            sd: components.socialMetaTagParameters?.descriptionText,
            si: components.socialMetaTagParameters?.imageURL?.absoluteString,
            // Analytics (UTM)
            utm_source: components.analyticsParameters?.source,
            utm_medium: components.analyticsParameters?.medium,
            utm_campaign: components.analyticsParameters?.campaign,
            utm_content: components.analyticsParameters?.content,
            utm_term: components.analyticsParameters?.term,
            // iTunes Connect
            at: components.iTunesConnectParameters?.affiliateToken,
            ct: components.iTunesConnectParameters?.campaignToken,
            mt: nil,
            pt: components.iTunesConnectParameters?.providerToken,
            // Path mode (GRIVN-2): nil => backend default (UNGUESSABLE)
            pathMode: components.options?.pathLength.pathMode
        )
        
        return try await post(url: url, body: body)
    }
    
    /// Resolves a short link back to its long-link representation.
    func exchangeShortLink(requestedLink: URL) async throws -> ExchangeLinkResponse {
        let url = URL(string: "\(baseUrl)/api/v1/deeplinks/exchangeShortLink")!
        
        let body = ExchangeShortLinkRequest(requestedLink: requestedLink.absoluteString)
        
        return try await post(url: url, body: body)
    }
    
    /// Retrieves a deferred deeplink.
    /// The server matches the request IP, device type, OS and language against
    /// recent clicks on the customer's links.
    func getDeferredDeeplink(
        userAgent: String,
        language: String?
    ) async throws -> DeferredDeeplinkResponse {
        let url = URL(string: "\(baseUrl)/api/v1/analytics/deferred")!
        
        let body = DeferredDeeplinkRequest(
            user_agent: userAgent,
            language: language
        )
        
        return try await post(url: url, body: body)
    }
    
    /// Sends a batch of SDK events.
    func trackEvents(request: EventBatchRequest) async throws -> EventBatchResponse {
        let url = URL(string: "\(baseUrl)/api/v1/events")!
        return try await post(url: url, body: request)
    }

    /// Issues a POST request and decodes the response.
    private func post<T: Encodable, R: Decodable>(url: URL, body: T) async throws -> R {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(secretKey, forHTTPHeaderField: "X-API-Key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try encoder.encode(body)

        SDKLogger.debug("→ POST \(url) [key=\(SDKLogger.maskApiKey(secretKey))]")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            SDKLogger.error("Network I/O error: \(error.localizedDescription)", error)
            throw DynamicLinksSDKError.networkError(message: "Network error: \(error.localizedDescription)", cause: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            SDKLogger.error("Invalid response (not HTTP)")
            throw DynamicLinksSDKError.networkError(message: "Invalid response", cause: nil)
        }

        SDKLogger.debug("← \(httpResponse.statusCode) (\(data.count) bytes)")

        guard httpResponse.statusCode >= 200 && httpResponse.statusCode < 300 else {
            // Preserve the HTTP status so callers can distinguish auth (401/403)
            // and validation (4xx) from a transport blip (WF-2 #8). networkError
            // is reserved for actual I/O failures (caught elsewhere).
            SDKLogger.error("HTTP error \(httpResponse.statusCode)")
            throw DynamicLinksSDKError.serverError(message: "HTTP \(httpResponse.statusCode)", code: httpResponse.statusCode)
        }

        guard !data.isEmpty else {
            SDKLogger.error("Empty response body")
            throw DynamicLinksSDKError.networkError(message: "Empty response", cause: nil)
        }

        // Prefer decoding the wrapped `code`/`data` format first.
        if let wrapped = try? decoder.decode(BaseApiResponse<R>.self, from: data) {
            let status = wrapped.code ?? 0
            if status != 0 {
                SDKLogger.error("Server error code=\(status): \(wrapped.message ?? "")")
                throw DynamicLinksSDKError.serverError(message: wrapped.message ?? "Server error", code: status)
            }
            if let payload = wrapped.data {
                return payload
            }
        }

        // Fallback: support backend responses that return the bare `data` object without wrapping.
        if let direct = try? decoder.decode(R.self, from: data) {
            return direct
        }

        SDKLogger.error("Response parse error — failed to decode response body")
        throw DynamicLinksSDKError.parseError(message: "Missing data in response", cause: nil)
    }
}
