import SwiftUI

struct S3BackupView: View {
    @Environment(S3BackupStore.self) private var s3Store
    @Environment(StationStore.self) private var store
    @Environment(ProfitLedgerStore.self) private var ledger
    @Environment(AuditLogStore.self) private var auditStore

    @State private var pendingRestoreItem: S3RemoteBackupItem? = nil
    @State private var showRestoreAlert: Bool = false
    @State private var restorePassphrase: String = ""

    @State private var pendingDeleteItem: S3RemoteBackupItem? = nil
    @State private var showDeleteAlert: Bool = false

    @State private var restoreSummary: BackupRestoreSummary? = nil

    private static let byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        ZStack {
            LiquidAmbientBackground(accent: Color(hex: "#38BDF8"))

            ScrollView {
                VStack(spacing: 16) {
                    configCard
                    policyCard
                    remoteBackupsCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
        }
        .navigationTitle("S3 云端备份")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if s3Store.isReady && s3Store.remoteBackups.isEmpty {
                await s3Store.refreshBackupList()
            }
        }
        .alert("确认从云端备份恢复？", isPresented: $showRestoreAlert, presenting: pendingRestoreItem) { item in
            SecureField("解密口令（可选，留空沿用当前配置）", text: $restorePassphrase)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {
                pendingRestoreItem = nil
                restorePassphrase = ""
            }
            Button("覆盖本地并恢复", role: .destructive) {
                let passphrase = restorePassphrase.isEmpty ? nil : restorePassphrase
                pendingRestoreItem = nil
                restorePassphrase = ""
                Task {
                    if let summary = await s3Store.restore(
                        item: item,
                        overridePassphrase: passphrase,
                        stationStore: store,
                        ledgerStore: ledger,
                        auditStore: auditStore
                    ) {
                        restoreSummary = summary
                    }
                }
            }
        } message: { item in
            Text(restoreConfirmationMessage(for: item))
        }
        .alert("确认删除云端备份？", isPresented: $showDeleteAlert, presenting: pendingDeleteItem) { item in
            Button("取消", role: .cancel) {
                pendingDeleteItem = nil
            }
            Button("确认删除", role: .destructive) {
                pendingDeleteItem = nil
                Task {
                    _ = await s3Store.deleteBackup(item)
                }
            }
        } message: { item in
            Text("将从存储桶永久删除「\(item.fileName)」，此操作不可撤销。")
        }
        .alert(
            "恢复完成",
            isPresented: Binding(
                get: { restoreSummary != nil },
                set: { if !$0 { restoreSummary = nil } }
            ),
            presenting: restoreSummary
        ) { _ in
            Button("完成", role: .cancel) {
                restoreSummary = nil
            }
        } message: { summary in
            Text(
                """
                已从云端备份恢复本地数据：
                • 中转站：\(summary.stationsCount) 个
                • 站点凭据：\(summary.credentialsRestoredCount) 组
                • 利润记录：\(summary.profitRecordsCount) 条
                • 固定成本：\(summary.fixedCostsCount) 项
                • 审计日志：\(summary.auditLogsCount) 条
                """
            )
        }
    }

    // MARK: - S3 服务配置

