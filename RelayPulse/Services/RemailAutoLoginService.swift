import Foundation
import UIKit
import WebKit

typealias RemailTwoFactorCodeProvider = @MainActor () async -> String?

enum RemailAutoLoginError: LocalizedError {
    case invalidURL(String)
    case hostUnavailable
    case webViewLoadFailed(String)
    case turnstileUnavailable(String)
    case turnstileInteractionRequired
    case turnstileRejected(String)
    case solverFailed(String)
    case invalidCredentials(String)
    case rateLimited(String)
    case twoFactorRequired(String)
    case twoFactorCancelled
    case twoFactorFailed(String)
    case loginFailed(Int, String)
    case missingSessionCookie

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "ReMail 登录地址无效：\(url)"
        case .hostUnavailable:
            return "无法创建后台登录页面，请在应用前台重试"
        case .webViewLoadFailed(let message):
            return "加载 ReMail 登录页失败：\(message)"
        case .turnstileUnavailable(let message):
            return "Cloudflare 人机验证不可用：\(message)"
        case .turnstileInteractionRequired:
            return "Cloudflare 要求人工完成人机验证。请点击「网页交互登录」手动完成一次，或在设置中配置 CapSolver / 2Captcha 进行纯后台过盾。"
        case .turnstileRejected(let message):
            return "Cloudflare 人机验证未通过：\(message)"
        case .solverFailed(let message):
            return "外部 Turnstile 验证服务失败：\(message)"
        case .invalidCredentials(let message):
            return "ReMail 邮箱或密码错误：\(message)"
        case .rateLimited(let message):
            return "ReMail 登录请求过于频繁，请稍后再试：\(message)"
        case .twoFactorRequired(let message):
            return message
        case .twoFactorCancelled:
            return "已取消 ReMail 两步验证，未完成登录"
        case .twoFactorFailed(let message):
            return "ReMail 两步验证失败：\(message)"
        case .loginFailed(let status, let message):
            if status <= 0 {
                return message
            }
            return "ReMail 登录失败（HTTP \(status)）：\(message)"
        case .missingSessionCookie:
            return "ReMail 登录成功但未返回有效会话 Cookie（sid）"
        }
    }
}

struct RemailAutoLoginResult {
    var cookieHeader: String
    var accountLabel: String?
    var detectedUserID: String?
}

