# TokenBoard

面向 **iOS 26** 的原生 SwiftUI **AI 移动工作台**（配零第三方依赖 Mac 伴侣 `tbcode`）：把 **多模型 Chat、直连 T3 远程编程、CLI 与模型用量成本分析，以及 AI 订阅额度 / API 余额 / 流量监控** 放进同一个液态玻璃客户端里。

- **纯手机也能用**：在 Chat 页配置模型接口即可独立直连主流模型与联网搜索，无需部署电脑端。
- **连上 Mac 完整形态**：在 Mac 运行 `tbcode link`，手机扫一次码即可同步配对 Mac 网关与 **T3**，随时在手机上继续写代码、审 Diff、查用量、盯额度。

> **快速上手**：安装、局域网 / Tailscale / 公网隧道配对与直连配置见 [安装与连接指南](docs/INSTALL_AND_CONNECT.md)。

---

## 核心模块

### 1. Chat · 多模型对话（双通道）
- **直连模式（免电脑）**：凭据加密存于系统钥匙串，直连 OpenAI、Anthropic、Google Gemini、DeepSeek、OpenRouter 及兼容接口；支持各家官方原生联网搜索（`web_search_preview` / `web_search_20250305` / `google_search` / OpenRouter Web）与通用检索 / Tavily 兜底。
- **Mac 网关**：连接本地 `tbcode` 守护，复用 Mac 上的模型配置、联网搜索与 SQLite 会话历史，支持在对话内切换网关模型。
- **阅读与交互**：支持 Markdown 表格与代码渲染、侧边栏历史检索、长按消息/会话预览菜单，以及点击消息中的 Mac 本地文件路径直接预览文件内容。

### 2. Code · 直连 T3 远程编程
- **一步直连 T3**：告别旧版终端同屏，直接与 Mac 上的 **T3** 同步多引擎会话（Claude Code、Codex、Pi 等），支持 `tbcode link` 自动发现配对，也支持独立扫码或输入一次性配对码。
- **高效会话管理**：支持按项目筛选、**置顶会话独立分组**、**0 会话项目自动折叠与展开/收起**、归档会话与定时任务查看。
- **完整编程工作流**：模型选择器内集成 **T3 收藏模型（引擎 + 模型）** 与思考强度调节；支持查看实时 Diff、工具调用轨迹、权限审批卡片、交互式提问卡片与 Mac 本地文件直览。

### 3. 用量与成本分析（Usage）
- **合规采集**：仅调用本机已登录官方 CLI 与 T3 会话账本汇总用量，不直连任何账号凭据。
- **多维可视化**：近 26 周每日活动热力图、按小时分布（Range Lens）、**月度用量存档与明细**（来源筛选、占比、峰值与环比）。
- **灵活定价**：内置 `backend/official_prices.json` 并自动同步官方定价与汇率；支持对未匹配模型标注待补录，也可在 App 内**自定义模型单价与货币单位**。

### 4. 额度、余额与流量看板（Dashboard & Widget）
- **AI 订阅额度**：实时查看 Codex、Grok（含会员类型）、Antigravity（含轨道子项）、Kiro 等剩余额度，支持隐藏指定卡片与官方异常状态提示。
- **万能余额与订阅流量**：自动探测官方接口与第三方中转站端点/字段/币种；支持手动或扫码导入流量订阅，按 `GB` 自动展示流量进度与到期时间。
- **WidgetKit 2×2 桌面小组件**：锁定服务绑定（订阅离线时展示骨架占位而非错位顶替），支持多额度矩阵、已用/剩余切换与隐私隐藏。

---

## 设计与工程特性

- **iOS 26 液态玻璃视觉**：悬浮液态玻璃顶栏与底部输入胶囊、深浅色自适应暖纸感色板；全 App UI 图标统一为 **Hugeicons** 1.5pt 矢量 SVG，搭配开源字体 **Newsreader**（衬线）+ **Figtree**（无衬线）及系统苹方中文回退，详情见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
- **零第三方后端依赖**：`backend/` 与 `tbcode/` 仅使用 Python 3.10+ 标准库，直接软链即可运行，不受 Homebrew Python PEP 668 限制。
- **安全与隐私优先**：源码与预览数据不包含任何个人域名、内网 IP 或账号凭据；Mac 端令牌以仅本人可读权限保存在用户配置目录，iPhone 端所有敏感配置均存于系统钥匙串。

