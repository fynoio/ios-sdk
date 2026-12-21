// Compatibility module for Swift Package Manager.
//
// With CocoaPods the SDK is imported as `fyno_push_ios` (derived from the pod name
// `fyno-push-ios`); with SPM the SDK module is `fyno`. Re-exporting `fyno` here lets
// existing code, including the React Native and Flutter bridges, keep using
// `import fyno_push_ios` after switching to SPM.
@_exported import fyno
