# Fyno iOS SDK

Fyno's iOS Push Notification SDK offers a comprehensive set of notification features within your app. It's designed to efficiently deliver messages, ensuring optimal performance and user experience.

## Prerequisites

In order to get started, there are a few prerequisites that needs to be in place:

1. **Fyno account:** A valid Fyno workspace with at least one active API Key. For more info, refer [Workspace Docs](https://docs.fyno.io/docs/workspace-settings).
2. **Configuration:** Configure your Fyno Push provider in [Fyno App](https://app.fyno.io/integrations).
3. **Swift iOS application:** A working Swift iOS application in which you want to integrate the SDK.
4. **Apple developer account:** Required details are mentioned in [APNs Docs](https://docs.fyno.io/docs/push-apns).

## SDK Setup to enable Push Notifications

### Step 1: Install the SDK

#### Swift Package Manager (recommended)

> Requires Xcode 16 or later (Swift 6 toolchain). Minimum deployment target: iOS 15.

1. In Xcode, go to **File** > **Add Package Dependencies…**
2. Enter `https://github.com/fynoio/ios-sdk` in the search box.
3. Choose **Up to Next Major Version** starting from `4.1.0`, then click **Add Package**.
4. Add the **fyno** product to your **app target**. Xcode sets it to **Embed & Sign** (it is a dynamic framework).

If your project is itself a Swift package, add the dependency in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/fynoio/ios-sdk", from: "4.1.0")
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [.product(name: "fyno", package: "ios-sdk")]
    )
]
```

Then import the SDK with:

```swift
import fyno
```

> `import fyno_push_ios` (the CocoaPods module name) also works over SPM, so existing code compiles unchanged.

#### CocoaPods (maintenance only)

> ⚠️ CocoaPods trunk becomes read-only on **December 2, 2026**. Versions already published keep installing, but **new SDK releases after that date are only published through Swift Package Manager**. New integrations should use SPM.

```ruby
target 'MyApp' do
  pod 'fyno-push-ios', '~> 4.1'
end
```

Run `pod install`, then import the SDK with `import fyno_push_ios`.

#### Migrating from CocoaPods to SPM

1. Remove `pod 'fyno-push-ios'` from your `Podfile` and run `pod install` (or `pod deintegrate` if it was your only pod).
2. Add the package as described above. Add the **fyno** product to the app target (**Embed & Sign**) and to the Notification Service Extension target (**Do Not Embed**), see Step 3.
3. No code changes are needed. `import fyno_push_ios` keeps working; you can switch to `import fyno` whenever convenient.
4. Clean the build folder (**Product** > **Clean Build Folder**) before building.

The public API is unchanged between the two distribution methods.

### Step 2: Add Required Capabilities
1. Inside Targets select signing and capabilities.
2. Click on +capabilities and add Push Notifications and Background Modes capabilities to your application.

![alt text](assets/APNS1.jpeg)

![alt text](assets/APNS2.jpeg)

3. In Background Modes, select Remote Notifications option. We use background notifications to receive delivery reports when your app is in quit and background state. Refer [doc](https://developer.apple.com/documentation/usernotifications/setting_up_a_remote_notification_server/pushing_background_updates_to_your_app) to know more about background notifications.

![alt text](assets/APNS3.png)

### Step 3: Add Notification Service Extension to your application

1. In Xcode go to **File** > **New** > **Target**.
2. Select `Notification Service Extension` from the template list.
3. Then in Next popup give it any product name, select your team, select swift language and click finish.

![alt text](assets/APNS4.png)

![alt text](assets/APNS5.png)

4. After clicking on "Finish", a folder will be created with your given product name. Replace the contents of the **NotificationService.swift** file with the below code.

```
import UserNotifications
import UIKit
import fyno

class NotificationService: UNNotificationServiceExtension {
    var contentHandler: ((UNNotificationContent) -> Void)?
    var bestAttemptContent: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        fyno.app.handleDidReceive(request, withContentHandler: contentHandler)
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler = contentHandler, let bestAttemptContent =  bestAttemptContent {
            contentHandler(bestAttemptContent)
        }
    }
}
```

5. In order for the **Notification Service Extension** to be able to access the fyno SDK, you will have to import it by following the below steps:

![alt text](assets/APNS6.png)

![alt text](assets/APNS7.png)

Search for `https://github.com/fynoio/ios-sdk` in the text box. Select and add the package named **ios-sdk**. (If you already added the package in Step 1, just add the **fyno** product to the extension target under **General** > **Frameworks and Libraries**.)

![alt text](assets/APNS8.png)

Select the Target as the Notification Service Extension you had created and click on `Add Package`.

