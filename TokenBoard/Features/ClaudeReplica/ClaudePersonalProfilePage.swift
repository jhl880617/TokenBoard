import ImageIO
import PhotosUI
import SwiftUI
import UIKit

struct ClaudePersonalProfilePage: View {
    let store: ClaudeChatStore
    let onClose: () -> Void

    @State private var draft = ClaudePersonalProfile()
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var loading = true
    @State private var loadingPhoto = false
    @State private var saving = false
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var confirmDiscard = false
    @State private var showsPhotoPicker = false
    @State private var showsPhotoMenu = false
    #if DEBUG
    @State private var debugBaseline: ClaudePersonalProfile?
    #endif
    @FocusState private var instructionsFocused: Bool

    private var baselineProfile: ClaudePersonalProfile {
        #if DEBUG
        if let debugBaseline { return debugBaseline }
        #endif
        return store.personalProfile
    }

    private var normalizedBaselineName: String {
        let cleaned = baselineProfile.cleaned
        return cleaned.nickname.isEmpty ? cleaned.fullName : cleaned.nickname
    }

    private var dirty: Bool {
        guard !loading && loadError == nil else { return false }
        let current = draft.cleaned
        let baseline = baselineProfile.cleaned
        return current.nickname != normalizedBaselineName
            || current.instructions != baseline.instructions
            || current.avatar != baseline.avatar
    }
    private var canSave: Bool { dirty && !saving && !loadingPhoto }
    private var blocksBackNavigation: Bool { dirty || saving || loadingPhoto }