enum RemailAutoLoginService {
    static func login(
        baseURL: String,
        email: String,
        password: String,
        twoFactorCodeProvider: RemailTwoFactorCodeProvider? = nil
    ) async throws -> RemailAutoLoginResult {
        let normalizedBase = RelayStation.normalizeBaseURL(baseURL)
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEmail.isEmpty, !password.isEmpty else {
            throw RemailAutoLoginError.invalidCredentials("请输入 ReMail 登录邮箱和密码")
        }
        guard let loginURL = URL(string: "\(normalizedBase)/login"),
              let scheme = loginURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              loginURL.host?.isEmpty == false else {
            throw RemailAutoLoginError.invalidURL("\(normalizedBase)/login")
        }

        var solverError: Error?

        if let solver = TurnstileSolverStore.activeConfiguration() {
            do {
                return try await RemailNativeLoginService.login(
                    baseURL: normalizedBase,
                    email: cleanEmail,
                    password: password,
                    solver: solver,
                    twoFactorCodeProvider: twoFactorCodeProvider
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as RemailAutoLoginError where !error.allowsHiddenWebFallback {
                throw error
            } catch {
                solverError = error
            }
        }

        do {
            return try await RemailHiddenWebLoginService.login(
                baseURL: normalizedBase,
                email: cleanEmail,
                password: password,
                twoFactorCodeProvider: twoFactorCodeProvider
            )
        } catch let error as RemailAutoLoginError {
            if let solverError, error.isTurnstileRelated {
                throw RemailAutoLoginError.turnstileUnavailable(
                    "外部验证服务失败（\(solverError.localizedDescription)）；内置 WebKit 自动登录也失败（\(error.localizedDescription)）"
                )
            }
            throw error
        }
    }

    static func errorForLoginStatus(status: Int, message: String) -> RemailAutoLoginError {
        let lower = message.lowercased()
        if status == 429 {
            return .rateLimited(message)
        }
        if status == 401 || status == 403 {
            if lower.contains("verification")
                || lower.contains("captcha")
                || lower.contains("turnstile")
                || lower.contains("human") {
                return .turnstileRejected(message)
            }
            return .invalidCredentials(message)
        }
        if status == 422
            || lower.contains("human verification")
            || lower.contains("turnstile")
            || lower.contains("captcha") {
            return .turnstileRejected(message)
        }
        return .loginFailed(status, message)
    }

    static func extractMessage(from data: [String: Any]?) -> String? {
        guard let data else { return nil }
        if let message = data["message"] as? String, !message.isEmpty {
            return message
        }
        if let message = data["error"] as? String, !message.isEmpty {
            return message
        }
        if let errorObject = data["error"] as? [String: Any],
           let message = errorObject["message"] as? String,
           !message.isEmpty {
            return message
        }
        if let message = data["detail"] as? String, !message.isEmpty {
            return message
        }
        return nil
    }

    static func isTwoFactorRequired(_ data: [String: Any]?) -> Bool {
        guard let data else { return false }
        if let flag = data["twoFactorRequired"] as? Bool {
            return flag
        }
        if let number = data["twoFactorRequired"] as? NSNumber {
            return number.boolValue
        }
        return false
    }

    static func extractUserInfo(_ data: [String: Any]?) -> (label: String?, id: String?) {
        guard let data else { return (nil, nil) }
        let user = (data["user"] as? [String: Any]) ?? data

        var detectedID: String?
        if let number = user["id"] as? NSNumber {
            detectedID = String(number.int64Value)
        } else if let string = user["id"] as? String, !string.isEmpty {
            detectedID = string
        }

        var label: String?
        for key in ["nickname", "name", "username", "email"] {
            if let value = user[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                label = value.trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return (label, detectedID)
    }
}

private extension RemailAutoLoginError {
    var allowsHiddenWebFallback: Bool {
        switch self {
        case .invalidCredentials, .rateLimited, .twoFactorRequired, .twoFactorCancelled, .twoFactorFailed:
            return false
        default:
            return true
        }
    }

    var isTurnstileRelated: Bool {
        switch self {
        case .turnstileUnavailable, .turnstileInteractionRequired, .turnstileRejected:
            return true
        default:
            return false
        }
    }
}

// MARK: - Hidden WKWebView Auto Login (No Manual Interaction When Turnstile Is Non-Interactive)

enum RemailHiddenWebLoginService {
    @MainActor
    static func login(
        baseURL: String,
        email: String,
        password: String,
        twoFactorCodeProvider: RemailTwoFactorCodeProvider? = nil
    ) async throws -> RemailAutoLoginResult {
        let session = RemailHiddenWebLoginSession(baseURL: baseURL, email: email, password: password)
        return try await session.performLogin(twoFactorCodeProvider: twoFactorCodeProvider)
    }
}

@MainActor
private final class RemailHiddenWebLoginSession {
    private let baseURL: String
    private let email: String
    private let password: String
    private var webView: WKWebView?

    init(baseURL: String, email: String, password: String) {
        self.baseURL = baseURL
        self.email = email
        self.password = password
    }

    func performLogin(twoFactorCodeProvider: RemailTwoFactorCodeProvider?) async throws -> RemailAutoLoginResult {
        defer { cleanup() }
        guard let loginURL = URL(string: "\(baseURL)/login") else {
            throw RemailAutoLoginError.invalidURL("\(baseURL)/login")
        }

        let webView = makeWebView()
        self.webView = webView
        try attach(webView)

        var request = URLRequest(url: loginURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 25)
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        webView.load(request)

        try await waitUntilPageReady(webView)

        let loginEnvelope = try await runJavaScript(Self.loginScript, arguments: [
            "email": email,
            "password": password
        ])
        var loginData = try validateEnvelope(loginEnvelope)

        if RemailAutoLoginService.isTwoFactorRequired(loginData) {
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
            let twoFactorEnvelope = try await runJavaScript(Self.twoFactorScript, arguments: ["code": code])
            loginData = try validateEnvelope(twoFactorEnvelope)
        }

        let cookies = try await captureCookies(from: webView)
        let userInfo = RemailAutoLoginService.extractUserInfo(loginData)
        return RemailAutoLoginResult(
            cookieHeader: cookies.header,
            accountLabel: userInfo.label,
            detectedUserID: userInfo.id
        )
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.02
        webView.isOpaque = false
        webView.backgroundColor = .clear
        return webView
    }

    private func attach(_ webView: WKWebView) throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let orderedScenes = scenes.sorted { lhs, rhs in
            let lhsRank = lhs.activationState == .foregroundActive ? 0 : (lhs.activationState == .foregroundInactive ? 1 : 2)
            let rhsRank = rhs.activationState == .foregroundActive ? 0 : (rhs.activationState == .foregroundInactive ? 1 : 2)
            return lhsRank < rhsRank
        }
        let windows = orderedScenes.flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow })
            ?? windows.first(where: { !$0.isHidden }),
              let rootView = window.rootViewController?.view else {
            throw RemailAutoLoginError.hostUnavailable
        }

        webView.translatesAutoresizingMaskIntoConstraints = false
        rootView.insertSubview(webView, at: 0)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            webView.topAnchor.constraint(equalTo: rootView.topAnchor),
            webView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor)
        ])
        rootView.layoutIfNeeded()
    }

    private func cleanup() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
    }

    private func waitUntilPageReady(_ webView: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(20)
        let expectedHost = URL(string: baseURL)?.host?.lowercased() ?? ""
        let probe = "JSON.stringify({ready: document.readyState, href: String(location.href || '')})"

        while Date() < deadline {
            try Task.checkCancellation()
            if let value = try? await webView.evaluateJavaScript(probe),
               let raw = value as? String,
               let data = raw.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (object["ready"] as? String) == "complete" {
                let href = (object["href"] as? String) ?? ""
                if expectedHost.isEmpty {
                    return
                }
                if let host = URL(string: href)?.host?.lowercased(),
                   host == expectedHost || host.hasSuffix(".\(expectedHost)") || expectedHost.hasSuffix(".\(host)") {
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        throw RemailAutoLoginError.webViewLoadFailed("加载登录页超时（\(baseURL)/login）")
    }

    private func runJavaScript(_ body: String, arguments: [String: Any]) async throws -> [String: Any] {
        guard let webView else {
            throw RemailAutoLoginError.hostUnavailable
        }

        var callError: Error?
        do {
            // The script stores its JSON envelope on `window.__remailAutoResult`.
            // Do not rely on callAsyncJavaScript's return-value bridging, which can
            // produce non-String values on some WebKit/iOS versions.
            _ = try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page)
        } catch let error as RemailAutoLoginError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            callError = error
        }

        for _ in 0..<10 {
            if let value = try? await webView.evaluateJavaScript("window.__remailAutoResult || ''"),
               let raw = value as? String,
               !raw.isEmpty,
               let data = raw.data(using: .utf8),
               let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                return object
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        if let callError {
            throw RemailAutoLoginError.loginFailed(0, "内置登录脚本执行失败：\(callError.localizedDescription)")
        }

        var diagnostic = ""
        if let value = try? await webView.evaluateJavaScript(
            "JSON.stringify({ready: document.readyState, href: String(location.href || ''), hasTurnstile: !!window.turnstile, resultType: typeof window.__remailAutoResult})"
        ),
           let text = value as? String {
            diagnostic = text
        }
        throw RemailAutoLoginError.loginFailed(
            0,
            "内置登录脚本返回了无法解析的数据" + (diagnostic.isEmpty ? "" : "（\(diagnostic)）")
        )
    }

    private func validateEnvelope(_ envelope: [String: Any]) throws -> [String: Any]? {
        let ok = (envelope["ok"] as? NSNumber)?.boolValue ?? (envelope["ok"] as? Bool ?? false)
        let stage = (envelope["stage"] as? String) ?? "login"
        let status = (envelope["status"] as? NSNumber)?.intValue ?? (envelope["status"] as? Int ?? 0)
        let data = envelope["data"] as? [String: Any]
        let raw = (envelope["raw"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (envelope["message"] as? String)
            ?? RemailAutoLoginService.extractMessage(from: data)
            ?? (raw?.isEmpty == false ? raw : nil)
            ?? "未知错误"

        guard ok else {
            if stage == "turnstile" {
                if message.contains("TURNSTILE_INTERACTION_REQUIRED")
                    || message.contains("TURNSTILE_TIMEOUT")
                    || message.contains("TURNSTILE_EXPIRED") {
                    throw RemailAutoLoginError.turnstileInteractionRequired
                }
                if message.contains("TURNSTILE_SCRIPT_FAILED") {
                    throw RemailAutoLoginError.turnstileUnavailable("无法加载 Cloudflare Turnstile 验证脚本")
                }
                throw RemailAutoLoginError.turnstileUnavailable(message)
            }
            if stage == "config" {
                throw RemailAutoLoginError.turnstileUnavailable("读取 Turnstile 配置失败：\(message)")
            }
            if stage == "2fa" {
                throw RemailAutoLoginError.twoFactorFailed(message)
            }
            throw RemailAutoLoginService.errorForLoginStatus(status: status, message: message)
        }
        return data
    }

    private func captureCookies(from webView: WKWebView) async throws -> (header: String, map: [String: String]) {
        let targetHost = URL(string: baseURL)?.host?.lowercased() ?? ""
        var map: [String: String] = [:]

        for attempt in 0..<8 {
            let allCookies: [HTTPCookie] = await withCheckedContinuation { continuation in
                webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                    continuation.resume(returning: cookies)
                }
            }
            map = [:]
            for cookie in allCookies {
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let matches = targetHost.isEmpty
                    || domain.isEmpty
                    || targetHost == domain
                    || targetHost.hasSuffix(".\(domain)")
                if matches {
                    map[cookie.name] = cookie.value
                }
            }
            if let sid = map["sid"], !sid.isEmpty {
                let header = map.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
                return (header, map)
            }
            if attempt < 7 {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        throw RemailAutoLoginError.missingSessionCookie
    }

    // MARK: - Page Scripts

    private static let loginScript = #"""
    window.__remailAutoResult = null;
    const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
    const encode = (value) => {
      const text = JSON.stringify(value);
      window.__remailAutoResult = text;
      return text;
    };

    function stageError(message, stage, status) {
      const error = new Error(message);
      error.stage = stage;
      error.status = status || 0;
      return error;
    }

    async function ensureTurnstileLoaded() {
      for (let i = 0; i < 20; i++) {
        if (window.turnstile && typeof window.turnstile.render === "function") return;
        await sleep(100);
      }

      const existing = document.querySelector('script[src*="challenges.cloudflare.com/turnstile"]');
      if (existing) {
        await new Promise((resolve) => {
          if (window.turnstile) { resolve(); return; }
          let settled = false;
          const done = () => { if (!settled) { settled = true; resolve(); } };
          existing.addEventListener("load", done, { once: true });
          existing.addEventListener("error", done, { once: true });
          setTimeout(done, 4000);
        });
      }

      if (!(window.turnstile && typeof window.turnstile.render === "function")) {
        await new Promise((resolve, reject) => {
          const script = document.createElement("script");
          script.src = "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit";
          script.async = true;
          script.defer = true;
          script.onload = () => resolve();
          script.onerror = () => reject(new Error("TURNSTILE_SCRIPT_FAILED"));
          document.head.appendChild(script);
        });
      }

      for (let i = 0; i < 50; i++) {
        if (window.turnstile && typeof window.turnstile.render === "function") return;
        await sleep(100);
      }
      throw new Error("TURNSTILE_SCRIPT_FAILED");
    }

    async function getTurnstileToken() {
      const configResponse = await fetch("/v1/turnstile/config", {
        method: "GET",
        credentials: "include",
        headers: { "Accept": "application/json" }
      });
      let config = {};
      try { config = await configResponse.json(); } catch (e) {}
      if (!configResponse.ok) {
        const message = (config && (config.message || config.error)) || "Turnstile config failed";
        throw stageError(message, "config", configResponse.status);
      }
      if (config.enabled === false) {
        return "captcha-disabled";
      }

      const siteKey = config.siteKey || "";
      if (!siteKey) {
        throw stageError("Turnstile siteKey missing", "config", 0);
      }
      await ensureTurnstileLoaded();

      let lastError = null;
      for (let attempt = 0; attempt < 2; attempt++) {
        const host = document.createElement("div");
        host.id = "__remail_auto_turnstile_" + attempt;
        host.style.cssText = "position:fixed;left:0;bottom:0;width:300px;height:90px;z-index:2147483646;";
        (document.body || document.documentElement).appendChild(host);

        try {
          const token = await new Promise((resolve, reject) => {
            let settled = false;
            let timer = null;
            const finish = (callback, value) => {
              if (settled) return;
              settled = true;
              if (timer !== null) clearTimeout(timer);
              callback(value);
            };
            timer = setTimeout(
              () => finish(reject, new Error("TURNSTILE_INTERACTION_REQUIRED")),
              25000
            );
            try {
              window.turnstile.render(host, {
                sitekey: siteKey,
                action: "login",
                appearance: "interaction-only",
                theme: "auto",
                size: "flexible",
                callback: (value) => finish(resolve, value),
                "expired-callback": () => finish(reject, new Error("TURNSTILE_EXPIRED")),
                "error-callback": (code) => finish(reject, new Error("TURNSTILE_ERROR:" + code)),
                "timeout-callback": () => finish(reject, new Error("TURNSTILE_INTERACTION_REQUIRED"))
              });
            } catch (error) {
              finish(reject, error);
            }
          });
          if (token) return token;
          throw new Error("TURNSTILE_EMPTY_TOKEN");
        } catch (error) {
          try { host.remove(); } catch (e) {}
          const message = String((error && error.message) || error);
          if (message.indexOf("TURNSTILE_INTERACTION_REQUIRED") !== -1
              || message.indexOf("TURNSTILE_TIMEOUT") !== -1) {
            throw error;
          }
          lastError = error;
          await sleep(600);
        }
      }
      throw lastError || new Error("TURNSTILE_ERROR");
    }

    try {
      let lastEnvelope = null;
      for (let attempt = 0; attempt < 2; attempt++) {
        let turnstileToken = "";
        try {
          turnstileToken = await getTurnstileToken();
        } catch (error) {
          const message = String((error && error.message) || error);
          const stage = (error && error.stage) || "turnstile";
          return encode({
            ok: false,
            stage: stage,
            status: (error && error.status) || 0,
            message: message
          });
        }

        const loginResponse = await fetch("/v1/login", {
          method: "POST",
          credentials: "include",
          headers: {
            "Content-Type": "application/json",
            "Accept": "application/json"
          },
          body: JSON.stringify({
            email: email,
            password: password,
            turnstileToken: turnstileToken
          })
        });
        const rawText = await loginResponse.text();
        let parsed = null;
        try { parsed = JSON.parse(rawText); } catch (e) {}
        lastEnvelope = {
          ok: loginResponse.ok,
          stage: "login",
          status: loginResponse.status,
          data: parsed,
          raw: rawText.slice(0, 800)
        };
        if (loginResponse.ok) {
          return encode(lastEnvelope);
        }
        if (loginResponse.status === 422 && attempt === 0) {
          await sleep(500);
          continue;
        }
        return encode(lastEnvelope);
      }
      return encode(lastEnvelope || { ok: false, stage: "login", message: "Login failed" });
    } catch (error) {
      const message = String((error && error.message) || error);
      const stage = message.indexOf("TURNSTILE_") === 0 ? "turnstile" : "login";
      return encode({ ok: false, stage: stage, message: message });
    }
    """#

    private static let twoFactorScript = #"""
    window.__remailAutoResult = null;
    const encode = (value) => {
      const text = JSON.stringify(value);
      window.__remailAutoResult = text;
      return text;
    };
    try {
      const response = await fetch("/v1/login/2fa", {
        method: "POST",
        credentials: "include",
        headers: {
          "Content-Type": "application/json",
          "Accept": "application/json"
        },
        body: JSON.stringify({ code: code })
      });
      const rawText = await response.text();
      let parsed = null;
      try { parsed = JSON.parse(rawText); } catch (e) {}
      return encode({
        ok: response.ok,
        stage: "2fa",
        status: response.status,
        data: parsed,
        raw: rawText.slice(0, 800)
      });
    } catch (error) {
      return encode({
        ok: false,
        stage: "2fa",
        message: String((error && error.message) || error)
      });
    }
    """#
}
