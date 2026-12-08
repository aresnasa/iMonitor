#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// CGDisplayCreateImage, isolated behind the Objective-C boundary so its SDK
/// availability warning stays out of the Swift build. The API is deprecated in
/// macOS 14 and marked obsoleted in macOS 15 for new deployment targets;
/// iMonitor still targets macOS 12, where it remains available (verified on
/// macOS 27, which backs it with the same window-server capture). If the
/// deployment target ever moves to 15+, replace this shim with
/// ScreenCaptureKit. Capture still goes through TCC's Screen Recording check.
CGImageRef _Nullable IMDisplayCreateImage(CGDirectDisplayID displayID)
    CF_RETURNS_RETAINED;

/// Captures the display content *below* one window, used by GIF recording so
/// the red recording frame and its stop panel stay out of the saved frames.
/// Falls back to the plain display capture when the window is not on screen.
CGImageRef _Nullable IMDisplayCreateImageBelowWindow(
    CGDirectDisplayID displayID, CGWindowID windowID) CF_RETURNS_RETAINED;

NS_ASSUME_NONNULL_END
