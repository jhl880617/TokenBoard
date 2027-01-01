import SwiftUI

/// 统一的异步操作半透明遮罩：全屏柔和压暗并拦截误触，不产生硬切边。
struct CodeActionScrim: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        (colorScheme == .dark ? Color.black.opacity(0.45) : Color.black.opacity(0.29))
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .transition(.opacity)
    }
}

/// 统一的异步操作顶部状态胶囊：带 loading 动画或完成勾号。
struct CodeActionStatusPill: View {
    let statusText: String
    var isBusy: Bool = true

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: isBusy ? 12 : 8) {
            if isBusy {
                ProgressView()
                    .controlSize(.regular)
            } else {
                ClaudeGlyph.selectedCircle
                    .sized(ClaudeGlyph.Size.inline)
                    .foregroundStyle(ClaudePalette.statusGreen)
            }
            Text(statusText)
                .multilineTextAlignment(.center)
                .font(BoardFont.sans(isBusy ? 16 : 13, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(2)
        }
        .padding(.horizontal, isBusy ? 20 : 14)
        .padding(.vertical, isBusy ? 12 : 9)
        .frame(minHeight: isBusy ? 46 : nil)
        .background(ClaudePalette.surface, in: Capsule())
        .overlay(Capsule().stroke(ClaudePalette.border, lineWidth: 0.75))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 10, y: 4)
        .transition(.move(edge: .top).combined(with: .opacity))
        .allowsHitTesting(false)
    }
}

/// 统一的异步操作进行中覆盖层：全屏柔和遮罩 + 上方固定状态条（用于 Sheet / 子页面）。
struct CodeActionLoadingOverlay: View {
    let statusText: String
    var topPadding: CGFloat = 12
    var showsScrim: Bool = true
    var isBusy: Bool = true

    var body: some View {
        ZStack(alignment: .top) {
            if showsScrim && isBusy {
                CodeActionScrim()
            }

            CodeActionStatusPill(statusText: statusText, isBusy: isBusy)
                .padding(.top, topPadding)
                .padding(.horizontal, 20)
        }
        .allowsHitTesting(showsScrim && isBusy)
        .animation(ClaudeMotion.snappy, value: isBusy)
    }
}

/// 对齐 T3「Git 控件 → 更多」弹窗：提交、推送、创建 PR、查看更改、分支与工作树、关联 PR。
struct CodeGitControlsSheet: View {
    @Bindable var store: CodeStore
    let onOpenDiff: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var showsCommitAlert = false
    @State private var commitMessageDraft = ""
    @State private var showsLinkPRAlert = false
    @State private var prReferenceDraft = ""
    @State private var showsBranches = false
    @State private var feedbackMessage: String?
    @State private var isFeedbackError = false

    private var status: T3VcsStatus? { store.activeVcsStatus }
    private var branchTitle: String {
        status?.branchLabel ?? store.activeSession?.gitBranch ?? "Git"
    }

