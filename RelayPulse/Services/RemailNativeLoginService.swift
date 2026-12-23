import Foundation

enum RemailNativeLoginService {
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/19.0 Mobile/15E148 Safari/604.1"

    static func login(
        baseURL: String,
        email: String,
        password: String,
        solver: TurnstileSolverConfiguration,
        twoFactorCodeProvider: RemailTwoFactorCodeProvider? = nil
    ) async throws -> RemailAutoLoginResult {
        let session = RelayAPIService.makeEphemeralSession()
        var cookieJar = RemailCookieJar()

        guard let configURL = URL(string: "\(baseURL)/v1/turnstile/config") else {
            throw RemailAutoLoginError.invalidURL("\(baseURL)/v1/turnstile/config")
        }
        let configResult = try await send(
            url: configURL,
            method: "GET",
            headers: baseHeaders(baseURL: baseURL, cookieHeader: nil, jsonBody: false),
            body: nil,
            session: session
        )
        cookieJar.absorb(configResult.response)
        guard configResult.status < 400 else {
            throw RemailAutoLoginService.errorForLoginStatus(
                status: configResult.status,
                message: configResult.message ?? "无法读取 Turnstile 配置"
            )
        }

        let turnstileEnabled = boolValue(configResult.json?["enabled"]) ?? false
        let siteKey = (configResult.json?["siteKey"] as? String) ?? ""
        let turnstileToken: String
        if turnstileEnabled {
            guard !siteKey.isEmpty else {
                throw RemailAutoLoginError.turnstileUnavailable("Turnstile 配置缺少 siteKey")
            }
            turnstileToken = try await RemailTurnstileSolver.solve(
                provider: solver.provider,
                apiKey: solver.apiKey,
                websiteURL: "\(baseURL)/login",
                siteKey: siteKey,
                action: "login"
            )
        } else {
            turnstileToken = "captcha-disabled"
        }

        guard let loginURL = URL(string: "\(baseURL)/v1/login") else {
            throw RemailAutoLoginError.invalidURL("\(baseURL)/v1/login")
        }
        let loginPayload: [String: Any] = [
            "email": email,
            "password": password,
            "turnstileToken": turnstileToken
        ]
        let loginBody = try JSONSerialization.data(withJSONObject: loginPayload)
        let loginResult = try await send(
            url: loginURL,
            method: "POST",
            headers: baseHeaders(baseURL: baseURL, cookieHeader: cookieJar.header, jsonBody: true),
            body: loginBody,
            session: session
        )
        cookieJar.absorb(loginResult.response)
        guard loginResult.status < 400 else {
            throw RemailAutoLoginService.errorForLoginStatus(
                status: loginResult.status,
                message: loginResult.message ?? "登录失败"
            )
        }

        var data = loginResult.json
        if RemailAutoLoginService.isTwoFactorRequired(data) {
            guard let provider = twoFactorCodeProvider else {
                throw RemailAutoLoginError.twoFactorRequired(
                    "该账号开启了两步验证，请在站点编辑页点击「测试连接并验证登录」并输入 6 位验证码"
                )
            }
            guard let rawCode = await provider() else {
                throw RemailAutoLoginError.twoFactorCancelled
            }
            let code = rawCode.filter { $0.isNumber }
            guard !code.isEmpty else {
                throw RemailAutoLoginError.twoFactorFailed("验证码格式无效")
            }
            guard let twoFactorURL = URL(string: "\(baseURL)/v1/login/2fa") else {
                throw RemailAutoLoginError.invalidURL("\(baseURL)/v1/login/2fa")
            }
            let twoFactorBody = try JSONSerialization.data(withJSONObject: ["code": code])
            let twoFactorResult = try await send(
                url: twoFactorURL,
                method: "POST",
                headers: baseHeaders(baseURL: baseURL, cookieHeader: cookieJar.header, jsonBody: true),
                body: twoFactorBody,
                session: session
            )
            cookieJar.absorb(twoFactorResult.response)
            guard twoFactorResult.status < 400 else {
                throw RemailAutoLoginError.twoFactorFailed(
                    twoFactorResult.message ?? "HTTP \(twoFactorResult.status)"
                )
            }
            data = twoFactorResult.json
        }

        guard let sid = cookieJar.cookies["sid"], !sid.isEmpty else {
            throw RemailAutoLoginError.missingSessionCookie
        }
        let header = cookieJar.header ?? "sid=\(sid)"
        let userInfo = RemailAutoLoginService.extractUserInfo(data)
        return RemailAutoLoginResult(
            cookieHeader: header,
            accountLabel: userInfo.label,
            detectedUserID: userInfo.id
        )
    }

