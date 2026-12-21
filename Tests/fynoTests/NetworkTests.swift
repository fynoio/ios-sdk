import XCTest
import UserNotifications
@preconcurrency import SwiftyJSON
@testable import fyno
import FMDB

private let api = "https://api.fyno.io/v2/WS1/track/live/profile"

/// Request pipeline, token handling and profile flows, against a stubbed network.
final class NetworkTests: XCTestCase {

    override func setUp() {
        super.setUp()
        resetSDKState()
    }

    override func tearDown() {
        tearDownSDKState()
        super.tearDown()
    }

    // MARK: - Request queue

    func testSuccessfulRequestIsSentWithHeadersAndRemovedFromQueue() throws {
        let result = run { done in
            RequestHandler.shared.PerformRequest(url: "\(api)/u1/channel", method: "PATCH",
                                                 payload: JSON(["channel": ["push": []]]), completionHandler: done)
        }
        guard case .success(true) = result else { return XCTFail("expected success, got \(String(describing: result))") }

        let sent = try XCTUnwrap(MockURLProtocol.recorded.first)
        XCTAssertEqual(MockURLProtocol.recorded.count, 1)
        XCTAssertEqual(sent.request.httpMethod, "PATCH")
        XCTAssertEqual(sent.header("verify_token"), "old-token")
        XCTAssertEqual(sent.header("integration"), "INT1")
        XCTAssertEqual(sent.header("Content-Type"), "application/json")
        XCTAssertNotNil(sent.header("x-fn-app-id"))
        XCTAssertNotNil(sent.json?["channel"])
        XCTAssertEqual(queuedCount(), 0)
    }

