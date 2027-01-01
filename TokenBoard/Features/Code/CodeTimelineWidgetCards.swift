import SwiftUI
import UIKit
import WebKit

// MARK: - MCP App 嵌入式视图卡（t3McpApp，P1-6）

struct CodeMcpAppCard: View {
    let sessionID: String
    let itemID: String
    let app: CodeMcpAppRender

    @Environment(\.colorScheme) private var colorScheme
    @State private var htmlContent: String?
    @State private var isLoading = true
    @State private var errorText: String?
    @State private var showsFullscreen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "puzzlepiece.extension.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(BoardTheme.accent)
                Text(app.displayTitle)
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                if let server = app.server, !server.isEmpty {
                    Text(server)
                        .font(BoardFont.mono(11))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if htmlContent != nil {
                    Button {
                        ClaudeHaptics.selection()
                        showsFullscreen = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(width: 28, height: 28)
                            .background(ClaudePalette.composerPlusFill, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if let htmlContent {
                CodeMcpAppWebView(
                    html: htmlContent,
                    colorScheme: colorScheme,
                    sessionID: sessionID,
                    itemID: itemID,
                    toolInputJSON: app.toolInputJSON,
                    toolOutputJSON: app.toolOutputJSON
                )
                .frame(height: CGFloat(max(200, min(app.height ?? 320, 560))))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
                )
            } else if isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载 MCP 应用视图…")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                .padding(.vertical, 12)
            } else {
                HStack(spacing: 8) {
                    Text(errorText ?? "无法加载 MCP 应用视图")
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Button("重试") { Task { await load() } }
                        .font(BoardFont.sans(12.5, weight: .medium))
                        .foregroundStyle(BoardTheme.accent)
                        .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.8)
        )
        .task(id: app.resourceUri) { await load() }
        .sheet(isPresented: $showsFullscreen) {
            NavigationStack {
                if let htmlContent {
                    CodeMcpAppWebView(
                        html: htmlContent,
                        colorScheme: colorScheme,
                        sessionID: sessionID,
                        itemID: itemID,
                        toolInputJSON: app.toolInputJSON,
                        toolOutputJSON: app.toolOutputJSON
                    )
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle(app.displayTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .appSheetNavigationInset()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showsFullscreen = false }
                        }
                    }
                }
            }
            .presentationCornerRadius(ClaudeRadius.sheet)
        }
    }

    private func load() async {
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            htmlContent = try await T3CodeBackend.shared.readMcpAppResource(
                threadId: sessionID,
                itemId: itemID,
                uri: app.resourceUri
            )
        } catch {
            errorText = error.localizedDescription
        }
    }
}

private struct CodeMcpAppWebView: UIViewRepresentable {
    let html: String
    let colorScheme: ColorScheme
    let sessionID: String
    let itemID: String
    let toolInputJSON: String?
    let toolOutputJSON: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(sessionID: sessionID, itemID: itemID)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let controller = WKUserContentController()
        controller.add(context.coordinator, name: "t3McpCallTool")
        config.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        webView.isOpaque = false
        webView.backgroundColor = .clear
        context.coordinator.webView = webView
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let targetStyle: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        if webView.overrideUserInterfaceStyle != targetStyle {
            webView.overrideUserInterfaceStyle = targetStyle
        }
        guard context.coordinator.lastHTML != html else { return }
        context.coordinator.lastHTML = html
        webView.loadHTMLString(html, baseURL: nil)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "t3McpCallTool")
        coordinator.webView = nil
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        let sessionID: String
        let itemID: String
        weak var webView: WKWebView?
        var lastHTML: String?

        init(sessionID: String, itemID: String) {
            self.sessionID = sessionID
            self.itemID = itemID
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "t3McpCallTool",
                  let body = message.body as? [String: Any],
                  let name = body["name"] as? String else { return }
            let rawArgs = body["arguments"] as? [String: Any] ?? [:]
            let callbackId = body["callbackId"] as? String
            Task {
                var encodedArgs: [String: CodeJSONValue] = [:]
                if let data = try? JSONSerialization.data(withJSONObject: rawArgs),
                   let json = try? JSONDecoder().decode(CodeJSONValue.self, from: data),
                   case .object(let obj) = json {
                    encodedArgs = obj
                }
                let result = try? await T3CodeBackend.shared.callMcpAppTool(
                    threadId: sessionID,
                    itemId: itemID,
                    name: name,
                    arguments: encodedArgs
                )
                if let callbackId, let result,
                   let encoded = try? JSONEncoder().encode(result),
                   let jsonStr = String(data: encoded, encoding: .utf8) {
                    await MainActor.run {
                        _ = self.webView?.evaluateJavaScript(
                            "window.__t3McpCallback && window.__t3McpCallback(\(Self.jsQuote(callbackId)), \(jsonStr));"
                        )
                    }
                }
            }
        }

        private static func jsQuote(_ s: String) -> String {
            let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
    }
}

