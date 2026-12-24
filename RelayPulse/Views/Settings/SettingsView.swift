import SwiftUI

struct SettingsView: View {
    @Environment(StationStore.self) private var store
    @Environment(ProfitLedgerStore.self) private var ledger
    @Environment(AuditLogStore.self) private var auditStore
    @Environment(S3BackupStore.self) private var s3Store
    @State private var defaultRateInput: String = ""
    @State private var showClearAlert: Bool = false
    @State private var showScheduleSheet: Bool = false
    @State private var showFixedCostSheet: Bool = false
    @State private var solverSettings: TurnstileSolverSettings = TurnstileSolverSettings()
    @State private var solverAPIKey: String = ""
    @State private var showSolverAPIKey: Bool = false
    @State private var solverSavedHint: String? = nil

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground(accent: Color(hex: "#10B981"))

                ScrollView {
                    VStack(spacing: 16) {
                        currencySettingsCard
                        profitAccountingCard
                        auditLogCard
                        s3BackupCard
                        remailSolverCard
                        demoModeCard
                        protocolTipsCard
                        aboutCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 32)
                }
            }
            .navigationTitle("偏好设置")
            .navigationBarTitleDisplayMode(.large)
            .onAppear {
                defaultRateInput = ValueFormatter.rate(store.defaultExchangeRate)
                solverSettings = TurnstileSolverStore.loadSettings()
                solverAPIKey = TurnstileSolverStore.loadAPIKey()
                solverSavedHint = nil
            }
            .sheet(isPresented: $showScheduleSheet) {
                ScheduleSettingsSheet()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showFixedCostSheet) {
                FixedCostEditorSheet()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .alert("清除所有本地中转站？", isPresented: $showClearAlert) {
                Button("取消", role: .cancel) {}
                Button("全部清除", role: .destructive) {
                    for s in store.stations {
                        store.deleteStation(s)
                    }
                }
            } message: {
                Text("将清空所有已保存的中转站配置与钥匙串凭据，此操作不可撤销。")
            }
        }
    }

    private var currencySettingsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("货币与默认汇率", systemImage: "yensign.circle.fill")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)

            VStack(alignment: .leading, spacing: 8) {
                Text("全局显示货币")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 98))], spacing: 8) {
                    ForEach(DisplayCurrency.allCases) { curr in
                        let selected = store.displayCurrency == curr
                        Button {
                            withAnimation(.spring(response: 0.3)) {
                                store.displayCurrency = curr
                                store.defaultExchangeRate = curr.defaultRate
                                defaultRateInput = ValueFormatter.rate(curr.defaultRate)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(curr.symbol)
                                    .fontWeight(.bold)
                                Text(curr.rawValue)
                                    .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .background(
                                selected ? Color(hex: "#10B981") : Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider().opacity(0.25)

            VStack(alignment: .leading, spacing: 8) {
                Text("新增中转站默认汇率（1 USD → \(store.displayCurrency.rawValue)）")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Text("$1 = \(store.displayCurrency.symbol)")
                        .font(.subheadline.weight(.semibold))
                    TextField("7.2", text: $defaultRateInput)
                        .keyboardType(.decimalPad)
                        .monospacedDigit()
                        .padding(10)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .onChange(of: defaultRateInput) { _, newValue in
                            if let parsed = Double(newValue.replacingOccurrences(of: ",", with: ".")), parsed > 0 {
                                store.defaultExchangeRate = parsed
                            }
                        }
                }

                Text("每个中转站均可独立覆盖汇率比例，修改此项仅影响后续新添加的站点默认值。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }

    private var profitAccountingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("每日利润核算与定时任务", systemImage: "clock.badge.checkmark.fill")
                .font(.headline.weight(.semibold))

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动结算定时任务")
                        .font(.subheadline.weight(.medium))
                    Text(ledger.scheduleConfig.isEnabled
                         ? "每晚 \(ledger.scheduleConfig.formattedTime) 自动拉取各渠道成本与主站点销售额"
                         : "已暂停自动结算")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("配置") { showScheduleSheet = true }
                    .font(.caption.weight(.semibold))
                    .glassButtonStyle()
            }

            Divider().opacity(0.25)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("每日固定成本（服务器等）")
                        .font(.subheadline.weight(.medium))
                    Text("当前合计 \(ValueFormatter.currency(ledger.totalDailyFixedCost, currency: store.displayCurrency))/天")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button("编辑") { showFixedCostSheet = true }
                    .font(.caption.weight(.semibold))
                    .glassButtonStyle()
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }

    private var auditLogCard: some View {
        let warnErrCount = auditStore.warningOrErrorCount

        return NavigationLink {
            AuditLogView()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("日志审计", systemImage: "doc.text.magnifyingglass")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if warnErrCount > 0 {
                        Text("\(warnErrCount) 告警")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color(hex: "#F59E0B"))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(hex: "#F59E0B").opacity(0.16), in: Capsule())
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }

                Text("查看站点同步耗时、超时兜底（常规 30 秒 / ReMail 自动登录最长 90 秒）、23:59 结算与异常详情；可配置保留日志级别与保留天数。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 8) {
                    Text(auditStore.config.isEnabled ? "级别 ≥ \(auditStore.config.minimumLevel.title)" : "已关闭")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(auditStore.config.isEnabled ? auditStore.config.minimumLevel.color : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: Capsule())

                    Text("保留 \(auditStore.config.retentionDays.title)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.06), in: Capsule())

                    Spacer()

                    Text("当前 \(auditStore.entries.count) 条")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(18)
        }
        .buttonStyle(.plain)
        .liquidGlassCard(cornerRadius: 24, interactive: true)
    }

    private var s3BackupCard: some View {
        let bucketName = s3Store.config.bucket.trimmingCharacters(in: .whitespacesAndNewlines)

        return NavigationLink {
            S3BackupView()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("S3 云端备份与恢复", systemImage: "externaldrive.badge.icloud")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if s3Store.isReady {
                        Text("已就绪")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color(hex: "#10B981"))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(hex: "#10B981").opacity(0.16), in: Capsule())
                    } else if s3Store.config.isConfigured {
                        Text("缺少密钥")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color(hex: "#F59E0B"))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(hex: "#F59E0B").opacity(0.16), in: Capsule())
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }

                Text("支持 AWS S3、Cloudflare R2、阿里云 OSS、MinIO 等兼容存储，可选 AES-GCM 端到端加密备份与跨设备恢复。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 8) {
                    if s3Store.isReady || s3Store.config.isConfigured {
                        Text("Bucket: \(bucketName)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color(hex: "#38BDF8"))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                            .lineLimit(1)

                        Spacer()

                        if let lastBackupAt = s3Store.config.lastBackupAt {
                            Text("上次备份 \(lastBackupAt.formatted(date: .numeric, time: .shortened))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text("尚未备份")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("未配置 · 支持 S3 / R2 / OSS / MinIO")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                        Spacer()
                    }
                }
            }
            .padding(18)
        }
        .buttonStyle(.plain)
        .liquidGlassCard(cornerRadius: 24, interactive: true)
    }

    private var demoModeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Label("演示数据体验模式", systemImage: "sparkles")
                        .font(.headline.weight(.semibold))
                    Text("使用 3 个不同汇率的中转站模拟数据预览 Liquid Glass 统计界面")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { store.isDemoMode },
                    set: { enabled in
                        withAnimation {
                            if enabled {
                                store.enableDemoMode()
                            } else {
                                store.disableDemoMode()
                            }
                        }
                    }
                ))
                .labelsHidden()
                .tint(Color(hex: "#38BDF8"))
            }

            if !store.stations.isEmpty {
                Divider().opacity(0.25)
                HStack {
                    Text("已保存 \(store.stations.count) 个真实中转站")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("清空所有站点", role: .destructive) {
                        showClearAlert = true
                    }
                    .font(.caption.weight(.semibold))
                    .glassButtonStyle()
                }
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }

    private var remailSolverCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("ReMail 后台过盾设置", systemImage: "lock.shield.fill")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)

            Text("ReMail 邮箱密码登录需要 Cloudflare Turnstile。未配置外部服务时，应用会在后台用隐藏 WebKit 自动执行登录页获取 token（无需手动点击）；若 Cloudflare 强制要求交互验证，配置外部验证服务后可在纯后台完成过盾。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("启用外部 Turnstile 验证服务", isOn: $solverSettings.enabled)
                .tint(Color(hex: "#F59E0B"))

            if solverSettings.enabled {
                Picker("验证服务", selection: $solverSettings.provider) {
                    ForEach(TurnstileSolverProvider.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 8) {
                    Group {
                        if showSolverAPIKey {
                            TextField("API Key", text: $solverAPIKey)
                        } else {
                            SecureField("API Key", text: $solverAPIKey)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Button {
                        showSolverAPIKey.toggle()
                    } label: {
                        Image(systemName: showSolverAPIKey ? "eye.slash.fill" : "eye.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Text(solverSettings.provider == .capSolver
                     ? "在 capsolver.com 控制台获取 API Key。使用 AntiTurnstileTaskProxyLess 任务，按次计费。"
                     : "在 2captcha.com 控制台获取 API Key。使用 Turnstile 任务，按次计费。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                if let hint = solverSavedHint {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(Color(hex: "#10B981"))
                }
                Spacer()
                Button("保存过盾配置") {
                    TurnstileSolverStore.saveSettings(solverSettings)
                    TurnstileSolverStore.saveAPIKey(solverAPIKey)
                    if solverSettings.enabled && !solverAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        solverSavedHint = "已保存，ReMail 自动登录将使用外部验证服务"
                    } else if solverSettings.enabled {
                        solverSavedHint = "已保存，但尚未填写 API Key"
                    } else {
                        solverSavedHint = "已保存，将使用内置 WebKit 自动登录"
                    }
                }
                .font(.caption.weight(.semibold))
                .glassButtonStyle()
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }

    private var protocolTipsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("接入与计费说明", systemImage: "book.closed.fill")
                .font(.headline.weight(.semibold))

            tipRow(
                title: "Sub2API 登录提示",
                detail: "账号密码模式直接调用 /api/v1/auth/login 并自动续期 Refresh Token；若站点开启验证码或 2FA，请使用网页端 JWT 访问令牌登录以获取完整趋势与模型统计。"
            )
            tipRow(
                title: "NewAPI / OneAPI 登录提示",
                detail: "支持用户名密码（独立隔离 Cookie 会话）与系统访问令牌（需同时填写个人设置中的数字 User ID 作为 New-Api-User 请求头）。超 28 天自定义查询自动分段拉取合并。"
            )
            tipRow(
                title: "ReMail (remail.best) 接入提示",
                detail: "支持三种方式：① 邮箱密码自动登录：应用在后台通过隐藏 WebKit 自动加载登录页获取 Cloudflare Turnstile token 并提取会话 Cookie，Cookie 失效时自动重新登录；② 官方开放 API Key (rk-...)：在 remail.best 个人中心生成后填入，调用 /v1/open/* 自动统计净消费积分；③ 手动网页登录提取 Cookie。若 Cloudflare 强制交互验证，可在上方配置 CapSolver / 2Captcha 实现纯后台过盾。"
            )
            tipRow(
                title: "多平台独立汇率折算",
                detail: "针对不同中转站汇率差异（如 1.5元/刀、2元/刀、原价 7.2元/刀）以及 ReMail 积分折算比例，每个站点均可单独设置汇率并统一汇总到总览。"
            )
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }

    private func tipRow(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var aboutCard: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("RelayPulse")
                    .font(.headline.weight(.bold))
                Text("原生 SwiftUI · iOS 26 / iOS 27 Liquid Glass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.6")")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .liquidGlassPill(interactive: false)
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 24)
    }
}
