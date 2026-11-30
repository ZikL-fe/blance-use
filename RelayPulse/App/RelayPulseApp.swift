import SwiftUI

@main
struct RelayPulseApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = StationStore()
    @State private var ledger = ProfitLedgerStore()
    @State private var auditStore = AuditLogStore.shared
    @State private var s3BackupStore = S3BackupStore()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(store)
                .environment(ledger)
                .environment(auditStore)
                .environment(s3BackupStore)
                .onAppear {
                    auditStore.pruneEntries()
                    auditStore.log(.info, category: .system, message: "应用启动完成")
                    DailySettlementScheduler.shared.configure(stationStore: store, ledgerStore: ledger)
                    if scenePhase == .active {
                        Task {
                            await DailySettlementScheduler.shared.checkAndCatchUpOnForeground()
                        }
                    }
                }
                .onChange(of: scenePhase) { oldPhase, newPhase in
                    switch newPhase {
                    case .active:
                        guard oldPhase != .active else { return }
                        Task {
                            await DailySettlementScheduler.shared.checkAndCatchUpOnForeground()
                        }
                    case .inactive:
                        ledger.flushLedgerSave()
                    case .background:
                        ledger.flushLedgerSave()
                        DailySettlementScheduler.shared.scheduleNextBackgroundTask()
                    default:
                        break
                    }
                }
        }
    }
}
