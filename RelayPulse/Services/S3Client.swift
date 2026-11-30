import Foundation
import CryptoKit

enum S3Client {
    private static let hkdfInfo = Data("RelayPulse-S3-Backup-AES-GCM-v1".utf8)
    private static let emptyPayloadSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    // MARK: - Public S3 Operations

    static func testConnection(config: S3Config, credentials: S3Credentials) async throws {
        var queryItems: [(String, String)] = [
            ("list-type", "2"),
            ("max-keys", "1")
        ]
        let prefix = config.normalizedPrefix
        if !prefix.isEmpty {
            queryItems.append(("prefix", prefix))
        }
        let data = try await sendSignedRequest(
            method: "GET",
            objectKey: nil,
            queryItems: queryItems,
            body: nil,
            contentType: nil,
            config: config,
            credentials: credentials
        )
        _ = try parseListObjectsResponse(data, statusCode: 200)
    }

    static func listBackups(config: S3Config, credentials: S3Credentials) async throws -> [S3RemoteBackupItem] {
        let queryItems: [(String, String)] = [
            ("list-type", "2"),
            ("prefix", config.normalizedPrefix),
            ("max-keys", "100")
        ]
        let data = try await sendSignedRequest(
            method: "GET",
            objectKey: nil,
            queryItems: queryItems,
            body: nil,
            contentType: nil,
            config: config,
            credentials: credentials
        )
        let items = try parseListObjectsResponse(data, statusCode: 200)
        return items
            .filter { !$0.key.hasSuffix("/") && $0.key.lowercased().hasSuffix(".json") }
            .sorted { lhs, rhs in
                let lhsDate = lhs.lastModified ?? .distantPast
                let rhsDate = rhs.lastModified ?? .distantPast
                if lhsDate != rhsDate {
                    return lhsDate > rhsDate
                }
                return lhs.key > rhs.key
            }
    }

    static func uploadObject(
        key: String,
        data: Data,
        contentType: String = "application/json",
        config: S3Config,
        credentials: S3Credentials
    ) async throws {
        let cleanKey = try validatedObjectKey(key)
        _ = try await sendSignedRequest(
            method: "PUT",
            objectKey: cleanKey,
            queryItems: [],
            body: data,
            contentType: contentType,
            config: config,
            credentials: credentials
        )
    }

    static func downloadObject(
        key: String,
        config: S3Config,
        credentials: S3Credentials
    ) async throws -> Data {
        let cleanKey = try validatedObjectKey(key)
        return try await sendSignedRequest(
            method: "GET",
            objectKey: cleanKey,
            queryItems: [],
            body: nil,
            contentType: nil,
            config: config,
            credentials: credentials
        )
    }

    static func deleteObject(
        key: String,
        config: S3Config,
        credentials: S3Credentials
    ) async throws {
        let cleanKey = try validatedObjectKey(key)
        _ = try await sendSignedRequest(
            method: "DELETE",
            objectKey: cleanKey,
            queryItems: [],
            body: nil,
            contentType: nil,
            config: config,
            credentials: credentials
        )
    }

    // MARK: - Client-Side Encryption (HKDF<SHA256> + AES-GCM)

    static func encryptPayload(
        _ data: Data,
        passphrase: String
    ) throws -> (ciphertextBase64: String, saltBase64: String) {
        guard !passphrase.isEmpty else {
            throw S3BackupError.encryptionFailed("加密口令不能为空")
        }

        var rng = SystemRandomNumberGenerator()
        var saltBytes = [UInt8](repeating: 0, count: 32)
        for index in saltBytes.indices {
            saltBytes[index] = rng.next()
        }
        let salt = Data(saltBytes)
        let key = deriveSymmetricKey(passphrase: passphrase, salt: salt)

        do {
            let sealedBox = try AES.GCM.seal(data, using: key)
            guard let combined = sealedBox.combined else {
                throw S3BackupError.encryptionFailed("无法生成 AES-GCM 组合密文")
            }
            return (
                ciphertextBase64: combined.base64EncodedString(),
                saltBase64: salt.base64EncodedString()
            )
        } catch let error as S3BackupError {
            throw error
        } catch {
            throw S3BackupError.encryptionFailed(error.localizedDescription)
        }
    }

