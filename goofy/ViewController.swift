//
//  ViewController.swift
//  goofy
//
//  Created by Daniel Büchele on 02/01/2026.
//

import AVFoundation
import Cocoa
import Network
import UserNotifications
import WebKit

class ViewController: NSViewController {

    private var webView: GoofyWebView!
    private let messageHandlerName = "goofy"

    // Zoom properties
    private static let zoomKey = "WebViewZoomLevel"
    private var zoomLevel: CGFloat {
        get {
            let stored = UserDefaults.standard.double(forKey: Self.zoomKey)
            return stored == 0 ? 1.0 : CGFloat(stored)
        }
        set {
            let clamped = min(max(newValue, 0.5), 3.0)
            UserDefaults.standard.set(Double(clamped), forKey: Self.zoomKey)
            webView.pageZoom = clamped
            syncZoomToPage()
        }
    }

    /// content.js keeps page controls out from under the traffic light
    /// buttons; it needs the zoom level to know where they are in page pixels.
    private func syncZoomToPage() {
        let script = "window.__GOOFY?.setZoom(\(Double(webView.pageZoom)));"
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
    }

    // Periodic reload properties
    private let reloadInterval: TimeInterval = 3 * 60 * 60  // 3 hours
    private var reloadPending = false
    private var reloadTimer: Timer?
    private var networkMonitor: NWPathMonitor?
    private var wasNetworkConnected = true
    private var windowConfigured = false
    private var isAuthenticated = false
    private var safariLoginController: SafariLoginController?

    // Keep-alive: WebKit can suspend a hidden window's page entirely, which
    // stalls Messenger's live connection. A call into the page from a native
    // timer (which WebKit doesn't throttle) keeps it running and re-scans
    // the thread list in case the observer missed something.
    private let keepAliveInterval: TimeInterval = 15
    private var keepAliveTimer: Timer?

    // Reload when coming back after a long time away, so chat previews that
    // Facebook stopped updating in the background are fresh again.
    private let staleAfterInactive: TimeInterval = 30 * 60
    private var resignedActiveAt: Date?

