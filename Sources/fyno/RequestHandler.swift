import Foundation
import UIKit
@preconcurrency import SwiftyJSON
import FMDB

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - RequestHandler

/// Persists API calls in SQLite and sends them one at a time, in order, with retry and exponential backoff.
///
/// Requests to the Fyno API and delivery callbacks use separate lanes, so a slow callback never
/// blocks profile calls and vice versa. Each lane is a serial queue; every request's completion
/// handler is tied to its own database row and is called exactly once, on the main thread.
final class RequestHandler: @unchecked Sendable {

    static let shared = RequestHandler()

    // Config
    static let TIMEOUT: Int = 6000 // ms
    static let MAX_BACKOFF_DELAY: Int64 = 60_000 // ms
    static let MAX_RETRIES: Int = 3

    typealias Completion = @Sendable (Result<Bool, Error>) -> Void

    // MARK: - Types

    struct Request: @unchecked Sendable {
        let url: String
        let payload: JSON?
        let method: String

        init(url: String, payload: JSON?, method: String = "POST") {
            self.url = url
            self.payload = payload
            self.method = method
        }
    }

    enum RequestError: LocalizedError {
        case failedWithResponseCode(Int)
        case invalidURL
        case jsonDeserialization
        case notQueued

        var errorDescription: String? {
            switch self {
            case .failedWithResponseCode(let code): return "Request failed with HTTP status \(code)"
            case .invalidURL: return "Invalid request URL"
            case .jsonDeserialization: return "Stored request payload could not be read"
            case .notQueued: return "Request could not be saved to the local queue"
            }
        }
    }

    /// Final result of sending one request.
    private enum Outcome {
        /// The server answered; the row is removed. The result is reported to the caller as-is.
        case delivered(Result<Bool, Error>)
        /// Network / 5xx failure after all retries; the row is kept and retried on the next flush.
        case retryLater(Error)
    }

    /// One serial processing lane backed by one SQLite table.
    private final class Lane: @unchecked Sendable {
        let tableName: String
        let queue: DispatchQueue
        /// Completion handlers by row id. Only accessed on `queue`.
        var pending: [Int: Completion] = [:]

        init(tableName: String, label: String) {
            self.tableName = tableName
            self.queue = DispatchQueue(label: label, qos: .utility)
        }
    }

    private let apiLane = Lane(tableName: SQLHelper.DatabaseConstants.reqTableName, label: "io.fyno.sdk.requests")
    private let callbackLane = Lane(tableName: SQLHelper.DatabaseConstants.cbTableName, label: "io.fyno.sdk.callbacks")

