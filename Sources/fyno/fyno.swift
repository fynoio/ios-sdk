import UserNotifications
import UIKit
import SwiftyJSON

@objc
public class fyno:UNNotificationServiceExtension, UNUserNotificationCenterDelegate, @unchecked Sendable {
    
    @objc public static let app = fyno()
    
    var contentHandler: ((UNNotificationContent) -> Void)?
    var modifiedNotificationContent: UNMutableNotificationContent?
    
    @objc public override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        
        // Start monitoring network changes
        ConnectionStateMonitor.shared.startMonitoring()
        
        // Add observer for network status changes
        NotificationCenter.default.addObserver(self, selector: #selector(networkStatusChanged(_:)), name: ConnectionStateMonitor.networkStatusChangedNotification, object: nil)
    }
    
    deinit {
        // Stop monitoring
        ConnectionStateMonitor.shared.stopMonitoring()
        NotificationCenter.default.removeObserver(self)
    }
    
    @objc func networkStatusChanged(_ notification: Notification) {
        if let isConnected = notification.userInfo?["isConnected"] as? Bool {
            if isConnected {
                FynoLog.info("Connected to the network", .network)
                RequestHandler.shared.flushQueuedRequests()
            }
        } else {
            FynoLog.info("Not connected to the network", .network)
        }
    }
    
    public func initializeApp(
        workspaceID: String,
        integrationID: String,
        distinctId: String,
        version: String = "live",
        baseURL: String? = nil,
        callbackBaseURL: String? = nil,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        guard !workspaceID.isEmpty && !integrationID.isEmpty else {
            let error = NSError(
                domain: "FynoSDK",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                           "workspaceID and/or integrationID cannot be empty. Please check your configuration"]
            )
            FynoLog.error(error.localizedDescription, .general)
            completionHandler(.failure(error))
            return
        }
        
        FynoConfig.configure(baseURL: baseURL, callbackBaseURL: callbackBaseURL)
        
        SQLHelper.shared.updateAllRequestsToNotProcessed()
        
        Utilities.setWSID(WSID: workspaceID)
        Utilities.setintegrationID(integrationID: integrationID)
        Utilities.setVersion(Version: version)
        Utilities.setFynoInitialized()
        
        if !Utilities.getDistinctID().isEmpty &&
            !distinctId.isEmpty &&
            Utilities.getDistinctID() == distinctId {
            completionHandler(.success(true))
            return
        }
        
        let myUUID = UUID()
        var distinctIdToBeSent = "fytp:" + myUUID.uuidString
            
        if !distinctId.isEmpty {
            distinctIdToBeSent = distinctId
        }
        
        if Utilities.getDistinctID().starts(with: "fytp:") &&
            distinctIdToBeSent.starts(with: "fytp:") {
            completionHandler(.success(true))
            return
        }
        
        let payloadInstance = Payload(
            distinctID: distinctIdToBeSent,
            status: 1
        )
        