---

## 目录结构

| 目录 / 文件 | 用途 |
|---|---|
| `TokenBoard/App` | App 入口、全局路由、外观设置与预览宿主 |
| `TokenBoard/Core` | 数据模型、钥匙串与 App Group 共享存储、远端快照 / 定价 / 余额客户端、Widget 内容 |
| `TokenBoard/UI` | 主题色板、字体注册、通用进度条与反馈组件 |
| `TokenBoard/Features` | Chat（`ClaudeReplica/`）、直连 T3 编程（`Code/`）、用量与月度明细、模型定价、余额来源与首页看板 |
| `TokenBoardWidget/` | WidgetKit 2×2 桌面小组件扩展 |
| `backend/` | Python 标准库 HTTP/SSE 守护、CLI 用量/额度采集、万能余额探测、远端官方计价与 SQLite 对话服务 |
| `tbcode/` | 独立 Mac CLI（`init` / `serve` / `setup` / `config` / `link` / `pair` / `usage` / `sources` / `prices` / `service`） |
| `scripts/` | `tbcode.py` 入口、模拟器运行、未签名 IPA 打包与 Release 发布脚本 |
| `Tests/` | Python 后端/CLI 单元测试与 Swift 本地校验 |

---

## 构建与验证

| 项目 | 说明 |
|---|---|
| 工程 / Scheme | `TokenBoard.xcodeproj` / `TokenBoard`（含扩展 `TokenBoardWidget`） |
| 默认预览包名 | `local.tokenboard.preview`（真机签名安装可通过 `TOKENBOARD_BUNDLE_ID` 与 `DEVELOPMENT_TEAM` 覆盖） |

### 1. 运行 Python 后端与 CLI 测试

```sh
python3 -m unittest discover -s Tests -p "test_*.py"
```

### 2. 运行 Swift 核心逻辑校验

```sh
swiftc -D TOKENBOARD_SNAPSHOT_CHECKS -parse-as-library TokenBoard/Core/DashboardSnapshot.swift TokenBoard/Core/DemoSnapshotRepository.swift Tests/UsageFilteringChecks.swift -o /tmp/tb-usage-checks && /tmp/tb-usage-checks
swiftc -parse-as-library TokenBoard/Core/VpnTrafficHeader.swift Tests/VpnTrafficChecks.swift -o /tmp/tb-vpn-checks && /tmp/tb-vpn-checks
swiftc -parse-as-library TokenBoard/Core/{DashboardSnapshot,DirectChatUsageStore,RemoteSnapshotRepository,SharedStorage,VpnTrafficHeader,VpnTrafficService}.swift \
  TokenBoard/Features/ClaudeReplica/DirectChatService.swift Tests/DirectChatChecks.swift \
  -o /tmp/tb-direct-checks && /tmp/tb-direct-checks
```

### 3. 在 iOS 模拟器启动并预览

```sh
xcrun simctl list devices available
bash scripts/run-simulator.sh <模拟器-UDID>
```

### 4. 下载或构建未签名 IPA（自签安装，**无小组件**）

可直接从 GitHub Releases 页面下载 `TokenBoard-<版本>-unsigned.ipa`，或在本地构建：

```sh
bash scripts/build-ipa.sh        # 仅打包 → dist/TokenBoard-<版本>-unsigned.ipa
bash scripts/release.sh v1.1.0   # 打包 + push + 打 tag + 创建 Release 并上传 IPA
```

- IPA 不进 Git 历史，仅作为 GitHub Release 附件发布（`dist/` 已在 `.gitignore` 中）。
- 未签名包不含构建者证书与 provisioning profile，可用自己的 Apple ID 重签安装。
- **系统要求 iOS 26.0 及以上**（工程 deployment target 为 26.0）。
- **关于桌面小组件**：包里虽包含 `TokenBoardWidget.appex`，但小组件依赖共享钥匙串 / App Group 读取快照，重签更换 Team 后对应权限必然失效（小组件会停留在离线占位，主 App 功能不受影响）。如需完整桌面小组件，请 clone 仓库后在 Xcode 中使用**自己的 Apple Developer Team** 编译安装。

## 开源协议

本项目采用 [MIT License](LICENSE) 开源，可自由 Fork、修改与分发。第三方组件许可说明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
