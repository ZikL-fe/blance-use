import Foundation

enum TurnstileSolverProvider: String, Codable, CaseIterable, Identifiable {
    case capSolver = "capsolver"
    case twoCaptcha = "2captcha"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .capSolver: return "CapSolver"
        case .twoCaptcha: return "2Captcha"
        }
    }

    var websiteLabel: String {
        switch self {
        case .capSolver: return "capsolver.com"
        case .twoCaptcha: return "2captcha.com"
        }
    }
}

struct TurnstileSolverSettings: Codable, Equatable {
    var enabled: Bool = false
    var provider: TurnstileSolverProvider = .capSolver
}

struct TurnstileSolverConfiguration {
    let provider: TurnstileSolverProvider
    let apiKey: String
}

enum TurnstileSolverStore {
    private static let settingsKey = "relaypulse.remail.turnstileSolver.v1"

    static func loadSettings() -> TurnstileSolverSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let decoded = try? JSONDecoder().decode(TurnstileSolverSettings.self, from: data) else {
            return TurnstileSolverSettings()
        }
        return decoded
    }

    static func saveSettings(_ settings: TurnstileSolverSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    static func loadAPIKey() -> String {
        KeychainStore.loadTurnstileSolverKey().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func saveAPIKey(_ key: String) {
        KeychainStore.saveTurnstileSolverKey(key.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func activeConfiguration() -> TurnstileSolverConfiguration? {
        let settings = loadSettings()
        guard settings.enabled else { return nil }
        let key = loadAPIKey()
        guard !key.isEmpty else { return nil }
        return TurnstileSolverConfiguration(provider: settings.provider, apiKey: key)
    }
}

enum RemailTurnstileSolver {
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/19.0 Mobile/15E148 Safari/604.1"
    private static let capSolverCreateURL = "https://api.capsolver.com/createTask"
    private static let capSolverResultURL = "https://api.capsolver.com/getTaskResult"
    private static let twoCaptchaCreateURL = "https://2captcha.com/in.php"
    private static let twoCaptchaResultURL = "https://2captcha.com/res.php"

    static func solve(
        provider: TurnstileSolverProvider,
        apiKey: String,
        websiteURL: String,
        siteKey: String,
        action: String = "login",
        timeout: TimeInterval = 75
    ) async throws -> String {
        switch provider {
        case .capSolver:
            return try await solveCapSolver(
                apiKey: apiKey,
                websiteURL: websiteURL,
                siteKey: siteKey,
                action: action,
                timeout: timeout
            )
        case .twoCaptcha:
            return try await solveTwoCaptcha(
                apiKey: apiKey,
                websiteURL: websiteURL,
                siteKey: siteKey,
                action: action,
                timeout: timeout
            )
        }
    }

    // MARK: - CapSolver

    private static func solveCapSolver(
        apiKey: String,
        websiteURL: String,
        siteKey: String,
        action: String,
        timeout: TimeInterval
    ) async throws -> String {
        let session = makeSession()
        guard let createURL = URL(string: capSolverCreateURL),
              let resultURL = URL(string: capSolverResultURL) else {
            throw RemailAutoLoginError.solverFailed("CapSolver 地址无效")
        }

        let createPayload: [String: Any] = [
            "clientKey": apiKey,
            "task": [
                "type": "AntiTurnstileTaskProxyLess",
                "websiteURL": websiteURL,
                "websiteKey": siteKey,
                "metadata": ["action": action]
            ]
        ]
        let createResult = try await postJSON(url: createURL, payload: createPayload, session: session)
        if intValue(createResult.json?["errorId"]) ?? 0 != 0 {
            throw RemailAutoLoginError.solverFailed(capSolverError(createResult.json) ?? "CapSolver 创建任务失败")
        }
        guard let taskId = createResult.json?["taskId"] as? String, !taskId.isEmpty else {
            throw RemailAutoLoginError.solverFailed("CapSolver 未返回 taskId")
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 1_500_000_000)

            let pollResult = try await postJSON(
                url: resultURL,
                payload: ["clientKey": apiKey, "taskId": taskId],
                session: session
            )
            if intValue(pollResult.json?["errorId"]) ?? 0 != 0 {
                throw RemailAutoLoginError.solverFailed(capSolverError(pollResult.json) ?? "CapSolver 查询任务失败")
            }
            if let status = pollResult.json?["status"] as? String {
                if status == "ready" {
                    if let token = (pollResult.json?["solution"] as? [String: Any])?["token"] as? String,
                       !token.isEmpty {
                        return token
                    }
                    throw RemailAutoLoginError.solverFailed("CapSolver 返回成功但缺少 token")
                }
                if status == "processing" {
                    continue
                }
            }
        }
        throw RemailAutoLoginError.solverFailed("CapSolver 验证超时")
    }

    private static func capSolverError(_ json: [String: Any]?) -> String? {
        if let desc = json?["errorDescription"] as? String, !desc.isEmpty {
            return desc
        }
        if let code = json?["errorCode"] as? String, !code.isEmpty {
            return "错误码 \(code)"
        }
        return nil
    }

    // MARK: - 2Captcha

    private static func solveTwoCaptcha(
        apiKey: String,
        websiteURL: String,
        siteKey: String,
        action: String,
        timeout: TimeInterval
    ) async throws -> String {
        let session = makeSession()
        guard let createURL = URL(string: twoCaptchaCreateURL),
              let resultURL = URL(string: twoCaptchaResultURL) else {
            throw RemailAutoLoginError.solverFailed("2Captcha 地址无效")
        }

        let formBody = try formEncoded([
            "key": apiKey,
            "method": "turnstile",
            "sitekey": siteKey,
            "pageurl": websiteURL,
            "action": action,
            "json": "1"
        ])
        var createReq = URLRequest(url: createURL)
        createReq.httpMethod = "POST"
        createReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        createReq.setValue("application/json", forHTTPHeaderField: "Accept")
        createReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        createReq.httpBody = formBody
        let createResult = try await perform(createReq, session: session)

        guard let createJSON = createResult.json else {
            throw RemailAutoLoginError.solverFailed("2Captcha 返回异常：\(String(createResult.text.prefix(160)))")
        }
        guard intValue(createJSON["status"]) == 1,
              let requestId = createJSON["request"] as? String,
              !requestId.isEmpty else {
            let message = (createJSON["request"] as? String) ?? "2Captcha 创建任务失败"
            throw RemailAutoLoginError.solverFailed(message)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 2_000_000_000)

            guard var components = URLComponents(string: twoCaptchaResultURL) else {
                throw RemailAutoLoginError.solverFailed("2Captcha 查询地址无效")
            }
            components.queryItems = [
                URLQueryItem(name: "key", value: apiKey),
                URLQueryItem(name: "action", value: "get"),
                URLQueryItem(name: "id", value: requestId),
                URLQueryItem(name: "json", value: "1")
            ]
            guard let pollURL = components.url else {
                throw RemailAutoLoginError.solverFailed("2Captcha 查询参数无效")
            }
            var pollReq = URLRequest(url: pollURL)
            pollReq.httpMethod = "GET"
            pollReq.setValue("application/json", forHTTPHeaderField: "Accept")
            pollReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            let pollResult = try await perform(pollReq, session: session)

            guard let pollJSON = pollResult.json else {
                continue
            }
            let status = intValue(pollJSON["status"]) ?? 0
            let request = (pollJSON["request"] as? String) ?? ""
            if status == 1, !request.isEmpty {
                return request
            }
            if status == 0, request.uppercased().contains("NOT_READY") {
                continue
            }
            throw RemailAutoLoginError.solverFailed(request.isEmpty ? "2Captcha 验证失败" : request)
        }
        throw RemailAutoLoginError.solverFailed("2Captcha 验证超时")
    }

    // MARK: - HTTP Helpers

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }

    private static func postJSON(
        url: URL,
        payload: [String: Any],
        session: URLSession
    ) async throws -> (status: Int, json: [String: Any]?, text: String) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return try await perform(request, session: session)
    }

    private static func perform(
        _ request: URLRequest,
        session: URLSession
    ) async throws -> (status: Int, json: [String: Any]?, text: String) {
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let text = String(data: data, encoding: .utf8) ?? ""
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return (status, json, text)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw RemailAutoLoginError.solverFailed("请求验证服务失败：\(error.localizedDescription)")
        }
    }

    private static func formEncoded(_ params: [String: String]) throws -> Data {
        var components = URLComponents()
        components.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let encoded = components.percentEncodedQuery,
              let data = encoded.data(using: .utf8) else {
            throw RemailAutoLoginError.solverFailed("无法编码验证服务请求")
        }
        return data
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let string = value as? String {
            return Int(string)
        }
        return nil
    }
}
