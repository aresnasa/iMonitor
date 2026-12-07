#import "ScreenCaptureCompat.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

CGImageRef IMDisplayCreateImage(CGDirectDisplayID displayID) {
    return CGDisplayCreateImage(displayID);
}

#pragma clang diagnostic pop
