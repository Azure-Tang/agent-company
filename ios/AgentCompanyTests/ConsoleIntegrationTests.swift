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
        try await waitUntil("CEO chat did not finish loading") {
            guard session.phase == .online, !session.syncing else { return false }
            let ready = try await view.evaluateJavaScript("""
                !!document.querySelector('#chatList[data-role="ceo"]') &&
                !!document.querySelector('#ceoInput:enabled') && !!document.querySelector('#btnSendCeo:enabled')
                """)
            return ready as? Bool == true
        }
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
              && !document.querySelector('#authTokenInput');
            """, arguments: [:], in: nil, contentWorld: .page)
        guard ready as? Bool == true else { return XCTFail("Expected the authenticated mock company") }

        // The mock CEO replies with a fixed result, not an echo. Match it after this run's owner message.
        _ = try await view.callAsyncJavaScript("""
            const original = window.fetch.bind(window);
            const fixture = window.iosFixture = {chatPosts: 0, resumes: 0, stateReads: 0};
            window.fetch = (path, init) => {
              if (path === '/api/ceo/chat' && init?.method === 'POST') fixture.chatPosts++;
              if (path === '/api/state?view=lite') fixture.stateReads++;
              return original(path, init);
            };
            window.addEventListener('agent-company:resume', () => fixture.resumes++);
            fixture.hasReply = () => {
              const rows = [...document.querySelectorAll('#chatList[data-role="ceo"] .msg')];
              const owner = rows.findIndex(row => row.matches('.owner') &&
                row.querySelector('.msg-body')?.innerText.trim() === task);
              return owner >= 0 && rows.slice(owner + 1).some(row => row.matches('.ceo') &&
                row.querySelector('.msg-body')?.innerText.includes('已完成核查'));
            };
            const input = document.querySelector('#ceoInput');
            input.value = task;
            input.dispatchEvent(new Event('input', {bubbles:true}));
            document.querySelector('#btnSendCeo').click();
            return true;
            """, arguments: ["task": "请核查进度 \(name)"], in: nil, contentWorld: .page)
        try await waitUntil("Sent task and mock CEO reply did not appear in chat") {
            let replied = try await view.evaluateJavaScript("""
                window.iosFixture.hasReply() && document.querySelector('#ceoInput')?.value === ''
                """)
            return replied as? Bool == true
        }

        let prepared = try await view.callAsyncJavaScript("""
            const res = await fetch('/api/decisions', {method:'POST', headers:{'Content-Type':'application/json'},
              body:JSON.stringify({title:'Mobile fixture?',context:'Integration',options:['yes','no']})});
            if (!res.ok) throw new Error(`Create decision: ${res.status}`);
            const {decision} = await res.json();
            window.iosFixture.decision = decision.id;
            const input = document.querySelector('#ceoInput');
            input.value = '只保留草稿';
            input.dispatchEvent(new Event('input', {bubbles:true}));
            window.iosFixture.stateReads = 0;
            return !!decision.id && window.iosFixture.chatPosts === 1;
            """, arguments: [:], in: nil, contentWorld: .page)
        guard prepared as? Bool == true else { return XCTFail("Expected one chat submission and a pending decision") }

        session.sceneChanged(.background)
        session.sceneChanged(.inactive)
        session.sceneChanged(.active)
        session.sceneChanged(.active)
        // Reconnecting can read state again after hello. Count resume events separately from those reads.
        try await waitUntil("Foreground refresh did not restore the conversation and pending decision") {
            guard !session.syncing, session.phase == .online else { return false }
            let restored = try await view.evaluateJavaScript("""
                window.iosFixture.stateReads > 0 && window.iosFixture.hasReply() &&
                !!document.querySelector(`.dec-opt[data-dec="${window.iosFixture.decision}"][data-ans="yes"]:enabled`)
                """)
            return restored as? Bool == true
        }
        XCTAssertTrue(session.webView === view)
        let recovered = try await view.evaluateJavaScript("""
            document.querySelector('#ceoInput').value === '只保留草稿' &&
            window.iosFixture.resumes === 1 && window.iosFixture.chatPosts === 1
            """)
        XCTAssertEqual(recovered as? Bool, true)

        _ = try await view.evaluateJavaScript("""
            document.querySelector(`.dec-opt[data-dec="${window.iosFixture.decision}"][data-ans="yes"]`).click();
            true;
            """)
        try await waitUntil("Decision did not reach confirmed state") {
            let result = try await view.callAsyncJavaScript("""
                const {decision} = await (await fetch('/api/decisions/' + window.iosFixture.decision)).json();
                return decision.status === 'confirmed' && decision.owner_answer === 'yes' &&
                       !document.querySelector(`.decision-card[data-dec="${decision.id}"]`);
                """, arguments: [:], in: nil, contentWorld: .page)
            return result as? Bool == true
        }
        _ = try await view.evaluateJavaScript("""
            document.querySelector('#btnSystemHub').click();
            document.querySelector('[data-system-tab="run"]').click();
            document.querySelector('#btnLogout').click();
            true;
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