// MARK: - Home Widget 卡片（t3_widget_set，P1-6）

struct CodeHomeWidgetCard: View {
    let widget: CodeHomeWidgetRef

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.system(size: 14))
                .foregroundStyle(BoardTheme.accent)
                .frame(width: 28, height: 28)
                .background(BoardTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(widget.title ?? "已更新桌面小组件")
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Text("Widget ID: \(widget.widgetId)")
                    .font(BoardFont.mono(11))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.75)
        )
    }
}

// MARK: - Todo List 三态任务清单卡（P2-2）

struct CodeTodoStepsCard: View {
    let steps: [CodeTodoStep]

    private var completedCount: Int {
        steps.filter { $0.status == "completed" }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("任务清单")
                    .font(BoardFont.sans(12, weight: .semibold))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Spacer()
                Text("\(completedCount)/\(steps.count)")
                    .font(BoardFont.mono(11.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ForEach(steps) { step in
                HStack(alignment: .top, spacing: 8) {
                    stepIcon(for: step.status)
                        .frame(width: 16, height: 16)
                        .padding(.top, 2)
                    Text(step.text)
                        .font(BoardFont.sans(13.5))
                        .foregroundStyle(step.status == "completed" ? ClaudePalette.secondaryInk : ClaudePalette.ink)
                        .strikethrough(step.status == "completed", color: ClaudePalette.secondaryInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
        )
    }

    @ViewBuilder
    private func stepIcon(for status: String) -> some View {
        switch status {
        case "completed":
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13.5))
                .foregroundStyle(ClaudePalette.statusGreen)
        case "running", "in_progress":
            ProgressView()
                .controlSize(.mini)
                .tint(BoardTheme.accent)
        default:
            Image(systemName: "circle")
                .font(.system(size: 13.5))
                .foregroundStyle(ClaudePalette.placeholderInk)
        }
    }
}

// MARK: - 压缩摘要 / 结构化错误 / MCP 登录提示行（P2-3, P2-4）

struct CodeNoticeRichRow: View {
    let item: CodeTimelineItem
    @State private var showsSummary = false

    var body: some View {
        if item.role == "compaction" {
            VStack(spacing: 8) {
                Button {
                    guard item.compactionSummary != nil else { return }
                    ClaudeHaptics.selection()
                    withAnimation(ClaudeMotion.snappy) { showsSummary.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        ClaudeDivider()
                        HStack(spacing: 4) {
                            Text(item.text)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                            if item.compactionSummary != nil {
                                Image(systemName: showsSummary ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                        }
                        ClaudeDivider()
                    }
                }
                .buttonStyle(.plain)

                if showsSummary, let summary = item.compactionSummary, !summary.isEmpty {
                    Text(summary)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.mutedInk)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
                        )
                }
            }
            .padding(.vertical, 4)
        } else if let detail = item.errorDetail {
            VStack(alignment: .leading, spacing: 8) {
                Text(item.text)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.destructive)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    if let attempt = detail.retryAttempt {
                        let maxStr = detail.retryMaxAttempts.map { "/\($0)" } ?? ""
                        let delayStr = detail.retryDelayMs.map { " · \(max(1, $0 / 1000))s 后重试" } ?? ""
                        Text("第 \(attempt)\(maxStr) 次重试\(delayStr)")
                            .font(BoardFont.mono(11.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    Spacer(minLength: 4)
                    if let urlStr = detail.verificationUrl, let url = URL(string: urlStr) {
                        Link(destination: url) {
                            Label("前往账号验证", systemImage: "arrow.up.right.square")
                                .font(BoardFont.sans(12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(BoardTheme.accent, in: Capsule())
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ClaudePalette.destructive.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ClaudePalette.destructive.opacity(0.28), lineWidth: 0.8)
            )
            .padding(.vertical, 4)
        } else if let signIn = item.mcpSignIn {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "person.badge.key.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(BoardTheme.accent)
                    Text("MCP 服务「\(signIn.server)」需要登录授权")
                        .font(BoardFont.sans(13, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                }
                Text(item.text)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.mutedInk)
                Text("请在 Mac 端 T3 点击登录按钮完成 OAuth 授权后继续。")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(BoardTheme.accent.opacity(0.35), lineWidth: 0.8)
            )
            .padding(.vertical, 4)
        } else {
            HStack(spacing: 8) {
                ClaudeDivider()
                Text(item.text)
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                ClaudeDivider()
            }
            .padding(.vertical, 4)
        }
    }
}
