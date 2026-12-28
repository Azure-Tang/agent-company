import SwiftUI
import UIKit
import WebKit

struct ForegroundSync {
    private var pending = false
    private var active = true

    mutating func shouldSync(on phase: ScenePhase, busy: Bool = false) -> Bool {
        active = phase == .active
        if phase == .background { pending = true }
        return !busy && takePending()
    }

    mutating func takePending() -> Bool {
        guard active, pending else { return false }
        pending = false
        return true
    }
}

@MainActor
final class CompanySession: NSObject, ObservableObject {
    enum Phase { case setup, authenticating, loading, online, offline, failed }

    @Published private(set) var phase: Phase = .setup
    @Published private(set) var webView: WKWebView?
    @Published private(set) var notice: String?
    @Published private(set) var syncing = false
    @Published var address = "" {
        didSet {
            if address != oldValue {
                token = ""
                notice = nil
            }
        }
    }
    @Published var token = ""

    private let service: CompanyService
    private let vault: any TokenStoring
    private let defaults: UserDefaults
    private let savedOrigin = "company.origin"
    private let pendingRemoval = "company.removeToken"
    private var started = false
    private var login: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var site: CompanySite?
    private var authenticated: (site: CompanySite, cookie: HTTPCookie)?
    private var foreground = ForegroundSync()
    private var confirm: CheckedContinuation<Bool, Never>?
    private weak var dialog: UIAlertController?

    init(service: CompanyService = CompanyService(), vault: any TokenStoring = TokenVault(),
         defaults: UserDefaults = .standard) {
        self.service = service
        self.vault = vault
        self.defaults = defaults
    }

    func start() {
        guard !started else { return }
        started = true
        do {
            try finishRemoval()
            guard let origin = defaults.string(forKey: savedOrigin) else { return }
            address = origin
            connect()
        } catch {
            notice = error.localizedDescription
        }
    }

    /// Only a previously successful login to this exact origin can supply a saved token.
    @discardableResult
    func connect() -> Task<Void, Never>? {
        guard phase == .setup || phase == .failed else { return nil }
        do {
            try finishRemoval()
            let target = try CompanySite(address)
            let saved = defaults.string(forKey: savedOrigin)
            if site != target { endSession() }
            if let saved, saved != target.origin { try forget(CompanySite(saved)) }
            var credential = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if credential.isEmpty, saved == target.origin {
                credential = try vault.read(target) ?? ""
            }
            notice = nil
            site = target
            phase = .authenticating
            login = Task { [weak self, service] in
                do {
                    let cookie = try await service.authenticate(target, token: credential)
                    try Task.checkCancellation()
                    let store = WKWebsiteDataStore.nonPersistent()
                    if let cookie {
                        await store.httpCookieStore.setCookie(cookie)
                        let installed = await store.httpCookieStore.allCookies()
                        guard installed.contains(where: {
                            $0.name == cookie.name && $0.value == cookie.value && $0.isHTTPOnly &&
                                $0.isSecure == cookie.isSecure && $0.domain == cookie.domain
                        }) else { throw ConnectionError.cookie }
                    }
                    try Task.checkCancellation()
                    guard let self else { return }
                    if cookie != nil {
                        try self.vault.save(credential, for: target)
                    } else if saved == target.origin {
                        try self.forget(target)
                    }
                    self.defaults.set(target.origin, forKey: self.savedOrigin)
                    self.address = target.origin
                    self.token = ""
                    self.authenticated = cookie.map { (target, $0) }
                    self.openConsole(store)
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    if let problem = error as? ConnectionError,
                       problem == .rejected || problem == .cookie || problem == .needsToken {
                        self.disconnect(message: problem.localizedDescription)
                    } else {
                        self.phase = .setup
                        self.notice = (error as? ConnectionError)?.localizedDescription ??
                            "无法连接公司。请检查网络、地址和证书后重试。"
                    }
                }
                self?.login = nil
            }
            return login
        } catch {
            notice = error.localizedDescription
            phase = .setup
            return nil
        }
    }

    private func forget(_ site: CompanySite) throws {
        // A device may lock during teardown. Don't auto-login if deletion needs a retry.
        defaults.removeObject(forKey: savedOrigin)
        defaults.set(site.origin, forKey: pendingRemoval)
        try finishRemoval()
    }

    private func finishRemoval() throws {
        guard let pending = defaults.string(forKey: pendingRemoval) else { return }
        try vault.remove(CompanySite(pending))
        defaults.removeObject(forKey: pendingRemoval)
    }

    func disconnect(changeSite: Bool = false, message: String? = nil) {
        login?.cancel()
        login = nil
        closeConsole()
        token = ""
        if changeSite { address = "" }
        notice = message
        phase = .setup
        if let site {
            do { try forget(site) } catch { notice = error.localizedDescription }
        }
        site = nil
        endSession()
    }

