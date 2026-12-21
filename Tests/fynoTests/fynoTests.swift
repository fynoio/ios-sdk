import XCTest
@testable import fyno

final class fynoTests: XCTestCase {

    private let defaults = UserDefaults.standard
    private let keys = ["distinctID", "userName", "fynoInitialized", "apnsToken", "fcmToken", "WSID", "version", FynoConfig.baseURLKey, FynoConfig.callbackBaseURLKey]

    override func setUp() {
        super.setUp()
        keys.forEach { defaults.removeObject(forKey: $0) }
    }

    override func tearDown() {
        keys.forEach { defaults.removeObject(forKey: $0) }
        super.tearDown()
    }

    // MARK: - Push token

    func testStripTokenPrefix() {
        XCTAssertEqual(Utilities.stripTokenPrefix("apns_token:abc123"), "abc123")
        XCTAssertEqual(Utilities.stripTokenPrefix("fcm_token:a:b:c"), "a:b:c", "FCM tokens contain colons; only the prefix is removed")
        // Previously crashed (index out of range) when a token was registered before APNs returned one.
        XCTAssertEqual(Utilities.stripTokenPrefix("apns_token:"), "")
        XCTAssertEqual(Utilities.stripTokenPrefix(""), "")
    }

    // MARK: - Readiness

    func testNotReadyBeforeInitialize() {
        XCTAssertEqual(Utilities.notReadyError()?.localizedDescription, "fyno instance not initialized")
    }

    func testNotReadyWhenInitializeFailedToCreateProfile() {
        Utilities.setFynoInitialized()
        XCTAssertNotNil(Utilities.notReadyError(), "calls must not run with an empty distinct ID (URLs like /profile//channel)")
        Utilities.setDistinctID(distinctID: "user-1")
        XCTAssertNil(Utilities.notReadyError())
    }

    func testChangingProfileClearsCachedName() {
        Utilities.setDistinctID(distinctID: "user-1")
        Utilities.setUserName(userName: "Alex")
        Utilities.setDistinctID(distinctID: "user-1")
        XCTAssertEqual(Utilities.getUserName(), "Alex", "same profile keeps its name")
        Utilities.setDistinctID(distinctID: "user-2")
        XCTAssertEqual(Utilities.getUserName(), "", "a new profile must get its name sent again")
    }

    // MARK: - Notification payloads

    func testCallbackURLFromAPNsPayload() {
        let userInfo: [AnyHashable: Any] = ["provider": "apns", "extraData": ["callback": "https://callback.fyno.io/x"]]
        XCTAssertEqual(fyno.callbackURL(from: userInfo), "https://callback.fyno.io/x")
    }

