#!/usr/bin/env swift
import AppKit
import ScreenCaptureKit

// Capture only the real companion window, even when another app covers it.
// Navigation stays in Computer Use; this command never sends UI input.
func fail(_ message: String) -> Never { fputs(message + "\n", stderr); exit(1) }

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
guard CGPreflightScreenCaptureAccess() else { fail("Screen Recording permission is required for window capture.") }
guard let server = NSRunningApplication.runningApplications(withBundleIdentifier: "io.archivebox.Server").first else {
    fail("ArchiveBox Server must be running.")
}
let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 1, args[0].hasSuffix(".png") else { fail("Usage: capture-server-window.swift OUTPUT.png") }
Task { @MainActor in
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let candidates = content.windows.filter { $0.owningApplication?.processID == server.processIdentifier && $0.title == "ArchiveBox Server" && $0.frame.width >= 820 }
        guard candidates.count == 1, let target = candidates.first else { fail("Expected one Server window.") }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(target.frame.width * 2)
        configuration.height = Int(target.frame.height * 2)
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: configuration)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { fail("PNG encoding failed.") }
        try png.write(to: URL(fileURLWithPath: args[0]), options: .atomic)
        print("Captured Server window without activating it:", args[0])
        exit(0)
    } catch { fail("Window capture failed: \(error)") }
}
app.run()
