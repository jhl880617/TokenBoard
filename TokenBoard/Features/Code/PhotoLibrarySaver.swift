import Photos
import SwiftUI
import UIKit

enum PhotoLibrarySaveError: LocalizedError {
    case permissionDenied
    case encodingFailed
    case unknown

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "请在系统设置中允许 TokenBoard 添加到「照片」"
        case .encodingFailed:
            return "图片数据编码失败"
        case .unknown:
            return "保存到「照片」失败"
        }
    }
}

enum PhotoLibrarySaver {
    static func saveImage(_ image: UIImage) async throws {
        try await requestAddOnlyPermission()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            } completionHandler: { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: PhotoLibrarySaveError.unknown)
                }
            }
        }
    }

    static func saveImageData(_ data: Data) async throws {
        try await requestAddOnlyPermission()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
            } completionHandler: { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: PhotoLibrarySaveError.unknown)
                }
            }
        }
    }

    static func saveVideo(at fileURL: URL) async throws {
        try await requestAddOnlyPermission()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            } completionHandler: { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: PhotoLibrarySaveError.unknown)
                }
            }
        }
    }

    private static func requestAddOnlyPermission() async throws {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch current {
        case .authorized, .limited:
            return
        case .notDetermined:
            let next = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard next == .authorized || next == .limited else {
                throw PhotoLibrarySaveError.permissionDenied
            }
        case .denied, .restricted:
            throw PhotoLibrarySaveError.permissionDenied
        @unknown default:
            throw PhotoLibrarySaveError.permissionDenied
        }
    }
}

struct FileShareActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct MediaSaveToastView: View {
    let message: String
    let isError: Bool

    var body: some View {
        HStack(spacing: 6) {
            (isError ? ClaudeGlyph.alertCircle : ClaudeGlyph.check)
                .sized(ClaudeGlyph.Size.text)
                .foregroundStyle(isError ? ClaudePalette.destructive : Color.white)
                .id(isError ? "err" : "ok")
                .transition(.familyMorph)
            Text(message)
                .font(BoardFont.sans(13.5, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(2)
                .id(message)
                .transition(.familyMorph)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.black.opacity(0.78), in: Capsule())
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        .animation(FamilySpring.morph, value: message)
        .allowsHitTesting(false)
    }
}
