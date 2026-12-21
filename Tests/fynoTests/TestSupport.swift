import XCTest
@testable import fyno

/// Shared by the package tests and the app-hosted tests in Example/FynoSample.
extension XCTestCase {

    static let sdkDefaultsKeys = ["distinctID", "userName", "fynoInitialized", "apnsToken", "fcmToken", "deviceToken",
                                  "deviceTokenData", "WSID", "version", "integrationID", "jwtToken", "integrationIdForInApp",
                                  "isNotificationPermissionEnabled", "fyno_push_distinct_id", "pushPermissionFirstTime",
                                  "fyno_registered_push_token", "FynoBaseURL", "FynoCallbackBaseURL"]

    /// Fresh SDK state with a stubbed network: workspace WS1, integration INT1, JWT "old-token", empty queues.
    func resetSDKState() {
        Self.sdkDefaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        Utilities.setWSID(WSID: "WS1")
        Utilities.setVersion(Version: "live")
        Utilities.setintegrationID(integrationID: "INT1")
        Utilities.setJWTToken(jwtToken: "old-token")

        RequestHandler.shared.session = MockURLProtocol.makeSession()
        RequestHandler.shared.backoffBaseMillis = 1
        URLProtocol.registerClass(MockURLProtocol.self) // for URLSession.shared (image downloads)
        MockURLProtocol.reset { _ in .http(200, #"{"status":"ok"}"#) }
        clearQueues()
    }

    func tearDownSDKState() {
        URLProtocol.unregisterClass(MockURLProtocol.self)
        clearQueues()
        Self.sdkDefaultsKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }


    func clearQueues() {
        for table in [SQLHelper.DatabaseConstants.reqTableName, SQLHelper.DatabaseConstants.cbTableName] {
            while let row = SQLHelper.shared.getNextRequest(tableName: table),
                  let id = (row["id"] as? NSNumber)?.intValue {
                SQLHelper.shared.deleteRequestByID(id: id, tableName: table)
            }
        }
    }

    func queuedCount(_ table: String = SQLHelper.DatabaseConstants.reqTableName) -> Int {
        SQLHelper.shared.getNextRequest(tableName: table) == nil ? 0 : 1
    }

    /// Runs an async SDK call and returns its result, failing if the completion is not called exactly once.
    func run(
        timeout: TimeInterval = 10,
        _ call: (@escaping @Sendable (Result<Bool, Error>) -> Void) -> Void,
        file: StaticString = #filePath, line: UInt = #line
    ) -> Result<Bool, Error>? {
        let done = expectation(description: "completion")
        let box = Box<[Result<Bool, Error>]>([])
        let lock = NSLock()
        call { result in
            lock.lock(); box.value.append(result); lock.unlock()
            done.fulfill()
        }
        wait(for: [done], timeout: timeout)
        settle()
        XCTAssertEqual(box.value.count, 1, "completion must be called exactly once", file: file, line: line)
        return box.value.first
    }

    func settle(_ seconds: TimeInterval = 0.2) {
        let pause = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { pause.fulfill() }
        wait(for: [pause], timeout: seconds + 2)
    }

    func message(_ result: Result<Bool, Error>?) -> String? {
        if case .failure(let error) = result { return error.localizedDescription }
        return nil
    }

    func apiRequests() -> [MockURLProtocol.Recorded] {
        MockURLProtocol.recorded.filter { !$0.url.hasSuffix("/token") }
    }

    func tokenRequests() -> [MockURLProtocol.Recorded] {
        MockURLProtocol.recorded.filter { $0.url.hasSuffix("/token") }
    }

}
