import SwiftUI

struct CodeDiffSheet: View {
    @Bindable var store: CodeStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedFile: String?

    var body: some View {
        NavigationStack {
            Group {
                if store.isDiffLoading && store.currentDiff == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在读取 Git 变更…")
                            .font(BoardFont.sans(14))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let diff = store.currentDiff {
                    if !diff.isGitRepo {
                        emptyMessage("当前目录不是 Git 仓库")
                    } else if diff.files.isEmpty {
                        emptyMessage("无更改", subtitle: comparisonSubtitle(for: diff))
                    } else {
                        diffContent(diff)
                    }
                } else if let err = store.diffError {
                    emptyMessage(err)
                } else {
                    emptyMessage("暂无变更记录")
                }
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .appTitledHeader(store.currentDiff?.title ?? "代码变更", leadingLabel: "关闭变更") {
                AppHeaderCircleButton(glyph: .regenerate, label: "刷新 Diff") {
                    Task { await store.loadDiff(path: selectedFile) }
                }
            }
        }
        .presentationBackground(ClaudePalette.canvas)
        .task {
            await store.loadDiff(path: selectedFile)
            selectedFile = store.currentDiff?.selectedPath
        }
    }

    private func comparisonSubtitle(for diff: CodeDiffResponse) -> String? {
        if let base = diff.baseRef, !base.isEmpty, let head = diff.headRef ?? diff.branch, !head.isEmpty {
            return "\(base) … \(head)"
        }
        if let branch = diff.branch, !branch.isEmpty {
            return branch
        }
        return nil
    }

    private func diffContent(_ diff: CodeDiffResponse) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    if let refLabel = comparisonSubtitle(for: diff) {
                        Label { Text(refLabel) } icon: { ClaudeGlyph.branch.sized(15) }
                            .font(BoardFont.mono(12.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(ClaudePalette.composerPlusFill, in: Capsule())
                    }
                    Text("\(diff.files.count) 个文件")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    HStack(spacing: 6) {
                        Text("+\(diff.totalAdded)").foregroundStyle(ClaudePalette.statusGreen)
                        Text("-\(diff.totalRemoved)").foregroundStyle(ClaudePalette.destructive)
                    }
                    .font(BoardFont.mono(13, weight: .semibold))
                    .monospacedDigit()
                }
                .padding(.horizontal, 4)

                VStack(spacing: 0) {
                    ForEach(Array(diff.files.enumerated()), id: \.element.id) { index, file in
                        let isSelected = (selectedFile ?? diff.selectedPath) == file.path
                        Button {
                            ClaudeHaptics.impact()
                            selectedFile = file.path
                            Task { await store.loadDiff(path: file.path) }
                        } label: {
                            HStack(spacing: 10) {
                                Text(file.status)
                                    .font(BoardFont.mono(11.5, weight: .bold))
                                    .foregroundStyle(file.status == "??" || file.status == "A" ? ClaudePalette.statusGreen : BoardTheme.accent)
                                    .frame(width: 24)
                                Text(file.path)
                                    .font(BoardFont.mono(12.5))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 8)
                                HStack(spacing: 4) {
                                    Text("+\(file.added)").foregroundStyle(ClaudePalette.statusGreen)
                                    Text("-\(file.removed)").foregroundStyle(ClaudePalette.destructive)
                                }
                                .font(BoardFont.mono(11.5, weight: .medium))
                                .monospacedDigit()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(isSelected ? BoardTheme.accent.opacity(0.08) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.claudePress)
                        if index + 1 < diff.files.count {
                            ClaudeDivider(leading: 14, trailing: 14)
                        }
                    }
                }
                .claudeCard()

                if !diff.diffText.isEmpty {
                    let activeFile = diff.files.first(where: { $0.path == diff.selectedPath })
                    CodeInlineDiffBlock(
                        diff: CodeToolDiff(
                            path: diff.selectedPath ?? "diff",
                            added: activeFile?.added ?? diff.totalAdded,
                            removed: activeFile?.removed ?? diff.totalRemoved,
                            text: diff.diffText,
                            truncated: false
                        ),
                        maxLines: nil
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 32)
        }
    }

    private func emptyMessage(_ message: String, subtitle: String? = nil) -> some View {
        VStack(spacing: 10) {
            ClaudeGlyph.check.sized(32)
                .foregroundStyle(ClaudePalette.secondaryInk)
            Text(message)
                .font(BoardFont.sans(15, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
                .multilineTextAlignment(.center)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(BoardFont.mono(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