    func testClientErrorReportsServerMessageAndIsNotRetried() {
        MockURLProtocol.reset { _ in .http(403, #"{"status":"error","_message":"incoming host is not whitelisted"}"#) }
        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/u1", method: "PUT", completionHandler: $0) }
        XCTAssertEqual(message(result), "incoming host is not whitelisted")
        XCTAssertEqual(MockURLProtocol.recorded.count, 1)
        XCTAssertEqual(queuedCount(), 0, "4xx is final; the request must not stay queued")
    }

    func testClientErrorWithoutJSONBodyReportsStatus() {
        MockURLProtocol.reset { _ in .http(404, "<html>Cannot PATCH</html>", mimeType: "text/html") }
        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/u1", method: "PATCH", completionHandler: $0) }
        XCTAssertEqual(message(result), "Request failed with HTTP status 404")
    }

    func testUnauthorizedOtherThanExpiryIsNotRetried() {
        MockURLProtocol.reset { _ in .http(401, #"{"_message":"invalid signature"}"#) }
        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/u1", method: "PUT", completionHandler: $0) }
        XCTAssertEqual(message(result), "invalid signature")
        XCTAssertEqual(tokenRequests().count, 0)
        XCTAssertEqual(apiRequests().count, 1)
    }

    func testExpiredTokenIsRefreshedAndRequestRetriedWithNewToken() {
        MockURLProtocol.reset { request in
            if request.url.hasSuffix("/token") { return .http(200, #"{"token":"new-token"}"#) }
            return request.header("verify_token") == "old-token"
                ? .http(401, #"{"_message":"jwt_expired"}"#)
                : .http(200, #"{"status":"ok"}"#)
        }
        Utilities.setDistinctID(distinctID: "u1")
        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/u1", method: "PUT", completionHandler: $0) }

        guard case .success = result else { return XCTFail("expected success, got \(String(describing: result))") }
        XCTAssertEqual(Utilities.getJWTToken(), "new-token")
        XCTAssertEqual(tokenRequests().count, 1)
        XCTAssertTrue(tokenRequests()[0].url.hasSuffix("/WS1/u1/token"))
        XCTAssertEqual(apiRequests().map { $0.header("verify_token") }, ["old-token", "new-token"])
    }

    func testRepeatedTokenExpiryRefreshesOnlyOnce() {
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(200, #"{"token":"new-token"}"#) : .http(401, #"{"_message":"jwt_expired"}"#)
        }
        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/u1", method: "PUT", completionHandler: $0) }
        XCTAssertEqual(message(result), "jwt_expired")
        XCTAssertEqual(tokenRequests().count, 1, "must not loop refreshing the token")
        XCTAssertEqual(apiRequests().count, 2)
    }

    func testServerErrorsAreRetriedThenKeptAndSentOnFlush() {
        MockURLProtocol.reset { _ in .http(503, "") }
        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/u1", method: "PUT", completionHandler: $0) }

        XCTAssertEqual(message(result), "Request failed with HTTP status 503")
        XCTAssertEqual(MockURLProtocol.recorded.count, RequestHandler.MAX_RETRIES)
        XCTAssertEqual(queuedCount(), 1, "a request that never reached the server is kept for later")

        // Network back: the kept request is delivered and removed.
        MockURLProtocol.reset { _ in .http(200, #"{"status":"ok"}"#) }
        RequestHandler.shared.flushQueuedRequests()
        let deadline = Date().addingTimeInterval(5)
        while queuedCount() > 0 && Date() < deadline { settle(0.1) }
        XCTAssertEqual(queuedCount(), 0)
        XCTAssertEqual(MockURLProtocol.recorded.count, 1)
    }

    func testNetworkErrorIsRetried() {
        let attempts = Box(0)
        MockURLProtocol.reset { _ in
            attempts.value += 1
            return attempts.value == 1 ? .failure(.notConnectedToInternet) : .http(200, #"{"status":"ok"}"#)
        }
        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/u1", method: "PUT", completionHandler: $0) }
        guard case .success = result else { return XCTFail("expected success after retry") }
        XCTAssertEqual(MockURLProtocol.recorded.count, 2)
    }

    func testCallersQueuedBehindAFailureAreAllAnswered() {
        MockURLProtocol.reset { _ in .http(500, "") }
        let results = Box<[Int: Int]>([:])
        let lock = NSLock()
        let done = (0..<3).map { expectation(description: "request \($0)") }
        for index in 0..<3 {
            RequestHandler.shared.PerformRequest(url: "\(api)/u\(index)", method: "PUT") { result in
                if case .success = result { XCTFail("request \(index) should fail") }
                lock.lock(); results.value[index, default: 0] += 1; lock.unlock()
                done[index].fulfill()
            }
        }
        wait(for: done, timeout: 10)
        settle()
        XCTAssertEqual(results.value, [0: 1, 1: 1, 2: 1], "every caller gets exactly one answer")
    }

    func testRequestsAreSentInOrder() {
        let done = (0..<4).map { expectation(description: "request \($0)") }
        for index in 0..<4 {
            RequestHandler.shared.PerformRequest(url: "\(api)/order\(index)", method: "PUT") { _ in done[index].fulfill() }
        }
        wait(for: done, timeout: 10)
        XCTAssertEqual(MockURLProtocol.recorded.map { $0.url.components(separatedBy: "/").last }, ["order0", "order1", "order2", "order3"])
    }

    func testFlushWithEmptyQueueSendsNothing() {
        RequestHandler.shared.flushQueuedRequests()
        settle(0.3)
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
    }

    func testBackoffGrowsAndIsCapped() {
        RequestHandler.shared.backoffBaseMillis = 1000
        defer { RequestHandler.shared.backoffBaseMillis = 1 }
        XCTAssertEqual(RequestHandler.shared.calculateDelay(retryCount: 1), 4_000)
        XCTAssertEqual(RequestHandler.shared.calculateDelay(retryCount: 2), 16_000)
        XCTAssertEqual(RequestHandler.shared.calculateDelay(retryCount: 5), RequestHandler.MAX_BACKOFF_DELAY)
    }

    func testRequestErrorDescriptions() {
        XCTAssertEqual(RequestHandler.RequestError.invalidURL.localizedDescription, "Invalid request URL")
        XCTAssertEqual(RequestHandler.RequestError.notQueued.localizedDescription, "Request could not be saved to the local queue")
        XCTAssertEqual(RequestHandler.RequestError.jsonDeserialization.localizedDescription, "Stored request payload could not be read")
        XCTAssertEqual(RequestHandler.RequestError.failedWithResponseCode(502).localizedDescription, "Request failed with HTTP status 502")
    }

    func testCorruptQueuedRowsAreDroppedAndDoNotBlockTheQueue() throws {
        // Simulate rows written by an older/crashed process: unreadable payload, and a missing method.
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let db = try XCTUnwrap(FMDatabase(url: docs.appendingPathComponent("fyno.db.sqlite")))
        XCTAssertTrue(db.open())
        try db.executeUpdate("INSERT INTO requests (url, post_data, method, last_processed_at, status) VALUES (?, ?, ?, 0, 'not_processed')",
                             values: ["\(api)/corrupt", "{not json", "PUT"])
        try db.executeUpdate("INSERT INTO requests (url, post_data, method, last_processed_at, status) VALUES (?, ?, NULL, 0, 'not_processed')",
                             values: ["\(api)/no-method", ""])
        db.close()

        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/valid", method: "PUT", completionHandler: $0) }
        guard case .success = result else { return XCTFail("a corrupt row must not block later requests") }
        XCTAssertEqual(MockURLProtocol.recorded.map(\.url), ["\(api)/valid"])
        XCTAssertEqual(queuedCount(), 0)
    }

    func testTokenRefreshFailureAfterExpiryIsRetriedThenReported() {
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(500, "") : .http(401, #"{"_message":"jwt_expired"}"#)
        }
        let result = run { RequestHandler.shared.PerformRequest(url: "\(api)/u1", method: "PUT", completionHandler: $0) }
        XCTAssertEqual(message(result), "Token request failed with HTTP status 500")
        XCTAssertEqual(queuedCount(), 1, "kept for a later retry")
    }

    func testTokenRefreshFailureAfterMergeIsRetriedThenReported() {
        Utilities.setDistinctID(distinctID: "fytp:1")
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(500, "") : .http(200, "{}")
        }
        let result = run { Utilities.mergeUserProfile(oldDistinctId: "fytp:1", newDistinctId: "u2", completionHandler: $0) }
        XCTAssertEqual(message(result), "Token request failed with HTTP status 500")
        XCTAssertEqual(Utilities.getDistinctID(), "fytp:1")
    }

    // MARK: - JWT

    func testCreateProfileFetchesTokenBeforeTheCall() {
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(200, #"{"token":"tok-u1"}"#) : .http(200, #"{"status":"ok"}"#)
        }
        let result = run { done in
            RequestHandler.shared.PerformRequest(url: api, method: "POST", payload: JSON(["distinct_id": "u1"]), completionHandler: done)
        }
        guard case .success = result else { return XCTFail("expected success") }
        XCTAssertEqual(MockURLProtocol.recorded.map(\.url), ["https://api.fyno.io/v2/WS1/u1/token", api])
        XCTAssertEqual(apiRequests().first?.header("verify_token"), "tok-u1", "the new token must be used immediately")
    }

    func testCreateProfileWithoutDistinctIdUsesCurrentProfileForToken() {
        Utilities.setDistinctID(distinctID: "current")
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(200, #"{"token":"t"}"#) : .http(200, "{}")
        }
        _ = run { RequestHandler.shared.PerformRequest(url: api, method: "POST", completionHandler: $0) }
        XCTAssertEqual(tokenRequests().first?.url, "https://api.fyno.io/v2/WS1/current/token")
    }

    func testTokenFailurePreventsTheCall() {
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(404, #"{"_message":"workspace not found"}"#) : .http(200, "{}")
        }
        let result = run { done in
            RequestHandler.shared.PerformRequest(url: api, method: "POST", payload: JSON(["distinct_id": "u1"]), completionHandler: done)
        }
        XCTAssertNotNil(message(result))
        XCTAssertTrue(apiRequests().isEmpty)
    }

    func testTokenHandlerResponses() {
        let cases: [(MockURLProtocol.Response, String?)] = [
            (.http(200, #"{"token":"abc"}"#), nil),
            (.http(200, #"{}"#), "Token response did not contain a token"),
            (.http(404, #"{"_message":"workspace not found"}"#), "workspace not found"),
            (.http(400, "oops"), "Token request failed with HTTP status 400"),
            (.http(500, ""), "Token request failed with HTTP status 500"),
            (.failure(.timedOut), URLError(.timedOut).localizedDescription),
        ]
        for (response, expected) in cases {
            MockURLProtocol.reset { _ in response }
            let result = run { JWTRequestHandler().getAndSetJWTToken(distinctID: "u1", completionHandler: $0) }
            XCTAssertEqual(message(result), expected, "\(response)")
        }
        XCTAssertEqual(Utilities.getJWTToken(), "abc")
    }

    func testMergeRefreshesTokenForTheNewProfile() {
        Utilities.setDistinctID(distinctID: "fytp:1")
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(200, #"{"token":"tok-u2"}"#) : .http(200, "{}")
        }
        let result = run { Utilities.mergeUserProfile(oldDistinctId: "fytp:1", newDistinctId: "u2", completionHandler: $0) }

        guard case .success = result else { return XCTFail("expected success") }
        XCTAssertEqual(MockURLProtocol.recorded.map(\.url), ["\(api)/fytp:1/merge/u2", "https://api.fyno.io/v2/WS1/u2/token"])
        XCTAssertEqual(apiRequests().first?.request.httpMethod, "PATCH")
        XCTAssertEqual(Utilities.getDistinctID(), "u2")
        XCTAssertEqual(Utilities.getJWTToken(), "tok-u2")
    }

    func testMergeFailureKeepsCurrentProfile() {
        Utilities.setDistinctID(distinctID: "fytp:1")
        MockURLProtocol.reset { _ in .http(400, #"{"_message":"bad merge"}"#) }
        let result = run { Utilities.mergeUserProfile(oldDistinctId: "fytp:1", newDistinctId: "u2", completionHandler: $0) }
        XCTAssertEqual(message(result), "bad merge")
        XCTAssertEqual(Utilities.getDistinctID(), "fytp:1")
    }

    // MARK: - Profile flows

    func testMergeIntoSameProfileSendsNothing() {
        Utilities.setDistinctID(distinctID: "u2")
        let result = run { Utilities.mergeUserProfile(oldDistinctId: "u2", newDistinctId: "u2", completionHandler: $0) }
        guard case .success = result else { return XCTFail() }
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
    }

    func testIdentifyFromKnownProfileCreatesTheNewProfile() {
        Utilities.setDistinctID(distinctID: "user-a")
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(200, #"{"token":"t"}"#) : .http(200, "{}")
        }
        let result = run { Utilities.mergeUserProfile(oldDistinctId: "user-a", newDistinctId: "user-b", completionHandler: $0) }

        guard case .success = result else { return XCTFail("expected success, got \(String(describing: result))") }
        XCTAssertEqual(Utilities.getDistinctID(), "user-b")
        XCTAssertEqual(apiRequests().map(\.url), [api], "a known user is not merged into another; a new profile is created")
        XCTAssertEqual(apiRequests().first?.json?["distinct_id"] as? String, "user-b")
    }

    func testIdentifyFromKnownProfileReportsFailures() {
        Utilities.setDistinctID(distinctID: "user-a")
        Utilities.setAPNsToken(apnsToken: "abc")

        MockURLProtocol.reset { _ in .http(400, #"{"_message":"delete failed"}"#) }
        XCTAssertEqual(message(run { Utilities.mergeUserProfile(oldDistinctId: "user-a", newDistinctId: "user-b", completionHandler: $0) }), "delete failed")

        MockURLProtocol.reset { request in
            if request.url.hasSuffix("/token") { return .http(200, #"{"token":"t"}"#) }
            return request.url.hasSuffix("/delete") ? .http(200, "{}") : .http(400, #"{"_message":"create failed"}"#)
        }
        XCTAssertEqual(message(run { Utilities.mergeUserProfile(oldDistinctId: "user-a", newDistinctId: "user-b", completionHandler: $0) }), "create failed")
        XCTAssertEqual(Utilities.getDistinctID(), "user-a")
    }

    func testCreateProfileReportsChannelCleanupFailure() {
        Utilities.setDistinctID(distinctID: "user-a")
        Utilities.setAPNsToken(apnsToken: "abc")
        MockURLProtocol.reset { request in
            if request.url.hasSuffix("/token") { return .http(200, #"{"token":"t"}"#) }
            return request.url.hasSuffix("/delete") ? .http(400, #"{"_message":"cleanup failed"}"#) : .http(200, "{}")
        }
        let result = run { Utilities.createUserProfile(payload: Payload(distinctID: "user-b"), completionHandler: $0) }
        XCTAssertEqual(message(result), "cleanup failed")
    }

    func testCreateTemporaryProfileIsSkippedWhenAProfileExists() {
        Utilities.setDistinctID(distinctID: "user-a")
        let result = run { Utilities.createUserProfile(payload: Payload(distinctID: "fytp:new"), completionHandler: $0) }
        guard case .success = result else { return XCTFail() }
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
        XCTAssertEqual(Utilities.getDistinctID(), "user-a")
    }

    func testCreateProfileFromTemporaryProfileMerges() {
        Utilities.setDistinctID(distinctID: "fytp:a")
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(200, #"{"token":"t"}"#) : .http(200, "{}")
        }
        let result = run { Utilities.createUserProfile(payload: Payload(distinctID: "u4"), completionHandler: $0) }
        guard case .success = result else { return XCTFail() }
        XCTAssertEqual(apiRequests().first?.url, "\(api)/fytp:a/merge/u4")
        XCTAssertEqual(Utilities.getDistinctID(), "u4")
    }

    func testCreateProfileFailureIsReported() {
        MockURLProtocol.reset { request in
            request.url.hasSuffix("/token") ? .http(200, #"{"token":"t"}"#) : .http(422, #"{"_message":"invalid distinct id"}"#)
        }
        let result = run { Utilities.createUserProfile(payload: Payload(distinctID: "bad"), completionHandler: $0) }
        XCTAssertEqual(message(result), "invalid distinct id")
        XCTAssertEqual(Utilities.getDistinctID(), "", "no profile is stored when creation fails")
    }

    func testDeleteChannelDataSendsAllKnownTokens() {
        Utilities.setDistinctID(distinctID: "u1")
        Utilities.setAPNsToken(apnsToken: "abc")
        Utilities.setFCMToken(fcmToken: "def")
        let result = run { Utilities.deleteChannelData(completionHandler: $0) }
        guard case .success = result else { return XCTFail() }

        let sent = MockURLProtocol.recorded.first
        XCTAssertEqual(sent?.url, "\(api)/u1/channel/delete")
        XCTAssertEqual(sent?.request.httpMethod, "POST")
        XCTAssertEqual(sent?.json?["push"] as? [String], ["fcm_token:def", "apns_token:abc"])
    }

    func testDeleteChannelDataWithoutTokensSendsNothing() {
        let result = run { Utilities.deleteChannelData(completionHandler: $0) }
        guard case .success = result else { return XCTFail() }
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
    }

    func testDeleteChannelDataFailureIsReported() {
        Utilities.setDistinctID(distinctID: "u1")
        Utilities.setAPNsToken(apnsToken: "abc")
        MockURLProtocol.reset { _ in .http(400, #"{"_message":"no such channel"}"#) }
        let result = run { Utilities.deleteChannelData(completionHandler: $0) }
        XCTAssertEqual(message(result), "no such channel")
    }

    func testUpdateUserNameIsSentOnceAndCached() {
        Utilities.setDistinctID(distinctID: "u1")
        _ = run { Utilities.updateUserName(userName: "Alex", completionHandler: $0) }
        _ = run { Utilities.updateUserName(userName: "Alex", completionHandler: $0) }

        XCTAssertEqual(MockURLProtocol.recorded.count, 1, "an unchanged name is not re-sent")
        XCTAssertEqual(MockURLProtocol.recorded.first?.url, "\(api)/u1")
        XCTAssertEqual(MockURLProtocol.recorded.first?.json?["name"] as? String, "Alex")
        XCTAssertEqual(Utilities.getUserName(), "Alex")
    }

    func testUpdateUserNameFailureDoesNotCacheTheName() {
        Utilities.setDistinctID(distinctID: "u1")
        MockURLProtocol.reset { _ in .http(400, #"{"_message":"nope"}"#) }
        let result = run { Utilities.updateUserName(userName: "Alex", completionHandler: $0) }
        XCTAssertEqual(message(result), "nope")
        XCTAssertEqual(Utilities.getUserName(), "")
    }

    func testUpdateUserProfileSendsProfileAndDeviceToken() {
        Utilities.setdeviceToken(deviceToken: "dev123")
        let result = run { Utilities.updateUserProfile(payload: Payload(distinctID: "u9", status: 1), completionHandler: $0) }
        guard case .success = result else { return XCTFail() }
        let body = JSON(MockURLProtocol.recorded.first?.json ?? [:])
        XCTAssertEqual(MockURLProtocol.recorded.first?.url, "\(api)/u9")
        XCTAssertEqual(body["distinct_id"].string, "u9")
        XCTAssertEqual(body["channel"]["push"][0]["token"].string, "dev123")
        XCTAssertEqual(body["channel"]["push"][0]["integration_id"].string, "INT1")
    }

    func testUpdateUserProfileFailureIsReported() {
        MockURLProtocol.reset { _ in .http(400, #"{"_message":"bad"}"#) }
        let result = run { Utilities.updateUserProfile(payload: Payload(distinctID: "u9"), completionHandler: $0) }
        XCTAssertEqual(message(result), "bad")
    }

    // MARK: - Delivery callbacks

    func testCallbackUsesCallbackQueueAndNormalisesStatus() throws {
        let url = "https://callback.fyno.io/v1/abc"
        _ = run { Utilities.callback(url: url, action: "clicked", completionHandler: $0) }
        _ = run { Utilities.callback(url: url, action: "something-else", completionHandler: $0) }

        let bodies = MockURLProtocol.recorded.map { JSON($0.json ?? [:]) }
        XCTAssertEqual(bodies.map { $0["status"].stringValue }, ["CLICKED", "UNKNOWN"])
        XCTAssertEqual(bodies.first?["eventType"].string, "Delivery")
        let timestamp = try XCTUnwrap(bodies.first?["timestamp"].string)
        XCTAssertFalse(timestamp.isEmpty)
        XCTAssertFalse(timestamp.contains("at"), "timestamp holds only the date")
        XCTAssertEqual(bodies.first?["message"].string, "CLICKED at \(timestamp)")
        XCTAssertEqual(queuedCount(SQLHelper.DatabaseConstants.cbTableName), 0)
    }

    func testButtonClickCallbackIncludesButtonLabel() throws {
        let url = "https://callback.fyno.io/v1/abc"
        _ = run { Utilities.callback(url: url, action: "CLICKED", buttonLabel: "Track order", completionHandler: $0) }
        _ = run { Utilities.callback(url: url, action: "DISMISSED", buttonLabel: "Track order", completionHandler: $0) }

        let bodies = MockURLProtocol.recorded.map { JSON($0.json ?? [:]) }
        let clicked = try XCTUnwrap(bodies.first)
        XCTAssertEqual(clicked["status"].string, "CLICKED")
        XCTAssertEqual(clicked["message"].string, "CLICKED \"Track order\" at \(clicked["timestamp"].stringValue)")
        XCTAssertEqual(bodies.last?["message"].string, "DISMISSED at \(bodies.last?["timestamp"].stringValue ?? "")",
                       "only clicks carry a button label")
    }

    func testCallbackMessage() {
        let ts = "2026-12-16T10:00:00+05:30"
        XCTAssertEqual(Utilities.callbackMessage(status: "CLICKED", buttonLabel: nil, timestamp: ts), "CLICKED at \(ts)")
        XCTAssertEqual(Utilities.callbackMessage(status: "CLICKED", buttonLabel: "", timestamp: ts), "CLICKED at \(ts)")
        XCTAssertEqual(Utilities.callbackMessage(status: "CLICKED", buttonLabel: "Reply", timestamp: ts), "CLICKED \"Reply\" at \(ts)")
        XCTAssertEqual(Utilities.callbackMessage(status: "RECEIVED", buttonLabel: nil, timestamp: ts), "RECEIVED at \(ts)")
    }

    func testActionButtonTitleLookup() {
        let apns: [AnyHashable: Any] = ["actions": [
            ["link": "https://example.com/track", "title": "Track order"],
            ["link": "myapp://reply", "title": "Reply"],
        ]]
        XCTAssertEqual(Utilities.actionButtonTitle(for: "myapp://reply", in: apns), "Reply")
        XCTAssertNil(Utilities.actionButtonTitle(for: "myapp://other", in: apns))
        XCTAssertNil(Utilities.actionButtonTitle(for: "myapp://reply", in: [:]))

        // FCM delivers `actions` as a JSON string.
        let fcm: [AnyHashable: Any] = ["actions": #"[{"link":"https://example.com/track","title":"Track order"}]"#]
        XCTAssertEqual(Utilities.actionButtonTitle(for: "https://example.com/track", in: fcm), "Track order")
    }

    func testCallbackFailureIsReported() {
        MockURLProtocol.reset { _ in .http(410, #"{"_message":"expired"}"#) }
        let result = run { Utilities.callback(url: "https://callback.fyno.io/v1/x", action: "RECEIVED", completionHandler: $0) }
        XCTAssertEqual(message(result), "expired")
    }

    // MARK: - Rich notification content (no category, so no notification-center access)

    func testImageIsAttachedAndDefaultSoundSet() throws {
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }.pngData())
        MockURLProtocol.reset { _ in .data(200, png, mimeType: "image/png") }

        let content = UNMutableNotificationContent()
        content.userInfo = ["urlImageString": "https://cdn.example.com/banner.png"]
        let result = try XCTUnwrap(attach(content))
        XCTAssertEqual(result.attachments.count, 1)
        XCTAssertEqual(result.sound, UNNotificationSound.default)
    }

    func testUnsupportedImageTypeIsSkipped() throws {
        MockURLProtocol.reset { _ in .http(200, "<html/>", mimeType: "text/html") }
        let content = UNMutableNotificationContent()
        content.userInfo = ["urlImageString": "https://cdn.example.com/page", "sound": "chime.caf"]
        let result = try XCTUnwrap(attach(content))
        XCTAssertTrue(result.attachments.isEmpty)
        XCTAssertEqual(result.sound, UNNotificationSound(named: UNNotificationSoundName("chime.caf")))
    }

    func testFailedImageDownloadStillDeliversNotification() throws {
        MockURLProtocol.reset { _ in .failure(.timedOut) }
        let content = UNMutableNotificationContent()
        content.userInfo = ["urlImageString": "https://cdn.example.com/a.png"]
        XCTAssertTrue(try XCTUnwrap(attach(content)).attachments.isEmpty)
    }

    func testImageServedAsOctetStreamIsDetectedFromBytes() throws {
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }.pngData())
        MockURLProtocol.reset { _ in .data(200, png, mimeType: "application/octet-stream") }
        let content = UNMutableNotificationContent()
        content.userInfo = ["urlImageString": " https://cdn.example.com/images/12345 "]
        XCTAssertEqual(try XCTUnwrap(attach(content)).attachments.count, 1)
    }

    func testImageWithHTTPErrorIsSkipped() throws {
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }.pngData())
        MockURLProtocol.reset { _ in .data(404, png, mimeType: "image/png") }
        let content = UNMutableNotificationContent()
        content.userInfo = ["urlImageString": "https://cdn.example.com/a.png"]
        XCTAssertTrue(try XCTUnwrap(attach(content)).attachments.isEmpty)
    }

    func testImageURLWithSpacesIsEncoded() {
        XCTAssertEqual(Utilities.imageURL(from: "https://cdn.example.com/my image.png")?.absoluteString,
                       "https://cdn.example.com/my%20image.png")
        XCTAssertNil(Utilities.imageURL(from: "not a url"))
    }

    func testActionsParsedFromArrayAndFromFCMJSONString() {
        let array: [[String: Any]] = [["link": "app://a", "title": "A"], ["title": "no link"]]
        XCTAssertEqual(Utilities.parseActions(array).map(\.title), ["A"])
        let json = #"[{"link":"app://a","title":"A"},{"link":"https://b.com","title":"B"}]"#
        XCTAssertEqual(Utilities.parseActions(json).map(\.link), ["app://a", "https://b.com"])
        XCTAssertTrue(Utilities.parseActions("not json").isEmpty)
        XCTAssertTrue(Utilities.parseActions(nil).isEmpty)
    }

    func testNotificationWithoutImageIsDeliveredImmediately() throws {
        XCTAssertNotNil(attach(UNMutableNotificationContent()))
    }

    private func attach(_ content: UNMutableNotificationContent) -> UNMutableNotificationContent? {
        let done = expectation(description: "content")
        let box = Box<UNMutableNotificationContent?>(nil)
        Utilities.addImageAndActionButtons(bestAttemptContent: content) { result in
            box.value = result
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        return box.value
    }

    // MARK: - Models

    func testPayloadDefaults() {
        let payload = Payload()
        XCTAssertEqual(payload.distinctID, "")
        XCTAssertEqual(payload.status, 1)
        XCTAssertEqual(payload.pushToken, "")
        XCTAssertEqual(payload.integrationId, "")
        XCTAssertEqual(payload.name, "")
    }

    func testAllEndpoints() {
        let utils = FynoUtils()
        XCTAssertEqual(utils.getEndpoint(event: "get_profile", profile: "u1"), "\(api)/u1")
        XCTAssertEqual(utils.getEndpoint(event: "upsert_profile", profile: "u1"), "\(api)/u1")
        XCTAssertEqual(utils.getEndpoint(event: "delete_channel", profile: "u1"), "\(api)/u1/channel/delete")
        XCTAssertEqual(utils.getEndpoint(event: "event_trigger"), "https://api.fyno.io/v2/WS1/live/event")
        FynoConfig.configure(baseURL: "https://proxy.example.com/v2", callbackBaseURL: nil)
        XCTAssertEqual(utils.getEndpoint(event: "create_profile"), "https://proxy.example.com/v2/WS1/track/live/profile")
        FynoConfig.configure(baseURL: nil, callbackBaseURL: nil)
        XCTAssertEqual(utils.getEndpoint(event: "unknown"), "")
    }
}
