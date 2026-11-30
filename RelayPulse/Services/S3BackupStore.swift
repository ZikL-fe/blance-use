import Foundation
import Observation

@MainActor
@Observable
final class S3BackupStore {
    // MARK: - Persisted Configuration & Credentials

    var config: S3Config = S3Config() {
        didSet {
            guard !isInitializing, config != oldValue else { return }
            saveConfig()
        }
    }

    var credentials: S3Credentials = S3Credentials() {
        didSet {
            guard !isInitializing, credentials != oldValue else { return }
            KeychainStore.saveS3Credentials(credentials)
        }
    }

    // MARK: - Runtime State

    var remoteBackups: [S3RemoteBackupItem] = []
    var isTesting: Bool = false
    var isLoadingList: Bool = false
    var isBackingUp: Bool = false
    var isRestoring: Bool = false
    var statusMessage: String? = nil
    var errorMessage: String? = nil

    var isReady: Bool {
        config.isConfigured && credentials.hasAccessKeys
    }

    @ObservationIgnored private var isInitializing = true

    private enum Keys {
        static let config = "relaypulse.s3Backup.config.v1"
    }

    private static let filenameDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        return df
    }()

    init() {
        loadConfig()
        self.credentials = KeychainStore.loadS3Credentials()
        isInitializing = false
    }

    // MARK: - Actions

    func testConnection() async -> Bool {
        guard !isTesting else { return false }
        guard isReady else {
            statusMessage = nil
            errorMessage = "请先填写完整的 Endpoint、Region、Bucket 及 Access Key / Secret Key"
            return false
        }

        isTesting = true
        statusMessage = nil
        errorMessage = nil

        do {
            try await S3Client.testConnection(config: config, credentials: credentials)
            isTesting = false
            statusMessage = "S3 连接成功"
            AuditLogStore.shared.log(
                .info,
                category: .system,
                message: "S3 存储连接测试成功",
                detail: "Bucket: \(config.bucket) · Region: \(config.region)"
            )
            await refreshBackupList()
            if errorMessage == nil {
                statusMessage = "S3 连接成功 · 共发现 \(remoteBackups.count) 个云端备份"
            }
            return true
        } catch {
            isTesting = false
            errorMessage = error.localizedDescription
            AuditLogStore.shared.log(
                .warning,
                category: .system,
                message: "S3 存储连接测试失败",
                detail: error.localizedDescription
            )
            return false
        }
    }

    func refreshBackupList() async {
        guard !isLoadingList else { return }
        guard isReady else {
            errorMessage = "请先配置有效的 S3 连接信息"
            return
        }

        isLoadingList = true
        defer { isLoadingList = false }
        errorMessage = nil

        do {
            remoteBackups = try await S3Client.listBackups(config: config, credentials: credentials)
        } catch {
            errorMessage = error.localizedDescription
            AuditLogStore.shared.log(
                .warning,
                category: .system,
                message: "获取 S3 云端备份列表失败",
                detail: error.localizedDescription
            )
        }
    }

    func backupNow(
        stationStore: StationStore,
        ledgerStore: ProfitLedgerStore,
        auditStore: AuditLogStore
    ) async -> Bool {
        guard !isBackingUp, !isRestoring else { return false }
        guard isReady else {
            statusMessage = nil
            errorMessage = "请先配置有效的 S3 连接信息"
            return false
        }

        isBackingUp = true
        defer { isBackingUp = false }
        statusMessage = nil
        errorMessage = nil

        do {
            var stationCredentials: [String: StationSecretCredentials]? = nil
            if config.includeCredentials {
                var map: [String: StationSecretCredentials] = [:]
                for station in stationStore.stations {
                    map[station.id.uuidString] = KeychainStore.load(for: station.id)
                }
                stationCredentials = map
            }

            let payload = RelayPulseBackupPayload(
                stations: stationStore.stations,
                stationCredentials: stationCredentials,
                displayCurrency: stationStore.displayCurrency,
                defaultExchangeRate: stationStore.defaultExchangeRate,
                isDemoMode: stationStore.isDemoMode,
                profitRecords: ledgerStore.sortedRecords,
                fixedCostItems: ledgerStore.fixedCostItems,
                scheduleConfig: ledgerStore.scheduleConfig,
                lastAutoSettledDateKey: ledgerStore.lastAutoSettledDateKey,
                auditLogConfig: config.includeAuditLogs ? auditStore.config : nil,
                auditLogEntries: config.includeAuditLogs ? auditStore.entries : nil
            )

            let encoder = makeEncoder()
            let now = Date()
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.2"
            let passphrase = credentials.encryptionPassphrase

            let envelope: RelayPulseBackupEnvelope
            if !passphrase.isEmpty {
                let payloadData = try encoder.encode(payload)
                let (ciphertextBase64, saltBase64) = try S3Client.encryptPayload(payloadData, passphrase: passphrase)
                envelope = RelayPulseBackupEnvelope(
                    schemaVersion: 1,
                    appVersion: appVersion,
                    createdAt: now,
                    isEncrypted: true,
                    payload: nil,
                    encryptedPayloadBase64: ciphertextBase64,
                    saltBase64: saltBase64
                )
            } else {
                envelope = RelayPulseBackupEnvelope(
                    schemaVersion: 1,
                    appVersion: appVersion,
                    createdAt: now,
                    isEncrypted: false,
                    payload: payload,
                    encryptedPayloadBase64: nil,
                    saltBase64: nil
                )
            }

            let envelopeData = try encoder.encode(envelope)
            let timestamp = Self.filenameDateFormatter.string(from: now)
            let key = "\(config.normalizedPrefix)relaypulse-backup-\(timestamp).json"

            try await S3Client.uploadObject(
                key: key,
                data: envelopeData,
                contentType: "application/json",
                config: config,
                credentials: credentials
            )

            config.lastBackupAt = now
            statusMessage = "备份已上传（\(ByteCountFormatter.string(fromByteCount: Int64(envelopeData.count), countStyle: .file))）"

            AuditLogStore.shared.log(
                .info,
                category: .system,
                message: "S3 云端备份成功",
                detail: "Key: \(key) · 站点 \(payload.stations.count) 个 · 账单 \(payload.profitRecords.count) 天 · 加密: \(envelope.isEncrypted ? "是" : "否")"
            )

            await refreshBackupList()
            return true
        } catch {
            errorMessage = error.localizedDescription
            AuditLogStore.shared.log(
                .error,
                category: .system,
                message: "S3 云端备份失败",
                detail: error.localizedDescription
            )
            return false
        }
    }

    func restore(
        item: S3RemoteBackupItem,
        overridePassphrase: String? = nil,
        stationStore: StationStore,
        ledgerStore: ProfitLedgerStore,
        auditStore: AuditLogStore
    ) async -> BackupRestoreSummary? {
        guard !isRestoring, !isBackingUp else { return nil }
        guard isReady else {
            statusMessage = nil
            errorMessage = "请先配置有效的 S3 连接信息"
            return nil
        }

        isRestoring = true
        defer { isRestoring = false }
        statusMessage = nil
        errorMessage = nil

        do {
            let data = try await S3Client.downloadObject(key: item.key, config: config, credentials: credentials)
            let decoder = makeDecoder()

            let envelope: RelayPulseBackupEnvelope
            do {
                envelope = try decoder.decode(RelayPulseBackupEnvelope.self, from: data)
            } catch {
                throw S3BackupError.invalidBackupFormat("无法解析备份文件：\(error.localizedDescription)")
            }

            guard envelope.schemaVersion == 1 else {
                throw S3BackupError.invalidBackupFormat("不支持的备份版本号（v\(envelope.schemaVersion)）")
            }

            let payload: RelayPulseBackupPayload
            if envelope.isEncrypted {
                guard let ciphertextBase64 = envelope.encryptedPayloadBase64,
                      let saltBase64 = envelope.saltBase64,
                      !ciphertextBase64.isEmpty,
                      !saltBase64.isEmpty else {
                    throw S3BackupError.invalidBackupFormat("加密备份缺少密文或盐值")
                }

                let effectivePassphrase: String
                if let overridePassphrase, !overridePassphrase.isEmpty {
                    effectivePassphrase = overridePassphrase
                } else {
                    effectivePassphrase = credentials.encryptionPassphrase
                }

                guard !effectivePassphrase.isEmpty else {
                    throw S3BackupError.decryptionPassphraseRequired
                }

                let decryptedData = try S3Client.decryptPayload(
                    ciphertextBase64: ciphertextBase64,
                    saltBase64: saltBase64,
                    passphrase: effectivePassphrase
                )

                do {
                    payload = try decoder.decode(RelayPulseBackupPayload.self, from: decryptedData)
                } catch {
                    throw S3BackupError.invalidBackupFormat("解密后的备份数据格式无效：\(error.localizedDescription)")
                }
            } else {
                guard let plainPayload = envelope.payload else {
                    throw S3BackupError.invalidBackupFormat("备份文件中缺少有效数据负载")
                }
                payload = plainPayload
            }

            let credentialsRestoredCount = stationStore.applyBackupRestore(
                stations: payload.stations,
                credentials: payload.stationCredentials,
                displayCurrency: payload.displayCurrency,
                defaultExchangeRate: payload.defaultExchangeRate,
                isDemoMode: payload.isDemoMode
            )

            ledgerStore.applyBackupRestore(
                records: payload.profitRecords,
                fixedCostItems: payload.fixedCostItems,
                scheduleConfig: payload.scheduleConfig,
                lastAutoSettledDateKey: payload.lastAutoSettledDateKey
            )

            auditStore.applyBackupRestore(
                config: payload.auditLogConfig,
                entries: payload.auditLogEntries
            )

            DailySettlementScheduler.shared.scheduleNextBackgroundTask()

            let summary = BackupRestoreSummary(
                stationsCount: payload.stations.count,
                credentialsRestoredCount: credentialsRestoredCount,
                profitRecordsCount: payload.profitRecords.count,
                fixedCostsCount: payload.fixedCostItems.count,
                auditLogsCount: payload.auditLogEntries?.count ?? 0
            )

            statusMessage = "已从 \(item.fileName) 恢复数据"
            AuditLogStore.shared.log(
                .info,
                category: .system,
                message: "已从 S3 恢复云端备份（\(item.fileName)）",
                detail: "站点 \(summary.stationsCount) 个 · 密钥 \(summary.credentialsRestoredCount) 组 · 利润账单 \(summary.profitRecordsCount) 天 · 固定成本 \(summary.fixedCostsCount) 项 · 审计日志 \(summary.auditLogsCount) 条"
            )

            return summary
        } catch {
            errorMessage = error.localizedDescription
            AuditLogStore.shared.log(
                .error,
                category: .system,
                message: "S3 云端备份恢复失败（\(item.fileName)）",
                detail: error.localizedDescription
            )
            return nil
        }
    }

    func deleteBackup(_ item: S3RemoteBackupItem) async -> Bool {
        guard isReady else {
            statusMessage = nil
            errorMessage = "请先配置有效的 S3 连接信息"
            return false
        }

        statusMessage = nil
        errorMessage = nil

        do {
            try await S3Client.deleteObject(key: item.key, config: config, credentials: credentials)
            remoteBackups.removeAll { $0.id == item.id }
            statusMessage = "已删除云端备份 \(item.fileName)"
            AuditLogStore.shared.log(
                .info,
                category: .system,
                message: "已删除 S3 云端备份（\(item.fileName)）",
                detail: item.key
            )
            return true
        } catch {
            errorMessage = error.localizedDescription
            AuditLogStore.shared.log(
                .warning,
                category: .system,
                message: "删除 S3 云端备份失败（\(item.fileName)）",
                detail: error.localizedDescription
            )
            return false
        }
    }

    // MARK: - Persistence & Coding Helpers

    private func loadConfig() {
        guard let data = UserDefaults.standard.data(forKey: Keys.config),
              let decoded = try? JSONDecoder().decode(S3Config.self, from: data) else {
            return
        }
        config = decoded
    }

    private func saveConfig() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Keys.config)
        }
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = fractional.date(from: str) {
                    return date
                }
                let standard = ISO8601DateFormatter()
                standard.formatOptions = [.withInternetDateTime]
                if let date = standard.date(from: str) {
                    return date
                }
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO8601 date string: \(str)")
            }
            if let seconds = try? container.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported date value")
        }
        return decoder
    }
}
