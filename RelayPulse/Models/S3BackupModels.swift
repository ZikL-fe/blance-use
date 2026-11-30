import Foundation

struct S3Config: Codable, Equatable, Sendable {
    var endpoint: String = ""
    var region: String = "auto"
    var bucket: String = ""
    var prefix: String = "relaypulse-backups/"
    var usePathStyle: Bool = true
    var includeCredentials: Bool = true
    var includeAuditLogs: Bool = true
    var lastBackupAt: Date? = nil

    init(
        endpoint: String = "",
        region: String = "auto",
        bucket: String = "",
        prefix: String = "relaypulse-backups/",
        usePathStyle: Bool = true,
        includeCredentials: Bool = true,
        includeAuditLogs: Bool = true,
        lastBackupAt: Date? = nil
    ) {
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.prefix = prefix
        self.usePathStyle = usePathStyle
        self.includeCredentials = includeCredentials
        self.includeAuditLogs = includeAuditLogs
        self.lastBackupAt = lastBackupAt
    }

    enum CodingKeys: String, CodingKey {
        case endpoint, region, bucket, prefix, usePathStyle
        case includeCredentials, includeAuditLogs, lastBackupAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? ""
        region = try c.decodeIfPresent(String.self, forKey: .region) ?? "auto"
        bucket = try c.decodeIfPresent(String.self, forKey: .bucket) ?? ""
        prefix = try c.decodeIfPresent(String.self, forKey: .prefix) ?? "relaypulse-backups/"
        usePathStyle = try c.decodeIfPresent(Bool.self, forKey: .usePathStyle) ?? true
        includeCredentials = try c.decodeIfPresent(Bool.self, forKey: .includeCredentials) ?? true
        includeAuditLogs = try c.decodeIfPresent(Bool.self, forKey: .includeAuditLogs) ?? true
        lastBackupAt = try c.decodeIfPresent(Date.self, forKey: .lastBackupAt)
    }

    var isConfigured: Bool {
        !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var normalizedPrefix: String {
        var trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("/") {
            trimmed.removeFirst()
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return "" }
        return trimmed + "/"
    }
}

struct S3Credentials: Codable, Equatable, Sendable {
    var accessKeyID: String = ""
    var secretAccessKey: String = ""
    var sessionToken: String = ""
    var encryptionPassphrase: String = ""

    init(
        accessKeyID: String = "",
        secretAccessKey: String = "",
        sessionToken: String = "",
        encryptionPassphrase: String = ""
    ) {
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
        self.encryptionPassphrase = encryptionPassphrase
    }

    enum CodingKeys: String, CodingKey {
        case accessKeyID, secretAccessKey, sessionToken, encryptionPassphrase
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessKeyID = try c.decodeIfPresent(String.self, forKey: .accessKeyID) ?? ""
        secretAccessKey = try c.decodeIfPresent(String.self, forKey: .secretAccessKey) ?? ""
        sessionToken = try c.decodeIfPresent(String.self, forKey: .sessionToken) ?? ""
        encryptionPassphrase = try c.decodeIfPresent(String.self, forKey: .encryptionPassphrase) ?? ""
    }

    var hasAccessKeys: Bool {
        !accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct S3RemoteBackupItem: Identifiable, Hashable, Sendable {
    var id: String { key }
    let key: String
    let fileName: String
    let lastModified: Date?
    let sizeBytes: Int64
    let eTag: String?
}

struct RelayPulseBackupPayload: Codable, Sendable {
    var stations: [RelayStation]
    var stationCredentials: [String: StationSecretCredentials]?
    var displayCurrency: DisplayCurrency
    var defaultExchangeRate: Double
    var isDemoMode: Bool
    var profitRecords: [DailyProfitRecord]
    var fixedCostItems: [FixedCostItem]
    var scheduleConfig: AutoSettlementConfig
    var lastAutoSettledDateKey: String?
    var auditLogConfig: AuditLogConfig?
    var auditLogEntries: [AuditLogEntry]?
}

struct RelayPulseBackupEnvelope: Codable, Sendable {
    var schemaVersion: Int
    var appVersion: String
    var createdAt: Date
    var isEncrypted: Bool
    var payload: RelayPulseBackupPayload?
    var encryptedPayloadBase64: String?
    var saltBase64: String?
}

struct BackupRestoreSummary: Sendable {
    let stationsCount: Int
    let credentialsRestoredCount: Int
    let profitRecordsCount: Int
    let fixedCostsCount: Int
    let auditLogsCount: Int
}

enum S3BackupError: LocalizedError, Sendable {
    case invalidConfiguration(String)
    case invalidURL(String)
    case httpError(statusCode: Int, message: String)
    case networkError(String)
    case xmlParseError(String)
    case encryptionFailed(String)
    case decryptionPassphraseRequired
    case decryptionFailed
    case invalidBackupFormat(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            return "S3 配置无效：\(message)"
        case .invalidURL(let url):
            return "S3 地址无效：\(url)"
        case .httpError(let statusCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "S3 请求失败 (HTTP \(statusCode))"
            }
            return "S3 HTTP \(statusCode)：\(trimmed)"
        case .networkError(let message):
            return "网络请求异常：\(message)"
        case .xmlParseError(let message):
            return "S3 响应解析失败：\(message)"
        case .encryptionFailed(let message):
            return "备份加密失败：\(message)"
        case .decryptionPassphraseRequired:
            return "该备份已加密，请输入解密口令"
        case .decryptionFailed:
            return "备份解密失败，请确认解密口令是否正确"
        case .invalidBackupFormat(let message):
            return "备份文件格式无效：\(message)"
        }
    }
}
