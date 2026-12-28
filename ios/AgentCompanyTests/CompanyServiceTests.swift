import XCTest
@testable import AgentCompany

final class CompanyServiceTests: XCTestCase {
    func testCanonicalOriginIsTheSecurityBoundary() throws {
        let site = try CompanySite("  HTTPS://Example.org:443/  ")
        XCTAssertEqual(site.origin, "https://example.org")
        XCTAssertTrue(site.contains(URL(string: "https://example.org:443/api/state?view=lite")))
        for address in ["https://sub.example.org", "https://example.org:444", "http://example.org",
                        "https://owner@example.org", "https://example.org.example.net"] {
            XCTAssertFalse(site.contains(URL(string: address)), address)
        }
        for address in ["", "example.org", "file:///etc", "https://", "https://user:pass@example.org",
                        "https://example.org/a", "https://example.org?token=secret", "https://example.org/#token",
                        "https://example.org:0", "https://example.org:65536", "https://example.org:",
                        "http://localhost.example.org", "http://192.168.0.1", "http://127.0.0.1@evil.test",
                        "http://127.0.0.1:4310\\@evil.test", "http://0.0.0.0:4310"] {
            XCTAssertThrowsError(try CompanySite(address), address)
        }
        for local in ["http://127.0.0.1:4310", "http://localhost", "http://[::1]:4310"] {
            #if targetEnvironment(simulator)
            XCTAssertNoThrow(try CompanySite(local))
            #else
            XCTAssertThrowsError(try CompanySite(local))
            #endif
        }
    }

    func testOnlyTappedWebLinksLeaveTheConsole() throws {
        let site = try CompanySite("https://company.test")
        func route(_ url: String, tap: Bool = true, popup: Bool = false) -> CompanySite.Destination {
            site.destination(URL(string: url), tappedLink: tap, newWindow: popup)
        }
        XCTAssertEqual(route("https://company.test/", tap: false), .console)
        XCTAssertEqual(route("https://docs.test/", popup: true), .browser)
        XCTAssertEqual(route("https://company.test:444/"), .browser)
        XCTAssertEqual(route("https://docs.test/", tap: false), .blocked)
        XCTAssertEqual(route("https://company.test/", tap: false, popup: true), .blocked)
        XCTAssertEqual(route("javascript:alert(1)"), .blocked)
        XCTAssertEqual(route("file:///tmp/local"), .blocked)
        XCTAssertEqual(route("https://user:pass@docs.test"), .blocked)
    }

    func testNoAuthNeverPostsEvenIfTokenWasSupplied() async throws {
        let service = CompanyService { request in
            XCTAssertEqual(request.url?.path, "/api/auth/status")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            return try reply(request, json: #"{"authRequired":false,"authenticated":true}"#)
        }
        let cookie = try await service.authenticate(CompanySite("https://company.test"), token: "unused")
        XCTAssertNil(cookie)
    }

    func testTokenIsOnlySentAsLoginJSONAndLogoutOnlyReceivesCookie() async throws {
        let site = try CompanySite("https://company.test:9443")
        var calls = [String]()
        let service = CompanyService { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertTrue(site.contains(url))
            XCTAssertNil(url.query)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            calls.append(url.path)
            if url.path == "/api/auth/status" {
                XCTAssertNil(request.httpBody)
                return try reply(request, json: protectedStatus)
            }
            XCTAssertEqual(request.httpMethod, "POST")
            if url.path == "/api/auth/login" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                let body = try XCTUnwrap(request.httpBody)
                XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["token": "secret"])
                return try reply(request, json: loginResult, cookie: validCookie)
            }
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "agent_company_session=session-id")
            return try reply(request, json: #"{"ok":true}"#)
        }
        let result = try await service.authenticate(site, token: "secret")
        let cookie = try XCTUnwrap(result)
        XCTAssertTrue(cookie.isHTTPOnly && cookie.isSecure)
        await service.logout(site, cookie: cookie)
        XCTAssertEqual(calls, ["/api/auth/status", "/api/auth/login", "/api/auth/logout"])
    }

    func testRejectsMissingBroadUnsafeAndExpiredCookies() async throws {
        let site = try CompanySite("https://company.test")
        let headers: [String?] = [
            nil, "other=abc; HttpOnly; Secure; Path=/", "agent_company_session=abc; Path=/; Secure",
            "agent_company_session=abc; Path=/; HttpOnly", "agent_company_session=abc; Path=/api; HttpOnly; Secure",
            "agent_company_session=secret; Path=/; HttpOnly; Secure",
            validCookie + "; Domain=example.test", validCookie + "; Domain=.company.test",
            "agent_company_session=abc; Path=/; HttpOnly; Secure; Expires=Thu, 01 Jan 1970 00:00:01 GMT"
        ]
        for header in headers {
            let service = CompanyService { request in
                if request.httpMethod == "GET" { return try reply(request, json: protectedStatus) }
                return try reply(request, json: loginResult, cookie: header)
            }
            do {
                _ = try await service.authenticate(site, token: "secret")
                XCTFail("Unsafe login accepted: \(header ?? "no cookie")")
            } catch {
                XCTAssertEqual(error as? ConnectionError, .cookie)
            }
        }
    }

    func testInvalidStatusAndRedirectsFailClosed() async throws {
        let site = try CompanySite("https://company.test")
        for (status, expected) in [(200, ConnectionError.invalidResponse), (307, .redirect), (401, .rejected)] {
            let service = CompanyService { request in
                XCTAssertEqual(request.httpMethod, "GET")
                return try reply(request, json: "{}", status: status)
            }
            do {
                _ = try await service.authenticate(site, token: "secret")
                XCTFail("Unexpected success")
            } catch { XCTAssertEqual(error as? ConnectionError, expected) }
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var login = URLRequest(url: site.url.appendingPathComponent("api/auth/login"))
        login.httpMethod = "POST"
        login.httpBody = Data("secret".utf8)
        let task = session.dataTask(with: login)
        let destination = try CompanySite("https://another.test")
        let redirect = try XCTUnwrap(HTTPURLResponse(url: site.url, statusCode: 308, httpVersion: nil,
                                                     headerFields: ["Location": destination.origin]))
        login.url = destination.url
        let handled = expectation(description: "Redirect refused before body replay")
        AuthPolicy().urlSession(session, task: task, willPerformHTTPRedirection: redirect, newRequest: login) {
            XCTAssertNil($0)
            handled.fulfill()
        }
        await fulfillment(of: [handled], timeout: 1)
    }
}

let protectedStatus = #"{"authRequired":true,"authenticated":false}"#
let loginResult = #"{"ok":true,"authenticated":true}"#
let validCookie = "agent_company_session=session-id; Path=/; HttpOnly; SameSite=Lax; Max-Age=3600; Secure"

func reply(_ request: URLRequest, json: String, status: Int = 200, cookie: String? = nil) throws -> (Data, URLResponse) {
    let url = try XCTUnwrap(request.url)
    let headers = cookie.map { ["Set-Cookie": $0] }
    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                 headerFields: headers))
    return (Data(json.utf8), response)
}
