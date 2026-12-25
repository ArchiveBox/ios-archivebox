#if os(macOS)
import AppKit
import WebKit

/// WebKit searches the rendered document, including embedded frames. AppKit
/// supplies the accessible find bar and keeps it outside the page viewport.
@MainActor public final class BrowserScrollView: NSScrollView {
    public let finder = NSTextFinder()

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Add URLs puts the browser and the native guide in a second scroll
        // view. Its rubber band can pull the entire web header off the top.
        if window != nil { enclosingScrollView?.verticalScrollElasticity = .none }
    }

    public func display(_ page: WKWebView) {
        guard documentView !== page else { return }
        if isFindBarVisible { finder.performAction(.hideFindInterface) }
        drawsBackground = false
        page.frame = contentView.bounds
        page.autoresizingMask = [.width, .height]
        documentView = page
        finder.client = page
        finder.findBarContainer = self
        finder.isIncrementalSearchingEnabled = true
    }

    // Accept the Windows shortcut alongside the standard Mac Find menu.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control,
           event.charactersIgnoringModifiers == "f", !isHiddenOrHasHiddenAncestor {
            finder.performAction(.showFindInterface)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
#endif
