import SwiftUI

struct FixedCostEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(StationStore.self) private var store
    @Environment(ProfitLedgerStore.self) private var ledger

    @State private var newName: String = ""
    @State private var newDailyAmountText: String = ""
    @State private var newMonthlyHelperText: String = ""
    @State private var newNote: String = ""

    var body: some View {
        NavigationStack {
            ZStack {
                LiquidAmbientBackground(accent: Color(hex: "#F59E0B"))

                ScrollView {
                    VStack(spacing: 16) {
                        // Summary header
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("当前每日固定成本合计")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("\(ValueFormatter.currency(ledger.totalDailyFixedCost, currency: store.displayCurrency)) / 天")
                                    .font(.title2.weight(.bold))
                                    .foregroundStyle(Color(hex: "#F59E0B"))
                                    .monospacedDigit()
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("约合每月 (×30)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(ValueFormatter.currency(ledger.totalDailyFixedCost * 30, currency: store.displayCurrency))
                                    .font(.subheadline.weight(.semibold))
                                    .monospacedDigit()
                            }
                        }
                        .padding(16)
                        .liquidGlassCard(cornerRadius: 22, tint: Color(hex: "#F59E0B").opacity(0.10))

                        // Existing items
                        VStack(alignment: .leading, spacing: 12) {
                            Text("已配置的固定成本项目")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)

                            if ledger.fixedCostItems.isEmpty {
                                Text("暂无固定成本项目，可在下方添加（如服务器、代理、域名等）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 8)
                            } else {
                                ForEach(ledger.fixedCostItems) { item in
                                    FixedCostItemRow(
                                        item: item,
                                        currencySymbol: store.displayCurrency.symbol,
                                        onToggle: { ledger.toggleFixedCost(item) },
                                        onUpdateAmount: { newAmount in
                                            var updated = item
                                            updated.dailyAmount = newAmount
                                            ledger.updateFixedCost(updated)
                                        },
                                        onDelete: { ledger.deleteFixedCost(item) }
                                    )
                                }
                            }
                        }
                        .padding(16)
                        .liquidGlassCard(cornerRadius: 22)

                        // Add new fixed cost item
                        VStack(alignment: .leading, spacing: 12) {
                            Text("新增每日固定成本")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)

                            TextField("项目名称（如：服务器费用 / 专线节点 / CDN）", text: $newName)
                                .padding(12)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("每日金额 (\(store.displayCurrency.symbol)/天)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    TextField("例如：35", text: $newDailyAmountText)
                                        .keyboardType(.decimalPad)
                                        .monospacedDigit()
                                        .padding(10)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    Text("或填月费自动 ÷30")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    TextField("例如：900", text: $newMonthlyHelperText)
                                        .keyboardType(.decimalPad)
                                        .monospacedDigit()
                                        .padding(10)
                                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .onChange(of: newMonthlyHelperText) { _, val in
                                            if let monthly = Double(val.replacingOccurrences(of: ",", with: ".")), monthly >= 0 {
                                                newDailyAmountText = String(format: "%.2f", monthly / 30.0)
                                            }
                                        }
                                }
                            }

                            TextField("备注（可选）", text: $newNote)
                                .padding(12)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                            Button {
                                addNewItem()
                            } label: {
                                Label("添加到每日固定成本", systemImage: "plus.circle.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 5)
                            }
                            .glassButtonStyle(prominent: true)
                            .tint(Color(hex: "#F59E0B"))
                            .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (Double(newDailyAmountText.replacingOccurrences(of: ",", with: ".")) ?? -1) < 0)
                        }
                        .padding(16)
                        .liquidGlassCard(cornerRadius: 22)
                    }
                    .padding(16)
                }
            }
            .navigationTitle("每日固定成本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func addNewItem() {
        let cleanedAmount = Double(newDailyAmountText.replacingOccurrences(of: ",", with: ".")) ?? 0
        ledger.addFixedCost(name: newName, dailyAmount: max(0, cleanedAmount), note: newNote)
        newName = ""
        newDailyAmountText = ""
        newMonthlyHelperText = ""
        newNote = ""
    }
}

private struct FixedCostItemRow: View {
    let item: FixedCostItem
    let currencySymbol: String
    let onToggle: () -> Void
    let onUpdateAmount: (Double) -> Void
    let onDelete: () -> Void

    @State private var amountText: String
    @FocusState private var isAmountFocused: Bool

    init(
        item: FixedCostItem,
        currencySymbol: String,
        onToggle: @escaping () -> Void,
        onUpdateAmount: @escaping (Double) -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.item = item
        self.currencySymbol = currencySymbol
        self.onToggle = onToggle
        self.onUpdateAmount = onUpdateAmount
        self.onDelete = onDelete
        self._amountText = State(initialValue: Self.formatAmount(item.dailyAmount))
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onToggle) {
                Image(systemName: item.isEnabled ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(item.isEnabled ? Color(hex: "#F59E0B") : .secondary)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(item.isEnabled ? .primary : .secondary)
                if !item.note.isEmpty {
                    Text(item.note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            HStack(spacing: 4) {
                Text(currencySymbol)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                TextField("0", text: $amountText)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                    .focused($isAmountFocused)
                    .frame(width: 72)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onChange(of: amountText) { _, raw in
                        if let val = Self.parseAmount(raw), val >= 0 {
                            if abs(val - item.dailyAmount) > 1e-9 {
                                onUpdateAmount(val)
                            }
                        }
                    }
                    .onChange(of: isAmountFocused) { _, focused in
                        if !focused {
                            commitAndNormalizeInput()
                        }
                    }
                    .onSubmit {
                        commitAndNormalizeInput()
                    }
                    .onChange(of: item.dailyAmount) { _, newValue in
                        guard !isAmountFocused else { return }
                        let currentParsed = Self.parseAmount(amountText)
                        if currentParsed == nil || abs((currentParsed ?? 0) - newValue) > 1e-9 {
                            amountText = Self.formatAmount(newValue)
                        }
                    }
                    .onDisappear {
                        if isAmountFocused {
                            commitAndNormalizeInput()
                        }
                    }
            }

            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.red.opacity(0.8))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
    }

    private func commitAndNormalizeInput() {
        let trimmed = amountText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if item.dailyAmount != 0 {
                onUpdateAmount(0)
            }
            amountText = Self.formatAmount(0)
            return
        }
        if let val = Self.parseAmount(trimmed), val >= 0 {
            if abs(val - item.dailyAmount) > 1e-9 {
                onUpdateAmount(val)
            }
            amountText = Self.formatAmount(val)
        } else {
            amountText = Self.formatAmount(item.dailyAmount)
        }
    }

    private static func parseAmount(_ raw: String) -> Double? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard !normalized.isEmpty, let value = Double(normalized), value.isFinite else {
            return nil
        }
        return value
    }

    private static func formatAmount(_ amount: Double) -> String {
        let safe = amount.isFinite ? max(0, amount) : 0
        return String(format: safe.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f" : "%.2f", safe)
    }
}
