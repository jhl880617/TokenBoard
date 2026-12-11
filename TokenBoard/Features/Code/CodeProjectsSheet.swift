import SwiftUI

/// 项目 = Mac 上的工作目录。这里能看全部项目、改名、删除、新建。
struct CodeProjectsSheet: View {
    @Bindable var store: CodeStore
    @Environment(\.dismiss) private var dismiss

    @State private var renameTarget: CodeProject?
    @State private var renameDraft = ""
    @State private var deleteTarget: CodeProject?
    @State private var showsCreate = false
    @State private var createTitle = ""
    @State private var createPath = ""
    @State private var isBusy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if store.projects.isEmpty {
                        Text("还没有项目。新建一个，或直接在 Code 页开会话时选目录。")
                            .font(BoardFont.sans(14))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 20)
                            .padding(.top, 24)
                    } else {
                        ForEach(store.projects) { project in
                            projectRow(project)
                        }
                    }
                    if let error = store.sessionError {
                        Text(error)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.destructive)
                            .padding(.horizontal, 20)
                    }
                }
                .padding(.vertical, 16)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .navigationTitle("项目")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "关闭项目") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        ClaudeHaptics.impact()
                        createTitle = ""
                        createPath = ""
                        showsCreate = true
                    } label: {
                        ClaudeGlyph.plus.sized(17)
                            .foregroundStyle(ClaudePalette.iconInk)
                    }
                    .accessibilityLabel("新建项目")
                    .disabled(isBusy)
                }
            }
        }
        .presentationBackground(ClaudePalette.canvas)
        .task { await store.refreshAll(silent: true) }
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
        .alert("新建项目", isPresented: $showsCreate) {
            TextField("项目名称", text: $createTitle)
            TextField("Mac 上的绝对路径，如 /Users/你/code/app", text: $createPath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("新建") {
                let title = createTitle
                let path = createPath
                isBusy = true
                Task {
                    defer { isBusy = false }
                    await store.createProject(title: title, path: path)
                }
            }
        } message: {
            Text("路径必须在这台 Mac 上，目录不存在会新建。")
        }
    }

    private var deleteMessage: String {
        guard let project = deleteTarget else { return "" }
        return project.sessionCount > 0
            ? "「\(project.title)」下有 \(project.sessionCount) 个会话。删除项目只移除项目，对话会留在 Mac 上。"
            : "删除后不会再出现在列表里，Mac 上的文件不动。"
    }

    private func projectRow(_ project: CodeProject) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(ClaudePalette.mutedInk)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(project.title)
                        .font(BoardFont.sans(16))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                    if project.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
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
                Button("重命名", systemImage: "pencil") {
                    renameTarget = project
                    renameDraft = project.title
                }
                Button("删除", systemImage: "trash", role: .destructive) {
                    deleteTarget = project
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 16))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
    }
}
