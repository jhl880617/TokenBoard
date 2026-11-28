# TokenBoard

原生 SwiftUI iPhone 客户端与零第三方依赖 Mac 伴侣 CLI（`tbcode`）：集 **AI 订阅额度、通用余额与机场流量监控、模型用量统计、手机独立 Chat 对话与远程 Code 同屏协作** 于一体。

> **快速上手**：请先阅读 [安装与连接指南](docs/INSTALL_AND_CONNECT.md)，了解 Mac 端 `tbcode` CLI 部署、局域网 / Tailscale / 公网隧道配对，以及纯手机「直连 API」免电脑对话配置。

---

## 核心特性

| 模块 | 当前能力 |
|---|---|
| **订阅额度与直读探测** | 电脑安装 `tbcode` 后直接探测实时剩余额度（Codex、Grok、Antigravity、Kiro）并直读本机已登录 CLI（Claude Code、Codex、Pi、Grok、Antigravity 等）的本地用量账本，无需依赖第三方额度常驻工具 |
| **万能余额与机场流量** | 内置通用端点/字段/币种自动探测，支持官方 API（OpenAI / Anthropic / DeepSeek / OpenRouter 等）与第三方中转站；支持直接输入或扫码导入 VPN 机场订阅，按 `GB` 流量自动显示进度条与到期时间；兼容读取本机代理积分 |
| **模型用量与远端定价** | 近 26 周每日活动热力图、按来源与周期筛选统计；内置 `backend/official_prices.json` 并每日自动拉取官方 API 定价（LiteLLM 主源 + OpenRouter 兜底），未知价格标注 **「价格待填写」**，支持 App 内一键补录或批量填充 |
| **Chat（双通道）** | **直连 API（手机独立可用）**：无需连接 Mac，钥匙串加密保存 API Key，直连 OpenAI / DeepSeek / OpenRouter / Anthropic / Google Gemini 或兼容中转，支持官方原生联网搜索（`web_search_preview` / `web_search_20250305` / `google_search` / OpenRouter Web）与通用检索 / Tavily 兜底<br>**Mac 网关**：连接本地 `tbcode` 守护，复用 Mac 上 `pi` 的模型配置、AnySearch 联网搜索与 SQLite 会话历史 |
| **Code 同屏协作** | 终端运行 `tbcode new` / `tbcode attach` 与 iPhone `</> Code` 页实时双向同屏，支持工具调用折叠、Unified Diff 与交互式审批 |
| **桌面小组件** | WidgetKit 2×2 小号组件，跟随 App 分享钥匙串快照与「已用 / 剩余」及隐私隐藏设置，支持额度、积分、金额与 `GB` 流量进度卡片 |

---

## 安全与开源原则

- **零个人硬编码**：源码与默认预览数据不包含任何个人域名、内网 IP、账号令牌或特定服务商专属逻辑。
- **零第三方后端依赖**：Mac 端 `tbcode` 与后端 HTTP 服务（`backend/`、`tbcode/`）仅依赖 Python 3.10+ 标准库，直接软链即可运行，免受 Homebrew Python PEP 668 限制。
- **凭据最小权限**：Mac 端访问令牌存放于 `~/.config/tokenboard/native-api-token`（权限 `0600`）；iPhone 端网关令牌、直连 API Key、搜索 Key 与 Tailscale Auth Key 均以 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` 存储在系统钥匙串。
- **开源字体与素材**：界面衬线与无衬线字体采用遵循 **SIL OFL 1.1** 的 **Lora** 与 **Figtree**，中文使用系统苹方回退；图标来自 Solar Icon Set（CC BY 4.0）、Lobe Icons（MIT）及 SF Symbols，详情见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

---

## 目录结构

| 目录 / 文件 | 用途 |
|---|---|
| `TokenBoard/App` | App 入口、全局路由、外观设置与 Xcode 预览宿主 |
| `TokenBoard/Core` | 数据模型、钥匙串与 App Group 共享存储、远端快照/价格/余额客户端、Widget 内容 |
| `TokenBoard/UI` | 主题色板、字体注册、通用进度条与反馈组件 |
| `TokenBoard/Features` | 首页看板、用量与每日热力图、模型定价、余额来源、Code 伴侣及 Chat 模块 |
| `backend/` | Python 标准库 HTTP/SSE 守护、CLI 用量/额度采集器、万能余额探测、远端官方计价与 SQLite 对话服务 |
| `tbcode/` | 独立 Mac CLI（`init` / `serve` / `setup` / `config` / `link` / `pair` / `usage` / `sources` / `prices` / `service` / `ls` / `new` / `attach`） |
| `scripts/` | `tbcode.py` 启动入口与模拟器运行/预览辅助脚本 |
| `Tests/` | Python 后端/CLI 单元测试与 Swift 本地检查 |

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

### 4. 打包未签名 IPA（供他人自签安装，**无小组件**）

```sh
bash scripts/build-ipa.sh        # 只打包 → dist/TokenBoard-<版本>-unsigned.ipa
bash scripts/release.sh v1.0.0   # 打包 + push + 打 tag + 建 Release 并挂上 IPA
```

- IPA **不进 git 历史**，只作为 GitHub Release 附件发布（`dist/` 已在 `.gitignore` 中）。
- 未签名包不含构建者证书与 provisioning profile，用 Sideloadly / Esign / AltStore 等以自己的 Apple ID 重签即可安装。
- **系统要求 iOS 26.0 及以上**（工程 deployment target 为 26.0）。
- ⚠️ **自签安装的 IPA 没有小组件**：包里虽然带着 `TokenBoardWidget.appex`，但小组件要靠共享钥匙串 / App Group 读取快照，这组 entitlement 绑定构建者的 Team（`AR87SV64X8`），重签后必然失效——小组件会一直停在离线占位，主 App 功能不受影响。
- 需要小组件：不要用这个 IPA，按第 3 节 clone 仓库，用**你自己的 Team** 编译安装。

## 开源协议

本项目采用 [MIT License](LICENSE) 开源，可自由 Fork、修改与分发。第三方组件许可说明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
