#if IOS_INTEGRATION && targetEnvironment(simulator)
import UIKit
import WebKit
import XCTest
@testable import AgentCompany

final class ConsoleIntegrationTests: XCTestCase {
    @MainActor
    func testAuthenticatedConsoleDelegatesReconcilesDecidesAndLogsOut() async throws {
        let name = UUID().uuidString
        let site = try CompanySite("http://127.0.0.1:4310")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let vault = TokenVault(service: name)
        let session = CompanySession(vault: vault, defaults: defaults)
        defer {
            session.disconnect()
            defaults.removePersistentDomain(forName: name)
            try? vault.remove(site)
        }
        session.address = site.origin
        session.token = "ios-fixture-token"
        await session.connect()?.value
        let view = try XCTUnwrap(session.webView, session.notice ?? "Missing authenticated web view")
        let store = view.configuration.websiteDataStore
        XCTAssertFalse(store.isPersistent)
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap {
            ($0 as? UIWindowScene)?.keyWindow
        }.first)
        view.frame = window.bounds
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        try await waitUntil("Console did not finish loading") { session.phase == .online }
        XCTAssertTrue(site.contains(view.url))
        XCTAssertNil(view.url?.query)
        XCTAssertTrue(session.token.isEmpty)
        XCTAssertNotNil(try vault.read(site))

        // Fetch inside the real page: no native headers, synthetic cookie or token in JS.
        let ready = try await view.callAsyncJavaScript("""
            const status = await (await fetch('/api/auth/status')).json();
            const state = await (await fetch('/api/state?view=lite')).json();
            return status.authRequired && status.authenticated && state.view === 'lite'
              && ['ceo','sample-engineer'].every(id => state.employees.some(e => e.id === id && e.runtime === 'mock'))
              && !document.cookie.includes('agent_company_session')
              && !document.querySelector('#authTokenInput') && !!document.querySelector('#ceoInput');
            """, arguments: [:], in: nil, contentWorld: .page)
        guard ready as? Bool == true else { return XCTFail("Expected the authenticated mock company") }

        let delegated = try await view.callAsyncJavaScript("""
            const original = window.fetch.bind(window);
            window.fixtureCalls = [];
            window.fetch = (path, init) => {
              window.fixtureCalls.push([init?.method || 'GET', String(path)]);
              return original(path, init);
            };
            async function post(path, body) {
              const res = await fetch(path, {method:'POST', headers:{'Content-Type':'application/json'},
                                             body:JSON.stringify(body)});
              if (!res.ok) throw new Error(`${path}: ${res.status}`);
              return res.json();
            }
            const task = await post('/api/internal/delegate', {fromRole:'owner', toRole:'sample-engineer',
                                    description:'mock-test', title:'mock-test', sync:true});
            const {decision} = await post('/api/decisions',
                                    {title:'Mobile fixture?',context:'Integration',options:['yes','no']});
            window.fixtureDecision = decision.id;
            const input = document.querySelector('#ceoInput');
            input.value = '只保留草稿';
            input.dispatchEvent(new Event('input', {bubbles:true}));
            return !!(task.taskId && task.sessionId && task.text && decision.id);
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(delegated as? Bool, true)

        session.sceneChanged(.background)
        session.sceneChanged(.inactive)
        session.sceneChanged(.active)
        session.sceneChanged(.active)
        try await waitUntil("No foreground state refresh") { !session.syncing && session.phase == .online }
        XCTAssertTrue(session.webView === view)
        let recovered = try await view.evaluateJavaScript("""
            document.querySelector('#ceoInput').value === '只保留草稿' &&
            fixtureCalls.filter(([method]) => method === 'POST').length === 2 &&
            fixtureCalls.filter(([,path]) => path === '/api/state?view=lite').length === 1
            """)
        XCTAssertEqual(recovered as? Bool, true)

        _ = try await view.evaluateJavaScript("""
            document.querySelector(`.dec-opt[data-dec="${fixtureDecision}"][data-ans="yes"]`).click()
            """)
        try await waitUntil("Decision did not reach confirmed state") {
            let result = try await view.callAsyncJavaScript("""
                const {decision} = await (await fetch('/api/decisions/' + fixtureDecision)).json();
                return decision.status === 'confirmed' &&
                       !document.querySelector(`.decision-card[data-dec="${fixtureDecision}"]`);
                """, arguments: [:], in: nil, contentWorld: .page)
            return result as? Bool == true
        }
        _ = try await view.evaluateJavaScript("""
            document.querySelector('#btnSystemHub').click();
            document.querySelector('[data-system-tab="run"]').click();
            document.querySelector('#btnLogout').click();
            """)
        try await waitUntil("Page logout did not clear native session") { session.phase == .setup }
        XCTAssertNil(session.webView)
        XCTAssertNil(try vault.read(site))
        try await waitUntil("Old cookie survived logout") {
            let cookies = await store.httpCookieStore.allCookies()
            return cookies.isEmpty
        }
        let restarted = CompanySession(vault: vault, defaults: defaults)
        restarted.start()
        XCTAssertEqual(restarted.phase, .setup)
        XCTAssertTrue(restarted.address.isEmpty)
    }

    @MainActor
    private func waitUntil(_ reason: String, condition: () async throws -> Bool) async throws {
        for _ in 0..<150 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "ConsoleIntegrationTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: reason])
    }
}
#endif
