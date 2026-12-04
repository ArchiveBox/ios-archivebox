import AppKit
import ScreenCaptureKit

func fail(_ message: String) -> Never { fputs(message + "\n", stderr); exit(1) }
let application = NSApplication.shared
// ScreenCaptureKit retains this property unsafely across its asynchronous call.
let transparentBackground = CGColor(gray: 0, alpha: 0)
application.setActivationPolicy(.prohibited)
guard CommandLine.arguments.count == 2 else { fail("Usage: capture-mac-window OUTPUT.png") }

Task { @MainActor in
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == "io.archivebox.ArchiveBox" && $0.frame.width >= 500
        }.sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }
        // SwiftUI sheets appear as additional windows. The app has one Window
        // scene; capture its larger parent, including its attached sheet.
        guard let window = windows.first else { fail("Expected a visible ArchiveBox window") }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(window.frame.width * CGFloat(filter.pointPixelScale))
        configuration.height = Int(window.frame.height * CGFloat(filter.pointPixelScale))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.includeChildWindows = true
        // WindowServer owns the rounded window shape. Preserve its transparency;
        // flattening it against the default black background corrupts the corners.
        configuration.shouldBeOpaque = false
        configuration.backgroundColor = transparentBackground
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let bitmap = NSBitmapImageRep(cgImage: image)
        for (x, y) in [(0, 0), (image.width - 1, 0), (0, image.height - 1), (image.width - 1, image.height - 1)] {
            guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent < 0.01 else {
                fail("Window capture lost corner transparency")
            }
        }
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fail("PNG encoding failed") }
        try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
        print("Captured native ArchiveBox window: \(image.width) × \(image.height), transparent corners")
        exit(0)
    } catch { fail("Native window capture failed: \(error)") }
}
application.run()
