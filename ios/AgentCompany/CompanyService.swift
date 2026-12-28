import Foundation

/// One server, rooted at /. The canonical origin also identifies the Keychain account.
struct CompanySite: Equatable {
    let url: URL
    var origin: String { url.absoluteString }

    init(_ input: String) throws {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.contains(where: { $0.isWhitespace || "\\%".contains($0) }),
              var parts = URLComponents(string: address, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path == "" || parts.path == "/",
              !address.trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasSuffix(":"),
              (1...65535).contains(parts.port ?? 443) else { throw ConnectionError.address }

        var permitted = scheme == "https"
        #if targetEnvironment(simulator)
        if scheme == "http", ["localhost", "127.0.0.1", "[::1]"].contains(host) {
            permitted = true
        }
        #endif
        guard permitted else { throw ConnectionError.https }
        parts.scheme = scheme
        parts.host = host
        parts.path = ""
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        guard let url = parts.url else { throw ConnectionError.address }
        self.url = url
    }

    func contains(_ candidate: URL?) -> Bool {
        guard let candidate, candidate.user == nil, candidate.password == nil else { return false }
        let defaultPort = url.scheme == "https" ? 443 : 80
        return candidate.scheme?.lowercased() == url.scheme &&
            candidate.host?.lowercased() == url.host &&
            (candidate.port ?? defaultPort) == (url.port ?? defaultPort)
    }

    enum Destination { case console, browser, blocked }

    func destination(_ target: URL?, tappedLink: Bool, newWindow: Bool) -> Destination {
        if contains(target), !newWindow { return .console }
        guard tappedLink, let target, target.user == nil, target.password == nil,
              let host = target.host, !host.isEmpty,
              ["http", "https"].contains(target.scheme?.lowercased()) else { return .blocked }
        return .browser
    }
}

enum ConnectionError: LocalizedError, Equatable {
    case address, https, invalidResponse, redirect, needsToken, rejected, cookie, keychain, page

    var errorDescription: String? {
        switch self {
        case .address: return "请填写完整的公司地址，只含协议、主机和可选端口。"
        case .https: return "请使用 HTTPS 地址。"
        case .invalidResponse: return "服务响应异常。请确认这是 Agent Company 的根地址。"
        case .redirect: return "服务要求跳转。请直接填写最终的公司地址。"
        case .needsToken: return "这家公司需要访问令牌。"
        case .rejected: return "令牌无效或会话已过期，请重新登录。"
        case .cookie: return "服务未返回安全会话。请检查 HTTPS 和反向代理设置。"
        case .keychain: return "无法访问系统钥匙串。请解锁设备后重试。"
        case .page: return "控制台加载失败。请检查网络和服务版本后重试。"
        }
    }
}

final class AuthPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // In particular, never let 307/308 replay the login body.
        completionHandler(nil)
    }
}

struct CompanyService {
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)
    private let send: Transport

    init(send: @escaping Transport = CompanyService.request) {
        self.send = send
    }

    private static func request(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request, delegate: AuthPolicy())
    }

    private func checked(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await send(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw ConnectionError.invalidResponse }
        guard http.url == request.url, !(300...399).contains(http.statusCode) else {
            throw ConnectionError.redirect
        }
        if http.statusCode == 401 { throw ConnectionError.rejected }
        guard http.statusCode == 200 else { throw ConnectionError.invalidResponse }
        return (data, http)
    }

    /// A nil cookie is valid only for a server that explicitly reports anonymous access.
    func authenticate(_ site: CompanySite, token: String) async throws -> HTTPCookie? {
        struct Status: Decodable { let authRequired: Bool; let authenticated: Bool }
        struct Login: Decodable { let ok: Bool; let authenticated: Bool }
        let statusURL = site.url.appendingPathComponent("api/auth/status")
        let (data, _) = try await checked(URLRequest(url: statusURL))
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else {
            throw ConnectionError.invalidResponse
        }
        if !status.authRequired {
            guard status.authenticated else { throw ConnectionError.invalidResponse }
            return nil
        }
        guard !token.isEmpty else { throw ConnectionError.needsToken }

        let loginURL = site.url.appendingPathComponent("api/auth/login")
        var request = URLRequest(url: loginURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["token": token])
        let (body, http) = try await checked(request)
        guard let result = try? JSONDecoder().decode(Login.self, from: body), result.ok, result.authenticated,
              let header = http.value(forHTTPHeaderField: "Set-Cookie"),
              !header.split(separator: ";").contains(where: {
                  $0.split(separator: "=").first?.trimmingCharacters(in: .whitespaces).lowercased() == "domain"
              }),
              let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: loginURL)
                .first(where: { $0.name == "agent_company_session" }),
              cookie.domain.lowercased() == site.url.host, cookie.path == "/",
              !cookie.value.isEmpty, cookie.value != token, cookie.isHTTPOnly,
              cookie.isSecure == (site.url.scheme == "https"),
              cookie.expiresDate.map({ $0 > Date() }) ?? true else { throw ConnectionError.cookie }
        return cookie
    }

    func logout(_ site: CompanySite, cookie: HTTPCookie) async {
        var request = URLRequest(url: site.url.appendingPathComponent("api/auth/logout"))
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: [cookie])
        _ = try? await checked(request)
    }
}