    // Where each in-progress download is being saved
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]

    // Loading screen and error banner
    private var loadingView: MessengerLoadingView!
    private var errorBanner: NSStackView!
    private var errorLabel: NSTextField!
    private var loadingTimeout: DispatchWorkItem?
    private var loginCancelled = false

    // Automatic recovery when Messenger fails to load or its web process
    // crashes: retry after 1, 2 and 4 seconds, then ask the user.
    private let maxRecoveryAttempts = 3
    private var recoveryAttempts = 0
    private var recoveryWork: DispatchWorkItem?

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        setupWebView()
        setupLoadingView()
        setupErrorBanner()
        setupNotifications()
        loadMessenger()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if !windowConfigured {
            configureWindow()
            setupPeriodicReload()
            setupKeepAlive()
            checkNotificationSettings()
            windowConfigured = true
        }
    }

    deinit {
        reloadTimer?.invalidate()
        keepAliveTimer?.invalidate()
        networkMonitor?.cancel()
        NotificationCenter.default.removeObserver(self)
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: messageHandlerName, contentWorld: .defaultClient)
    }

    // MARK: - WebView Setup

    private func setupWebView() {
        let configuration = WKWebViewConfiguration()
        configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")

        // Closing the window only hides it. Without this, WebKit throttles or
        // suspends the hidden page's JavaScript, so new-message detection and
        // badge updates silently stop after a while.
        configuration.preferences.inactiveSchedulingPolicy = .none

        let userContentController = WKUserContentController()

        // Use .defaultClient world to isolate our code from the page's JS
        userContentController.add(
            WeakScriptMessageHandler(self), contentWorld: .defaultClient, name: messageHandlerName)

        // Inject style.css at document start (before page renders)
        if let cssURL = Bundle.main.url(forResource: "style", withExtension: "css"),
            let cssContent = try? String(contentsOf: cssURL, encoding: .utf8)
        {
            let escapedCSS = cssContent
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "`", with: "\\`")
                .replacingOccurrences(of: "$", with: "\\$")
            let cssScript = WKUserScript(
                source: """
                    (function() {
                        const style = document.createElement('style');
                        style.textContent = `\(escapedCSS)`;
                        (document.head || document.documentElement).appendChild(style);
                    })();
                    """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true,
                in: .page
            )
            userContentController.addUserScript(cssScript)
        }

        // Inject page.js at document start, in the page's own world, so it can
        // adjust browser APIs before Facebook's code runs
        if let pageURL = Bundle.main.url(forResource: "page", withExtension: "js"),
            let pageContent = try? String(contentsOf: pageURL, encoding: .utf8)
        {
            userContentController.addUserScript(
                WKUserScript(
                    source: pageContent,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true,
                    in: .page
                ))
        }

        // Inject content.js at document end
        if let scriptURL = Bundle.main.url(forResource: "content", withExtension: "js"),
            let scriptContent = try? String(contentsOf: scriptURL, encoding: .utf8)
        {
            let userScript = WKUserScript(
                source: scriptContent,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: .defaultClient
            )
            userContentController.addUserScript(userScript)
        }

        configuration.userContentController = userContentController

        // Create WebView
        webView = GoofyWebView(frame: view.bounds, configuration: configuration)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.downloadDelegate = self

        webView.allowsBackForwardNavigationGestures = true
        webView.underPageBackgroundColor = .windowBackgroundColor

        // Set custom user agent to appear as Safari
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let osVersionString =
            "\(osVersion.majorVersion)_\(osVersion.minorVersion)_\(osVersion.patchVersion)"
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X \(osVersionString)) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

        webView.pageZoom = zoomLevel

        view.addSubview(webView)

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func configureWindow() {
        guard let window = view.window else { return }

        // Set minimum window size
        window.minSize = NSSize(width: 400, height: 600)

        // On first launch, no saved frame exists — set default size
        if UserDefaults.standard.string(forKey: "NSWindow Frame MainWindow") == nil {
            window.setContentSize(NSSize(width: 1200, height: 800))
            window.center()
        }

        // Make window resizable
        window.styleMask.insert(.resizable)

        // Full-size content view with transparent titlebar for inset traffic lights
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden

        // Add toolbar for inset traffic light style and window corner radius
        let toolbar = NSToolbar(identifier: "MainToolbar")
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        // Set background color for window and titlebar (light grey in light
        // mode, system window background in dark mode)
        window.backgroundColor = NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
                return .windowBackgroundColor
            }
            return NSColor(red: 245 / 255, green: 245 / 255, blue: 245 / 255, alpha: 1.0)
        }
    }

    // MARK: - Loading Screen, Errors and Recovery

    private func setupLoadingView() {
        loadingView = MessengerLoadingView(frame: .zero)
        loadingView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingView)
        NSLayoutConstraint.activate([
            loadingView.topAnchor.constraint(equalTo: view.topAnchor),
            loadingView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            loadingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            loadingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    private func showLoading() {
        loadingView.isHidden = false
        // Never leave the spinner up for good: if Facebook changed its page so
        // Goofy can't tell when it's ready, show the page anyway.
        loadingTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in self?.hideLoading() }
        loadingTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
    }

    private func hideLoading() {
        loadingTimeout?.cancel()
        loadingTimeout = nil
        loadingView.isHidden = true
    }

    private func setupErrorBanner() {
        errorLabel = NSTextField(wrappingLabelWithString: "")
        let retryButton = NSButton(title: "Retry", target: self, action: #selector(retryLoading))
        errorBanner = NSStackView(views: [errorLabel, retryButton])
        errorBanner.orientation = .horizontal
        errorBanner.spacing = 12
        errorBanner.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        errorBanner.wantsLayer = true
        errorBanner.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        errorBanner.layer?.cornerRadius = 10
        errorBanner.translatesAutoresizingMaskIntoConstraints = false
        errorBanner.isHidden = true
        view.addSubview(errorBanner)
        NSLayoutConstraint.activate([
            errorBanner.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            errorBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            errorBanner.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
        ])
    }

    private func showLoadError(_ message: String?) {
        errorLabel.stringValue = message ?? ""
        errorBanner.isHidden = message == nil
    }

    @objc private func retryLoading() {
        recoveryWork?.cancel()
        recoveryWork = nil
        recoveryAttempts = 0
        showLoadError(nil)
        if loginCancelled {
            loginWithSafari(nil)
        } else {
            loadMessenger()
        }
    }

    private func recover(reason: String) {
        guard safariLoginController == nil, recoveryWork == nil else { return }
        guard recoveryAttempts < maxRecoveryAttempts else {
            hideLoading()
            showLoadError("\(reason) Click Retry to try again.")
            return
        }
        let delay = pow(2, Double(recoveryAttempts))
        recoveryAttempts += 1
        print("\(reason) Retrying in \(Int(delay))s")
        showLoadError("Reconnecting to Messenger…")
        let work = DispatchWorkItem { [weak self] in
            self?.recoveryWork = nil
            self?.loadMessenger()
        }
        recoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func loadMessenger() {
        guard let url = URL(string: "https://www.facebook.com/messages/") else { return }
        let request = URLRequest(url: url)
        webView.load(request)
    }

    // MARK: - Periodic Reload

    private func setupPeriodicReload() {
        // Observer for when app goes to background - handles pending reloads
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )

        // Re-check unread state whenever the app comes to the foreground, so the
        // badge never stays stale after messages were read
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )

        // Observer for system wake from sleep
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: NSWorkspace.shared
        )

        // Timer that fires every 4 hours
        reloadTimer = Timer.scheduledTimer(
            withTimeInterval: reloadInterval,
            repeats: true
        ) { [weak self] _ in
            self?.timerFired()
        }

        // Network connectivity monitor
        setupNetworkMonitor()
    }

    private func setupKeepAlive() {
        keepAliveTimer = Timer.scheduledTimer(
            withTimeInterval: keepAliveInterval,
            repeats: true
        ) { [weak self] _ in
            self?.webView.evaluateJavaScript(
                "window.__GOOFY?.keepAlive();", in: nil, in: .defaultClient
            ) { result in
                if case .failure(let error) = result {
                    print("Keep-alive failed: \(error)")
                }
            }
        }
    }

    private func setupNetworkMonitor() {
        networkMonitor = NWPathMonitor()
        networkMonitor?.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.handleNetworkChange(path)
            }
        }
        networkMonitor?.start(queue: DispatchQueue(label: "NetworkMonitor"))
    }

    private func timerFired() {
        if NSApplication.shared.isActive {
            // App is in foreground - defer reload
            reloadPending = true
            print("Reload deferred - app is in foreground")
        } else {
            // App is in background - reload now
            performReload()
        }
    }

    @objc private func systemDidWake(_ notification: Notification) {
        print("System woke from sleep - reloading")
        performReload()
    }

    private func handleNetworkChange(_ path: NWPath) {
        let isConnected = path.status == .satisfied

        // Reload when connection is restored after being disconnected
        if !wasNetworkConnected && isConnected {
            print("Network connection restored - reloading")
            recoveryAttempts = 0
            showLoadError(nil)
            performReload()
        }

        wasNetworkConnected = isConnected
    }

    private func performReload() {
        reloadPending = false
        webView.reload()
        print("Reload performed")
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        resignedActiveAt = Date()
        if reloadPending {
            performReload()
        }
    }

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        // Back after a long time away: Facebook may have stopped updating
        // chat previews in the background, so start from a fresh page.
        if let since = resignedActiveAt,
            Date().timeIntervalSince(since) >= staleAfterInactive
        {
            resignedActiveAt = nil
            print("Inactive for \(Int(Date().timeIntervalSince(since)))s - reloading")
            performReload()
            return
        }
        resignedActiveAt = nil

        webView.evaluateJavaScript("window.__GOOFY?.refresh();", in: nil, in: .defaultClient) {
            result in
            if case .failure(let error) = result {
                print("Failed to refresh unread state: \(error)")
            }
        }
    }

    // MARK: - Window Actions (forwarded to window)

    @IBAction func performMiniaturize(_ sender: Any?) {
        view.window?.performMiniaturize(sender)
    }

    @IBAction func performZoom(_ sender: Any?) {
        view.window?.performZoom(sender)
    }

    // MARK: - Zoom Actions

    @IBAction func zoomIn(_ sender: Any?) {
        zoomLevel += 0.1
    }

    @IBAction func zoomOut(_ sender: Any?) {
        zoomLevel -= 0.1
    }

    @IBAction func resetZoom(_ sender: Any?) {
        zoomLevel = 1.0
    }

    // MARK: - Reload Action (CMD+R)

    @IBAction func reloadPage(_ sender: Any?) {
        loadMessenger()
    }

    // MARK: - New Message Action (CMD+N)

    @IBAction func newMessage(_ sender: Any?) {
        let script = "window.__GOOFY.newMessage();"
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
            if case .failure(let error) = result {
                print("Failed to trigger new message: \(error)")
            }
        }
    }

    // MARK: - Search Action (CMD+F)

    @IBAction func focusSearch(_ sender: Any?) {
        let script = "window.__GOOFY.focusSearch();"
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
            if case .failure(let error) = result {
                print("Failed to focus search: \(error)")
            }
        }
    }

    // MARK: - Login with Safari Action

    @IBAction func loginWithSafari(_ sender: Any?) {
        guard safariLoginController == nil else { return }
        recoveryWork?.cancel()
        recoveryWork = nil
        view.window?.orderOut(nil)
        let controller = SafariLoginController()
        safariLoginController = controller
        controller.startLogin { [weak self] success in
            guard let self else { return }
            self.safariLoginController = nil
            if success {
                self.loginCancelled = false
                self.isAuthenticated = true
                self.showLoadError(nil)
                self.loadMessenger()
            } else {
                // Closing the login window used to leave Goofy with no
                // window at all; bring it back with a way to try again.
                self.loginCancelled = true
                self.hideLoading()
                self.showLoadError("Sign-in was cancelled. Click Retry to sign in.")
            }
            self.view.window?.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: - Log Out Action

    @IBAction func logOut(_ sender: Any?) {
        isAuthenticated = false
        updateBadge(count: 0)
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        let dataStore = WKWebsiteDataStore.default()
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()

        dataStore.fetchDataRecords(ofTypes: dataTypes) { records in
            let messengerRecords = records.filter { record in
                record.displayName.contains("messenger.com")
                    || record.displayName.contains("facebook.com")
            }
            dataStore.removeData(ofTypes: dataTypes, for: messengerRecords) {
                DispatchQueue.main.async {
                    self.loadMessenger()
                }
            }
        }
    }

    // MARK: - Notifications Setup

    private func setupNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        // Request permission
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error = error {
                print("Notification authorization error: \(error)")
            }
            print("Notification permission granted: \(granted)")
        }
    }

    /// If macOS is set to not show Goofy's banners (permission denied, or the
    /// alert style set to "None"), messages only show up as the Dock badge and
    /// it looks like notifications are broken. Explain once and offer a
    /// shortcut to the right settings page.
    private static let notificationHintShownKey = "NotificationSettingsHintShown"

    private func checkNotificationSettings() {
        guard !UserDefaults.standard.bool(forKey: Self.notificationHintShownKey) else { return }

        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let bannersOff =
                settings.authorizationStatus == .denied
                || (settings.authorizationStatus == .authorized && settings.alertStyle == .none)
            guard bannersOff else { return }

            DispatchQueue.main.async {
                UserDefaults.standard.set(true, forKey: Self.notificationHintShownKey)

                let alert = NSAlert()
                alert.messageText = "Message banners are turned off"
                alert.informativeText =
                    "Goofy can only show the Dock badge right now. To see a banner when a message arrives, allow notifications for Goofy and set the alert style to Banners or Alerts in System Settings > Notifications."
                alert.alertStyle = .informational
                alert.addButton(withTitle: "Open Notification Settings")
                alert.addButton(withTitle: "Not Now")

                if alert.runModal() == .alertFirstButtonReturn {
                    let id = Bundle.main.bundleIdentifier ?? ""
                    let url =
                        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")
                        ?? URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    // MARK: - Badge Updates

    private func updateBadge(count: Int) {
        DispatchQueue.main.async {
            if count > 0 {
                NSApp.dockTile.badgeLabel = "\(count)"
            } else {
                NSApp.dockTile.badgeLabel = nil
            }
        }
    }

    // MARK: - Show Notification

    private func showNotification(title: String, body: String, threadKey: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["threadKey": threadKey]

        // Use threadKey as identifier to group/replace notifications from same thread
        let identifier = threadKey.replacingOccurrences(of: "/", with: "_")
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("Failed to show notification: \(error)")
            }
        }
    }

    // MARK: - Navigate to Thread

    func navigateToThread(threadKey: String) {
        // JSON-encode so any quote or backslash in the key stays inside the string
        guard let data = try? JSONEncoder().encode(threadKey),
            let encodedKey = String(data: data, encoding: .utf8)
        else { return }
        let script = "window.__GOOFY.navigateToThread(\(encodedKey));"
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
            if case .failure(let error) = result {
                print("Failed to navigate to thread: \(error)")
            }
        }

        // Bring window to front
        NSApp.activate(ignoringOtherApps: true)
        if view.window?.isMiniaturized == true { view.window?.deminiaturize(nil) }
        view.window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - WKScriptMessageHandler

extension ViewController: WKScriptMessageHandler {
    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        // Only accept messages from Messenger's own page, not from an
        // embedded frame or any other site
        guard message.name == messageHandlerName,
            message.frameInfo.isMainFrame,
            isHost(message.frameInfo.securityOrigin.host, in: "facebook.com"),
            let body = message.body as? [String: Any],
            let type = body["type"] as? String
        else {
            return
        }

        switch type {
        case "ready":
            recoveryAttempts = 0
            showLoadError(nil)
            hideLoading()

        case "read":
            // Chats read on any device: clear their banners from Notification Center
            if let keys = body["threadKeys"] as? [String] {
                let identifiers = keys.map { $0.replacingOccurrences(of: "/", with: "_") }
                UNUserNotificationCenter.current()
                    .removeDeliveredNotifications(withIdentifiers: identifiers)
            }

        case "badge":
            if let count = body["count"] as? Int {
                updateBadge(count: count)
            }

        case "notification":
            if let title = body["title"] as? String,
                let notificationBody = body["body"] as? String,
                let threadKey = body["threadKey"] as? String
            {
                showNotification(title: title, body: notificationBody, threadKey: threadKey)
            }

        case "log":
            if let logMessage = body["message"] as? String {
                print("[Goofy JS] \(logMessage)")
            }

        default:
            break
        }
    }
}