    private var headerSubtitle: String {
        if let status {
            if !status.isRepo { return "当前目录不是 Git 仓库" }
            return status.changedFilesSubtitle
        }
        if store.isVcsStatusLoading { return "正在读取仓库状态…" }
        return "加载中…"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerRow

                    if let feedbackMessage, !feedbackMessage.isEmpty {
                        HStack(spacing: 8) {
                            (isFeedbackError ? ClaudeGlyph.alertCircle : ClaudeGlyph.selectedCircle)
                                .sized(ClaudeGlyph.Size.text)
                                .foregroundStyle(isFeedbackError ? ClaudePalette.destructive : ClaudePalette.statusGreen)
                            Text(feedbackMessage)
                                .font(BoardFont.sans(13))
                                .foregroundStyle(isFeedbackError ? ClaudePalette.destructive : ClaudePalette.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            (isFeedbackError ? ClaudePalette.destructive : ClaudePalette.statusGreen).opacity(0.09),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                    }

                    // Card 1: 提交 / 推送 / 创建 PR
                    VStack(spacing: 0) {
                        actionRow(
                            glyph: .selectedCircle,
                            title: "提交",
                            subtitle: status?.canCommit == true
                                ? (status?.changedFilesSubtitle ?? "有本地更改")
                                : "没有可提交的本地更改。",
                            enabled: !store.isRunningGitAction && (status?.canCommit == true)
                        ) {
                            commitMessageDraft = ""
                            showsCommitAlert = true
                        }

                        ClaudeDivider(leading: 48, trailing: 14)

                        actionRow(
                            glyph: .send,
                            title: "推送",
                            subtitle: status?.pushSubtitle ?? "推送前请先提交或贮藏本地更改。",
                            enabled: !store.isRunningGitAction && (status?.canPush == true)
                        ) {
                            runAction(.push)
                        }

                        ClaudeDivider(leading: 48, trailing: 14)

                        actionRow(
                            glyph: .forward,
                            title: status?.pr != nil ? "查看 PR" : "创建 PR",
                            subtitle: status?.prSubtitle ?? "没有可包含在 PR 中的本地提交。",
                            enabled: !store.isRunningGitAction && (status?.canCreateOrOpenPR == true)
                        ) {
                            if let pr = status?.pr, let url = URL(string: pr.url) {
                                openURL(url)
                            } else if status?.canCommit == true {
                                runAction(.commitPushPR)
                            } else {
                                runAction(.createPR)
                            }
                        }
                    }
                    .claudeCard()

                    // Card 2: 查看更改 / 分支与工作树 / 关联 PR
                    VStack(spacing: 0) {
                        actionRow(
                            glyph: .chat,
                            title: "查看更改",
                            subtitle: "检查更改、未提交的编辑和轮次差异",
                            enabled: status?.isRepo != false
                        ) {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                onOpenDiff()
                            }
                        }

                        ClaudeDivider(leading: 48, trailing: 14)

                        actionRow(
                            glyph: .branch,
                            title: "分支与工作树",
                            subtitle: "切换分支、创建分支或移到工作树",
                            enabled: !store.isRunningGitAction && status?.isRepo != false
                        ) {
                            showsBranches = true
                        }

                        ClaudeDivider(leading: 48, trailing: 14)

                        actionRow(
                            glyph: .link,
                            title: "关联 PR",
                            subtitle: "通过 URL 或编号附加 PR",
                            enabled: !store.isRunningGitAction && status?.isRepo != false
                        ) {
                            prReferenceDraft = ""
                            showsLinkPRAlert = true
                        }
                    }
                    .claudeCard()
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .overlay(alignment: .top) {
                if let progress = store.gitActionProgress, store.isRunningGitAction {
                    CodeActionLoadingOverlay(statusText: progress, topPadding: 14)
                }
            }
            .navigationDestination(isPresented: $showsBranches) {
                CodeGitBranchesView(store: store)
            }
        }
        .task {
            await store.refreshActiveVcsStatus(localOnly: false)
        }
        .alert("提交本地更改", isPresented: $showsCommitAlert) {
            TextField("提交说明（留空由 T3 自动生成）", text: $commitMessageDraft)
            Button("取消", role: .cancel) {}
            Button("提交") {
                runAction(.commit, commitMessage: commitMessageDraft)
            }
            Button("提交并推送") {
                runAction(.commitPush, commitMessage: commitMessageDraft)
            }
        } message: {
            Text("留空时将由 T3 根据当前改动自动生成提交说明。")
        }
        .alert("关联 Pull Request", isPresented: $showsLinkPRAlert) {
            TextField("输入 PR 链接或编号（如 #123）", text: $prReferenceDraft)
            Button("取消", role: .cancel) {}
            Button("关联") {
                let ref = prReferenceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !ref.isEmpty else { return }
                Task {
                    do {
                        let pr = try await store.linkPullRequest(reference: ref)
                        isFeedbackError = false
                        feedbackMessage = "已关联 PR #\(pr.number)：\(pr.title)"
                    } catch {
                        isFeedbackError = true
                        feedbackMessage = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("支持 GitHub PR 链接或 #编号。")
        }
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(ClaudeRadius.sheet)
        .presentationDragIndicator(.visible)
        .presentationBackground(ClaudePalette.groupedBackground)
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(branchTitle)
                    .font(BoardFont.sans(19, weight: .bold))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                Text(headerSubtitle)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                ClaudeHaptics.impact()
                dismiss()
            } label: {
                ClaudeGlyph.close.sized(ClaudeGlyph.Size.text)
                    .foregroundStyle(ClaudePalette.ink)
                    .frame(width: 34, height: 34)
                    .background(ClaudePalette.surface, in: Circle())
                    .overlay(Circle().stroke(ClaudePalette.border, lineWidth: 0.75))
            }
            .buttonStyle(.claudePress)
            .accessibilityLabel("关闭 Git 控件")
        }
        .padding(.horizontal, 2)
    }

    private func actionRow(
        glyph: ClaudeGlyph,
        title: String,
        subtitle: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            HStack(spacing: 12) {
                glyph.sized(ClaudeGlyph.Size.control)
                    .foregroundStyle(enabled ? ClaudePalette.ink : ClaudePalette.tertiaryInk)
                    .frame(width: 24, alignment: .center)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(BoardFont.sans(15.5, weight: .medium))
                        .foregroundStyle(enabled ? ClaudePalette.ink : ClaudePalette.tertiaryInk)
                    Text(subtitle)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(enabled ? ClaudePalette.secondaryInk : ClaudePalette.tertiaryInk)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                    .foregroundStyle(enabled ? ClaudePalette.tertiaryInk : ClaudePalette.tertiaryInk.opacity(0.45))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudePress)
        .disabled(!enabled)
    }

    private func runAction(_ action: T3GitStackedAction, commitMessage: String? = nil) {
        feedbackMessage = nil
        Task {
            do {
                let outcome = try await store.runGitAction(action, commitMessage: commitMessage)
                isFeedbackError = false
                feedbackMessage = outcome.summary
                if let urlStr = outcome.prURL, let url = URL(string: urlStr) {
                    openURL(url)
                }
            } catch {
                isFeedbackError = true
                feedbackMessage = error.localizedDescription
            }
        }
    }
}

/// 「分支与工作树」子页面：拉取、切换分支、新建分支、新建工作树。
struct CodeGitBranchesView: View {
    @Bindable var store: CodeStore
    @State private var refs: [T3VcsRef] = []
    @State private var searchText = ""
    @State private var isLoading = false
    @State private var busyMessage: String?
    @State private var errorMessage: String?
    @State private var successMessage: String?

