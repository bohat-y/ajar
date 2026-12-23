import AppKit
import Metal
import ScreenCaptureKit
print("Metal", MTLCreateSystemDefaultDevice()?.name ?? "unavailable")
print("capture preflight", CGPreflightScreenCaptureAccess())
print("main", CGMainDisplayID(), "bounds", CGDisplayBounds(CGMainDisplayID()))
for screen in NSScreen.screens {
    let id = (screen.deviceDescription[.init("NSScreenNumber")] as! NSNumber).uint32Value
    print(id, screen.frame, screen.backingScaleFactor, CGDisplayBounds(id),
          CGDisplayCopyDisplayMode(id)?.pixelWidth ?? 0, CGDisplayCopyDisplayMode(id)?.pixelHeight ?? 0)
}