// MARK: - WKNavigationDelegate

extension ViewController: WKNavigationDelegate {

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        // Handle blob URLs and <a download> links as downloads
        if url.scheme == "blob" || navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }

        let host = url.host
        let isFacebook = isHost(host, in: "facebook.com")

        // Messenger itself, and Facebook's own embedded frames
        if isFacebook
            && (url.path.hasPrefix("/messages") || navigationAction.targetFrame?.isMainFrame == false)
        {
            decisionHandler(.allow)
            return
        }

        // Facebook sent us to a login or checkpoint page: sign in through the
        // login window instead of getting stuck on a blank page
        let authPaths = ["/login", "/checkpoint", "/two_step_verification", "/recover", "/auth"]
        if isFacebook
            && (!isAuthenticated || authPaths.contains { url.path.lowercased().hasPrefix($0) })
        {
            decisionHandler(.cancel)
            if safariLoginController == nil {
                DispatchQueue.main.async { [weak self] in self?.loginWithSafari(nil) }
            }
            return
        }

        // Facebook's media and attachment servers
        if isHost(host, in: "fbsbx.com") || isHost(host, in: "fbcdn.net") {
            decisionHandler(.allow)
            return
        }

        // Anything else opens in your browser, but only when you clicked a
        // link, so background redirects can't open random tabs
        if navigationAction.navigationType == .linkActivated,
            let scheme = url.scheme, ["http", "https"].contains(scheme)
        {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    // Files the web view can't display, or that the server marks as an
    // attachment, are saved instead of replacing the Messenger page.
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let disposition =
            (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        // Facebook's media servers only ever serve files; opening one in the
        // main frame would replace Messenger with a bare photo or video.
        let host = navigationResponse.response.url?.host
        let isMediaFile =
            navigationResponse.isForMainFrame
            && (isHost(host, in: "fbcdn.net") || isHost(host, in: "fbsbx.com"))

        if !navigationResponse.canShowMIMEType || disposition.hasPrefix("attachment")
            || isMediaFile
        {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        print("Page finished loading: \(url.absoluteString)")
        syncZoomToPage()

        guard isHost(url.host, in: "facebook.com"),
              safariLoginController == nil else { return }

        // Check if the user is authenticated; if not, open Safari login
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            let authenticated = cookies.contains {
                isHost($0.domain, in: "facebook.com") && $0.name == "c_user"
            }
            DispatchQueue.main.async {
                if authenticated {
                    self?.isAuthenticated = true
                } else {
                    print("[Goofy] Not authenticated, opening Safari login window")
                    self?.loginWithSafari(nil)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url, isHost(url.host, in: "facebook.com"),
            url.path.hasPrefix("/messages")
        {
            showLoading()
        } else {
            hideLoading()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        print("Navigation failed: \(error.localizedDescription)")
        if shouldRecover(from: error) {
            recover(reason: "Messenger could not load.")
        }
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        print("Provisional navigation failed: \(error.localizedDescription)")
        if shouldRecover(from: error) {
            recover(reason: "Messenger could not load. Check your connection.")
        }
    }

    // The page's web process crashed or was killed by macOS: the window would
    // otherwise stay blank until Goofy was relaunched.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        print("Web content process terminated")
        recover(reason: "Messenger stopped unexpectedly.")
    }

    /// Cancelled loads and loads turned into downloads also report as
    /// failures; only real errors should trigger a retry.
    private func shouldRecover(from error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return false }
        if error.domain == "WebKitErrorDomain" && error.code == 102 { return false }  // interrupted by policy change
        return true
    }
}

// MARK: - WKUIDelegate

extension ViewController: WKUIDelegate {
    // Handle JavaScript alerts
    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
        completionHandler()
    }

    // Handle JavaScript confirms
    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    // Handle file upload picker
    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        if panel.runModal() == .OK {
            completionHandler(panel.urls)
        } else {
            completionHandler(nil)
        }
    }

    // Handle new window requests (target="_blank" links)
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            if url.scheme == "blob" {
                // Load in current webview so decidePolicyFor can handle it as .download
                webView.load(navigationAction.request)
            } else {
                NSWorkspace.shared.open(url)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    // Handle camera/microphone permission requests
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        // Only allow for messenger.com and facebook.com
        guard isHost(origin.host, in: "messenger.com") || isHost(origin.host, in: "facebook.com")
        else {
            decisionHandler(.deny)
            return
        }

        // Determine which media types are being requested
        let mediaTypes: [AVMediaType] = {
            switch type {
            case .camera:
                return [.video]
            case .microphone:
                return [.audio]
            case .cameraAndMicrophone:
                return [.video, .audio]
            @unknown default:
                return []
            }
        }()

        // Check and request permissions for all required media types
        checkAndRequestPermissions(for: mediaTypes) { allGranted in
            DispatchQueue.main.async {
                if allGranted {
                    decisionHandler(.grant)
                } else {
                    decisionHandler(.deny)
                    self.showPermissionDeniedAlert(for: type)
                }
            }
        }
    }

    private func checkAndRequestPermissions(
        for mediaTypes: [AVMediaType],
        completion: @escaping (Bool) -> Void
    ) {
        let group = DispatchGroup()
        var allGranted = true

        for mediaType in mediaTypes {
            group.enter()

            let status = AVCaptureDevice.authorizationStatus(for: mediaType)

            switch status {
            case .authorized:
                group.leave()

            case .notDetermined:
                AVCaptureDevice.requestAccess(for: mediaType) { granted in
                    if !granted {
                        allGranted = false
                    }
                    group.leave()
                }

            case .denied, .restricted:
                allGranted = false
                group.leave()

            @unknown default:
                allGranted = false
                group.leave()
            }
        }

        group.notify(queue: .main) {
            completion(allGranted)
        }
    }

    private func showPermissionDeniedAlert(for type: WKMediaCaptureType) {
        let alert = NSAlert()

        let deviceName: String
        switch type {
        case .camera:
            deviceName = "camera"
        case .microphone:
            deviceName = "microphone"
        case .cameraAndMicrophone:
            deviceName = "camera and microphone"
        @unknown default:
            deviceName = "media device"
        }

        alert.messageText = "\(deviceName.capitalized) Access Required"
        alert.informativeText =
            "Goofy needs \(deviceName) access for calls. Please enable it in System Settings > Privacy & Security > \(type == .microphone ? "Microphone" : "Camera")."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            let urlString: String
            switch type {
            case .camera:
                urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
            case .microphone:
                urlString =
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
            case .cameraAndMicrophone:
                urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
            @unknown default:
                urlString = "x-apple.systempreferences:com.apple.preference.security"
            }

            if let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - WKDownloadDelegate

extension ViewController: WKDownloadDelegate {
    /// Saves straight to the Downloads folder, like Safari, without asking
    /// where. An existing file is never overwritten: "photo.jpg" becomes
    /// "photo 2.jpg" and so on.
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let fileManager = FileManager.default
        guard let downloads = fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first
        else {
            completionHandler(nil)
            return
        }

        var name = (suggestedFilename as NSString).lastPathComponent
        if name.isEmpty { name = "Download" }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension

        var destination = downloads.appendingPathComponent(name)
        var counter = 2
        while fileManager.fileExists(atPath: destination.path) {
            let numbered = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            destination = downloads.appendingPathComponent(numbered)
            counter += 1
        }

        downloadDestinations[ObjectIdentifier(download)] = destination
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let destination = downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        else { return }
        print("Downloaded to \(destination.path)")
        // Bounce the Downloads stack in the Dock, as browsers do
        DistributedNotificationCenter.default().post(
            name: Notification.Name("com.apple.DownloadFileFinished"),
            object: destination.path)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        print("Download failed: \(error.localizedDescription)")
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "Download Failed"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension ViewController: UNUserNotificationCenterDelegate {
    // Handle notification when app is in foreground
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show notification even when app is in foreground
        completionHandler([.banner, .sound])
    }

    // Handle notification click
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let threadKey = userInfo["threadKey"] as? String {
            navigateToThread(threadKey: threadKey)
        }
        completionHandler()
    }
}

// MARK: - Domain Matching

/// True if `host` is exactly `domain` or one of its subdomains. Unlike
/// `host.contains(domain)`, this rejects look-alikes such as
/// "notfacebook.com" or "facebook.com.evil.example". A leading dot (as used in
/// cookie domains) is ignored.
func isHost(_ host: String?, in domain: String) -> Bool {
    guard var host = host?.lowercased() else { return false }
    if host.hasPrefix(".") { host.removeFirst() }
    return host == domain || host.hasSuffix("." + domain)
}

// MARK: - Custom WebView

/// WKWebView subclass that passes through mouse events in the titlebar drag area
/// so the window can be dragged. The drag area is taller on the left side (55px
/// across the traffic light buttons) when the window is wide enough (664px+).
/// Otherwise it's a uniform 18px strip. The tall part stops right after the
/// buttons, so page controls next to them (such as the back arrow in
/// Marketplace chats, which content.js moves out from under the buttons) can
/// still be clicked.
class GoofyWebView: WKWebView {
    /// Width of the area covered by the traffic light buttons, in points.
    static let trafficLightsWidth: CGFloat = 80

    weak var downloadDelegate: WKDownloadDelegate?

    override func hitTest(_ point: NSPoint) -> NSView? {
        let dragHeight: CGFloat
        if bounds.width >= 664 && point.x <= Self.trafficLightsWidth {
            dragHeight = 55
        } else {
            dragHeight = 18
        }
        if point.y > bounds.height - dragHeight {
            return nil
        }
        return super.hitTest(point)
    }

    // MARK: Context menu downloads

    // WebKit's own "Download Image" / "Download Linked File" / "Download
    // Video" items do nothing in an app's web view. Point them at our own
    // handler, which saves the file to the Downloads folder.
    private static let downloadItems: [String: String] = [
        "WKMenuItemIdentifierDownloadImage": "image",
        "WKMenuItemIdentifierDownloadLinkedFile": "link",
        "WKMenuItemIdentifierDownloadMedia": "media",
    ]

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        for item in menu.items {
            guard let id = item.identifier?.rawValue, let kind = Self.downloadItems[id] else {
                continue
            }
            item.target = self
            item.action = #selector(downloadContextItem(_:))
            item.representedObject = kind
        }
    }

    @objc private func downloadContextItem(_ sender: NSMenuItem) {
        guard let kind = sender.representedObject as? String else { return }
        let script = "window.__GOOFY?.contextMenuURL(\"\(kind)\") ?? null;"
        evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, case .success(let value) = result,
                let string = value as? String, let url = URL(string: string)
            else {
                print("Nothing to download for \(kind)")
                return
            }
            self.downloadFile(at: url)
        }
    }

    private func downloadFile(at url: URL) {
        switch url.scheme {
        case "http", "https":
            startDownload(using: URLRequest(url: url)) { [weak self] download in
                download.delegate = self?.downloadDelegate
            }
        case "blob", "data":
            // Only the page can read these; have it save the file itself,
            // which arrives back here as a download navigation.
            evaluateJavaScript(
                "window.__GOOFY?.saveURL(\(String(reflecting: url.absoluteString)));",
                in: nil, in: .defaultClient) { _ in }
        default:
            break
        }
    }
}
