import SwiftUI

/// 项目 = Mac 上的工作目录。这里能看全部项目、改名、删除、新建。
struct CodeProjectsSheet: View {
    @Bindable var store: CodeStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var renameTarget: CodeProject?
    @State private var renameDraft = ""
    @State private var deleteTarget: CodeProject?
    @State private var showsCreate = false
    @State private var isBusy = false

    private var isConnected: Bool {
        store.linkPhase.isConnected
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !isConnected {
                        offlineBanner
                    }

                    if store.projects.isEmpty {
                        Text(isConnected
                             ? "还没有项目。点击右上角「+」新建，或直接在 Code 页开会话时选目录。"
                             : "暂无已缓存的项目，连接 T3 后即可同步与管理。")
                            .font(BoardFont.sans(14))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 20)
                            .padding(.top, 24)
                    } else {
                        ForEach(store.projects) { project in
                            projectRow(project)
                        }
                    }

                    if isConnected, let error = store.sessionError {
                        Text(error)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.horizontal, 20)
                    }
                }
                .padding(.vertical, 16)
            }
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .appTitledHeader("项目", leadingLabel: "关闭项目") {
                AppHeaderCircleButton(glyph: .plus, label: "新建项目") {
                    showsCreate = true
                }
                .disabled(isBusy || !isConnected)
                .opacity(isConnected ? 1 : 0.35)
            }
        }
        .presentationBackground(ClaudePalette.groupedBackground)
        .task {
            guard isConnected else { return }
            await store.refreshAll(silent: true)
        }
        .sheet(isPresented: $showsCreate) {
            CodeAddProjectSheet(store: store)
                .environment(\.colorScheme, colorScheme)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
        .alert("重命名项目", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("项目名称", text: $renameDraft)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("保存") {
                guard let project = renameTarget else { return }
                let title = renameDraft
                renameTarget = nil
                isBusy = true
                Task {
                    defer { isBusy = false }
                    await store.renameProject(project, title: title)
                }
            }
        }
        .alert("删除项目？", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )) {
            Button("取消", role: .cancel) { deleteTarget = nil }
            Button("删除", role: .destructive) {
                guard let project = deleteTarget else { return }
                deleteTarget = nil
                isBusy = true
                Task {
                    defer { isBusy = false }
                    await store.deleteProject(project)
                }
            }
        } message: {
            Text(deleteMessage)
        }
    }

    private var offlineBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)
            Text("未连接 T3 · 当前仅展示缓存项目，连接后可新增或编辑")
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.secondaryInk)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(ClaudePalette.warmSand.opacity(0.65), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    private var deleteMessage: String {
        guard let project = deleteTarget else { return "" }
        return project.sessionCount > 0
            ? "「\(project.title)」下有 \(project.sessionCount) 个会话。删除项目只移除项目，对话会留在 Mac 上。"
            : "删除后不会再出现在列表里，Mac 上的文件不动。"
    }

    private func projectRow(_ project: CodeProject) -> some View {
        HStack(spacing: 12) {
            CodeProjectIconView(project: project, fallbackName: project.displayTitle, size: 18)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(project.displayTitle)
                        .font(BoardFont.sans(16))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                    if project.pinned {
                        ClaudeGlyph.pinFilled.sized(11)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
                Text(project.workspaceRoot)
                    .font(BoardFont.mono(11.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
                if project.sessionCount > 0 {
                    Text("\(project.sessionCount) 个会话")
                        .font(BoardFont.sans(11.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }
            Spacer(minLength: 6)
            Menu {
                Button {
                    renameTarget = project
                    renameDraft = project.title
                } label: {
                    Label("重命名", image: "ClaudeIconRename")
                }
                Button(role: .destructive) {
                    deleteTarget = project
                } label: {
                    Label("删除", image: "ClaudeIconTrash")
                }
            } label: {
                ClaudeGlyph.more.sized(15)
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .disabled(!isConnected || isBusy)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .claudeCard()
        .opacity(isConnected ? 1 : 0.48)
        .padding(.horizontal, 16)
    }
}

// MARK: - 新增项目底部弹出框（复用 ModelPriceEditorSheet 视觉规范，对齐 T3 四种项目类型）

private struct CodeAddProjectSheet: View {
    enum ProjectKind: String, CaseIterable, Identifiable {
        case newProject
        case localFolder
        case gitURL
        case hostedRepo

        var id: String { rawValue }

        var title: String {
            switch self {
            case .newProject: return "新建项目"
            case .localFolder: return "本地文件夹"
            case .gitURL: return "Git 链接"
            case .hostedRepo: return "托管仓库"
            }
        }

        var subtitle: String {
            switch self {
            case .newProject: return "自动初始化 Git"
            case .localFolder: return "浏览 Mac 目录"
            case .gitURL: return "从远程 URL 克隆"
            case .hostedRepo: return "GitHub / GitLab"
            }
        }

        var symbol: String {
            switch self {
            case .newProject: return "folder.badge.plus"
            case .localFolder: return "folder"
            case .gitURL: return "link"
            case .hostedRepo: return "globe"
            }
        }
    }

    enum HostedProvider: String, CaseIterable, Identifiable {
        case github
        case gitlab

        var id: String { rawValue }
        var title: String {
            switch self {
            case .github: return "GitHub"
            case .gitlab: return "GitLab"
            }
        }
    }

    enum CloneProtocol: String, CaseIterable, Identifiable {
        case https
        case ssh

        var id: String { rawValue }
        var title: String { rawValue.uppercased() }
    }

    @Bindable var store: CodeStore
    @Environment(\.dismiss) private var dismiss

    @State private var kind: ProjectKind = .localFolder
    @State private var projectName = ""
    @State private var gitURL = ""
    @State private var provider: HostedProvider = .github
    @State private var repository = ""
    @State private var cloneProtocol: CloneProtocol = .https

    // Mac 目录浏览状态（filesystem.browse）
    @State private var currentPath = ""
    @State private var entries: [T3CodeBackend.T3DirectoryEntry] = []
    @State private var isLoadingDir = false
    @State private var dirError: String?

    @State private var isSaving = false
    @State private var errorMessage: String?

    private var derivedRepoName: String {
        switch kind {
        case .gitURL:
            let trimmed = gitURL.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let last = trimmed.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
            return last.hasSuffix(".git") ? String(last.dropLast(4)) : last
        case .hostedRepo:
            let trimmed = repository.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let last = trimmed.split(separator: "/").last.map(String.init) ?? ""
            return last.hasSuffix(".git") ? String(last.dropLast(4)) : last
        case .localFolder:
            return (currentPath as NSString).lastPathComponent
        case .newProject:
            return projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private var effectiveTitle: String {
        let custom = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? derivedRepoName : custom
    }

    private var cloneDestinationPath: String {
        guard !currentPath.isEmpty else { return "" }
        let folder = derivedRepoName
        guard !folder.isEmpty else { return currentPath }
        return (currentPath as NSString).appendingPathComponent(folder)
    }

    private var canSave: Bool {
        guard !isSaving else { return false }
        switch kind {
        case .newProject:
            return !projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .localFolder:
            return !currentPath.isEmpty
        case .gitURL:
            return !gitURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !currentPath.isEmpty
        case .hostedRepo:
            let repo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
            return repo.contains("/") && !derivedRepoName.isEmpty && !currentPath.isEmpty
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                ClaudePalette.destructive.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                    }

                    // 1. 项目类型四选一
                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("添加方式")
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                            ForEach(ProjectKind.allCases) { item in
                                let selected = kind == item
                                Button {
                                    ClaudeHaptics.impact()
                                    kind = item
                                    errorMessage = nil
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: item.symbol)
                                            .font(.system(size: 15, weight: .medium))
                                            .foregroundStyle(selected ? BoardTheme.accent : ClaudePalette.secondaryInk)
                                            .frame(width: 22)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .font(BoardFont.sans(14, weight: selected ? .semibold : .medium))
                                                .foregroundStyle(ClaudePalette.ink)
                                                .lineLimit(1)
                                            Text(item.subtitle)
                                                .font(BoardFont.sans(11))
                                                .foregroundStyle(ClaudePalette.tertiaryInk)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 11)
                                    .background(
                                        selected ? ClaudePalette.warmSand : ClaudePalette.surface,
                                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .strokeBorder(
                                                selected ? ClaudePalette.ink.opacity(0.24) : ClaudePalette.border,
                                                lineWidth: 1
                                            )
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // 2. 各类型专属表单
                    switch kind {
                    case .newProject:
                        newProjectFields
                    case .localFolder:
                        localFolderFields
                    case .gitURL:
                        gitURLFields
                    case .hostedRepo:
                        hostedRepoFields
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .navigationTitle("新增项目")
            .navigationBarTitleDisplayMode(.inline)
            .appSheetNavigationInset()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "取消新增项目") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    ClaudeToolbarSaveButton(accessibilityLabel: "确认添加项目", canSave: canSave, saving: isSaving) {
                        Task { await submit() }
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .presentationBackground(ClaudePalette.groupedBackground)
        .task {
            if currentPath.isEmpty {
                await loadDirectory("~/")
            }
        }
    }

    // MARK: - 1. 新建项目

    private var newProjectFields: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("项目名称")
                TextField("如 my-app", text: $projectName)
                    .font(BoardFont.sans(15))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 15)
                    .frame(height: 46)
                    .background(ClaudePalette.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
                Text("T3 会在 Mac 的默认工作目录下新建文件夹并初始化 Git 仓库。")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
                    .padding(.leading, 8)
            }
        }
    }

    // MARK: - 2. 本地文件夹

    private var localFolderFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            directoryBrowserSection(title: "选择 Mac 文件夹", previewLabel: "将添加目录")

            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("显示名称（可选）")
                TextField(derivedRepoName.isEmpty ? "默认使用文件夹名称" : derivedRepoName, text: $projectName)
                    .font(BoardFont.sans(15))
                    .padding(.horizontal, 15)
                    .frame(height: 46)
                    .background(ClaudePalette.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
            }
        }
    }

    // MARK: - 3. Git 链接

    private var gitURLFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("Git 仓库地址")
                TextField("https://github.com/owner/repo.git", text: $gitURL)
                    .font(BoardFont.mono(13.5))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .padding(.horizontal, 15)
                    .frame(height: 46)
                    .background(ClaudePalette.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
            }

            directoryBrowserSection(title: "克隆到 Mac 目录", previewLabel: "目标路径", previewPath: cloneDestinationPath)

            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("项目名称（可选）")
                TextField(derivedRepoName.isEmpty ? "默认使用仓库名称" : derivedRepoName, text: $projectName)
                    .font(BoardFont.sans(15))
                    .padding(.horizontal, 15)
                    .frame(height: 46)
                    .background(ClaudePalette.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
            }
        }
    }

    // MARK: - 4. 托管仓库（GitHub / GitLab）

    private var hostedRepoFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("代码托管平台")
                HStack(spacing: 8) {
                    ForEach(HostedProvider.allCases) { item in
                        let selected = provider == item
                        Button {
                            ClaudeHaptics.impact()
                            provider = item
                        } label: {
                            Text(item.title)
                                .font(BoardFont.sans(14, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .background(
                                    selected ? ClaudePalette.warmSand : ClaudePalette.surface,
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(
                                        selected ? ClaudePalette.ink.opacity(0.24) : ClaudePalette.border,
                                        lineWidth: 1
                                    )
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("仓库标识（owner/repo）")
                TextField("如 vercel/next.js", text: $repository)
                    .font(BoardFont.mono(14))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 15)
                    .frame(height: 46)
                    .background(ClaudePalette.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(ClaudePalette.border, lineWidth: 1) }
            }

            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("克隆协议")
                HStack(spacing: 8) {
                    ForEach(CloneProtocol.allCases) { proto in
                        let selected = cloneProtocol == proto
                        Button {
                            ClaudeHaptics.impact()
                            cloneProtocol = proto
                        } label: {
                            Text(proto.title)
                                .font(BoardFont.sans(14, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .background(
                                    selected ? ClaudePalette.warmSand : ClaudePalette.surface,
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(
                                        selected ? ClaudePalette.ink.opacity(0.24) : ClaudePalette.border,
                                        lineWidth: 1
                                    )
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            directoryBrowserSection(title: "克隆到 Mac 目录", previewLabel: "目标路径", previewPath: cloneDestinationPath)
        }
    }

    // MARK: - 交互式 Mac 文件夹浏览器

    private func directoryBrowserSection(
        title: String,
        previewLabel: String,
        previewPath: String? = nil
    ) -> some View {
        let shownPreview = previewPath ?? currentPath
        let canGoUp = !currentPath.isEmpty && currentPath != "/"

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                fieldLabel(title)
                Spacer(minLength: 8)
                if canGoUp {
                    Button {
                        ClaudeHaptics.impact()
                        let parent = (currentPath as NSString).deletingLastPathComponent
                        let target = parent.isEmpty ? "/" : (parent.hasSuffix("/") ? parent : parent + "/")
                        Task { await loadDirectory(target) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.turn.left.up")
                                .font(.system(size: 11, weight: .semibold))
                            Text("上一级")
                                .font(BoardFont.sans(12, weight: .semibold))
                        }
                        .foregroundStyle(BoardTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 4)
                }
            }

            VStack(spacing: 0) {
                // 当前路径条
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(BoardTheme.accent)
                    Text(currentPath.isEmpty ? "正在读取 Mac 目录…" : currentPath)
                        .font(BoardFont.mono(12))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer(minLength: 6)
                    if isLoadingDir {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(ClaudePalette.warmSand.opacity(0.45))

                ClaudeDivider(leading: 0, trailing: 0)

                if let dirError {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(dirError)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.destructive)
                        Button("重试") {
                            Task { await loadDirectory(currentPath.isEmpty ? "~/" : currentPath + "/") }
                        }
                        .font(BoardFont.sans(12.5, weight: .semibold))
                        .foregroundStyle(BoardTheme.accent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                } else if entries.isEmpty && !isLoadingDir {
                    Text("当前文件夹下没有子文件夹")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                                Button {
                                    ClaudeHaptics.impact()
                                    let next = entry.fullPath.hasSuffix("/") ? entry.fullPath : entry.fullPath + "/"
                                    Task { await loadDirectory(next) }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "folder")
                                            .font(.system(size: 14, weight: .regular))
                                            .foregroundStyle(ClaudePalette.secondaryInk)
                                            .frame(width: 20)
                                        Text(entry.name)
                                            .font(BoardFont.sans(15))
                                            .foregroundStyle(ClaudePalette.ink)
                                            .lineLimit(1)
                                        Spacer(minLength: 8)
                                        ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                                            .foregroundStyle(ClaudePalette.tertiaryInk)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if index + 1 < entries.count {
                                    ClaudeDivider(leading: 44, trailing: 14)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(ClaudePalette.border, lineWidth: 1)
            }

            if !shownPreview.isEmpty {
                Text("\(previewLabel)：\(shownPreview)")
                    .font(BoardFont.mono(11.5))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
                    .lineLimit(2)
                    .padding(.leading, 8)
            }
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(BoardFont.sans(12, weight: .medium))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.leading, 8)
    }

    private func loadDirectory(_ path: String) async {
        isLoadingDir = true
        dirError = nil
        defer { isLoadingDir = false }
        do {
            let res = try await store.browseDirectories(partialPath: path)
            currentPath = res.parentPath
            entries = res.entries.filter { !$0.name.hasPrefix(".") }
        } catch {
            dirError = error.localizedDescription
        }
    }

    private func submit() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let ok: Bool
        switch kind {
        case .newProject:
            ok = await store.createNewProject(name: projectName)
        case .localFolder:
            ok = await store.createProject(title: effectiveTitle, path: currentPath)
        case .gitURL:
            ok = await store.cloneProject(
                title: effectiveTitle,
                destinationPath: cloneDestinationPath,
                remoteUrl: gitURL.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        case .hostedRepo:
            ok = await store.cloneProject(
                title: effectiveTitle,
                destinationPath: cloneDestinationPath,
                provider: provider.rawValue,
                repository: repository.trimmingCharacters(in: .whitespacesAndNewlines),
                cloneProtocol: cloneProtocol.rawValue
            )
        }

        if ok {
            ClaudeHaptics.success()
            dismiss()
        } else {
            errorMessage = store.sessionError ?? "添加项目失败，请稍后重试。"
        }
    }
}