    private func endSession() {
        guard let previous = authenticated else { return }
        authenticated = nil
        // Bind the cookie to its original port even if the address was edited after a failure.
        Task { [service] in await service.logout(previous.site, cookie: previous.cookie) }
    }

    private func openConsole(_ store: WKWebsiteDataStore) {
        guard let site else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.userContentController.add(ConsoleBridge(self), name: ConsoleBridge.name)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isOpaque = false
        view.underPageBackgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        webView = view
        phase = .loading
        armTimeout()
        view.load(URLRequest(url: site.url.appendingPathComponent("/")))
    }

    private func closeConsole() {
        timeout?.cancel()
        syncing = false
        foreground = ForegroundSync()
        finishConfirm(false)
        dialog?.dismiss(animated: false)
        guard let view = webView else { return }
        webView = nil
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: ConsoleBridge.name)
        view.configuration.websiteDataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast
        ) {}
    }

    private func failed() {
        closeConsole()
        phase = .failed
        notice = ConnectionError.page.localizedDescription
    }

    private func armTimeout() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self else { return }
            if self.phase == .loading {
                self.failed()
            } else if self.syncing {
                self.finishSync(.offline)
            }
        }
    }

    func sceneChanged(_ scene: ScenePhase) {
        if webView != nil, foreground.shouldSync(on: scene, busy: syncing || phase == .loading) { sync() }
    }

    private func finishSync(_ result: Phase) {
        timeout?.cancel()
        syncing = false
        phase = result
        if foreground.takePending() { sync() }
    }

    func sync() {
        guard let view = webView, phase == .online || phase == .offline, !syncing else { return }
        syncing = true
        armTimeout()
        view.evaluateJavaScript("window.dispatchEvent(new Event('agent-company:resume'))") {
            [weak self, weak view] _, error in
            guard let self, let view, view === self.webView, error != nil else { return }
            self.finishSync(.offline)
        }
    }

    private func trusted(_ view: WKWebView?, frame: WKFrameInfo) -> Bool {
        guard let view, view === webView, let site, site.contains(view.url), frame.isMainFrame else {
            return false
        }
        let origin = frame.securityOrigin
        let defaultPort = site.url.scheme == "https" ? 443 : 80
        return origin.protocol == site.url.scheme &&
            origin.host.lowercased().trimmingCharacters(in: .init(charactersIn: "[]")) ==
                site.url.host?.trimmingCharacters(in: .init(charactersIn: "[]")) &&
            (origin.port == 0 ? defaultPort : origin.port) == (site.url.port ?? defaultPort)
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        guard trusted(message.webView, frame: message.frameInfo),
              let event = message.body as? String else { return }
        switch event {
        case "login": disconnect(message: ConnectionError.rejected.localizedDescription)
        case "logout": disconnect()
        case "ready", "offline":
            finishSync(event == "ready" ? .online : .offline)
        default: break
        }
    }
}

/// WKUserContentController retains handlers; the session owns the web view.
@MainActor
private final class ConsoleBridge: NSObject, WKScriptMessageHandler {
    static let name = "agentCompanyIOS"
    weak var owner: CompanySession?

    init(_ owner: CompanySession) { self.owner = owner }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        owner?.receive(message)
    }
}

extension CompanySession: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard webView === self.webView, let site else { return .cancel }
        let target = action.request.url
        let tapped = action.navigationType == .linkActivated && action.sourceFrame.isMainFrame
        switch site.destination(target, tappedLink: tapped, newWindow: action.targetFrame == nil) {
        case .console:
            return .allow
        case .browser:
            if let target { await UIApplication.shared.open(target) }
        case .blocked:
            if phase == .loading, action.targetFrame?.isMainFrame == true { failed() }
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard webView === self.webView, let site else { return .cancel }
        guard site.contains(response.response.url) else { return .cancel }
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse {
            if http.statusCode == 401 {
                disconnect(message: ConnectionError.rejected.localizedDescription)
                return .cancel
            }
            guard (200...299).contains(http.statusCode), response.canShowMIMEType else {
                failed()
                return .cancel
            }
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView, (error as NSError).code != NSURLErrorCancelled { failed() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView, (error as NSError).code != NSURLErrorCancelled { failed() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { failed() }
    }

    private func finishConfirm(_ answer: Bool) {
        let pending = confirm
        confirm = nil
        pending?.resume(returning: answer)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard trusted(webView, frame: frame), confirm == nil,
              let presenter = webView.window?.rootViewController,
              presenter.presentedViewController == nil else { return false }
        return await withCheckedContinuation { continuation in
            confirm = continuation
            let alert = UIAlertController(title: site?.origin, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in self?.finishConfirm(false) })
            alert.addAction(UIAlertAction(title: "确认", style: .default) { [weak self] _ in self?.finishConfirm(true) })
            dialog = alert
            presenter.present(alert, animated: true)
        }
    }
}