    func testCallbackURLFromFCMPayload() {
        let userInfo: [AnyHashable: Any] = ["provider": "fcm", "extraData": #"{"callback":"https://callback.fyno.io/y"}"#]
        XCTAssertEqual(fyno.callbackURL(from: userInfo), "https://callback.fyno.io/y")
    }

    func testCallbackURLDoesNotCrashOnMalformedPayloads() {
        // Previously force-unwrapped and crashed for FCM pushes without a string extraData.
        XCTAssertEqual(fyno.callbackURL(from: ["provider": "fcm"]), "")
        XCTAssertEqual(fyno.callbackURL(from: ["provider": "fcm", "extraData": ["callback": "x"]]), "")
        XCTAssertEqual(fyno.callbackURL(from: [:]), "")
    }

    func testImageFileExtension() {
        let url = URL(string: "https://cdn.example.com/banner")!
        XCTAssertEqual(Utilities.imageFileExtension(mimeType: "image/png", url: url), "png")
        XCTAssertEqual(Utilities.imageFileExtension(mimeType: "image/jpeg", url: url), "jpg")
        XCTAssertEqual(Utilities.imageFileExtension(mimeType: "image/gif", url: url), "gif")
        XCTAssertEqual(Utilities.imageFileExtension(mimeType: "application/octet-stream", url: URL(string: "https://x/a.PNG")!), "png")
        XCTAssertNil(Utilities.imageFileExtension(mimeType: "text/html", url: url))
    }

    func testCallbackTimestampIgnoresDeviceCalendar() {
        let date = Date(timeIntervalSince1970: 0)
        let timestamp = Utilities.callbackTimestamp(date)
        XCTAssertTrue(timestamp.hasPrefix("1970-01-01") || timestamp.hasPrefix("1969-12-31"), timestamp)
    }

    // MARK: - Networking helpers

    func testServerMessage() {
        XCTAssertEqual(RequestHandler.serverMessage(from: Data(#"{"status":"error","_message":"incoming host is not whitelisted"}"#.utf8)), "incoming host is not whitelisted")
        XCTAssertEqual(RequestHandler.serverMessage(from: Data(#"{"_message":{"code":"x"}}"#.utf8)), #"{"code":"x"}"#)
        XCTAssertNil(RequestHandler.serverMessage(from: Data("<html>Cannot PATCH</html>".utf8)))
        XCTAssertNil(RequestHandler.serverMessage(from: nil))
    }

    func testEndpoints() {
        Utilities.setWSID(WSID: "WS1")
        Utilities.setVersion(Version: "test")
        let utils = FynoUtils()
        XCTAssertEqual(utils.getEndpoint(event: "create_profile"), "https://api.fyno.io/v2/WS1/track/test/profile")
        XCTAssertEqual(utils.getEndpoint(event: "update_channel", profile: "u1"), "https://api.fyno.io/v2/WS1/track/test/profile/u1/channel")
        XCTAssertEqual(utils.getEndpoint(event: "merge_profile", profile: "a", newId: "b"), "https://api.fyno.io/v2/WS1/track/test/profile/a/merge/b")
    }

    // MARK: - Request queue

    /// Concurrent calls must each get exactly one completion. Before the queue rewrite, overlapping
    /// calls could leave a completion uncalled or deliver another request's result.
    func testConcurrentRequestsEachCompleteExactlyOnce() {
        let count = 5
        let calls = Box([Int](repeating: 0, count: count))
        let lock = NSLock()
        let expectations = (0..<count).map { expectation(description: "request \($0)") }

        for index in 0..<count {
            // An unparsable URL fails immediately without touching the network.
            RequestHandler.shared.PerformRequest(url: "http://[invalid-\(index)", method: "POST") { result in
                lock.lock(); calls.value[index] += 1; lock.unlock()
                if case .success = result { XCTFail("request \(index) should fail") }
                expectations[index].fulfill()
            }
        }

        wait(for: expectations, timeout: 10)
        // Allow any stray duplicate callbacks to arrive before checking.
        let settle = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settle.fulfill() }
        wait(for: [settle], timeout: 2)
        XCTAssertEqual(calls.value, [Int](repeating: 1, count: count))
    }

    // MARK: - Custom base URLs

    func testBaseURLDefaults() {
        XCTAssertEqual(FynoConfig.baseURL, FynoConstants.PROD_ENDPOINT)
        XCTAssertNil(FynoConfig.callbackBaseURL)
        let cb = "https://callback.fyno.io/path?a=1"
        XCTAssertEqual(FynoConfig.rewriteCallbackURL(cb), cb)
    }

    func testCustomBaseURLIsUsedForProfileCalls() {
        FynoConfig.configure(baseURL: " https://proxy.example.com/fyno/v2/ ", callbackBaseURL: nil)
        XCTAssertEqual(FynoConfig.baseURL, "https://proxy.example.com/fyno/v2")
        XCTAssertTrue(FynoUtils().getEndpoint(event: "create_profile").hasPrefix("https://proxy.example.com/fyno/v2/"))
    }

    func testInvalidBaseURLFallsBackToDefault() {
        FynoConfig.configure(baseURL: "ftp://x.com", callbackBaseURL: "not a url")
        XCTAssertEqual(FynoConfig.baseURL, FynoConstants.PROD_ENDPOINT)
        XCTAssertNil(FynoConfig.callbackBaseURL)
    }

    func testCallbackRewriteKeepsPathAndQuery() {
        FynoConfig.configure(baseURL: nil, callbackBaseURL: "https://cb.example.com:8443/prefix")
        XCTAssertEqual(
            FynoConfig.rewriteCallbackURL("https://callback.fyno.io/abc/def?x=1"),
            "https://cb.example.com:8443/prefix/abc/def?x=1")
    }

    func testCallbackClassification() {
        XCTAssertTrue(FynoConfig.isCallbackURL("https://callback.fyno.io/a"))
        XCTAssertFalse(FynoConfig.isCallbackURL("https://cb.example.com/a"))
        FynoConfig.configure(baseURL: "https://proxy.example.com/api", callbackBaseURL: "https://proxy.example.com/cb")
        XCTAssertTrue(FynoConfig.isCallbackURL("https://proxy.example.com/cb/a"))
        XCTAssertFalse(FynoConfig.isCallbackURL("https://proxy.example.com/api/a"))
    }
}
