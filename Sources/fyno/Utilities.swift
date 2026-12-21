#if os(iOS)

import Foundation
import UIKit
@preconcurrency import UserNotifications
import CommonCrypto
import SwiftyJSON

@objc
class Utilities : NSObject{
    nonisolated(unsafe) static let preferences = UserDefaults.standard
        
    @objc public static func addImageAndActionButtons(bestAttemptContent: UNMutableNotificationContent, completion: @escaping (UNMutableNotificationContent) -> Void) {
        let userInfo = bestAttemptContent.userInfo
        FynoLog.info("Rich content: payload keys = \(userInfo.keys.map { "\($0)" }.sorted())")
        FynoLog.sensitive("Rich content: payload =", "\(userInfo)")

        if let soundName = userInfo["sound"] as? String, !soundName.isEmpty {
            bestAttemptContent.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: soundName))
        } else {
            bestAttemptContent.sound = UNNotificationSound.default
        }

        let content = Box(bestAttemptContent)
        let completion = Box(completion)
        // The category must be registered before the content is handed back, otherwise iOS
        // renders the notification without its buttons. Only then is the image downloaded.
        registerCategory(for: bestAttemptContent) {
            attachImage(to: content.value) {
                let result = content.value
                FynoLog.info("Rich content: delivering notification (category: '\(result.categoryIdentifier)', attachments: \(result.attachments.count))")
                completion.value(result)
            }
        }
    }

    /// Registers the payload's category and action buttons, then calls `done` once iOS has stored them.
    private static func registerCategory(for content: UNMutableNotificationContent, done: @escaping @Sendable () -> Void) {
        // Pushes not sent by Fyno (or without buttons) have no category; leave their category untouched.
        guard let categoryIdentifier = content.userInfo["category"] as? String, !categoryIdentifier.isEmpty else {
            FynoLog.info("Buttons: no 'category' in payload, skipping action buttons")
            done()
            return
        }
        content.categoryIdentifier = categoryIdentifier

        let notificationActions = parseActions(content.userInfo["actions"]).map {
            UNNotificationAction(identifier: $0.link, title: $0.title)
        }
        let declineAction = UNNotificationAction(identifier: "DECLINE_ACTION", title: "Decline", options: .destructive)
        let category = UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: notificationActions + [declineAction],
            intentIdentifiers: [],
            options: .customDismissAction
        )
        FynoLog.info("Buttons: registering category '\(categoryIdentifier)' with actions \(category.actions.map(\.title))")

        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { categories in
            // Replace any older category with the same id so its buttons are updated.
            let others = categories.filter { $0.identifier != categoryIdentifier }
            center.setNotificationCategories(others.union([category]))
            // setNotificationCategories has no completion handler; reading the categories back goes through
            // the same serial connection, so it returns only after the new category has been stored.
            center.getNotificationCategories { stored in
                if let registered = stored.first(where: { $0.identifier == categoryIdentifier }) {
                    FynoLog.info("Buttons: category '\(categoryIdentifier)' registered with \(registered.actions.count) action(s)")
                } else {
                    FynoLog.error("Buttons: category '\(categoryIdentifier)' is missing after registration; buttons will not show")
                }
                done()
            }
        }
    }

    /// Action buttons from the payload. APNs delivers `actions` as an array; FCM delivers every
    /// data value as a string, so `actions` may also be a JSON-encoded array.
    static func parseActions(_ raw: Any?) -> [(link: String, title: String)] {
        let list: [[String: Any]]
        switch raw {
        case nil:
            FynoLog.info("Buttons: no 'actions' in payload, only 'Decline' will be shown")
            return []
        case let array as [[String: Any]]:
            list = array
        case let string as String:
            guard let data = string.data(using: .utf8),
                  let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                FynoLog.error("Buttons: 'actions' is a string but not a JSON array of objects")
                FynoLog.sensitive("Buttons: raw 'actions' =", string)
                return []
            }
            list = array
        default:
            FynoLog.error("Buttons: unexpected type for 'actions': \(type(of: raw!))")
            return []
        }

        return list.compactMap { action in
            guard let link = action["link"] as? String, !link.isEmpty,
                  let title = action["title"] as? String, !title.isEmpty else {
                FynoLog.error("Buttons: skipping action without 'link' or 'title': keys \(action.keys.sorted())")
                return nil
            }
            return (link, title)
        }
    }

    /// Downloads `urlImageString` and attaches it, then calls `done` (always exactly once).
    private static func attachImage(to content: UNMutableNotificationContent, done: @escaping @Sendable () -> Void) {
        guard let rawURL = content.userInfo["urlImageString"] as? String,
              !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            FynoLog.info("Image: no 'urlImageString' in payload, skipping image")
            done()
            return
        }
        guard let attachmentURL = imageURL(from: rawURL) else {
            FynoLog.error("Image: 'urlImageString' is not a valid http(s) URL")
            FynoLog.sensitive("Image: raw URL =", rawURL)
            done()
            return
        }
        FynoLog.sensitive("Image: downloading", attachmentURL.absoluteString)

        // Stay well inside the ~30s a Notification Service Extension is given.
        var request = URLRequest(url: attachmentURL)
        request.timeoutInterval = 20

        let content = Box(content)
        let started = Date()
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            let elapsed = String(format: "%.2fs", Date().timeIntervalSince(started))
            if let error {
                FynoLog.error("Image: download failed after \(elapsed): \(error.localizedDescription)")
                done()
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let data, !data.isEmpty, let response, (200..<300).contains(status) else {
                FynoLog.error("Image: bad response after \(elapsed): HTTP \(status), \(data?.count ?? 0) bytes")
                done()
                return
            }
            FynoLog.info("Image: downloaded \(data.count) bytes in \(elapsed), HTTP \(status), MIME '\(response.mimeType ?? "none")'")

            guard let fileExtension = imageFileExtension(mimeType: response.mimeType, url: attachmentURL, data: data) else {
                FynoLog.error("Image: unsupported image type (MIME '\(response.mimeType ?? "none")'); only PNG, JPEG and GIF are supported")
                done()
                return
            }

            // Write the downloaded bytes as-is (no re-encoding), so GIFs stay animated and quality is kept.
            let fileName = "\(UUID().uuidString).\(fileExtension)"
            let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            do {
                try data.write(to: fileURL)
                let attachment = try UNNotificationAttachment(identifier: fileName, url: fileURL, options: nil)
                content.value.attachments = [attachment]
                FynoLog.info("Image: attached as .\(fileExtension)")
            } catch {
                FynoLog.error("Image: could not create attachment: \(error.localizedDescription)")
            }
            done()
        }
        task.resume()
    }

    /// Parses the image URL, percent-encoding characters such as spaces that `URL(string:)` rejects.
    static func imageURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: trimmed)
            ?? trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return url
    }

    /// File extension for a notification image, from the response MIME type or, failing that, the URL.
    static func imageFileExtension(mimeType: String?, url: URL, data: Data? = nil) -> String? {
        switch mimeType?.lowercased() {
        case "image/png": return "png"
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/gif": return "gif"
        default:
            let ext = url.pathExtension.lowercased()
            if ["png", "jpg", "jpeg", "gif"].contains(ext) { return ext }
            // CDNs often serve images as application/octet-stream from extension-less URLs: check the bytes.
            guard let data else { return nil }
            let bytes = [UInt8](data.prefix(4))
            if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
            if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
            if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "gif" }
            return nil
        }
    }
    
    public static func createUserProfile(
        payload: Payload,
        forceCreate: Bool = false,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        let currentDistinctID = getDistinctID()
        let newDistinctID = payload.distinctID ?? ""
        
        if !currentDistinctID.isEmpty && newDistinctID.starts(with: "fytp:") && !forceCreate {
            completionHandler(.success(true))
            return
        }

        let finalizeProfileSetup: @Sendable (Bool, @escaping @Sendable (Result<Bool, Error>) -> Void) -> Void = { success, completion in
            setDistinctID(distinctID: newDistinctID)

            let fcmToken = getFCMToken()
            let apnsToken = getAPNsToken()
            let pushToken = !fcmToken.isEmpty ? fcmToken : apnsToken

            guard !pushToken.isEmpty else {
                completion(.success(true))
                return
            }

            let payloadInstance = Payload(
                pushToken: pushToken,
                integrationId: Utilities.getintegrationID()
            )

            Utilities.addChannelData(payload: payloadInstance) { channelResult in
                completion(channelResult)
            }
        }

        let handleCompletion: @Sendable (Result<Bool, Error>) -> Void = { result in
            switch result {
            case .success:
                deleteChannelData { deleteResult in
                    switch deleteResult {
                    case .failure(let error):
                        completionHandler(.failure(error))
                    case .success:
                        finalizeProfileSetup(true, completionHandler)
                    }
                }
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }

        if currentDistinctID.isEmpty || !currentDistinctID.starts(with: "fytp:") || forceCreate {
            let jsonPayload: JSON = [
                "distinct_id": newDistinctID,
                "status": payload.status as Any,
            ]

            let url = FynoUtils().getEndpoint(event: "create_profile", profile: newDistinctID)
            RequestHandler.shared.PerformRequest(
                url: url,
                method: "POST",
                payload: jsonPayload,
                completionHandler: handleCompletion
            )
        } else {
            mergeUserProfile(
                oldDistinctId: currentDistinctID,
                newDistinctId: newDistinctID,
                isForceMerge: true,
                completionHandler: handleCompletion
            )
        }
    }

    
    public static func deleteChannelData(
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        let fcmToken = getFCMToken()
        let apnsToken = getAPNsToken()

        var pushArray: [String] = []

        if !fcmToken.isEmpty {
            pushArray.append(fcmToken)
        }

        if !apnsToken.isEmpty {
            pushArray.append(apnsToken)
        }
        
        if pushArray.isEmpty { // no channel data to delete
            completionHandler(.success(true))
            return
        }

        let payload: JSON = [
            "push": pushArray
        ]
        
        RequestHandler.shared.PerformRequest(
            url: FynoUtils().getEndpoint(event: "delete_channel", profile: getDistinctID()),
            method: "POST",
            payload: payload
        ) { @Sendable result in
            switch result {
            case .success(let success):
                completionHandler(.success(success))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }
 
    public static func updateUserProfile(
        payload: Payload,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        let payloadInstance: JSON = [
            "distinct_id": payload.distinctID as Any,
            "status": payload.status as Any,
            "channel": [
                "push": [
                    [
                        "token": getdeviceToken(),
                        "integration_id": getintegrationID()
                    ]
                ]
            ]
        ]
        
        RequestHandler.shared.PerformRequest(
            url: FynoUtils().getEndpoint(event: "upsert_profile", profile: payload.distinctID),
            method: "PUT",
            payload: payloadInstance
        ) { @Sendable result in
            switch result {
            case .success(let success):
                completionHandler(.success(success))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }
    
    public static func addChannelData(
        payload: Payload,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let permissionStatus: Int
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                FynoLog.info("Notification permission: authorized", .general)
                permissionStatus = 1
            case .denied:
                FynoLog.info("Notification permission: denied", .general)
                permissionStatus = 0
            case .notDetermined:
                FynoLog.info("Notification permission: not determined, asking the user now", .general)
                fyno.app.requestNotificationAuthorization { granted in
                    if granted {
                        DispatchQueue.main.async {
                            fyno.app.registerForRemoteNotifications()
                        }
                    }
                }
                permissionStatus = 0
            case .ephemeral:
                FynoLog.info("Notification permission: ephemeral", .general)
                permissionStatus = 0
            @unknown default:
                FynoLog.info("Notification permission: unknown status", .general)
                permissionStatus = 0
            }
            
            // Re-send when permission, profile or the token itself changed (APNs/FCM tokens can rotate).
            if permissionStatus != getPushPermission()
                || getDistinctID() != getPushDistinctID()
                || (payload.pushToken ?? "") != getRegisteredPushToken()
                || getPushPermissionFirstTime() == false {
                
                let payloadInstance: JSON = [
                    "channel": [
                        "push": [
                            [
                                "token": payload.pushToken as Any,
                                "integration_id": payload.integrationId as Any,
                                "status": permissionStatus
                            ]
                        ]
                    ]
                ]
                
                RequestHandler.shared.PerformRequest(
                    url: FynoUtils().getEndpoint(
                        event: "update_channel",
                        profile: Utilities.getDistinctID()
                    ),
                    method: "PATCH",
                    payload: payloadInstance
                ) { @Sendable result in
                    switch result {
                    case .success(let success):
                        setPushPermission(isNotificationPermissionEnabled: permissionStatus)
                        setPushDistinctID(fynoPushDistinctID: getDistinctID())
                        setRegisteredPushToken(payload.pushToken ?? "")
                        setPushPermissionFirstTime(value: true)
                        completionHandler(.success(success))
                    case .failure(let error):
                        completionHandler(.failure(error))
                    }
                }
            } else {
                completionHandler(.success(true))
            }
        }
    }
    
    /// Last push token successfully sent to Fyno.
    static func setRegisteredPushToken(_ token: String) {
        preferences.set(token, forKey: "fyno_registered_push_token")
    }
    
    static func getRegisteredPushToken() -> String {
        return preferences.string(forKey: "fyno_registered_push_token") ?? ""
    }
    
    public static func setPushPermissionFirstTime(value:Bool) -> Void {
        let currentLevelKey = "pushPermissionFirstTime"
        let currentLevel = value
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getPushPermissionFirstTime() -> Bool {
        let currentLevelKey = "pushPermissionFirstTime"
        return preferences.bool(forKey: currentLevelKey)
    }
    
    public static func setPushPermission(isNotificationPermissionEnabled:Int)->Void {
        let currentLevelKey = "isNotificationPermissionEnabled"
        let currentLevel = isNotificationPermissionEnabled
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getPushPermission ()->Int {
        let currentLevelKey = "isNotificationPermissionEnabled"
        return preferences.integer(forKey: currentLevelKey)
    }
    
    public static func setPushDistinctID(fynoPushDistinctID:String)->Void {
        let currentLevelKey = "fyno_push_distinct_id"
        let currentLevel = fynoPushDistinctID
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getPushDistinctID ()->String {
        let currentLevelKey = "fyno_push_distinct_id"
        return preferences.string(forKey: currentLevelKey) ?? ""
    }
    
    public static func mergeUserProfile(
        oldDistinctId: String,
        newDistinctId: String,
        isForceMerge: Bool = false,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        let currentDistinctID = getDistinctID()

        guard currentDistinctID != newDistinctId else {
            completionHandler(.success(true))
            return
        }

        if currentDistinctID.starts(with: "fytp:") || isForceMerge {
            let url = FynoUtils().getEndpoint(
                event: "merge_profile",
                profile: oldDistinctId,
                newId: newDistinctId
            )
            RequestHandler.shared.PerformRequest(url: url, method: "PATCH") { @Sendable result in
                switch result {
                case .success:
                    setDistinctID(distinctID: newDistinctId)
                    completionHandler(.success(true))
                case .failure(let error):
                    completionHandler(.failure(error))
                }
            }
        } else {
            deleteChannelData { @Sendable deleteResult in
                switch deleteResult {
                case .success:
                    let payload = Payload(distinctID: newDistinctId, status: 1)
                    createUserProfile(payload: payload) { @Sendable result in
                        switch result {
                        case .success:
                            completionHandler(.success(true))
                        case .failure(let error):
                            completionHandler(.failure(error))
                        }
                    }
                case .failure(let error):
                    completionHandler(.failure(error))
                }
            }
        }
    }
    
    /// Sends a delivery callback. `buttonLabel` is the title of the action button that was tapped;
    /// pass nil for a tap on the notification itself and for non-click statuses.
    public static func callback(
        url: String,
        action: String,
        buttonLabel: String? = nil,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        let formattedDate = callbackTimestamp(Date())

        var updatedAction = action.uppercased()
        if !["RECEIVED", "CLICKED", "DISMISSED"].contains(updatedAction) {
            updatedAction = "UNKNOWN"
        }

        let payload: JSON = [
            "status": updatedAction,
            "eventType": "Delivery",
            "timestamp": "\(formattedDate)",
            "message": callbackMessage(status: updatedAction, buttonLabel: buttonLabel, timestamp: formattedDate),
        ]

        RequestHandler.shared.PerformRequest(
            url: FynoConfig.rewriteCallbackURL(url),
            method: "POST",
            payload: payload
        ) { @Sendable result in
            switch result {
            case .success(let success):
                completionHandler(.success(success))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }
    
    /// `CLICKED "Reply" at <timestamp>` for an action button, `<STATUS> at <timestamp>` otherwise.
    static func callbackMessage(status: String, buttonLabel: String?, timestamp: String) -> String {
        if status == "CLICKED", let label = buttonLabel, !label.isEmpty {
            return "\(status) \"\(label)\" at \(timestamp)"
        }
        return "\(status) at \(timestamp)"
    }

    /// Title of the payload action button whose `link` is `identifier` (buttons are registered with
    /// the link as their identifier). Nil when no button matches.
    static func actionButtonTitle(for identifier: String, in userInfo: [AnyHashable: Any]) -> String? {
        parseActions(userInfo["actions"]).first { $0.link == identifier }?.title
    }

    /// ISO-8601 timestamp, independent of the device's calendar and locale
    /// (a Thai or Japanese calendar would otherwise produce e.g. year 2569).
    static func callbackTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXX"
        return formatter.string(from: date)
    }
    
    public static func updateUserName(
        userName: String,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        if getUserName() == userName {
            completionHandler(.success(true))
            return
        }
        
        let payloadInstance: JSON = [
            "name": userName
        ]

        RequestHandler.shared.PerformRequest(
            url: FynoUtils().getEndpoint(
                event: "upsert_profile",
                profile: getDistinctID()
            ),
            method: "PUT",
            payload: payloadInstance
        ) { @Sendable result in
            switch result {
            case .success(let success):
                setUserName(userName: userName)
                completionHandler(.success(success))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }
    
    public static func setUserName(userName:String) -> Void {
        let currentLevelKey = "userName"
        let currentLevel = userName
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getUserName ()-> String {
        let currentLevelKey = "userName"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }
    
    public static func setWSID (WSID:String)->Void
    {
        let currentLevelKey = "WSID"
        let currentLevel = WSID
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getWSID ()-> String
    {
        let currentLevelKey = "WSID"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }
    
    public static func setVersion (Version:String)->Void
    {
        let currentLevelKey = "version"
        let currentLevel = Version
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getVersion ()-> String?
    {
        let currentLevelKey = "version"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return nil
    }
    
    public static func setintegrationID(integrationID:String)->Void
    {
        let currentLevelKey = "integrationID"
        let currentLevel = integrationID
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getintegrationID ()->String
    {
        let currentLevelKey = "integrationID"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }
        
    public static func setJWTToken(jwtToken:String)->Void{
        let currentLevelKey = "jwtToken"
        let currentLevel = jwtToken
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getJWTToken()->String{
        let currentLevelKey = "jwtToken"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }
          
    public static func setdeviceToken (deviceToken:String)->Void
    {
        let currentLevelKey = "deviceToken"
        let currentLevel = deviceToken
        if getdeviceToken() != deviceToken {
            preferences.set(currentLevel, forKey: currentLevelKey)
        }
    }
    
    public static func getdeviceToken ()->String
    {
        let currentLevelKey = "deviceToken"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }
    
    public static func setAPNsToken (apnsToken:String)->Void
    {
        let currentLevelKey = "apnsToken"
        preferences.set("apns_token:" + apnsToken,forKey: currentLevelKey)
    }
    
    public static func getAPNsToken ()->String
    {
        let currentLevelKey = "apnsToken"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }
    
    public static func setFCMToken (fcmToken:String)->Void
    {
        let currentLevelKey = "fcmToken"
        preferences.set("fcm_token:" + fcmToken,forKey: currentLevelKey)
    }
    
    public static func getFCMToken ()->String
    {
        let currentLevelKey = "fcmToken"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }
    
    public static func setDeviceTokenData(deviceTokenData: Data) {
        let currentLevelKey = "deviceTokenData"
        preferences.set(deviceTokenData, forKey: currentLevelKey)
    }
    
    public static func getDeviceTokenData() -> Data? {
        let currentLevelKey = "deviceTokenData"
        if let deviceTokenData = preferences.data(forKey: currentLevelKey) {
            return deviceTokenData
        }
        return nil
    }

    
    public static func setDistinctID(distinctID:String)->Void{
        let currentLevelKey = "distinctID"
        // The cached name belongs to the previous profile; without clearing it, identify() on a new
        // profile with the same name would skip sending the name.
        if getDistinctID() != distinctID {
            preferences.removeObject(forKey: "userName")
        }
        preferences.set(distinctID, forKey: currentLevelKey)
    }
    
    public static func getDistinctID ()->String
    {
        let currentLevelKey = "distinctID"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }
    
    /// Error to report when a profile-scoped call is made before `initializeApp` has succeeded, else nil.
    static func notReadyError() -> NSError? {
        if !isFynoInitialized() {
            return NSError(domain: "FynoSDK", code: 1, userInfo: [NSLocalizedDescriptionKey: "fyno instance not initialized"])
        }
        if getDistinctID().isEmpty {
            return NSError(domain: "FynoSDK", code: 2, userInfo: [NSLocalizedDescriptionKey: "fyno profile not created yet; call initializeApp and wait for it to succeed"])
        }
        return nil
    }
    
    /// Removes the "apns_token:" / "fcm_token:" prefix. Returns "" when there is no token value.
    static func stripTokenPrefix(_ token: String) -> String {
        guard let separator = token.firstIndex(of: ":") else { return token }
        return String(token[token.index(after: separator)...])
    }
    
    public static func setFynoInitialized() -> Void{
        let currentLevelKey = "fynoInitialized"
        let currentLevel = true
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func isFynoInitialized () -> Bool
    {
        let currentLevelKey = "fynoInitialized"
        return preferences.bool(forKey: currentLevelKey)
    }
        
    public static func setIntegrationIdForInapp (integrationIdForInApp:String)->Void{
        let currentLevelKey = "integrationIdForInApp"
        let currentLevel = integrationIdForInApp + "_" + Utilities.getDistinctID()
        preferences.set(currentLevel, forKey: currentLevelKey)
    }
    
    public static func getIntegrationIdForInapp()->String{
        let currentLevelKey = "integrationIdForInApp"
        if preferences.object(forKey: currentLevelKey) != nil {
            return preferences.string(forKey: currentLevelKey) ?? ""
        }
        return ""
    }

    @MainActor
    public static func getDeviceDetails() -> [String: String] {
        let device = UIDevice.current
        var details = [String: String]()
        details["name"] = device.name
        details["model"] =  UIDevice.modelName
        details["localizedModel"] = device.localizedModel
        details["systemName"] = device.systemName
        details["systemVersion"] = device.systemVersion
        details["identifierForVendor"] = device.identifierForVendor?.uuidString 
        return details
    }
}
#endif
