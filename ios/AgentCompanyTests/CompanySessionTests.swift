import Security
import SwiftUI
import XCTest
@testable import AgentCompany

private final class MemoryVault: TokenStoring {
    private var tokens: [String: String] = [:]
    func read(_ site: CompanySite) -> String? { tokens[site.origin] }
    func save(_ token: String, for site: CompanySite) { tokens[site.origin] = token }
    func remove(_ site: CompanySite) { tokens.removeValue(forKey: site.origin) }
}

final class CompanySessionTests: XCTestCase {
    func testKeychainBindsToCanonicalOriginAndRemovesSecret() throws {
        let vault = TokenVault(service: UUID().uuidString)
        let site = try CompanySite("https://company.test")
        #if IOS_UNSIGNED_TESTS && !IOS_INTEGRATION
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: vault.service]
        try XCTSkipIf(SecItemCopyMatching(query as CFDictionary, nil) == errSecMissingEntitlement,
                      "This simulator requires default ad hoc signing to access the Keychain.")
        #endif
        defer { try? vault.remove(site) }
        try vault.save("initial", for: site)
        try vault.save("new", for: site)
        XCTAssertEqual(try vault.read(CompanySite("https://COMPANY.test:443/")), "new")
        XCTAssertNil(try vault.read(CompanySite("https://company.test:8443")))
        XCTAssertNil(try vault.read(CompanySite("https://another.test")))
        try vault.remove(site)
        XCTAssertNil(try vault.read(site))
    }

    func testOneSyncPerBackgroundTripNotPerInterruption() {
        var foreground = ForegroundSync()
        XCTAssertFalse(foreground.shouldSync(on: .active))
        XCTAssertFalse(foreground.shouldSync(on: .inactive))
        XCTAssertFalse(foreground.shouldSync(on: .active))
        for _ in 0..<2 {
            XCTAssertFalse(foreground.shouldSync(on: .background))
            XCTAssertFalse(foreground.shouldSync(on: .inactive))
            XCTAssertTrue(foreground.shouldSync(on: .active))
            XCTAssertFalse(foreground.shouldSync(on: .active))
        }
    }

    func testBackgroundTripsDuringSyncCoalesceUntilCompletionInForeground() {
        var foreground = ForegroundSync()
        for _ in 0..<2 {
            XCTAssertFalse(foreground.shouldSync(on: .background, busy: true))
            XCTAssertFalse(foreground.shouldSync(on: .active, busy: true))
        }
        XCTAssertTrue(foreground.takePending())
        XCTAssertFalse(foreground.takePending())
        XCTAssertFalse(foreground.shouldSync(on: .background, busy: true))
        XCTAssertFalse(foreground.takePending())
        XCTAssertTrue(foreground.shouldSync(on: .active))
    }

    @MainActor
    func testSwitchingSiteDiscardsSavedAndTypedTokensBeforeContact() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let vault = MemoryVault()
        let site = try CompanySite("https://company.test")
        vault.save("old-secret", for: site)
        defaults.set(site.origin, forKey: "company.origin")
        let service = CompanyService { request in
            XCTAssertNil(vault.read(site))
            XCTAssertEqual(request.url?.port, 9443)
            XCTAssertEqual(request.httpMethod, "GET")
            return try reply(request, json: protectedStatus)
        }
        let session = CompanySession(service: service, vault: vault, defaults: defaults)
        session.address = site.origin
        session.token = "typed-secret"
        session.address = site.origin + ":9443"
        XCTAssertEqual(session.token, "")
        await session.connect()?.value
        XCTAssertEqual(session.phase, .setup)
        XCTAssertNil(session.webView)
        XCTAssertNil(defaults.string(forKey: "company.origin"))
        XCTAssertEqual(session.notice, ConnectionError.needsToken.localizedDescription)
    }

    @MainActor
    func testCancelledLoginCannotReopenAnOldCompany() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let vault = MemoryVault()
        let site = try CompanySite("https://company.test")
        let requested = expectation(description: "Login pending")
        let (gate, resume) = AsyncStream<Void>.makeStream()
        let service = CompanyService { request in
            if request.httpMethod == "GET" { return try reply(request, json: protectedStatus) }
            requested.fulfill()
            for await _ in gate {}
            return try reply(request, json: loginResult, cookie: validCookie)
        }
        let session = CompanySession(service: service, vault: vault, defaults: defaults)
        session.address = site.origin
        session.token = "secret"
        let login = try XCTUnwrap(session.connect())
        await fulfillment(of: [requested], timeout: 3)
        XCTAssertNil(session.webView)
        session.disconnect(changeSite: true)
        resume.finish()
        await login.value
        XCTAssertEqual(session.phase, .setup)
        XCTAssertEqual(session.address, "")
        XCTAssertEqual(session.token, "")
        XCTAssertNil(session.webView)
        XCTAssertNil(vault.read(site))
        XCTAssertNil(defaults.string(forKey: "company.origin"))
    }

    @MainActor
    func testRejectedLoginReturnsToNativeSetupAndCannotAutoLoginAgain() async throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let vault = MemoryVault()
        let site = try CompanySite("https://company.test")
        vault.save("expired", for: site)
        defaults.set(site.origin, forKey: "company.origin")
        let service = CompanyService { request in
            if request.httpMethod == "GET" { return try reply(request, json: protectedStatus) }
            return try reply(request, json: "{}", status: 401)
        }
        let session = CompanySession(service: service, vault: vault, defaults: defaults)
        session.address = site.origin
        await session.connect()?.value
        XCTAssertEqual(session.notice, ConnectionError.rejected.localizedDescription)
        XCTAssertNil(vault.read(site))
        XCTAssertNil(session.webView)
        let restarted = CompanySession(service: service, vault: vault, defaults: defaults)
        restarted.start()
        XCTAssertEqual(restarted.phase, .setup)
        XCTAssertEqual(restarted.address, "")
    }
}
