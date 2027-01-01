import SwiftUI

/// 按 T3 的订阅快照展示任务，编辑时保留原有执行环境。
struct CodeScheduledTasksSheet: View {
    @Bindable var store: CodeStore
    @Environment(\.dismiss) private var dismiss
    @State private var busy: String?
    @State private var editing: CodeScheduledTask?
    @State private var showingEditor = false

    private var isConnected: Bool { store.linkPhase.isConnected }

    var body: some View {
        NavigationStack {
            ScrollView {
                if isConnected {
                    LazyVStack(spacing: 10) {
                        if let error = store.scheduledTaskError, !error.isEmpty {
                            Text(T3ClientError.sanitizeText(error))
                                .font(BoardFont.sans(13))
                                .foregroundStyle(ClaudePalette.destructive)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(ClaudePalette.destructive.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        ForEach(store.scheduledTasks) { task in
                            card(task)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                }
            }
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .overlay {
                if !isConnected {
                    ClaudeEmptyStateView(
                        icon: .wifi,
                        title: "未连接 T3",
                        message: "请先在 Mac 上启动 T3 Code 并建立连接后再查看或管理定时任务。",
                        style: .plain
                    )
                    .padding(.horizontal, 20)
                } else if store.scheduledTasks.isEmpty && store.scheduledTaskError == nil {
                    ClaudeEmptyStateView(
                        icon: .history,
                        title: "暂无定时任务",
                        message: "点击右上角新建，或在 Mac 的 T3 中创建定时任务。",
                        style: .plain
                    )
                    .padding(.horizontal, 20)
                }
            }
            .appTitledHeader("定时任务", leadingLabel: "关闭定时任务") {
                Button("新建") { editing = nil; showingEditor = true }
                    .disabled(!isConnected)
            }
        }
        .presentationBackground(ClaudePalette.groupedBackground)
        .task(id: store.configurationVersion) {
            guard isConnected else { return }
            await store.observeScheduledTasks()
        }
        .sheet(isPresented: $showingEditor) {
            ScheduleEditor(store: store, original: editing)
                .presentationCornerRadius(ClaudeRadius.sheet)
        }
        .onChange(of: store.configurationVersion) { showingEditor = false }
    }

    private func card(_ task: CodeScheduledTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(task.title)
                    .font(BoardFont.sans(15, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { task.enabled },
                    set: { value in
                        guard busy == nil else { return }
                        busy = task.id
                        Task {
                            defer { busy = nil }
                            await store.setScheduledTask(task, enabled: value)
                        }
                    }
                ))
                .labelsHidden()
                .controlSize(.mini)
            }
            Text(task.scheduleText)
                .font(BoardFont.mono(11))
                .foregroundStyle(ClaudePalette.mutedInk)
            if let status = task.lastRunStatus, task.runCount > 0 {
                Text(statusText(status, error: task.lastRunError))
                    .font(BoardFont.sans(11))
                    .foregroundStyle(task.lastRunStatus == "failed" ? ClaudePalette.destructive : ClaudePalette.placeholderInk)
                    .lineLimit(2)
            }
            HStack(spacing: 16) {
                if let kind = task.definition?.field("schedule")?.t3String("type"),
                   ["once", "interval", "fixed_time"].contains(kind) {
                    Button("编辑") { editing = task; showingEditor = true }
                }
                Button("立即运行") {
                    run(task)
                }
                .font(BoardFont.sans(13, weight: .medium))
                .foregroundStyle(BoardTheme.accent)
                .disabled(busy != nil)
                Button("删除", role: .destructive) {
                    busy = task.id
                    Task {
                        defer { busy = nil }
                        await store.deleteScheduledTask(task)
                    }
                }
                .font(BoardFont.sans(13))
                .disabled(busy != nil)
                Spacer()
            }
        }
        .padding(14)
        .claudeCard()
    }

    private func statusText(_ status: String, error: String?) -> String {
        switch status {
        case "failed": return "上次失败：\(error ?? "未知原因")"
        case "succeeded": return "上次运行成功"
        case "running": return "正在运行"
        default: return "上次状态：\(status)"
        }
    }

    private func run(_ task: CodeScheduledTask) {
        busy = task.id
        Task {
            defer { busy = nil }
            await store.runScheduledTaskNow(task)
        }
    }
}

private struct ScheduleEditor: View {
    let store: CodeStore
    let original: CodeScheduledTask?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var prompt = ""
    @State private var project = ""
    @State private var kind = "once"
    @State private var date = Date.now.addingTimeInterval(3600)
    @State private var minutes = "60"
    @State private var clock = "09:00"
    @State private var weekdays = Set<Int>()
    @State private var saving = false
    @State private var error: String?
    @State private var initialized = false

    private var schedule: CodeJSONValue? {
        var data: [String: CodeJSONValue] = ["type": .string(kind)]
        switch kind {
        case "once":
            guard date > .now else { return nil }
            data["runAt"] = .string(date.ISO8601Format())
        case "interval":
            guard let interval = Int(minutes), (1...Int.max / 60_000).contains(interval) else { return nil }
            data["everyMs"] = .int(interval * 60_000)
        case "fixed_time":
            guard clock.range(of: "^([01][0-9]|2[0-3]):[0-5][0-9]$", options: .regularExpression) != nil else { return nil }
            data["timeOfDay"] = .string(clock)
            if !weekdays.isEmpty { data["weekdays"] = .array(weekdays.sorted().map(CodeJSONValue.int)) }
        default: return nil
        }
        return .object(data)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("任务名称", text: $name)
                    TextField("任务内容", text: $prompt, axis: .vertical).lineLimit(4...10)
                    if original == nil {
                        Picker("项目", selection: $project) {
                            ForEach(store.projects) { Text($0.title).tag($0.id) }
                        }
                        Text("使用项目可用的默认模型，在项目根目录新建会话，操作需审批。").font(.footnote)
                    } else {
                        Text("沿用现有项目、会话绑定、模型与权限。").font(.footnote)
                    }
                }
                Section("执行计划") {
                    Picker("类型", selection: $kind) {
                        Text("仅一次").tag("once")
                        Text("定时").tag("fixed_time")
                        Text("间隔").tag("interval")
                    }
                    switch kind {
                    case "once":
                        DatePicker("执行时间", selection: $date, in: Date.now...)
                    case "interval":
                        TextField("间隔分钟数", text: $minutes).keyboardType(.numberPad)
                    default:
                        TextField("Mac 时间 HH:mm", text: $clock).keyboardType(.numbersAndPunctuation)
                        Text("按 Mac 所在时区执行。不选星期则每天执行。").font(.footnote)
                        ForEach(0..<7, id: \.self) { day in
                            Button {
                                if !weekdays.insert(day).inserted { weekdays.remove(day) }
                            } label: {
                                HStack {
                                    Text(["周日","周一","周二","周三","周四","周五","周六"][day])
                                    Spacer()
                                    if weekdays.contains(day) { ClaudeGlyph.check.sized(14) }
                                }
                            }
                        }
                    }
                    if schedule == nil { Text("请检查执行时间或间隔。").foregroundStyle(.red) }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(original == nil ? "新建定时任务" : "编辑定时任务")
            .navigationBarTitleDisplayMode(.inline)
            .appSheetNavigationInset()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(saving || schedule == nil || project.isEmpty ||
                            name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                guard !initialized else { return }
                initialized = true
                project = original?.definition?.t3String("projectId") ?? store.projects.first?.id ?? ""
                guard let original, let value = original.definition?.field("schedule") else { return }
                name = original.title
                prompt = original.prompt
                kind = value.t3String("type") ?? ""
                clock = value.t3String("timeOfDay") ?? clock
                weekdays = Set(value.t3Array("weekdays").compactMap(\.intValue))
                if let ms = value.t3Int("everyMs") { minutes = ms % 60000 == 0 ? String(ms / 60000) : "" }
                if kind == "once" { date = T3Mapping.date(value.t3String("runAt")) ?? .now }
            }
        }
    }

    private func save() {
        guard !saving, let schedule else { return }
        if let original, store.scheduledTasks.first(where: { $0.id == original.id }) != original {
            error = "任务已在其他设备更新，请关闭后重新编辑。"
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await T3CodeBackend.shared.saveScheduledTask(original: original, title: name,
                    prompt: prompt, projectID: project, schedule: schedule)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
