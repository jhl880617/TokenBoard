# TokenBoard 项目开发指南

**TokenBoard 是 T3 Code 的原生 iOS 移动端皮肤，另提供独立的多模型 Chat，并可查看 Mac 上各类 AI 服务的订阅额度、用量和费用。**

用户在手机上打开 Code，应能接着电脑上的项目和会话继续工作。移动端可以调整布局、手势和操作路径，业务规则与操作结果应和所连接的 T3 Code 一致。产品决策和历史问题见 [MEMOS.md](MEMOS.md)。

## 模块与边界

| 模块 | 职责与数据来源 |
| --- | --- |
| Code | 直连 T3 Code。项目、会话、模型偏好、权限审批和任务状态均以 T3 为准。 |
| Chat | 提供独立对话，支持手机直连模型接口，也可通过 Mac 上的 tbcode 使用网关。 |
| 用量与额度 | 通过 tbcode 汇总 Mac 上各工具的用量和成本，展示订阅剩余额度、重置时间及已配置的 API 余额。 |
| 小组件 | 复用主应用的额度数据和服务标识，保证所选服务与展示内容一致。 |
| tbcode | Mac 端配套工具，负责连接配对、Chat 网关和本机数据采集。 |

## 开发原则

1. **先核对 T3 行为。** 修改 Code 前，按所连接的 T3 版本核对接口、事件和桌面端实现。发现差异时，主动检查同一数据在其他入口的表现。适配工作限于 TokenBoard 和 tbcode，保持 T3 本体及其服务配置不变。
2. **保持同一份状态。** T3 是 Code 业务数据的唯一权威来源。通过 T3 接口提交用户操作，并处理服务端确认、失败和其他设备的更新。缓存只用于加速展示，重连、切换主机或收到新配置时应重新核对，避免旧值覆盖新值。
3. **按实例和能力适配。** 区分引擎、实例和模型。根据服务端返回的能力展示可选项，兼顾 Codex、Claude 及其他提供商。将各家差异集中在适配层，避免在多个页面重复判断名称。
4. **优先保证交互流畅。** 排查卡顿时分别检查主线程工作、网络往返和 Mac 端采集耗时。合并重复请求，避免让页面返回、切换会话或首屏展示等待慢速采集。

## 按改动范围验收

| 改动范围 | 重点检查 |
| --- | --- |
| Code | 对照桌面端检查新建与已有会话、项目切换、模型隐藏与排序、收藏、默认模型和思考强度。验证重连后能收到最新配置。 |
| Chat | 分别检查手机直连和 Mac 网关。未连接 Mac 时，已配置的直连对话仍应可用。 |
| 额度与小组件 | 覆盖多个服务、单个来源超时、缺失数据和恢复刷新。区分额度为零、暂时未知与上次成功值。 |
| 性能与连接 | 在相同条件下比较改动前后的首屏、手势返回、刷新或重连表现，按需区分局域网和隧道。 |

优先用模拟配置做回归测试，避免改变用户的真实偏好和会话。交付时说明实际验证过的场景，区分编译通过、安装成功和真机行为验证。

## 顶栏模糊规范（2026-12-31 起）

| 顶栏类型 | 模糊与遮罩要求 | 适用页面 |
| --- | --- | --- |
| **有文字标题** | **保持现状**：使用完整渐进遮罩（`ClaudeProgressiveHeaderBlur()`），确保标题清晰可读、不与滚动内容打架 | 设置、详情页（`UsageView`、`DailyActivityView`、`ModelPricingView`、额度详情）、`CodeSessionView`、`.recent` / `.project` 详情、所有 `.appTitledHeader(...)` 页面 |
| **无文字标题** | **对齐 ChatGPT 轻量渐隐**：仅保留状态栏至按钮上沿的极薄渐隐（`compactBlurBackdrop: true` / `ClaudeTopHeaderBackdrop(topInset:compact: true)`），**不得**大面积糊白或遮挡按钮之间与下方的滚动内容 | 用量一级页（`DashboardView`）、Chat 对话详情页（`ClaudeChatView`，无痕模式除外）、Code 一级页（`ClaudeCodeModeView`）、项目列表页（`ClaudeBrowseView` `.projects`） |

新增或调整带滚动列表的页面时，必须按顶栏是否有文字标题对照本表选择对应档位；不得给无标题顶栏直接套用厚重的全高遮罩。

## 弹窗顶部留白与搜索卡片（2027-01-01 起）

| 场景 | 统一做法 |
| --- | --- |
| App 自有弹窗 | 使用 `.presentationCornerRadius(ClaudeRadius.sheet)`（56 pt），包括从不同页面打开同一弹窗的入口。系统相机、分享面板等保留系统布局。 |
| 系统导航栏 | 优先用 `.appTitledHeader(...)`，已包含顶部留白。需要保留系统工具栏时，在弹窗的 NavigationStack 内容上使用 `.appSheetNavigationInset()`，由弹窗宿主统一提供 28 pt。 |
| 自定义顶栏 | 搜索框与关闭按钮同排居中。无系统导航栏时，整行用 `.padding(.top, AppSheetLayout.headerTopInset)`（28 pt）。同一顶栏只加一次，普通全屏页面不加。 |
| 搜索分组 | Code 与 Chat 搜索对齐设置首页，复用 `ClaudeSettingsLayout`、`ClaudeSettingsRowContent` 和 `.claudeCard()`。搜索框、关闭按钮和卡片外沿距左右各 20 pt，分组标题距左 40 pt，整组连续圆角 26 pt。单行高 54 pt，双行至少 54 pt。分隔线从文字起点开始，末行不画。单条结果也保留整组圆角。 |
| 图片浏览 | 保存、分享、标记、关闭、文件名及加载提示必须在纯白、纯黑和复杂图片上清楚可读。白色前景应搭配有足够对比度的深色玻璃衬底，不能依赖图片本身或画布底色。 |

