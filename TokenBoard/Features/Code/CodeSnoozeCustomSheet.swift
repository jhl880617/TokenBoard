import SwiftUI

/// 对齐 T3「自定义稍后处理」弹窗：支持「日期和时间」滚轮选择与「时长」相对延迟选择。
struct CodeSnoozeCustomSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case dateTime = "日期和时间"
        case duration = "时长"
        var id: String { rawValue }
    }

    let onConfirm: (Date) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .dateTime
    @State private var targetDate: Date = Date().addingTimeInterval(3600)
    @State private var durationDays: Int = 0
    @State private var durationHours: Int = 1
    @State private var durationMinutes: Int = 0

    private var computedDate: Date {
        switch mode {
        case .dateTime:
            return max(targetDate, Date().addingTimeInterval(60))
        case .duration:
            let totalSeconds = TimeInterval(durationDays * 86400 + durationHours * 3600 + durationMinutes * 60)
            return Date().addingTimeInterval(max(60, totalSeconds))
        }
    }

    private var canConfirm: Bool {
        switch mode {
        case .dateTime:
            return targetDate > Date().addingTimeInterval(-30)
        case .duration:
            return (durationDays + durationHours + durationMinutes) > 0
        }
    }

    private var previewLabel: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 EEEE HH:mm"
        return "将于 \(formatter.string(from: computedDate)) 提醒"
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Button {
                    ClaudeHaptics.impact()
                    dismiss()
                } label: {
                    ClaudeGlyph.close.sized(ClaudeGlyph.Size.text)
                        .foregroundStyle(ClaudePalette.ink)
                        .frame(width: 36, height: 36)
                        .background(ClaudePalette.surface, in: Circle())
                        .overlay(Circle().stroke(ClaudePalette.border, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消")

                Spacer()

                Text("自定义稍后处理")
                    .font(BoardFont.sans(16, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)

                Spacer()

                Button {
                    ClaudeHaptics.impact()
                    onConfirm(computedDate)
                    dismiss()
                } label: {
                    ClaudeGlyph.check.sized(ClaudeGlyph.Size.text)
                        .foregroundStyle(ClaudePalette.canvas)
                        .frame(width: 36, height: 36)
                        .background(canConfirm ? ClaudePalette.ink : ClaudePalette.tertiaryInk, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canConfirm)
                .accessibilityLabel("确认推迟")
            }
            .padding(.horizontal, 20)
            .padding(.top, AppSheetLayout.headerTopInset)

            Picker("模式", selection: $mode) {
                ForEach(Mode.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)

            Group {
                switch mode {
                case .dateTime:
                    DatePicker(
                        "推迟到",
                        selection: $targetDate,
                        in: Date()...,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .datePickerStyle(.wheel)
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                    .clipped()
                case .duration:
                    VStack(spacing: 8) {
                        HStack(spacing: 0) {
                            Picker("天", selection: $durationDays) {
                                ForEach(0...30, id: \.self) { day in
                                    Text("\(day) 天").tag(day)
                                }
                            }
                            .pickerStyle(.wheel)
                            .frame(maxWidth: .infinity)
                            .clipped()

                            Picker("小时", selection: $durationHours) {
                                ForEach(0...23, id: \.self) { hour in
                                    Text("\(hour) 小时").tag(hour)
                                }
                            }
                            .pickerStyle(.wheel)
                            .frame(maxWidth: .infinity)
                            .clipped()

                            Picker("分钟", selection: $durationMinutes) {
                                ForEach(Array(stride(from: 0, through: 55, by: 5)), id: \.self) { minute in
                                    Text("\(minute) 分").tag(minute)
                                }
                            }
                            .pickerStyle(.wheel)
                            .frame(maxWidth: .infinity)
                            .clipped()
                        }
                        .frame(height: 170)

                        Text(previewLabel)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 8)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .presentationDetents([.height(370)])
        .presentationCornerRadius(ClaudeRadius.sheet)
        .presentationDragIndicator(.visible)
        .presentationBackground(ClaudePalette.groupedBackground)
    }
}