    // MARK: - HTTP Helpers

    private static func baseHeaders(
        baseURL: String,
        cookieHeader: String?,
        jsonBody: Bool
    ) -> [String: String] {
        var headers: [String: String] = [
            "Accept": "application/json",
            "User-Agent": userAgent,
            "Origin": baseURL,
            "Referer": "\(baseURL)/login",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"
        ]
        if jsonBody {
            headers["Content-Type"] = "application/json"
        }
        if let cookieHeader, !cookieHeader.isEmpty {
            headers["Cookie"] = cookieHeader
        }
        return headers
    }

    private static func send(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        session: URLSession
    ) async throws -> RemailHTTPResult {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 25
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpBody = body

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw RemailAutoLoginError.loginFailed(0, "无效的服务器响应")
            }
            return RemailHTTPResult(status: http.statusCode, data: data, response: http)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as RemailAutoLoginError {
            throw error
        } catch {
            throw RelayAPIError.networkError(error.localizedDescription)
        }
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let bool = value as? Bool {
            return bool
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        return nil
    }
}

private struct RemailHTTPResult {
    let status: Int
    let data: Data
    let response: HTTPURLResponse

    var json: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    var bodyText: String {
        String(data: data, encoding: .utf8) ?? ""
    }

    var message: String? {
        if let json = json {
            if let message = json["message"] as? String, !message.isEmpty {
                return message
            }
            if let message = json["error"] as? String, !message.isEmpty {
                return message
            }
            if let errorObject = json["error"] as? [String: Any],
               let message = errorObject["message"] as? String,
               !message.isEmpty {
                return message
            }
            if let message = json["detail"] as? String, !message.isEmpty {
                return message
            }
        }
        let text = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(240))
    }
}

private struct RemailCookieJar {
    private(set) var cookies: [String: String] = [:]

    var header: String? {
        guard !cookies.isEmpty else { return nil }
        return cookies
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: "; ")
    }

    mutating func absorb(_ response: HTTPURLResponse) {
        var rawHeaders: [String] = []
        for (key, value) in response.allHeaderFields {
            let keyString = String(describing: key)
            if keyString.caseInsensitiveCompare("Set-Cookie") == .orderedSame {
                rawHeaders.append(String(describing: value))
            }
        }
        for rawHeader in rawHeaders {
            for cookieLine in Self.splitSetCookieHeader(rawHeader) {
                if let pair = Self.parseCookiePair(cookieLine) {
                    cookies[pair.name] = pair.value
                }
            }
        }
    }

    private static let splitRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #",\s*(?=[A-Za-z0-9_\-]+=)"#
    )

    private static func splitSetCookieHeader(_ raw: String) -> [String] {
        guard let regex = splitRegex else { return [raw] }
        let nsString = raw as NSString
        let fullRange = NSRange(location: 0, length: nsString.length)
        let matches = regex.matches(in: raw, range: fullRange)
        if matches.isEmpty {
            return [raw]
        }

        var parts: [String] = []
        var start = 0
        for match in matches {
            let length = match.range.location - start
            if length > 0 {
                let part = nsString.substring(with: NSRange(location: start, length: length))
                if !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parts.append(part)
                }
            }
            start = match.range.location + match.range.length
        }
        if start < nsString.length {
            let tail = nsString.substring(from: start)
            if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(tail)
            }
        }
        return parts
    }

    private static func parseCookiePair(_ raw: String) -> (name: String, value: String)? {
        let firstPart = raw
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map(String.init) ?? raw
        guard let equalsIndex = firstPart.firstIndex(of: "=") else { return nil }
        let name = String(firstPart[..<equalsIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let value = String(firstPart[firstPart.index(after: equalsIndex)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return (name, value)
    }
}
