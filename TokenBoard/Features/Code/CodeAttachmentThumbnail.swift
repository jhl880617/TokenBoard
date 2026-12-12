import SwiftUI

/// 用户消息里的附件：图片先拉字节再显示缩略图，点开看大图；其他类型只显示文件名。
struct CodeAttachmentThumbnail: View {
    @Bindable var store: CodeStore
    let attachment: CodeTimelineAttachment
    var onOpen: (UIImage) -> Void = { _ in }

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Button {
                    onOpen(image)
                } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 168, height: 168)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
            } else if failed {
                Label { Text(attachment.name) } icon: { ClaudeGlyph.photo.sized(15) }
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.placeholderInk)
                    .lineLimit(1)
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(ClaudePalette.warmSand)
                    .frame(width: 168, height: 168)
                    .overlay { ProgressView().controlSize(.small) }
            }
        }
        .task(id: attachment.id) {
            guard image == nil, let id = attachment.id else { return }
            guard let data = await store.attachmentData(id: id) else {
                failed = true
                return
            }
            image = UIImage(data: data)
            if image == nil { failed = true }
        }
    }
}
