import PhotosUI
import SwiftUI
import UIKit

/// 智能体提问卡片：和工具审批分开，问题可能有多个、可多选、可自己写、可预览选项细节、可按题附带图片。
struct CodeQuestionCardView: View {
    let request: CodeApprovalRequest
    let isSubmitting: Bool
    let onSubmit: ([String: [String]], [String: [CodeAttachmentUpload]]) -> Void
    let onDismiss: () -> Void
    let onPreviewImage: ((UIImage, String) -> Void)?

    @State private var selections: [String: Set<String>] = [:]
    @State private var customTexts: [String: String] = [:]
    @State private var attachmentsByQuestion: [String: [CodeAttachmentUpload]] = [:]
    @State private var activePickerQuestionId: String?
    @State private var pickedPhotoItems: [PhotosPickerItem] = []

    private var questions: [CodeQuestion] { request.questions ?? [] }

    init(
        request: CodeApprovalRequest,
        isSubmitting: Bool,
        onSubmit: @escaping ([String: [String]], [String: [CodeAttachmentUpload]]) -> Void,
        onDismiss: @escaping () -> Void,
        onPreviewImage: ((UIImage, String) -> Void)? = nil
    ) {
        self.request = request
        self.isSubmitting = isSubmitting
        self.onSubmit = onSubmit
        self.onDismiss = onDismiss
        self.onPreviewImage = onPreviewImage
        var texts: [String: String] = [:]
        for question in request.questions ?? [] where !question.initialAnswer.isEmpty {
            texts[question.id] = question.initialAnswer
        }
        _customTexts = State(initialValue: texts)
    }