    static func decryptPayload(
        ciphertextBase64: String,
        saltBase64: String,
        passphrase: String
    ) throws -> Data {
        guard !passphrase.isEmpty else {
            throw S3BackupError.decryptionPassphraseRequired
        }
        guard let combinedData = Data(base64Encoded: ciphertextBase64),
              let saltData = Data(base64Encoded: saltBase64),
              !saltData.isEmpty else {
            throw S3BackupError.invalidBackupFormat("加密负载或盐值格式无效")
        }

        let key = deriveSymmetricKey(passphrase: passphrase, salt: saltData)
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: combinedData)
            return try AES.GCM.open(sealedBox, using: key)
        } catch {
            throw S3BackupError.decryptionFailed
        }
    }

    private static func deriveSymmetricKey(passphrase: String, salt: Data) -> SymmetricKey {
        let inputKey = SymmetricKey(data: Data(passphrase.utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: salt,
            info: hkdfInfo,
            outputByteCount: 32
        )
    }

    // MARK: - HTTP Execution & AWS SigV4 Signing

    private struct ResolvedEndpoint {
        let scheme: String
        let host: String
        let hostHeader: String
        let port: Int?
        let canonicalURI: String
        let canonicalQueryString: String
        let url: URL
    }

    private static func sendSignedRequest(
        method: String,
        objectKey: String?,
        queryItems: [(String, String)],
        body: Data?,
        contentType: String?,
        config: S3Config,
        credentials: S3Credentials
    ) async throws -> Data {
        let trimmedRegion = config.region.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBucket = config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let accessKeyID = credentials.accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secretAccessKey = credentials.secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionToken = credentials.sessionToken.trimmingCharacters(in: .whitespacesAndNewlines)

        guard config.isConfigured else {
            throw S3BackupError.invalidConfiguration("请填写 Endpoint、Region 和 Bucket")
        }
        guard !trimmedBucket.contains("/") else {
            throw S3BackupError.invalidConfiguration("Bucket 名称不能包含 '/'")
        }
        guard !accessKeyID.isEmpty && !secretAccessKey.isEmpty else {
            throw S3BackupError.invalidConfiguration("请填写 Access Key ID 和 Secret Access Key")
        }

        let resolved = try buildEndpoint(
            rawEndpoint: config.endpoint,
            bucket: trimmedBucket,
            usePathStyle: config.usePathStyle,
            objectKey: objectKey,
            queryItems: queryItems
        )

        var request = URLRequest(url: resolved.url)
        request.httpMethod = method
        request.httpBody = body

        let payloadHash = body.map { sha256Hex($0) } ?? emptyPayloadSHA256
        let (amzDate, dateStamp) = currentSigV4Timestamps()

        var signedHeaderMap: [String: String] = [
            "host": resolved.hostHeader,
            "x-amz-content-sha256": payloadHash,
            "x-amz-date": amzDate
        ]
        if !sessionToken.isEmpty {
            signedHeaderMap["x-amz-security-token"] = sessionToken
        }
        if let contentType, !contentType.isEmpty {
            signedHeaderMap["content-type"] = contentType
        }

        let sortedHeaders = signedHeaderMap
            .map { (key: $0.key.lowercased(), value: normalizeHeaderValue($0.value)) }
            .sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }

        let canonicalHeaders = sortedHeaders.map { "\($0.key):\($0.value)\n" }.joined()
        let signedHeaders = sortedHeaders.map(\.key).joined(separator: ";")

        let canonicalRequest = [
            method,
            resolved.canonicalURI,
            resolved.canonicalQueryString,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(trimmedRegion)/s3/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(Data(canonicalRequest.utf8))
        ].joined(separator: "\n")

        let signature = computeSigV4Signature(
            secretAccessKey: secretAccessKey,
            dateStamp: dateStamp,
            region: trimmedRegion,
            service: "s3",
            stringToSign: stringToSign
        )

        let authorization = "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

        for (headerKey, headerValue) in sortedHeaders {
            request.setValue(headerValue, forHTTPHeaderField: headerKey)
        }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw S3BackupError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw S3BackupError.networkError("未收到有效的 HTTP 响应")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let errorMessage = extractHTTPErrorMessage(data: data, statusCode: httpResponse.statusCode)
            throw S3BackupError.httpError(statusCode: httpResponse.statusCode, message: errorMessage)
        }

        return data
    }

    private static func validatedObjectKey(_ rawKey: String) throws -> String {
        var key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        while key.hasPrefix("/") {
            key.removeFirst()
        }
        guard !key.isEmpty else {
            throw S3BackupError.invalidURL("对象 Key 不能为空")
        }
        return key
    }

    private static func buildEndpoint(
        rawEndpoint: String,
        bucket: String,
        usePathStyle: Bool,
        objectKey: String?,
        queryItems: [(String, String)]
    ) throws -> ResolvedEndpoint {
        var cleaned = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.lowercased().hasPrefix("http://") && !cleaned.lowercased().hasPrefix("https://") {
            cleaned = "https://" + cleaned
        }

        guard var components = URLComponents(string: cleaned),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let rawHost = components.host,
              !rawHost.isEmpty else {
            throw S3BackupError.invalidURL(rawEndpoint)
        }

        let effectivePort: Int?
        if let port = components.port {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            effectivePort = isDefaultPort ? nil : port
        } else {
            effectivePort = nil
        }

        let finalHost: String
        if usePathStyle {
            finalHost = rawHost
        } else {
            finalHost = "\(bucket).\(rawHost)"
        }

        let formattedHostForHeader: String
        if finalHost.contains(":") && !finalHost.hasPrefix("[") {
            formattedHostForHeader = "[\(finalHost)]"
        } else {
            formattedHostForHeader = finalHost
        }
        let hostHeader = effectivePort.map { "\(formattedHostForHeader):\($0)" } ?? formattedHostForHeader

        var basePath = components.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }

        var pathSegments: [String] = []
        if !basePath.isEmpty && basePath != "/" {
            let baseParts = basePath.split(separator: "/").map(String.init)
            pathSegments.append(contentsOf: baseParts.map { awsURIEncode($0, encodeSlash: true) })
        }
        if usePathStyle {
            pathSegments.append(awsURIEncode(bucket, encodeSlash: true))
        }
        if let objectKey, !objectKey.isEmpty {
            pathSegments.append(awsURIEncode(objectKey, encodeSlash: false))
        }

        let canonicalURI: String
        if pathSegments.isEmpty {
            canonicalURI = "/"
        } else {
            canonicalURI = "/" + pathSegments.joined(separator: "/")
        }

        let encodedQueryPairs = queryItems
            .map { (name: awsURIEncode($0.0, encodeSlash: true), value: awsURIEncode($0.1, encodeSlash: true)) }
            .sorted { lhs, rhs in
                if lhs.name != rhs.name {
                    return lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8)
                }
                return lhs.value.utf8.lexicographicallyPrecedes(rhs.value.utf8)
            }
        let canonicalQueryString = encodedQueryPairs
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "&")

        components.scheme = scheme
        components.host = finalHost
        components.port = effectivePort
        components.percentEncodedPath = canonicalURI
        components.percentEncodedQuery = canonicalQueryString.isEmpty ? nil : canonicalQueryString

        guard let url = components.url else {
            throw S3BackupError.invalidURL(rawEndpoint)
        }

        return ResolvedEndpoint(
            scheme: scheme,
            host: finalHost,
            hostHeader: hostHeader,
            port: effectivePort,
            canonicalURI: canonicalURI,
            canonicalQueryString: canonicalQueryString,
            url: url
        )
    }

    // MARK: - SigV4 Helpers

    private static func currentSigV4Timestamps() -> (amzDate: String, dateStamp: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = formatter.string(from: Date())
        let dateStamp = String(amzDate.prefix(8))
        return (amzDate, dateStamp)
    }

    private static func computeSigV4Signature(
        secretAccessKey: String,
        dateStamp: String,
        region: String,
        service: String,
        stringToSign: String
    ) -> String {
        let kSecret = Data(("AWS4" + secretAccessKey).utf8)
        let kDate = hmacSHA256(key: kSecret, data: Data(dateStamp.utf8))
        let kRegion = hmacSHA256(key: kDate, data: Data(region.utf8))
        let kService = hmacSHA256(key: kRegion, data: Data(service.utf8))
        let kSigning = hmacSHA256(key: kService, data: Data("aws4_request".utf8))
        let signature = hmacSHA256(key: kSigning, data: Data(stringToSign.utf8))
        return hexString(signature)
    }

    private static func hmacSHA256(key: Data, data: Data) -> Data {
        let symmetricKey = SymmetricKey(data: key)
        let code = HMAC<SHA256>.authenticationCode(for: data, using: symmetricKey)
        return Data(code)
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return hexString(digest)
    }

    private static func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizeHeaderValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")
    }

    /// Percent-encodes UTF-8 bytes according to RFC 3986 for AWS SigV4.
    private static func awsURIEncode(_ input: String, encodeSlash: Bool) -> String {
        var result = ""
        result.reserveCapacity(input.utf8.count)
        for byte in input.utf8 {
            let isUpperAlpha = (0x41...0x5A).contains(byte)
            let isLowerAlpha = (0x61...0x7A).contains(byte)
            let isDigit = (0x30...0x39).contains(byte)
            let isUnreservedSymbol = byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E // - . _ ~
            let isSlash = byte == 0x2F

            if isUpperAlpha || isLowerAlpha || isDigit || isUnreservedSymbol || (!encodeSlash && isSlash) {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }

    // MARK: - XML Parsing

    private static func extractHTTPErrorMessage(data: Data, statusCode: Int) -> String {
        if !data.isEmpty {
            let delegate = S3XMLParserDelegate()
            let parser = XMLParser(data: data)
            parser.delegate = delegate
            if parser.parse(), delegate.hasErrorElement {
                return delegate.formattedErrorMessage
            }
            if let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return String(text.prefix(300))
            }
        }
        return HTTPURLResponse.localizedString(forStatusCode: statusCode)
    }

    private static func parseListObjectsResponse(_ data: Data, statusCode: Int) throws -> [S3RemoteBackupItem] {
        guard !data.isEmpty else {
            throw S3BackupError.xmlParseError("S3 返回空响应体")
        }

        let delegate = S3XMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "无效的 XML 格式"
            throw S3BackupError.xmlParseError(reason)
        }

        if delegate.hasErrorElement {
            throw S3BackupError.httpError(statusCode: statusCode, message: delegate.formattedErrorMessage)
        }

        guard delegate.rootElement == "ListBucketResult" else {
            throw S3BackupError.xmlParseError("未找到 ListBucketResult 根节点")
        }

        return delegate.items
    }

    private final class S3XMLParserDelegate: NSObject, XMLParserDelegate {
        private(set) var rootElement: String?
        private(set) var items: [S3RemoteBackupItem] = []
        private(set) var hasErrorElement = false
        private(set) var errorCode: String = ""
        private(set) var errorMessage: String = ""

        private var elementStack: [String] = []
        private var currentText: String = ""

        private var currentKey: String = ""
        private var currentLastModified: String = ""
        private var currentSize: String = ""
        private var currentETag: String = ""

        private let fractionalISOFormatter: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()

        private let basicISOFormatter: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()

        private let microsecondFormatter: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(secondsFromGMT: 0)
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX"
            return f
        }()

        var formattedErrorMessage: String {
            let code = errorCode.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            switch (code.isEmpty, msg.isEmpty) {
            case (false, false): return "\(code): \(msg)"
            case (false, true): return code
            case (true, false): return msg
            case (true, true): return "S3 Error"
            }
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if rootElement == nil {
                rootElement = elementName
            }
            elementStack.append(elementName)
            currentText = ""

            if elementName == "Contents" {
                currentKey = ""
                currentLastModified = ""
                currentSize = ""
                currentETag = ""
            } else if elementName == "Error" {
                hasErrorElement = true
                errorCode = ""
                errorMessage = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            currentText += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            let parent = elementStack.count >= 2 ? elementStack[elementStack.count - 2] : nil

            if parent == "Contents" {
                switch elementName {
                case "Key":
                    currentKey = trimmed
                case "LastModified":
                    currentLastModified = trimmed
                case "Size":
                    currentSize = trimmed
                case "ETag":
                    currentETag = trimmed
                default:
                    break
                }
            } else if parent == "Error" {
                switch elementName {
                case "Code":
                    errorCode = trimmed
                case "Message":
                    errorMessage = trimmed
                default:
                    break
                }
            }

            if elementName == "Contents" && !currentKey.isEmpty {
                let fileName = currentKey.split(separator: "/").last.map(String.init) ?? currentKey
                let cleanedETag = currentETag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                let item = S3RemoteBackupItem(
                    key: currentKey,
                    fileName: fileName,
                    lastModified: parseS3Date(currentLastModified),
                    sizeBytes: Int64(currentSize) ?? 0,
                    eTag: cleanedETag.isEmpty ? nil : cleanedETag
                )
                items.append(item)
            }

            if !elementStack.isEmpty {
                elementStack.removeLast()
            }
            currentText = ""
        }

        private func parseS3Date(_ raw: String) -> Date? {
            guard !raw.isEmpty else { return nil }
            if let date = fractionalISOFormatter.date(from: raw) {
                return date
            }
            if let date = basicISOFormatter.date(from: raw) {
                return date
            }
            return microsecondFormatter.date(from: raw)
        }
    }
}