验收使用真实业务行组件和模拟数据，逐项对照设置页的边距、标题、行高、圆角和分隔线。覆盖浅色、深色和小屏，检查键盘弹出后首末行、空结果、单条及多条结果。固定高度弹窗调整顶距时同步检查可用高度，确保底部按钮、选择器与说明完整。弹窗内进入子页再返回时，顶部留白不得叠加。

## 进度条与数据轨设计规范（2026-12-31 起）

| 规范项 | 统一标准 | 禁止做法 |
| --- | --- | --- |
| **线性进度条组件** | 全 App 统一使用 `ClaudeProgressBar(fraction:tint:height:)`；堆叠柱条使用 `MonthlyStackedBar` | 禁止在业务页手写 `Capsule().fill(...)` 自绘底轨 |
| **未填充轨道色 Token** | 统一使用 `ClaudePalette.progressTrack`（浅色 `#E0E0DC` / 深色 `#3D3D39`）；系统「增强对比度」开启时自动升档为 `ClaudePalette.progressTrackHighContrast`（浅色 `#CECECA` / 深色 `#4E4E49`） | **严禁复用** `composerPlusFill`（`#F4F4F4`）、`softCard`（`#F6F6F6`）或 `surface` 等容器/按钮填充色，避免在浅灰卡片上底轨隐身 |
| **卡片对比度要求** | 轨道色必须在 `surface`（`#FFFFFF` / `#282826`）与 `softCard`（`#F6F6F6` / `#262624`）两种卡片底色上均清晰可辨（浅色亮度差 ≥ 20 RGB 阶，深色亮度差 ≥ 20 RGB 阶） | 不得按页面单独覆盖或临时调色 |
| **高度与形状** | 订阅额度条 `6pt`、紧凑余额/列表条 `5pt`、堆叠条 `7pt`；两端全圆角 `Capsule()`，非零进度最小可见宽度 `4pt` | 不得混用直角矩形或零散高度 |

## 打包 IPA 给手机安装（BariStore，2026-12-30 起）

手机上的 TokenBoard 由 BariStore 自签、每天凌晨自动续签。改完代码打包新版时，严格按以下步骤，不要用 Xcode 签名安装到手机（会与 BariStore 证书互吊），不要改包名。

1. **带正确包名构建**（脚本默认包名 `com.tokenboard.app` 覆盖不了手机现有 App）：

   ```bash
   TOKENBOARD_BUNDLE_ID=com.taoxu.tokenboard ./scripts/build-ipa.sh
   ```

2. **ad-hoc 签名嵌入共享钥匙串权限**：脚本产出的是未签名 IPA，源码 entitlements 只是模板，不做这步小组件会空（共享钥匙串权限丢失）。解包后先签 appex 再签主 App：
   - 小组件 `Payload/TokenBoard.app/PlugIns/TokenBoardWidget.appex` 嵌 `keychain-access-groups`：`AR87SV64X8.com.taoxu.tokenboard.widget` + `AR87SV64X8.com.taoxu.tokenboard.shared`
   - 主 App `Payload/TokenBoard.app` 嵌：`AR87SV64X8.com.taoxu.tokenboard` + `AR87SV64X8.com.taoxu.tokenboard.shared`
   - 命令形如 `codesign -f -s - --entitlements <plist> <路径>`，plist 里只放展开后的 `keychain-access-groups` 数组。
   - 签完重新 zip 成 IPA，用 `codesign -d --entitlements - <路径>` 回读验证主 App 与小组件两边的组都在。
3. **导出到 iCloud（先删旧包、新包带版本号）**：同名覆盖 iCloud 可能不刷新、手机看不到新包，所以每次导出按以下做：
   - 先把 iCloud 目录 `/Users/tao-xu/Library/Mobile Documents/com~apple~CloudDocs/IPA/` 里之前的 TokenBoard 包（`TokenBoard*.ipa`）移入废纸篓删掉（只删 TokenBoard 的，目录里 javdb、简喵的包不要动）。
   - 新包文件名带版本号后缀，如 `TokenBoard-1.2.4.ipa`，放到同一 iCloud 目录。版本号不必与 App 真实版本一致，每次导出在上次基础上递增（+1 个小版本或 build 号，如 1.2.4 → 1.2.5），纯粹为了避免同名、强制 iCloud 刷新。
   - 导出前核对新包大小、包内主 App 与 `PlugIns/TokenBoardWidget.appex` 齐全。用户从手机「文件」里取这个带版本号的包安装。
4. **手机安装提示（交付时告诉用户）**：BariStore 选「安装」、自定 App ID 填 `com.taoxu.tokenboard`、「使用主描述文件」必须关。