    @State private var showsCreateBranchAlert = false
    @State private var newBranchName = ""
    @State private var showsCreateWorktreeAlert = false
    @State private var newWorktreeBranch = ""

    private var filteredRefs: [T3VcsRef] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return refs }
        return refs.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    ClaudeGlyph.search.sized(ClaudeGlyph.Size.text)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    TextField("搜索分支", text: $searchText)
                        .font(BoardFont.sans(14.5))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            ClaudeGlyph.cancelCircle.sized(ClaudeGlyph.Size.text)
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                        }
                        .buttonStyle(.claudePress)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(ClaudePalette.border, lineWidth: 0.75))

                HStack(spacing: 8) {
                    quickChip("拉取", glyph: .down) {
                        Task { await runPull() }
                    }
                    quickChip("新建分支", glyph: .plus) {
                        newBranchName = ""
                        showsCreateBranchAlert = true
                    }
                    quickChip("新建工作树", glyph: .folder) {
                        newWorktreeBranch = ""
                        showsCreateWorktreeAlert = true
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.destructive)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ClaudePalette.destructive.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if let successMessage {
                    Text(successMessage)
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.statusGreen)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ClaudePalette.statusGreen.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if isLoading && refs.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载分支列表…")
                            .font(BoardFont.sans(14))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .padding(.vertical, 20)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(filteredRefs.enumerated()), id: \.element.id) { index, ref in
                            Button {
                                guard !ref.current, busyMessage == nil else { return }
                                ClaudeHaptics.impact()
                                Task { await switchTo(ref.name) }
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(ref.name)
                                                .font(BoardFont.mono(13.5, weight: ref.current ? .semibold : .regular))
                                                .foregroundStyle(ClaudePalette.ink)
                                                .lineLimit(1)
                                            if ref.isDefault {
                                                Text("默认")
                                                    .font(BoardFont.sans(10.5, weight: .medium))
                                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(ClaudePalette.composerPlusFill, in: Capsule())
                                            }
                                            if ref.isRemote {
                                                Text("远程")
                                                    .font(BoardFont.sans(10.5, weight: .medium))
                                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(ClaudePalette.composerPlusFill, in: Capsule())
                                            }
                                        }
                                        if let wt = ref.worktreePath, !wt.isEmpty {
                                            Text("工作树：\(wt)")
                                                .font(BoardFont.mono(11))
                                                .foregroundStyle(ClaudePalette.secondaryInk)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    if ref.current {
                                        ClaudeGlyph.check.sized(13)
                                            .foregroundStyle(BoardTheme.accent)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.claudePress)
                            if index + 1 < filteredRefs.count {
                                ClaudeDivider(leading: 14, trailing: 14)
                            }
                        }
                    }
                    .claudeCard()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .overlay(alignment: .top) {
            if let busyText = busyMessage ?? (store.isRunningGitAction ? store.gitActionProgress : nil) {
                CodeActionLoadingOverlay(statusText: busyText, topPadding: 14)
            }
        }
        .navigationTitle("分支与工作树")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadRefs(refresh: false)
        }
        .alert("新建分支", isPresented: $showsCreateBranchAlert) {
            TextField("分支名称（如 feat/my-change）", text: $newBranchName)
            Button("取消", role: .cancel) {}
            Button("创建并切换") {
                let name = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                Task { await createBranch(name) }
            }
        }
        .alert("新建工作树", isPresented: $showsCreateWorktreeAlert) {
            TextField("新分支名称（可选）", text: $newWorktreeBranch)
            Button("取消", role: .cancel) {}
            Button("创建") {
                let base = store.activeVcsStatus?.refName ?? store.activeSession?.gitBranch ?? "main"
                let newName = newWorktreeBranch.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await createWorktree(base: base, newBranch: newName.isEmpty ? nil : newName) }
            }
        } message: {
            Text("将基于当前分支在独立工作树目录检出。")
        }
    }

    private func quickChip(_ title: String, glyph: ClaudeGlyph, action: @escaping () -> Void) -> some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            HStack(spacing: 5) {
                glyph.sized(ClaudeGlyph.Size.inline)
                Text(title)
                    .font(BoardFont.sans(12.5, weight: .medium))
            }
            .foregroundStyle(ClaudePalette.ink)
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(ClaudePalette.surface, in: Capsule())
            .overlay(Capsule().stroke(ClaudePalette.border, lineWidth: 0.75))
        }
        .buttonStyle(.claudePress)
        .disabled(busyMessage != nil)
    }

    private func loadRefs(refresh: Bool) async {
        isLoading = true
        defer { isLoading = false }
        do {
            refs = try await store.listGitRefs(refresh: refresh)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func switchTo(_ refName: String) async {
        busyMessage = "正在切换到 \(refName)…"
        errorMessage = nil
        successMessage = nil
        defer { busyMessage = nil }
        do {
            try await store.switchGitRef(refName)
            successMessage = "已切换到 \(refName)"
            await loadRefs(refresh: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func createBranch(_ name: String) async {
        busyMessage = "正在创建分支 \(name)…"
        errorMessage = nil
        successMessage = nil
        defer { busyMessage = nil }
        do {
            try await store.createGitRef(name)
            successMessage = "已创建并切换到 \(name)"
            await loadRefs(refresh: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func createWorktree(base: String, newBranch: String?) async {
        busyMessage = "正在创建工作树…"
        errorMessage = nil
        successMessage = nil
        defer { busyMessage = nil }
        do {
            let path = try await store.createGitWorktree(baseRef: base, newBranch: newBranch)
            successMessage = path.isEmpty ? "已创建工作树" : "已创建工作树：\(path)"
            await loadRefs(refresh: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func runPull() async {
        busyMessage = "正在拉取远程更新…"
        errorMessage = nil
        successMessage = nil
        defer { busyMessage = nil }
        do {
            try await store.pullGit()
            successMessage = "拉取完成"
            await loadRefs(refresh: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