    var body: some View {
        ScrollView {
            if loading {
                ProgressView().padding(.top, 44)
                    .accessibilityLabel("正在载入个人资料")
            } else if let loadError {
                VStack(spacing: 14) {
                    Text(loadError).multilineTextAlignment(.center)
                    Button("重新载入") { Task { await load() } }
                        .buttonStyle(.bordered)
                }
                .padding(.horizontal, 24)
                .padding(.top, 44)
            } else {
                form
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 36)
                    .disabled(saving)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scrollDismissesKeyboard(.interactively)
        .background(ClaudePalette.canvas.ignoresSafeArea())
        .background(ClaudeInteractivePopEnabler(enabled: !blocksBackNavigation))
        .appTitledHeader(
            "个人资料",
            onLeading: {
                if dirty { confirmDiscard = true }
                else { onClose() }
            },
            leadingLabel: "返回设置",
            leadingGlyph: .back
        ) {
            AppHeaderSaveButton(
                label: "保存个人资料",
                canSave: canSave && !saving && !loadingPhoto,
                saving: saving
            ) {
                Task { await save() }
            }
        }
        .interactiveDismissDisabled(blocksBackNavigation)
        .task { await load() }
        .task(id: selectedPhoto) {
            guard let item = selectedPhoto else { return }
            loadingPhoto = true
            defer {
                if selectedPhoto == item {
                    loadingPhoto = false
                    selectedPhoto = nil
                }
            }
            do {
                guard let data = try await item.loadTransferable(type: Data.self),
                      let image = await Self.thumbnail(data) else {
                    if !Task.isCancelled { actionError = "这张照片无法读取，请选另一张。" }
                    return
                }
                if !Task.isCancelled { draft.avatar = image }
            } catch {
                if !Task.isCancelled { actionError = "无法读取照片。\(error.localizedDescription)" }
            }
        }
        .alert("舍弃未保存的修改？", isPresented: $confirmDiscard) {
            Button("取消", role: .cancel) {}
            Button("舍弃修改", role: .destructive, action: onClose)
        } message: {
            Text("你所做的修改尚未保存。")
        }
        .confirmationDialog("个人头像", isPresented: $showsPhotoMenu, titleVisibility: .visible) {
            Button("从照片库选择") { showsPhotoPicker = true }
            Button("移除当前照片", role: .destructive) {
                ClaudeHaptics.impact()
                draft.avatar = nil
            }
            Button("取消", role: .cancel) {}
        }
        .photosPicker(isPresented: $showsPhotoPicker, selection: $selectedPhoto, matching: .images, photoLibrary: .shared())
        .alert("个人资料", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("好", role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
    }

    private var form: some View {
        VStack(spacing: 0) {
            ClaudeProfileAvatar(size: 96, profile: draft)
            Button {
                ClaudeHaptics.impact()
                if draft.avatar != nil {
                    showsPhotoMenu = true
                } else {
                    showsPhotoPicker = true
                }
            } label: {
                Text(loadingPhoto ? "正在读取照片" : "编辑照片")
                    .font(BoardFont.sans(14, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 32)
                    .background(ClaudePalette.canvas, in: Capsule())
                    .overlay { Capsule().strokeBorder(ClaudePalette.border) }
            }
            .buttonStyle(.plain)
            .disabled(loadingPhoto)
            .padding(.top, 10)

            VStack(spacing: 0) {
                nameField("昵称", value: $draft.nickname, contentType: .nickname)
            }
            .padding(.horizontal, 20)
            .claudeCard()
            .padding(.top, 16)

            VStack(alignment: .leading, spacing: 0) {
                Text("对话助手会用您的昵称称呼您。")
                    .font(BoardFont.sans(12))
                Text("指令")
                    .font(BoardFont.sans(14))
                    .padding(.top, 30)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.horizontal, 20)
            .padding(.top, 9)

            TextField("添加指令", text: $draft.instructions, axis: .vertical)
                .accessibilityLabel("个人指令")
                .focused($instructionsFocused)
                .font(BoardFont.sans(16))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(1...12)
                .padding(.horizontal, 20)
                .padding(.vertical, 15)
                .claudeCard()
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { instructionsFocused = true })
                .padding(.top, 10)

            Text("您的指令将应用于所有对话。")
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 9)
        }
    }

    private func nameField(_ title: String, value: Binding<String>, contentType: UITextContentType) -> some View {
        HStack(spacing: 15) {
            Text(title)
                .foregroundStyle(ClaudePalette.secondaryInk)
                .accessibilityHidden(true)
            TextField("输入\(title)", text: value)
                .accessibilityLabel(title)
                .textContentType(contentType)
                .foregroundStyle(ClaudePalette.ink)
        }
        .font(BoardFont.sans(16))
        .frame(minHeight: 50)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--claude-profile") || args.contains("--claude-profile-dirty") {
            let sample = ClaudePersonalProfile(
                fullName: "Alex Chen",
                nickname: "Alex",
                instructions: "回答简洁清晰"
            )
            debugBaseline = sample
            draft = sample
            if args.contains("--claude-profile-dirty") {
                draft.nickname = "Alex C"
            }
            loadError = nil
            return
        }
        #endif
        do {
            try await store.loadProfile()
            var loaded = store.personalProfile
            if loaded.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !loaded.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loaded.nickname = loaded.fullName
            }
            draft = loaded
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func save() async {
        guard canSave else { return }
        var profile = draft.cleaned
        profile.fullName = profile.nickname
        guard profile.nickname.unicodeScalars.count <= 80,
              profile.instructions.unicodeScalars.count <= 8000 else {
            actionError = "昵称限 80 字，指令限 8000 字。"
            return
        }
        saving = true
        defer { saving = false }
        do {
            try await store.saveProfile(profile)
            onClose()
        } catch {
            actionError = "保存失败。\(error.localizedDescription)"
        }
    }

    nonisolated private static func thumbnail(_ data: Data) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512
                  ] as CFDictionary) else { return nil }
            let photo = UIImage(cgImage: image)
            for quality in [0.85, 0.60, 0.35] {
                if let jpeg = photo.jpegData(compressionQuality: quality), jpeg.count <= 256 * 1024 {
                    return jpeg
                }
            }
            return nil
        }.value
    }
}
