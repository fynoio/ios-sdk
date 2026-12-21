import Foundation

/// Intercepts every request made through a session configured with it (and URLSession.shared once
/// registered), records it, and answers with a stubbed response. No real network traffic.
final class MockURLProtocol: URLProtocol {

    enum Response {
        case http(Int, String, mimeType: String = "application/json")
        case data(Int, Data, mimeType: String)
        case failure(URLError.Code)
    }

    struct Recorded {
        let request: URLRequest
        let body: Data?
        var url: String { request.url?.absoluteString ?? "" }
        var json: [String: Any]? {
            body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: ((Recorded) -> Response)?
    nonisolated(unsafe) private static var _recorded: [Recorded] = []

    static func reset(handler: @escaping (Recorded) -> Response) {
        lock.lock(); defer { lock.unlock() }
        _handler = handler
        _recorded = []
    }

    static var recorded: [Recorded] {
        lock.lock(); defer { lock.unlock() }
        return _recorded
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let entry = Recorded(request: request, body: Self.readBody(request))
        Self.lock.lock()
        Self._recorded.append(entry)
        let handler = Self._handler
        Self.lock.unlock()

        let response = handler?(entry) ?? .http(200, #"{"status":"ok"}"#)
        switch response {
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .http(let status, let body, let mimeType):
            respond(status: status, data: Data(body.utf8), mimeType: mimeType)
        case .data(let status, let data, let mimeType):
            respond(status: status, data: data, mimeType: mimeType)
        }
    }

    override func stopLoading() {}

    private func respond(status: Int, data: Data, mimeType: String) {
        let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": mimeType])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLProtocol receives the body as a stream, not `httpBody`.
    private static func readBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