    private var answers: [String: [String]] {
        var result: [String: [String]] = [:]
        for question in questions {
            var values = question.options
                .filter { selections[question.id]?.contains($0.value) == true }
                .map(\.value)
            let custom = (customTexts[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty { values.append(custom) }
            if !values.isEmpty { result[question.id] = values }
        }
        return result
    }

    private var canSubmit: Bool {
        let current = answers
        guard !current.isEmpty else { return false }
        for question in questions {
            let count = current[question.id]?.count ?? 0
            if question.required && count == 0 { return false }
            if question.multiSelect, question.minSelections > 0, count > 0, count < question.minSelections {
                return false
            }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ClaudeGlyph.help.sized(14)
                    .foregroundStyle(BoardTheme.accent)
                Text(questions.count > 1 ? "智能体有 \(questions.count) 个问题" : "智能体在问你")
                    .font(BoardFont.sans(14.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                if isSubmitting { ProgressView().controlSize(.mini) }
            }

            ForEach(questions) { question in
                questionBlock(question)
            }

            HStack(spacing: 10) {
                Button {
                    ClaudeHaptics.impact()
                    onDismiss()
                } label: {
                    Text("先不回答")
                        .font(BoardFont.sans(14, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(ClaudePalette.composerPlusFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    ClaudeHaptics.impact()
                    onSubmit(answers, attachmentsByQuestion)
                } label: {
                    Text("提交")
                        .font(BoardFont.sans(14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .background(
                            canSubmit ? BoardTheme.accent : ClaudePalette.disabledSendFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
            }
        }
        .disabled(isSubmitting)
        .padding(14)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(BoardTheme.accent.opacity(0.42), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.08), radius: 10, y: 3)
        .photosPicker(
            isPresented: Binding(
                get: { activePickerQuestionId != nil },
                set: { if !$0 { activePickerQuestionId = nil } }
            ),
            selection: $pickedPhotoItems,
            maxSelectionCount: 4,
            matching: .images
        )
        .onChange(of: pickedPhotoItems) { _, items in
            guard let qid = activePickerQuestionId, !items.isEmpty else { return }
            let picked = items
            pickedPhotoItems = []
            activePickerQuestionId = nil
            Task { await loadPickedImages(picked, for: qid) }
        }
    }

    private func questionBlock(_ question: CodeQuestion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !question.header.isEmpty {
                Text(question.header)
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
            }
            if !question.prompt.isEmpty {
                Text(question.prompt)
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            ForEach(question.options) { option in
                let selected = selections[question.id]?.contains(option.value) == true
                Button {
                    ClaudeHaptics.impact()
                    toggle(question, option)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        selectionGlyph(question: question, selected: selected).sized(16)
                            .foregroundStyle(selected ? BoardTheme.accent : ClaudePalette.secondaryInk)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label)
                                .font(BoardFont.sans(14))
                                .foregroundStyle(ClaudePalette.ink)
                                .multilineTextAlignment(.leading)
                            if !option.detail.isEmpty {
                                Text(option.detail)
                                    .font(BoardFont.sans(12))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .multilineTextAlignment(.leading)
                            }
                            if let preview = option.preview, !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(preview)
                                    .font(BoardFont.mono(11.5))
                                    .foregroundStyle(ClaudePalette.mutedInk)
                                    .multilineTextAlignment(.leading)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(ClaudePalette.surface.opacity(0.85), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .padding(.top, 4)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        selected ? BoardTheme.accent.opacity(0.12) : ClaudePalette.composerPlusFill.opacity(0.75),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }

            if question.allowCustomAnswer {
                TextField("自己写一个", text: Binding(
                    get: { customTexts[question.id] ?? "" },
                    set: { customTexts[question.id] = $0 }
                ), axis: .vertical)
                .font(BoardFont.sans(14))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(1...3)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(ClaudePalette.searchField, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
                }
            }

            questionAttachmentsBar(for: question.id)
        }
    }

    private func questionAttachmentsBar(for questionId: String) -> some View {
        let items = attachmentsByQuestion[questionId] ?? []
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    ClaudeHaptics.selection()
                    activePickerQuestionId = questionId
                } label: {
                    Label("附带图片", systemImage: "photo.badge.plus")
                        .font(BoardFont.sans(12, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(ClaudePalette.composerPlusFill.opacity(0.75), in: Capsule())
                }
                .buttonStyle(.plain)

                if !items.isEmpty {
                    Text("已附 \(items.count) 张")
                        .font(BoardFont.sans(11.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }

            if !items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(items) { upload in
                            ZStack(alignment: .topTrailing) {
                                if let data = upload.previewData, let img = UIImage(data: data) {
                                    Button {
                                        ClaudeHaptics.selection()
                                        onPreviewImage?(img, upload.name)
                                    } label: {
                                        Image(uiImage: img)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                            .frame(width: 52, height: 52)
                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("预览图片 \(upload.name)")
                                } else {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(ClaudePalette.composerPlusFill)
                                        .frame(width: 52, height: 52)
                                }
                                Button {
                                    attachmentsByQuestion[questionId]?.removeAll { $0.id == upload.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 15))
                                        .foregroundStyle(.white, Color.black.opacity(0.65))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    private func loadPickedImages(_ items: [PhotosPickerItem], for questionId: String) async {
        var added: [CodeAttachmentUpload] = []
        for (idx, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.85) ?? data
            let upload = CodeAttachmentUpload(
                kind: "image",
                name: "answer-\(idx + 1).jpg",
                mimeType: "image/jpeg",
                dataBase64: jpeg.base64EncodedString(),
                previewData: jpeg
            )
            added.append(upload)
        }
        guard !added.isEmpty else { return }
        var existing = attachmentsByQuestion[questionId] ?? []
        existing.append(contentsOf: added)
        attachmentsByQuestion[questionId] = Array(existing.prefix(8))
    }

    private func selectionGlyph(question: CodeQuestion, selected: Bool) -> ClaudeGlyph {
        if question.multiSelect { return selected ? .check : .squareDashed }
        return selected ? .selectedCircle : .circle
    }

    private func toggle(_ question: CodeQuestion, _ option: CodeQuestionOption) {
        var current = selections[question.id] ?? []
        if question.multiSelect {
            if current.contains(option.value) { current.remove(option.value) } else { current.insert(option.value) }
        } else {
            current = current.contains(option.value) ? [] : [option.value]
        }
        selections[question.id] = current
    }
}