    /// One shared session (a session per request is never released by URLSession).
    /// `var` so tests can substitute a session backed by a stub URLProtocol.
    var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = TimeInterval(RequestHandler.TIMEOUT) / 1000.0
        config.timeoutIntervalForResource = TimeInterval(RequestHandler.TIMEOUT) / 1000.0
        return URLSession(configuration: config)
    }()

    // MARK: - Public API

    func PerformRequest(
        url: String,
        method: String,
        payload: JSON? = nil,
        completionHandler: @escaping Completion
    ) {
        let request = Request(url: url, payload: payload, method: method)
        let lane = isCallBackRequest(url: url) ? callbackLane : apiLane

        lane.queue.async {
            guard let id = SQLHelper.shared.insertRequest(request: request, tableName: lane.tableName) else {
                DispatchQueue.main.async { completionHandler(.failure(RequestError.notQueued)) }
                return
            }
            lane.pending[id] = completionHandler
            self.drain(lane)
        }
    }

    /// Sends any requests left in the queue (e.g. after the network comes back).
    func flushQueuedRequests() {
        for lane in [apiLane, callbackLane] {
            lane.queue.async { self.drain(lane) }
        }
    }

    // MARK: - Queue processing (runs on the lane's serial queue)

    private func drain(_ lane: Lane) {
        var seen = Set<Int>()

        while let row = SQLHelper.shared.getNextRequest(tableName: lane.tableName) {
            guard let id = Self.rowID(row) else {
                FynoLog.error("Queued request without id, stopping", .database)
                return
            }
            // Safety net: if a row could not be deleted we would otherwise loop on it forever.
            guard seen.insert(id).inserted else { return }

            guard
                let url = row[SQLHelper.DatabaseConstants.columnUrl] as? String,
                let method = row[SQLHelper.DatabaseConstants.columnMethod] as? String
            else {
                SQLHelper.shared.deleteRequestByID(id: id, tableName: lane.tableName)
                finish(lane, id: id, with: .failure(RequestError.jsonDeserialization))
                continue
            }

            var payload: JSON?
            let payloadString = row[SQLHelper.DatabaseConstants.columnPostData] as? String ?? ""
            if !payloadString.isEmpty {
                guard let data = payloadString.data(using: .utf8), let json = try? JSON(data: data) else {
                    // A corrupt row must not block every later request.
                    FynoLog.sensitive("Dropping queued request with unreadable payload:", url, .database, error: true)
                    SQLHelper.shared.deleteRequestByID(id: id, tableName: lane.tableName)
                    finish(lane, id: id, with: .failure(RequestError.jsonDeserialization))
                    continue
                }
                payload = json
            }

            SQLHelper.shared.updateStatusAndLastProcessedTime(id: id, tableName: lane.tableName, status: "processing")

            switch send(Request(url: url, payload: payload, method: method)) {
            case .delivered(let result):
                SQLHelper.shared.deleteRequestByID(id: id, tableName: lane.tableName)
                finish(lane, id: id, with: result)

            case .retryLater(let error):
                FynoLog.sensitive("Max retries reached for request:", url, .network, error: true)
                SQLHelper.shared.updateStatusAndLastProcessedTime(id: id, tableName: lane.tableName, status: "not_processed")
                // Order matters (later calls depend on earlier ones), so stop here. Everything still
                // queued stays saved and is retried on the next flush; report the failure now so no
                // caller waits forever.
                for pendingID in Array(lane.pending.keys) {
                    finish(lane, id: pendingID, with: .failure(error))
                }
                return
            }
        }
    }

    private func finish(_ lane: Lane, id: Int, with result: Result<Bool, Error>) {
        guard let completion = lane.pending.removeValue(forKey: id) else { return }
        DispatchQueue.main.async { completion(result) }
    }

    private static func rowID(_ row: [String: Any]) -> Int? {
        let value = row[SQLHelper.DatabaseConstants.columnId]
        return (value as? Int) ?? (value as? NSNumber)?.intValue ?? Int(value as? String ?? "")
    }

    /// Sends one request with retries, blocking the calling lane until it is done.
    private func send(_ request: Request) -> Outcome {
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = Box<Outcome>(.retryLater(RequestError.failedWithResponseCode(-1)))
        handleRetries(for: request) { result in
            outcome.value = result
            semaphore.signal()
        }
        semaphore.wait()
        return outcome.value
    }

    // MARK: - Retry Logic

    /// Base unit of the retry backoff, in milliseconds (tests shorten it).
    var backoffBaseMillis: Double = 1000

    func calculateDelay(retryCount: Int) -> Int64 {
        // Exponential backoff: 4s, 16s ... capped
        return min(Int64(pow(4.0, Double(retryCount)) * backoffBaseMillis), RequestHandler.MAX_BACKOFF_DELAY)
    }

    private func handleRetries(for request: Request, completion: @escaping @Sendable (Outcome) -> Void) {
        @Sendable
        func attempt(retries: Int) {
            self.doRequest(request: request) { delivered, error in
                if delivered {
                    completion(.delivered(error.map { .failure($0) } ?? .success(true)))
                    return
                }

                if retries >= RequestHandler.MAX_RETRIES - 1 {
                    completion(.retryLater(error ?? RequestError.failedWithResponseCode(-1)))
                    return
                }

                // Must not run on the lane queue: it is blocked waiting for this request.
                let delayMillis = self.calculateDelay(retryCount: retries + 1)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(Int(delayMillis))) {
                    attempt(retries: retries + 1)
                }
            }
        }

        attempt(retries: 0)
    }

    // MARK: - Networking

    /// `delivered == true` means the server gave a final answer (2xx or 4xx) and the request must not be retried;
    /// `error` then carries a 4xx message to report. `delivered == false` means retry.
    private func doRequest(
        request: Request,
        canRefreshToken: Bool = true,
        completionHandler: @escaping @Sendable (_ delivered: Bool, _ error: Error?) -> Void
    ) {
        guard let url = URL(string: request.url) else {
            // Retrying cannot fix a malformed URL.
            completionHandler(true, RequestError.invalidURL)
            return
        }

        // fetch JWT token if it is a create profile call
        if request.method == "POST" && request.url.hasSuffix("/profile") {
            let distinctID = extractDistinctID(from: request.payload)
            JWTRequestHandler().getAndSetJWTToken(distinctID: distinctID) { result in
                switch result {
                case .failure(let error):
                    completionHandler(false, error)
                case .success:
                    self.apiCall(url: url, request: request, canRefreshToken: canRefreshToken, completionHandler: completionHandler)
                }
            }
        } else {
            apiCall(url: url, request: request, canRefreshToken: canRefreshToken, completionHandler: completionHandler)
        }
    }

    private func apiCall(
        url: URL,
        request: Request,
        canRefreshToken: Bool,
        completionHandler: @escaping @Sendable (_ delivered: Bool, _ error: Error?) -> Void
    ) {
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.addValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.addValue(Bundle.main.bundleIdentifier ?? "unknown", forHTTPHeaderField: "x-fn-app-id")
        urlRequest.addValue(Utilities.getintegrationID(), forHTTPHeaderField: "integration")
        urlRequest.addValue(Utilities.getJWTToken(), forHTTPHeaderField: "verify_token")

        if let payload = request.payload {
            do {
                urlRequest.httpBody = try payload.rawData()
            } catch {
                completionHandler(true, error)
                return
            }
        }

        let backgroundTaskID = BackgroundTask.begin()

        let task = session.dataTask(with: urlRequest) { data, response, error in
            defer { BackgroundTask.end(backgroundTaskID) }

            if let error = error {
                completionHandler(false, error)
                return
            }

            if let responseData = data, let responseBody = String(data: responseData, encoding: .utf8) {
                FynoLog.sensitive("Response body:", responseBody, .network)
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                completionHandler(false, RequestError.failedWithResponseCode(-1))
                return
            }

            let statusCode = httpResponse.statusCode
            switch statusCode {
            case 200..<300:
                if request.url.contains("/merge/") {
                    // Refresh token for the merged profile
                    let distinct = request.url.components(separatedBy: "/merge/").last ?? Utilities.getDistinctID()
                    JWTRequestHandler().getAndSetJWTToken(distinctID: distinct) { result in
                        switch result {
                        case .failure(let error):
                            completionHandler(false, error)
                        case .success:
                            completionHandler(true, nil)
                        }
                    }
                } else {
                    completionHandler(true, nil)
                }

            case 400..<500:
                let message = Self.serverMessage(from: data)

                if statusCode == 401 && message == "jwt_expired" && canRefreshToken {
                    JWTRequestHandler().getAndSetJWTToken(distinctID: Utilities.getDistinctID()) { result in
                        switch result {
                        case .failure(let error):
                            completionHandler(false, error)
                        case .success:
                            // Retry once with the fresh token; never loop on repeated expiry.
                            self.doRequest(request: request, canRefreshToken: false, completionHandler: completionHandler)
                        }
                    }
                    return
                }

                completionHandler(true, NSError(
                    domain: "FynoSDK",
                    code: statusCode,
                    userInfo: [NSLocalizedDescriptionKey: message ?? "Request failed with HTTP status \(statusCode)"]
                ))

            default:
                completionHandler(false, RequestError.failedWithResponseCode(statusCode))
            }
        }

        task.resume()
    }

    // MARK: - Helpers

    /// Reads `_message` from a Fyno error body, whether it is a string or an object.
    static func serverMessage(from data: Data?) -> String? {
        guard let data = data, !data.isEmpty, let json = try? JSON(data: data) else { return nil }
        let message = json["_message"]
        if let string = message.string, !string.isEmpty { return string }
        if message.exists(), message.type != .null { return message.rawString(options: []) }
        return nil
    }

    private func isCallBackRequest(url: String?) -> Bool {
        guard let url = url, !url.isEmpty else { return false }
        return FynoConfig.isCallbackURL(url)
    }

    /// Extracts "distinct_id" from a JSON-encoded payload Data (if present).
    private func extractDistinctID(from payload: JSON?) -> String {
        if let id = payload?["distinct_id"].string, !id.isEmpty {
            return id
        }
        return Utilities.getDistinctID()
    }
}

// MARK: - Background task

/// Keeps a request alive briefly if the app is backgrounded. App extensions (e.g. the Notification
/// Service Extension) have no UIApplication, so this is a no-op there.
enum BackgroundTask {
    static let isAppExtension = Bundle.main.bundlePath.hasSuffix(".appex")

    static func begin() -> UIBackgroundTaskIdentifier {
        guard !isAppExtension else { return .invalid }
        if Thread.isMainThread {
            return MainActor.assumeIsolated { UIApplication.shared.beginBackgroundTask(expirationHandler: nil) }
        }
        return DispatchQueue.main.sync {
            UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
        }
    }

    static func end(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        DispatchQueue.main.async {
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}
