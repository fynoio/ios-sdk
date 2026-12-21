import Foundation

class FynoUtils {
    func getEndpoint(event: String, profile: String? = nil, newId: String? = nil) -> String {
        let baseEndpoint = FynoConfig.baseURL
        let version = Utilities.getVersion() ?? "live"
        let commonPath = "\(Utilities.getWSID())/track/\(version)/\(FynoConstants.PROFILE)"
        
        switch event {
        case "create_profile":
            return "\(baseEndpoint)/\(commonPath)"
        case "get_profile":
            return "\(baseEndpoint)/\(commonPath)/\(profile ?? "")"
        case "merge_profile":
            return "\(baseEndpoint)/\(commonPath)/\(profile ?? "")/merge/\(newId ?? "")"
        case "upsert_profile":
            return "\(baseEndpoint)/\(commonPath)/\(profile ?? "")"
        case "update_channel":
            return "\(baseEndpoint)/\(commonPath)/\(profile ?? "")/channel"
        case "delete_channel":
            return "\(baseEndpoint)/\(commonPath)/\(profile ?? "")/channel/delete"
        case "event_trigger":
            return "\(baseEndpoint)/\(Utilities.getWSID())/\(version)/\(FynoConstants.EVENT_PATH)"
        default:
            return ""
        }
    }
}

struct FynoConstants {
    static let PROD_ENDPOINT = "https://api.fyno.io/v2"
    static let PROFILE = "profile"
    static let EVENT_PATH = "event"
    static let CALLBACK_URLS = [
        "callback.dev.fyno.io",
        "callback.fyno.io",
        "callback.dev.eu.fyno.io",
        "callback.eu.fyno.io"
    ]
}


/// Resolves the API and callback base URLs.
///
/// Precedence: value passed to `initializeApp` (persisted) > Info.plist > Fyno default.
/// The Info.plist keys are `FynoBaseURL` and `FynoCallbackBaseURL`. They are the only way to
/// configure the Notification Service Extension, which runs in its own process and does not
/// call `initializeApp`.
enum FynoConfig {
    static let baseURLKey = "FynoBaseURL"
    static let callbackBaseURLKey = "FynoCallbackBaseURL"

    /// Base URL for all profile, event and token calls (includes the version path, e.g. `https://api.fyno.io/v2`).
    static var baseURL: String {
        return resolve(key: baseURLKey) ?? FynoConstants.PROD_ENDPOINT
    }

    /// Custom callback base URL, or nil when Fyno's callback URLs should be used as received.
    static var callbackBaseURL: String? {
        return resolve(key: callbackBaseURLKey)
    }

    /// Persists (or clears, when nil/empty) the values passed to `initializeApp`.
    static func configure(baseURL: String?, callbackBaseURL: String?) {
        store(baseURL, key: baseURLKey)
        store(callbackBaseURL, key: callbackBaseURLKey)
    }

    /// Rewrites scheme, host and port of `url` to those of the custom callback base URL and
    /// prepends the base URL's path prefix. Returns `url` unchanged when no custom base is set.
    static func rewriteCallbackURL(_ url: String) -> String {
        guard let base = callbackBaseURL,
              let baseComponents = URLComponents(string: base),
              var components = URLComponents(string: url) else {
            return url
        }
        components.scheme = baseComponents.scheme
        components.host = baseComponents.host
        components.port = baseComponents.port
        components.path = baseComponents.path + components.path
        return components.string ?? url
    }

    /// True when `url` targets a callback endpoint (default Fyno hosts or the custom callback base).
    static func isCallbackURL(_ url: String) -> Bool {
        if FynoConstants.CALLBACK_URLS.contains(where: { url.contains($0) }) { return true }
        guard let callbackBase = callbackBaseURL, url.hasPrefix(callbackBase) else { return false }
        // The callback base may share a host with the API base; the more specific prefix wins.
        let apiBase = baseURL
        return !url.hasPrefix(apiBase) || callbackBase.count > apiBase.count
    }

    private static func store(_ value: String?, key: String) {
        if let value = value, let normalized = normalize(value, key: key) {
            Utilities.preferences.set(normalized, forKey: key)
        } else {
            Utilities.preferences.removeObject(forKey: key)
        }
    }

    private static func resolve(key: String) -> String? {
        if let stored = Utilities.preferences.string(forKey: key), let value = normalize(stored, key: key) {
            return value
        }
        if let plist = Bundle.main.object(forInfoDictionaryKey: key) as? String {
            return normalize(plist, key: key)
        }
        return nil
    }

    /// Trims whitespace and trailing slashes. Returns nil for empty or non-http(s) values.
    private static func normalize(_ raw: String, key: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        if value.isEmpty { return nil }
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            FynoLog.error("Ignoring invalid \(key) '\(raw)'. Expected an http(s) URL.", .general)
            return nil
        }
        return value
    }
}