        Utilities.createUserProfile(payload: payloadInstance) { @Sendable result in
            switch result {
            case .failure(let error):
                completionHandler(.failure(error))
            case .success(let success):
                FynoLog.info("Fyno instance initialized successfully", .general)
                completionHandler(.success(success))
            }
        }
    }

    
    @objc public func setdeviceToken (deviceToken: Data) -> Void {
        let token = deviceToken.map { String(format: "%.2hhx", $0) }.joined()
        FynoLog.sensitive("Registered for remote notifications with token:", token, .general)
        Utilities.setdeviceToken(deviceToken: token)
        Utilities.setDeviceTokenData(deviceTokenData: deviceToken)
    }

    /// The APNs token (or, if none, the FCM token) registered with the SDK, without its prefix; "" if none.
    public func getPushNotificationToken () -> String {
        let apnsToken = Utilities.stripTokenPrefix(Utilities.getAPNsToken())
        return apnsToken.isEmpty ? Utilities.stripTokenPrefix(Utilities.getFCMToken()) : apnsToken
    }
    
    public func registerPush(
        isAPNs: Bool,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [isAPNs] in
            
            @Sendable
            func complete(_ result: Result<Bool, Error>) {
                DispatchQueue.main.async {
                    completionHandler(result)
                }
            }
            
            if let error = Utilities.notReadyError() {
                FynoLog.error(error.localizedDescription, .general)
                complete(.failure(error))
                return
            }
            
            let payloadInstance = Payload(integrationId: Utilities.getintegrationID())
            
            if isAPNs {
                Utilities.setAPNsToken(apnsToken: Utilities.getdeviceToken())
                payloadInstance.pushToken = Utilities.getAPNsToken()
            } else {
                payloadInstance.pushToken = Utilities.getFCMToken()
            }
            
            if Utilities.stripTokenPrefix(payloadInstance.pushToken ?? "").isEmpty {
                let error = NSError(domain: "FynoSDK", code: 1, userInfo: [NSLocalizedDescriptionKey: "Push token not available"])
                FynoLog.error(error.localizedDescription, .general)
                complete(.failure(error))
                return
            }
            
            Utilities.addChannelData(payload: payloadInstance) { result in
                complete(result)
            }
        }
    }

    public func setFCMToken(fcmToken:String){
        Utilities.setFCMToken(fcmToken: fcmToken)
    }
    
    public func registerInapp(integrationID: String, completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void){
        if let error = Utilities.notReadyError() {
            FynoLog.error(error.localizedDescription, .general)
            completionHandler(.failure(error))
            return
        }
        
        if Utilities.getIntegrationIdForInapp() == integrationID + "_" + Utilities.getDistinctID() {
            completionHandler(.success(true))
            return
        }
        
        let payloadInstance: JSON =  [
            "channel": [
                "inapp": [
                    [
                        "token": Utilities.getDistinctID(),
                        "integration_id": integrationID,
                        "status": 1
                    ]
                ]
            ]
        ]
        
        RequestHandler.shared.PerformRequest(url: FynoUtils().getEndpoint(event: "update_channel", profile: Utilities.getDistinctID()), method: "PATCH", payload: payloadInstance){ result in
            switch result {
            case .success(let success):
                Utilities.setIntegrationIdForInapp(integrationIdForInApp: integrationID)
                completionHandler(.success(success))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }
    
    public func identify(
        newDistinctId: String,
        userName: String,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        if let error = Utilities.notReadyError() {
            FynoLog.error(error.localizedDescription, .general)
            completionHandler(.failure(error))
            return
        }
        
        guard !newDistinctId.isEmpty else {
            let error = NSError(domain: "FynoSDK", code: 3, userInfo: [NSLocalizedDescriptionKey: "distinct ID cannot be empty"])
            FynoLog.error(error.localizedDescription, .general)
            completionHandler(.failure(error))
            return
        }
        
        Utilities.mergeUserProfile(
            oldDistinctId: Utilities.getDistinctID(),
            newDistinctId: newDistinctId,
            isForceMerge: false
        ) { @Sendable result in
            switch result {
            case .success:
                FynoLog.info("Merge successful", .general)
                if !userName.isEmpty {
                    Utilities.updateUserName(userName: userName) { @Sendable result in
                        switch result {
                        case .success(let success):
                            completionHandler(.success(success))
                        case .failure(let error):
                            completionHandler(.failure(error))
                        }
                    }
                } else {
                    completionHandler(.success(true))
                }
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }
    
    public func updateName(
        userName: String,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        if let error = Utilities.notReadyError() {
            FynoLog.error(error.localizedDescription, .general)
            completionHandler(.failure(error))
            return
        }
        
        Utilities.updateUserName(userName: userName) { @Sendable result in
            switch result {
            case .success(let success):
                completionHandler(.success(success))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }

    public func mergeProfile(
        oldDistinctId: String,
        newDistinctId: String,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        if !Utilities.isFynoInitialized() {
            let error = NSError(
                domain: "FynoSDK",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "fyno instance not initialized"]
            )
            FynoLog.error(error.localizedDescription, .general)
            completionHandler(.failure(error))
            return
        }
        
        Utilities.mergeUserProfile(
            oldDistinctId: oldDistinctId,
            newDistinctId: newDistinctId,
            isForceMerge: true
        ) { @Sendable result in
            switch result {
            case .success(let success):
                completionHandler(.success(success))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }

    public func updateStatus(
        callbackUrl: String,
        status: String,
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        Utilities.callback(url: callbackUrl, action: status) { @Sendable result in
            switch result {
            case .success(let success):
                completionHandler(.success(success))
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }

    
    public func resetUser(
        completionHandler: @escaping @Sendable (Result<Bool, Error>) -> Void
    ) {
        if let error = Utilities.notReadyError() {
            FynoLog.error(error.localizedDescription, .general)
            completionHandler(.failure(error))
            return
        }
        
        if Utilities.getDistinctID().starts(with: "fytp:") {
            FynoLog.error("Can't reset a temporary profile", .general)
            completionHandler(.success(true))
            return
        }
        
        Utilities.deleteChannelData() { @Sendable result in
            switch result {
            case .success:
                FynoLog.info("Reset: push channel deleted", .general)
                // Completion is reported once, after the new temporary profile is created below.

                let myUUID = UUID()
                let distinctID = "fytp:" + myUUID.uuidString
                let payloadInstance = Payload(distinctID: distinctID)
                
                Utilities.createUserProfile(payload: payloadInstance, forceCreate: true) { @Sendable result in
                    switch result {
                    case .success(let success):
                        FynoLog.info("Reset: new user profile created", .general)
                        Utilities.setDistinctID(distinctID: distinctID)
                        // Separate instances: Payload is a class, and a shared one would make both
                        // requests send whichever token was assigned last.
                        if !Utilities.stripTokenPrefix(Utilities.getAPNsToken()).isEmpty {
                            let apnsPayload = Payload(pushToken: Utilities.getAPNsToken(), integrationId: Utilities.getintegrationID())
                            Utilities.addChannelData(payload: apnsPayload) { @Sendable result in
                                switch result {
                                case .success:
                                    FynoLog.info("Reset: APNs channel added", .general)
                                case .failure(let error):
                                    FynoLog.error("Reset: adding APNs channel failed: \(error.localizedDescription)", .general)
                                }
                            }
                        }
                        
                        if !Utilities.stripTokenPrefix(Utilities.getFCMToken()).isEmpty {
                            let fcmPayload = Payload(pushToken: Utilities.getFCMToken(), integrationId: Utilities.getintegrationID())
                            Utilities.addChannelData(payload: fcmPayload) { @Sendable result in
                                switch result {
                                case .success:
                                    FynoLog.info("Reset: FCM channel added", .general)
                                case .failure(let error):
                                    FynoLog.error("Reset: adding FCM channel failed: \(error.localizedDescription)", .general)
                                }
                            }
                        }
                        completionHandler(.success(success))
                    case .failure(let error):
                        completionHandler(.failure(error))
                    }
                }
            case .failure(let error):
                completionHandler(.failure(error))
            }
        }
    }
    
    public func requestNotificationAuthorization(completionHandler: @escaping (Bool) -> Void) {
        let center = UNUserNotificationCenter.current()
        let completion = Box(completionHandler)
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            
            if !Utilities.getintegrationID().isEmpty {
                self.registerPush(isAPNs: Utilities.getFCMToken().isEmpty) { result in
                    switch result {
                    case .success(let success):
                        FynoLog.info("Push re-registration succeeded: \(success)", .general)
                    case .failure(let error):
                        FynoLog.error("Push re-registration failed: \(error.localizedDescription)", .general)
                    }
                }
            }
            
            completion.value(granted)
        }
    }
    
    @objc public func registerForRemoteNotifications() {
        Task {@MainActor in
            UIApplication.shared.registerForRemoteNotifications()
        }
    }
    
    @objc public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // The notification was received while the app is active. Handle here. 
        // If you want to show the notification while the app is active, call the completion handler with .banner or .list
        completionHandler([.banner, .list, .sound])
    }
          
    /// Receives every SDK log line as `(level, message)`, in addition to the system log.
    /// Useful where Console.app is not available, e.g. to forward Notification Service Extension logs.
    /// Called on arbitrary threads. Pass `nil` to stop.
    @objc public func setLogHandler(_ handler: (@Sendable (String, String) -> Void)?) {
        FynoLog.handler = handler
    }

    @objc public func handleDidReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        FynoLog.info("Service extension: received notification \(request.identifier)")
        guard let bestAttemptContent = (request.content.mutableCopy() as? UNMutableNotificationContent) else{
            FynoLog.error("Service extension: could not copy notification content, delivering it unchanged")
            contentHandler(request.content)
            return
        }
        
        let callbackUrl = Self.callbackURL(from: request.content.userInfo)
        
        if callbackUrl.isEmpty {
            FynoLog.info("Service extension: no callback URL (provider: '\(request.content.userInfo["provider"] as? String ?? "none")'), skipping RECEIVED")
        } else {
            Utilities.callback(url: callbackUrl, action: "RECEIVED"){result in
                switch(result)
                {
                case .success(let success):
                    FynoLog.info("Service extension: RECEIVED callback sent: \(success)")
                case .failure(let failure):
                    FynoLog.error("Service extension: RECEIVED callback failed: \(failure.localizedDescription)")
                }
            }
        }
        
        
        Utilities.addImageAndActionButtons(bestAttemptContent: bestAttemptContent, completion: contentHandler)
    }
            
    @objc public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        var callbackUrl : String = ""
        
        callbackUrl = Self.callbackURL(from: content.userInfo)
        
        var action: String = ""
        var buttonLabel: String? = nil
        var additionalDataString = "{}"
        
        if let additionalData = content.userInfo["extraData"] as? [String: Any] {
            let json = JSON(additionalData)
            if let jsonString = json.rawString() {
                additionalDataString = jsonString
            } else {
                FynoLog.error("Failed to convert extraData to a JSON string")
            }
        } else if let additionalData = content.userInfo["extraData"] as? String, !additionalData.isEmpty {
            // FCM delivers extraData as a JSON string.
            additionalDataString = additionalData
        } else {
            FynoLog.info("extraData is missing")
        }
        
        if response.actionIdentifier == UNNotificationDismissActionIdentifier || response.actionIdentifier == "DECLINE_ACTION"{
            // The user dismissed the notification.
            FynoLog.info("Notification dismissed")
            NotificationCenter.default.post(name: NSNotification.Name("onNotificationDismissed"), object: additionalDataString)
            action = "DISMISSED"
        } else {
            FynoLog.info("Notification clicked (action: '\(response.actionIdentifier)')")
            NotificationCenter.default.post(name: NSNotification.Name("onNotificationClicked"), object: additionalDataString)
            action = "CLICKED"
            if response.actionIdentifier != UNNotificationDefaultActionIdentifier {
                buttonLabel = Utilities.actionButtonTitle(for: response.actionIdentifier, in: content.userInfo)
            }
        }
        
        if !callbackUrl.isEmpty
        {
            Utilities.callback(url: callbackUrl, action: action, buttonLabel: buttonLabel){ [action] result in
                switch(result)
                {
                case .success(let success):
                    FynoLog.info("Notification \(action) callback sent: \(success)")
                case .failure(let failure):
                    FynoLog.error("Notification \(action) callback failed: \(failure.localizedDescription)")
                }
            }
        }
        
        // To call URL on notification click
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            if let destinationURLString = content.userInfo["destination_url"] as? String {
                guard let url = URL(string: destinationURLString) else {
                    completionHandler()
                    return
                }
                
                Task{@MainActor in
                    UIApplication.shared.open(url) { (result) in
                        if result {
                            FynoLog.info("Opened deep link")
                        }
                    }
                }
            }
        }
        
        // To call URL on button click
        if response.actionIdentifier != UNNotificationDismissActionIdentifier &&
           response.actionIdentifier != "DECLINE_ACTION" &&
            response.actionIdentifier != UNNotificationDefaultActionIdentifier {
            guard let url = URL(string: response.actionIdentifier) else {
                completionHandler()
                return
            }
            
            Task{@MainActor in
                UIApplication.shared.open(url)
            }
        }
        
        completionHandler()
    }
    
    /// Fyno delivery-callback URL from a notification payload. APNs sends `extraData` as an object,
    /// FCM as a JSON string; anything else (including non-Fyno pushes) yields "".
    static func callbackURL(from userInfo: [AnyHashable: Any]) -> String {
        switch userInfo["provider"] as? String {
        case "fcm":
            guard let extraData = userInfo["extraData"] as? String else { return "" }
            return JSON(parseJSON: extraData)["callback"].stringValue
        case "apns":
            guard let extraData = userInfo["extraData"] as? [String: Any] else { return "" }
            return extraData["callback"] as? String ?? ""
        default:
            return ""
        }
    }
    
    public func handleNotification(userInfo: [AnyHashable: Any], completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        guard let aps = userInfo["aps"] as? [String: AnyObject] else {
            completionHandler([])
            return
        }
        FynoLog.info("handleNotification: received notification")
        
        let content = UNMutableNotificationContent()
        
        if let alert = aps["alert"] as? [String: Any] {
            content.title = alert["title"] as? String ?? ""
            content.subtitle = alert["subtitle"] as? String ?? ""
            content.body = alert["body"] as? String ?? ""
        }
        
        if let badge = aps["badge"] as? NSNumber {
            content.badge = badge
        }
        
        if let sound = aps["sound"] as? String {
            content.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: sound))
        }
        
        if let attachments = aps["attachments"] as? [[String: Any]] {
            var unAttachments: [UNNotificationAttachment] = []
            
            for attachment in attachments {
                guard let identifier = attachment["identifier"] as? String,
                      let url = attachment["url"] as? String,
                      let fileURL = URL(string: url),
                      let type = attachment["type"] as? String else { continue }
                
                if ["image", "icon"].contains(type) {
                    do {
                        FynoLog.info("handleNotification: image attachment found")
                        let options: [String: Any]?
                        if type == "icon" {
                            options = [UNNotificationAttachmentOptionsThumbnailHiddenKey: true]
                        } else {
                            options = nil
                        }
                        
                        let unAttachment = try UNNotificationAttachment(identifier: identifier, url: fileURL, options: options)
                        unAttachments.append(unAttachment)
                    } catch {
                        FynoLog.error("handleNotification: could not create attachment: \(error.localizedDescription)")
                    }
                }
            }
            content.attachments = unAttachments
        }
        completionHandler([.banner, .sound])
    }
}
