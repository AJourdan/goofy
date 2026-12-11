import WebKit

/// WKUserContentController keeps a strong reference to its message handlers,
/// and the view controller owns the web view that owns the content controller.
/// Registering the view controller directly would keep it alive forever; this
/// forwards messages without holding on to it.
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