    private var configCard: some View {
        @Bindable var bindableS3 = s3Store

        return VStack(alignment: .leading, spacing: 14) {
            Label("S3 服务配置", systemImage: "server.rack")
                .font(.headline.weight(.semibold))

            s3InputField(
                title: "Endpoint URL",
                placeholder: "https://s3.us-east-1.amazonaws.com",
                text: $bindableS3.config.endpoint,
                keyboardType: .URL
            )

            Text("兼容 AWS S3、Cloudflare R2、阿里云 OSS、MinIO 等对象存储服务地址。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            s3InputField(
                title: "Region",
                placeholder: "auto / us-east-1 / cn-hangzhou",
                text: $bindableS3.config.region
            )

            s3InputField(
                title: "Bucket 名称",
                placeholder: "relaypulse-backups",
                text: $bindableS3.config.bucket
            )

            s3InputField(
                title: "路径前缀",
                placeholder: "relaypulse-backups/",
                text: $bindableS3.config.prefix
            )

            Divider().opacity(0.25)

            s3InputField(
                title: "Access Key ID",
                placeholder: "输入 Access Key ID",
                text: $bindableS3.credentials.accessKeyID
            )

            s3InputField(
                title: "Secret Access Key",
                placeholder: "输入 Secret Access Key",
                text: $bindableS3.credentials.secretAccessKey,
                isSecure: true
            )

            s3InputField(
                title: "Session Token（可选）",
                placeholder: "临时 STS Session Token（可选）",
                text: $bindableS3.credentials.sessionToken,
                isSecure: true
            )

            Divider().opacity(0.25)

            Toggle(isOn: $bindableS3.config.usePathStyle) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("启用 Path-Style 访问模式")
                        .font(.subheadline.weight(.medium))
                    Text("Cloudflare R2、MinIO 通常需要开启；阿里云 OSS、AWS S3 Virtual-Host 模式可关闭。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Color(hex: "#38BDF8"))

            Button {
                Task {
                    _ = await s3Store.testConnection()
                }
            } label: {
                HStack(spacing: 8) {
                    if s3Store.isTesting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "network")
                    }
                    Text(s3Store.isTesting ? "正在测试连接..." : "测试连接")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .glassButtonStyle()
            .disabled(!s3Store.isReady || s3Store.isTesting || s3Store.isBackingUp || s3Store.isRestoring)

            if let errorMessage = s3Store.errorMessage, !errorMessage.isEmpty {
                statusBanner(text: errorMessage, isError: true)
            }

            if let statusMessage = s3Store.statusMessage, !statusMessage.isEmpty {
                statusBanner(text: statusMessage, isError: false)
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }

    // MARK: - 备份策略与加密

    private var policyCard: some View {
        @Bindable var bindableS3 = s3Store

        return VStack(alignment: .leading, spacing: 14) {
            Label("备份策略与加密", systemImage: "lock.shield.fill")
                .font(.headline.weight(.semibold))

            Toggle(isOn: $bindableS3.config.includeCredentials) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("包含站点密钥凭据（Keychain）")
                        .font(.subheadline.weight(.medium))
                    Text("同时备份各中转站的登录密码、访问令牌等敏感凭据")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Color(hex: "#10B981"))

            Toggle(isOn: $bindableS3.config.includeAuditLogs) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("包含审计日志记录")
                        .font(.subheadline.weight(.medium))
                    Text("导出本地保留的同步耗时、结算与异常日志")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(Color(hex: "#38BDF8"))

            Divider().opacity(0.25)

            s3InputField(
                title: "备份加密口令（可选，AES-GCM）",
                placeholder: "留空则明文备份；设置后将端到端加密",
                text: $bindableS3.credentials.encryptionPassphrase,
                isSecure: true
            )

            Text("若设置了加密口令，恢复该备份时必须提供相同口令才能解密。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let lastBackupAt = s3Store.config.lastBackupAt {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(Color(hex: "#10B981"))
                    Text("上次成功备份：\(lastBackupAt.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .font(.caption)
            }

            Button {
                Task {
                    _ = await s3Store.backupNow(
                        stationStore: store,
                        ledgerStore: ledger,
                        auditStore: auditStore
                    )
                }
            } label: {
                HStack(spacing: 8) {
                    if s3Store.isBackingUp {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "icloud.and.arrow.up.fill")
                    }
                    Text(s3Store.isBackingUp ? "正在备份到 S3..." : "立即备份到 S3")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .glassButtonStyle(prominent: true)
            .tint(Color(hex: "#10B981"))
            .disabled(!s3Store.isReady || s3Store.isBackingUp || s3Store.isRestoring)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }

    // MARK: - 云端备份列表与恢复

    private var remoteBackupsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("云端备份列表与恢复", systemImage: "icloud.and.arrow.down.fill")
                    .font(.headline.weight(.semibold))
                Spacer()
                Button {
                    Task {
                        await s3Store.refreshBackupList()
                    }
                } label: {
                    HStack(spacing: 4) {
                        if s3Store.isLoadingList {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text("刷新")
                    }
                    .font(.caption.weight(.semibold))
                }
                .glassButtonStyle()
                .disabled(!s3Store.isReady || s3Store.isLoadingList || s3Store.isBackingUp || s3Store.isRestoring)
            }

            if s3Store.isRestoring {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在下载并恢复云端备份...")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(12)
                .background(Color(hex: "#38BDF8").opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            if !s3Store.isReady {
                emptyListPlaceholder(
                    icon: "slider.horizontal.3",
                    text: "请先完善上方 S3 配置与访问密钥"
                )
            } else if s3Store.isLoadingList && s3Store.remoteBackups.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在拉取云端备份列表...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else if s3Store.remoteBackups.isEmpty {
                emptyListPlaceholder(
                    icon: "tray",
                    text: "云端暂无备份文件，点击「立即备份到 S3」创建首份备份"
                )
            } else {
                VStack(spacing: 10) {
                    ForEach(s3Store.remoteBackups) { item in
                        remoteBackupRow(item)
                    }
                }
            }

            if let errorMessage = s3Store.errorMessage, !errorMessage.isEmpty {
                statusBanner(text: errorMessage, isError: true)
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }

    private func remoteBackupRow(_ item: S3RemoteBackupItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.fileName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 10) {
                        if let lastModified = item.lastModified {
                            Text(lastModified.formatted(date: .abbreviated, time: .shortened))
                        }
                        Text(Self.byteCountFormatter.string(fromByteCount: item.sizeBytes))
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }

                Spacer()
            }

            HStack(spacing: 10) {
                Spacer()

                Button("恢复") {
                    pendingRestoreItem = item
                    restorePassphrase = ""
                    showRestoreAlert = true
                }
                .font(.caption.weight(.semibold))
                .glassButtonStyle()
                .disabled(s3Store.isRestoring || s3Store.isBackingUp)

                Button("删除", role: .destructive) {
                    pendingDeleteItem = item
                    showDeleteAlert = true
                }
                .font(.caption.weight(.semibold))
                .glassButtonStyle()
                .disabled(s3Store.isRestoring || s3Store.isBackingUp)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Helpers

    private func s3InputField(
        title: String,
        placeholder: String,
        text: Binding<String>,
        keyboardType: UIKeyboardType = .default,
        isSecure: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)

            Group {
                if isSecure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                        .keyboardType(keyboardType)
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textFieldStyle(.plain)
            .padding(12)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func statusBanner(text: String, isError: Bool) -> some View {
        let tint: Color = isError ? .red : Color(hex: "#10B981")
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.35), lineWidth: 0.8)
        )
    }

    private func emptyListPlaceholder(icon: String, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    private func restoreConfirmationMessage(for item: S3RemoteBackupItem) -> String {
        let passphraseHint = s3Store.credentials.encryptionPassphrase.isEmpty
            ? "若该备份已加密，请在下方输入解密口令。"
            : "若留空将使用当前配置的加密口令，也可输入新口令覆盖。"
        return "将从「\(item.fileName)」恢复并覆盖当前本地中转站、利润账本与配置数据。\(passphraseHint)"
    }
}