> In the Notification Service Extension target, set the **fyno** framework to **Do Not Embed**. The framework is embedded once in the app and the extension loads it from there (the extension's *Runpath Search Paths* must include `@executable_path/../../Frameworks`, which is the Xcode template default). Embedding it in the extension too causes App Store validation errors.

![alt text](assets/APNS9.png)

### Step 4: Register for push notification in AppDelegate.swift file

1. Add the below code in your **AppDelegate.swift** file.

> 🚧 Add the FCM integration code if you want to use FCM in iOS (we recommend to register with APNs)

```
// without FCM

import Foundation
import UIKit
import fyno

class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate  {
    let fynosdk  =  fyno.app

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
       UNUserNotificationCenter.current().delegate = fynosdk
       
       self.fynosdk.registerForRemoteNotifications()
       fynosdk.requestNotificationAuthorization{ _ in}
       
       return true
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("Failed to register for remote notifications: \(error.localizedDescription)")
    }
    
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        // Send the device token to fynoServer
        fynosdk.setdeviceToken(deviceToken: deviceToken)
    }
}
```

```
// with FCM

import Foundation
import UIKit
import fyno

// imports required for FCM integration
import FirebaseCore
import FirebaseMessaging

class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate  {
    let fynosdk  =  fyno.app

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
       UNUserNotificationCenter.current().delegate = fynosdk

        self.fynosdk.registerForRemoteNotifications()

        FirebaseApp.configure() // add only if FCM has been integrated
        
        fynosdk.requestNotificationAuthorization{ _ in}        
        return true
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("Failed to register for remote notifications: \(error.localizedDescription)")
    }
    
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        // Send the device token to fynoServer
        fynosdk.setdeviceToken(deviceToken: deviceToken)

        Messaging.messaging().apnsToken = deviceToken // add only if FCM has been integrated
    }
}
```

> 👍 You have successfully configured the iOS SDK for receiving push notifications.

## Usage

### Initialising the SDK (should be called on app launch)

- Workspace ID(Mandatory) - Fyno's unique workspace ID, which you will see at the top of the **Workspace Settings** page.
- Integration ID(Mandatory) - The ID of the push integration created in [Fyno Integrations](https://app.fyno.io/integrations).
- Distinct ID(Optional) - Unique identifier for your user (An [uuid](https://en.wikipedia.org/wiki/Universally_unique_identifier) is automatically generated if no value is passed).
- Version(Optional) - Indicates the environment in which the user has to be created. Could be either **test** or **live**. (Default value is "live").
- Base URL(Optional) - Base URL used for all profile, event and token calls, including the API version path (Default value is `https://api.fyno.io/v2`). See [Custom base URLs](#custom-base-urls).
- Callback Base URL(Optional) - Base URL used for notification delivery callbacks (Default: the callback URL received in the notification is used as is).

```Text swift
fyno.app.initializeApp(
    workspaceID: workspaceId,
    integrationID: integrationId,
    distinctId: userId,
    version: version,
    baseURL: "https://api.fyno.io/v2",      // optional
    callbackBaseURL: nil                     // optional
){
    initResult in
    switch initResult {
    case .success(_):
        print("Initialization successful")
    case .failure(let error):
        print(error)
    }
}
```

### Custom base URLs

Use this to route SDK traffic through your own proxy or to a different Fyno region. Both values must be `http(s)` URLs. Invalid values are ignored and Fyno's defaults are used.

There are two ways to set them. The order of precedence is: `initializeApp` parameters, then Info.plist, then Fyno's defaults.

1. Pass `baseURL` and `callbackBaseURL` to `initializeApp` (shown above).
2. Add these keys to `Info.plist`:

```xml
<key>FynoBaseURL</key>
<string>https://api.example.com/fyno/v2</string>
<key>FynoCallbackBaseURL</key>
<string>https://api.example.com/fyno-callback</string>
```

> 📘 Add the Info.plist keys to your **Notification Service Extension** target as well. The extension runs in a separate process and does not call `initializeApp`, so it reads only its own Info.plist. Without the keys there, the "received" callback is sent to Fyno's default callback URL.

For callbacks, the scheme, host and port of the callback URL received in the notification are replaced with those of `callbackBaseURL`. Any path in `callbackBaseURL` is prepended to the original path. If `callbackBaseURL` shares a host with `baseURL`, give them different path prefixes so the SDK can tell them apart.

### Identifying the User (should be called when you want to update previously created distinct ID or user name)

- Distinct ID(Mandatory) - The distinct ID you want to identify the user with.
- User Name(Optional) - The name you want to assign to the user.

```Text swift
fyno.app.identify(newDistinctId: distinctID, userName: userName) { identifyResult in
    switch identifyResult{
    case .success(_):
        print("Identify successful")
    case .failure(let error):
        print(error)
    }
}
```

### Registering Push Notifications with APNs or Google FCM

- isAPNs(Mandatory) - Use **true** if [APNs](https://docs.fyno.io/docs/push-apns) is configured, **false** if [Google FCM](https://docs.fyno.io/docs/push-fcm) is configured in the integration.

```Text swift
fyno.app.registerPush(isAPNs: isAPNs){
    registerPushResult in
    switch registerPushResult{
    case .success(_):
        print("registerPush successful")
    case .failure(let error):
        print(error)
    }
}
```

### Merging User Profiles

- Old Distinct ID(Mandatory).
- New Distinct ID(Mandatory).

```Text swift
fyno.app.mergeProfile(oldDistinctId: oldDistinctId, newDistinctId: newDistinctId){
    mergeResult in
    switch mergeResult{
    case .success(_):
        print("mergeProfile successful")
    case .failure(let error):
        print(error)
    }
}
```

### Updating Message Status

- Callback URL(Mandatory) - You can get the Callback URL from the notification additional payload if the notification was triggered from Fyno.
- Status(Mandatory) - The status of the notification (one of **RECEIVED**, **CLICKED** or **DISMISSED**).

```Text swift
fyno.app.updateStatus(callbackUrl: callbackUrl, status: status){
    updateStatusResult in
    switch updateStatusResult{
    case .success(_):
        print("updateStatus successful")
    case .failure(let error):
        print(error)
    }
}
```

### Resetting User Information (You can call this function when user logs out from your application)

```Text swift
fyno.app.resetUser() {
    resetUserResult in
    switch resetUserResult{
    case .success(_):
        print("resetUser successful")
    case .failure(let error):
        print(error)
    }
}
```
