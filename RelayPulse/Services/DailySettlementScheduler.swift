import BackgroundTasks
import Foundation
import UserNotifications

@MainActor
final class DailySettlementScheduler {
    static let shared = DailySettlementScheduler()
    static let taskIdentifier = "com.relaypulse.app.daily-settlement"

    private var isRegistered = false
    private var foregroundTimerTask: Task<Void, Never>? = nil
    private var activeForegroundCheckTask: Task<Void, Never>? = nil

    private weak var stationStore: StationStore?
    private weak var ledgerStore: ProfitLedgerStore?

    private init() {}

    // MARK: - Registration & Lifecycle

    func configure(stationStore: StationStore, ledgerStore: ProfitLedgerStore) {
        self.stationStore = stationStore
        self.ledgerStore = ledgerStore

        if !isRegistered {
            isRegistered = true
            BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.taskIdentifier,
                using: nil
            ) { task in
                guard let refreshTask = task as? BGAppRefreshTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                Task { @MainActor in
                    await DailySettlementScheduler.shared.handleBackgroundTask(refreshTask)
                }
            }
        }

        scheduleNextBackgroundTask()
        startForegroundClockWatcher()
    }

    /// Submits a BGAppRefreshTaskRequest targeting the next configured HH:mm (default 23:59).
    func scheduleNextBackgroundTask() {
        guard let ledgerStore else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)

        guard ledgerStore.scheduleConfig.isEnabled else { return }

        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = ledgerStore.scheduleConfig.nextFireDate()
        do {
            try BGTaskScheduler.shared.submit(request)
            AuditLogStore.shared.log(
                .debug,
                category: .scheduler,
                message: "已注册下次后台结算任务（\(ledgerStore.scheduleConfig.formattedTime)）"
            )
        } catch {
            AuditLogStore.shared.log(
                .debug,
                category: .scheduler,
                message: "后台任务调度未生效（模拟器或未开启后台刷新）",
                detail: error.localizedDescription
            )
        }
    }

    /// Requests local notification authorization when the user enables settlement alerts.
    func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// Called whenever the app becomes active: ensures missed yesterday settlement is caught up
    /// if iOS deferred the 23:59 background task overnight.
    func checkAndCatchUpOnForeground() async {
        if let existingTask = activeForegroundCheckTask {
            await existingTask.value
            return
        }
        guard let stationStore, let ledgerStore else { return }
        guard ledgerStore.scheduleConfig.isEnabled,
              !ledgerStore.isSettling,
              !stationStore.isDemoMode,
              !stationStore.stations.filter(\.isEnabled).isEmpty else {
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeForegroundCheckTask = nil }

            self.scheduleNextBackgroundTask()

            let cal = Calendar.current
            let now = Date()
            let todayStart = cal.startOfDay(for: now)

            // 1. If autoCatchUpYesterday is enabled and yesterday has no record (or only an incomplete pre-cutoff manual/backfill record), settle yesterday!
            if ledgerStore.scheduleConfig.autoCatchUpYesterday,
               !ledgerStore.isSettling,
               let yesterday = cal.date(byAdding: .day, value: -1, to: todayStart) {
                let yKey = DateFormatters.apiDay.string(from: yesterday)
                let existing = ledgerStore.records.first(where: { $0.dateKey == yKey })
                if self.needsYesterdayCatchUp(
                    existingRecord: existing,
                    yesterday: yesterday,
                    endOfYesterday: todayStart,
                    config: ledgerStore.scheduleConfig
                ) {
                    let record = await ledgerStore.settleDate(
                        yesterday,
                        trigger: .catchUpAuto,
                        using: stationStore
                    )
                    await self.postSettlementNotificationIfEnabled(record: record)
                }
            }

            // 2. If current time is already at or past today's target HH:mm (e.g. 23:59), settle today!
            if !ledgerStore.isSettling,
               self.isAtOrPastScheduledTime(now: now, config: ledgerStore.scheduleConfig) {
                let todayKey = DateFormatters.apiDay.string(from: now)
                if ledgerStore.lastAutoSettledDateKey != todayKey {
                    let record = await ledgerStore.settleDate(
                        now,
                        trigger: .scheduledAuto,
                        using: stationStore
                    )
                    await self.postSettlementNotificationIfEnabled(record: record)
                }
            }
        }
        activeForegroundCheckTask = task
        await task.value
    }

    // MARK: - Foreground 23:59 Clock Watcher

    private func startForegroundClockWatcher() {
        foregroundTimerTask?.cancel()
        foregroundTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self else { break }
                await self.evaluateForegroundTick()
            }
        }
    }

    private func evaluateForegroundTick() async {
        guard let stationStore, let ledgerStore else { return }
        guard ledgerStore.scheduleConfig.isEnabled,
              !ledgerStore.isSettling,
              !stationStore.isDemoMode,
              !stationStore.stations.filter(\.isEnabled).isEmpty else {
            return
        }

        let now = Date()
        guard isAtOrPastScheduledTime(now: now, config: ledgerStore.scheduleConfig) else { return }
        let todayKey = DateFormatters.apiDay.string(from: now)
        guard ledgerStore.lastAutoSettledDateKey != todayKey else { return }

        let record = await ledgerStore.settleDate(
            now,
            trigger: .scheduledAuto,
            using: stationStore
        )
        await postSettlementNotificationIfEnabled(record: record)
        scheduleNextBackgroundTask()
    }

    // MARK: - Background Task Execution

    private func handleBackgroundTask(_ task: BGAppRefreshTask) async {
        // Always schedule the next night's run first
        scheduleNextBackgroundTask()

        guard let stationStore, let ledgerStore else {
            task.setTaskCompleted(success: false)
            return
        }

        let workTask = Task { @MainActor in
            guard ledgerStore.scheduleConfig.isEnabled,
                  !ledgerStore.isSettling,
                  !stationStore.isDemoMode,
                  !stationStore.stations.filter(\.isEnabled).isEmpty else {
                return
            }

            // Determine target date relative to configured schedule time:
            // if we're past today's HH:mm, settle today; otherwise iOS woke us after yesterday's scheduled run.
            let now = Date()
            let cal = Calendar.current
            let todayStart = cal.startOfDay(for: now)
            let targetDate: Date
            if self.isAtOrPastScheduledTime(now: now, config: ledgerStore.scheduleConfig) {
                targetDate = now
            } else if let yesterday = cal.date(byAdding: .day, value: -1, to: todayStart) {
                targetDate = yesterday
            } else {
                targetDate = now
            }

            let targetKey = DateFormatters.apiDay.string(from: targetDate)
            guard ledgerStore.lastAutoSettledDateKey != targetKey else { return }

            if !cal.isDateInToday(targetDate) {
                let existing = ledgerStore.records.first(where: { $0.dateKey == targetKey })
                guard self.needsYesterdayCatchUp(
                    existingRecord: existing,
                    yesterday: cal.startOfDay(for: targetDate),
                    endOfYesterday: todayStart,
                    config: ledgerStore.scheduleConfig
                ) else {
                    return
                }
            }

            let record = await ledgerStore.settleDate(
                targetDate,
                trigger: .scheduledAuto,
                using: stationStore
            )
            await self.postSettlementNotificationIfEnabled(record: record)
        }

        task.expirationHandler = {
            workTask.cancel()
        }

        await workTask.value
        task.setTaskCompleted(success: !workTask.isCancelled)
    }

    // MARK: - Local Notification

    private func postSettlementNotificationIfEnabled(record: DailyProfitRecord) async {
        guard let ledgerStore, ledgerStore.scheduleConfig.notifyOnComplete else { return }

        let content = UNMutableNotificationContent()
        content.title = "RelayPulse 每日利润已结算 (\(record.dateKey))"
        let revStr = ValueFormatter.currency(record.revenue, currency: record.currency)
        let costStr = ValueFormatter.currency(record.totalCost, currency: record.currency)
        let sign = record.netProfit >= 0 ? "+" : ""
        let profitStr = "\(sign)\(ValueFormatter.currency(record.netProfit, currency: record.currency))"
        content.body = "销售额 \(revStr) · 总成本 \(costStr) · 净利润 \(profitStr)"
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "relaypulse.settlement.\(record.dateKey)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }

    private func isAtOrPastScheduledTime(now: Date, config: AutoSettlementConfig) -> Bool {
        let cal = Calendar.current
        let currentHour = cal.component(.hour, from: now)
        let currentMinute = cal.component(.minute, from: now)
        return (currentHour > config.hour) || (currentHour == config.hour && currentMinute >= config.minute)
    }

    private func needsYesterdayCatchUp(
        existingRecord: DailyProfitRecord?,
        yesterday: Date,
        endOfYesterday: Date,
        config: AutoSettlementConfig
    ) -> Bool {
        guard let existing = existingRecord else { return true }
        let cal = Calendar.current
        let scheduledCutoff = cal.date(
            bySettingHour: config.hour,
            minute: config.minute,
            second: 0,
            of: yesterday
        ) ?? endOfYesterday
        let effectiveCutoff = min(scheduledCutoff, endOfYesterday)
        switch existing.triggerSource {
        case .manual, .backfill:
            return existing.settledAt < effectiveCutoff
        case .scheduledAuto, .catchUpAuto:
            return false
        }
    }
}
