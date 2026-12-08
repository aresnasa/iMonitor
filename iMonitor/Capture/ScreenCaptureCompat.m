#import "ScreenCaptureCompat.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

CGImageRef IMDisplayCreateImage(CGDirectDisplayID displayID) {
    return CGDisplayCreateImage(displayID);
}

CGImageRef IMDisplayCreateImageBelowWindow(
    CGDirectDisplayID displayID, CGWindowID windowID
) {
    if (windowID == 0) {
        return CGDisplayCreateImage(displayID);
    }
    CGRect bounds = CGDisplayBounds(displayID);
    CGImageRef image = CGWindowListCreateImage(
        bounds,
        kCGWindowListOptionOnScreenBelowWindow,
        windowID,
        kCGWindowImageBestResolution | kCGWindowImageBoundsIgnoreFraming);
    return image ? image : CGDisplayCreateImage(displayID);
}

#pragma clang diagnostic pop
