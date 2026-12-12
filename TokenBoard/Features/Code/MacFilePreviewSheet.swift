import SwiftUI

/// 对话里点开 Mac 上的文件路径时弹出：目录可继续点进去，图片直接看，文本直接读。
struct MacFilePreviewSheet: View {
    let path: String

    @Environment(\.dismiss) private var dismiss
    @State private var currentPath: String
    @State private var listing: MacFileListing?
    @State private var content: MacFileContent?
    @State private var image: UIImage?
    @State private var errorText: String?
    @State private var isLoading = false

    init(path: String) {
        self.path = path
        _currentPath = State(initialValue: path)
    }

    private var title: String {
        let name = (currentPath as NSString).lastPathComponent
        return name.isEmpty ? "文件" : name
    }

    var body: some View {
        ZStack {
            ClaudePalette.canvas.ignoresSafeArea()
            contentBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .appTitledHeader(
            title,
            onLeading: { dismiss() },
            leadingLabel: "关闭",
            leadingGlyph: .close
        )
        .task(id: currentPath) { await load() }
    }

    @ViewBuilder
    private var contentBody: some View {
        if isLoading {
            ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorText {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 26))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Text(errorText)
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .multilineTextAlignment(.center)
                Button("重试") { Task { await load() } }
                    .font(BoardFont.sans(14, weight: .medium))
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let listing {
            directoryList(listing)
        } else if let image {
            imageView(image)
        } else if let content, let text = content.text {
            textView(text)
        } else if let content {
            VStack(spacing: 8) {
                ClaudeGlyph.file.sized(25).foregroundStyle(ClaudePalette.secondaryInk)
                Text("这个文件无法在手机上预览")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                if let size = content.size {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear
        }
    }

    private func directoryList(_ listing: MacFileListing) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let parent = listing.parent {
                    row(name: "上一级", icon: .back, subtitle: parent) {
                        currentPath = parent
                    }
                    Divider().opacity(0.4)
                }
                ForEach(listing.entries) { entry in
                    row(
                        name: entry.name,
                        icon: entry.isDir ? .folder : .file,
                        subtitle: entry.isDir ? "文件夹" : ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file)
                    ) {
                        currentPath = entry.path
                    }
                    if entry.id != listing.entries.last?.id {
                        Divider().opacity(0.4).padding(.leading, 46)
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func row(name: String, icon: ClaudeGlyph, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                icon.sized(17).foregroundStyle(ClaudePalette.ink.opacity(0.8))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func imageView(_ image: UIImage) -> some View {
        // ScrollView 会给子视图无限宽度提议，必须用容器宽度显式定尺，否则 scaledToFit 会缩成 0。
        GeometryReader { geometry in
            ScrollView([.vertical, .horizontal]) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geometry.size.width)
            }
        }
    }

    private func textView(_ text: String) -> some View {
        ScrollView {
            Text(text)
                .font(BoardFont.mono(12.5))
                .foregroundStyle(ClaudePalette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
    }

    private func load() async {
        isLoading = true
        errorText = nil
        listing = nil
        content = nil
        image = nil
        defer { isLoading = false }
        do {
            let payload = try await MacFileClient.shared.read(path: currentPath)
            if let entries = payload.entries {
                listing = MacFileListing(path: payload.path, parent: payload.parent, entries: entries)
            } else if let data = payload.imageData, let decoded = UIImage(data: data) {
                content = payload
                image = decoded
            } else if payload.kind == "image" {
                content = payload
                errorText = "图片解码失败"
            } else {
                content = payload
            }
        } catch {
            errorText = error.localizedDescription
        }
    }
}
