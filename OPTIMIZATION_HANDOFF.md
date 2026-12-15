# TokenBoard 优化交接

**从提交 `a4fd2db` 接手。先查小组件独立刷新和运行中网关的版本，再做真实用量对账。** 上轮改动已提交，写本文前工作区干净。若接手时已有更新，先看 `git status --short` 和 `git log --oneline a4fd2db..HEAD`，保留后续改动。用 `git show --stat a4fd2db` 查看上轮 28 个文件，普通 `git diff` 看不到这批已提交的修改。

## 范围与上次交付

先读 [AGENTS.md](AGENTS.md) 和 [MEMOS.md](MEMOS.md)。Code 是 T3 Code 的 iOS 移动端皮肤，业务以所连版本为准。Chat 独立运行，支持手机直连和 Mac 网关。保留 T3 之外的本机订阅、用量和费用。

- 仅改 TokenBoard 和 tbcode。T3 协议和桌面实现只读对照，不改 T3、调度器、隧道、真实设置、会话或凭据。测试用模拟配置，不发真实审批、付费生成或外部通知。
- 上次夜间自主执行、重启、安装授权仅限当次。接手后按当前用户指令和项目规则执行。本文不授权重启或安装。
- 上轮 Release 已通过签名检查，主应用和小组件共享钥匙串组一致。已向实体 iPhone Air 无线覆盖安装，回读为 `com.taoxu.tokenboard`、`1.1.0`、构建号 `2`。未打开应用，交互、额度和小组件尚未真机验收。
- **上轮没有重启 tbcode。** 手机安装成功不能证明 Mac 已加载新代码。之后服务是否自行重启未知。本文仅核对源码与上轮记录，未重跑测试、构建或部署。

## P0 · 先处理数据新鲜度和口径

### 1. 核实网关版本，区分独立刷新与补拉

**已有实现**　[分源缓存](backend/source_refresh.py) 和 [快照服务](backend/native_server.py) 已实现独立缓存、超时、失败退避、保留上次成功值、首批有效数据发布、并发合并和排队强刷。现有回归在 [test_source_refresh.py](Tests/test_source_refresh.py)。不要重写这套机制。

**代码可见的风险，尚待复现**　[小组件时间线](TokenBoardWidget/TokenBoardWidget.swift) 在缓存不新鲜时调用 `fetchSettledSnapshot()`。[请求层](TokenBoard/Core/RemoteSnapshotRepository.swift) 因此发送 `X-TokenBoard-Partial: 0`。服务端 `SnapshotSource.read_settled()` 在没有在途采集且已有 `_published` 时直接返回快照，不检查年龄。主应用补拉需要复用该轮结果，但如果只有小组件在刷新，可能长期读到同一份数据。另有 `widget=1` 精简分支只保留全局状态、账号和余额，遗漏了时间线读取的 `staleSources` 和 `refreshingSources`。

1. 先用模拟时钟和计数采集器复现。发布 A，结束所有采集，让缓存过期，将源改为 B，不启动主应用，仅发小组件请求。记录采集次数、目标账号 `observedAt` 和结果。检查是否存在其他定时采集路径。
2. 让独立读取按缓存时效决定是否采集，主应用补拉继续等待或复用原轮。保留旧客户端行为。精简响应保留来源状态，继续省略账本。核对服务 ID、实例 ID、子额度与后端来源键的映射。
3. 验收时独立读取能得到 B，晚到的补拉不新开采集，慢源不挡快源，失败只标记受影响的来源。空目录先返回不能抢占首份有效数据。普通刷新中触发多次强刷只追加一轮，超时迟到的旧结果不能覆盖恢复值。
4. 部署前只读核对网关入口、进程启动时间及实际代码路径。上次入口为 `scripts/tbcode.py serve`，本机默认健康检查为 `http://127.0.0.1:8766/healthz`。健康响应只能证明可达。若确需加载代码，在获得本轮授权并确认独立托管后仅重启 tbcode。复查健康和分源响应行为，避免记录令牌、路径或账号内容。

### 2. 对齐 T3 真实用量

**已有实现**　[用量汇总](TokenBoard/Features/Code/T3UsageStore.swift) 区分自然日和滚动 24 小时，读取 `settings.usageModelFilter`，按来源去重，按可证实的实例归属统计。[用量页](TokenBoard/Features/UsageView.swift) 提供“全部 / T3 Code / 其他来源”。[本机采集](backend/native_usage.py) 和 [快照合并](TokenBoard/Core/DashboardSnapshot.swift) 也有改动。

**证据边界**　自然日与滚动窗口起点不同，“全部”还包含其他来源，均可造成差异。尚未用同一时刻的真实数据确定用户遇到的具体原因。上轮对照版本为 T3 Nightly 6158，接手时重新确认版本。部分桶只有 provider 和 sourcePath，缺少 instanceId 时保留来源区分，不能按模型名猜实例。

| 上轮固定样本 | Token | 已定价费用（美元） |
| --- | ---: | ---: |
| 自然日，分桶之和 100 + 60 | 160 | 0.625 |
| T3 近 24 小时，含跨日数据 | 165 | 0.635 |

两行各自与预期差值为 0。样本含未定价模型，保留未定价提示。两行之间相差 5 是窗口差异。

- [ ] 手机选择“T3 Code”，与桌面固定同一主机、时区、截止分钟、起止区间、实例、模型和过滤条件。逐小时、逐日核对输入、输出、缓存读写、推理、总量、费用和未定价标记。按 T3 定义处理已包含在其他字段内的分项，避免重复相加。
- [ ] 单独对照订阅剩余额度、窗口和重置时间。测试双实例同模型、来源重复或缺失、跨午夜、过滤变化、断线恢复。确认“其他来源”没有重复计入 T3 数据。
- [ ] 验收要求同口径各桶及合计差值为 0 Token，同价表和显示精度下费用一致。仅记录脱敏差值。不能安全读取时明确标记真实对账待做。

## P1 · 补齐主应用和小组件边界

| 代码入口 | 待处理或复核 | 验收 |
| --- | --- | --- |
| `DashboardSnapshot.swift` 的 `snapshotApplyingVPN`、`publishWidget`、`directBalance` | 无远端快照时本地 VPN 余额直接返回空，直连余额单独计算。检查最终写入共享缓存的内容，按 ID 去重并保留原观测时间 | 仅手机来源也能选中并看到对应余额。明确移除最后一个来源后清旧卡，临时断线保留上次成功值 |
| [共享存储](TokenBoard/Core/SharedStorage.swift)、[小组件视图](TokenBoard/Core/WidgetContent.swift) | 重置时的时间线条目复用原快照。按条目日期检查窗口是否已过期，再决定子额度展示 | 部分过期保留有效窗口，全部过期显示待更新。真实零值、未知、过期、离线可区分，恢复后解除旧状态 |
| `TokenBoardWidget.swift`、`UsageView.swift` | 复查用 `@` 识别仅应用来源及两处 `account.id == "codex"` 的重置次数判断。优先按实际能力和来源元数据判断 | Codex、Claude、同服务双实例和未知服务分别验证。仅 T3 来源依赖主应用快照时显示真实更新时间，不切到别的账号 |
| `RemoteSnapshotRepository.swift`、`SnapshotRequest.load` | 现有快速切换和强刷通过抛出模拟超时中止重试，可能掩盖原始错误。考虑显式控制重试 | 首选线路超时能切备用，鉴权失败不重复尝试，已发送的强刷不重复触发。切主机后旧补拉不覆盖新结果 |

## P1 · Code 与 Chat 回归

下列功能已有实现或样本覆盖，优先验证缺口。Code 文件均在 [Features/Code](TokenBoard/Features/Code/)。

- [ ] `T3CodeBackend.swift`、`T3Mapping.swift`、`CodeStore.swift`。模拟全量配置、增量、移除实例、重连、多端修改。逐一检查新建与已有会话的隐藏模型、排序、项目默认、收藏、思考强度和分叉父子关系。断线不能当成有效空配置。
- [ ] `CodeApprovalCardView.swift`、`T3Mapping.swift`。核对真实决策作用域、警告和反馈。未知选项禁止默认同意，拒绝理由走原生反馈，过期或已被其他端处理的请求不能重复提交。
- [ ] `CodeScheduledTasksSheet.swift`。用模拟事件验证新建、编辑、重连和其他端更新。编辑已有任务要保留绑定会话和未展示的高级字段，不操作真实任务。
- [ ] [DirectChatService.swift](TokenBoard/Features/ClaudeReplica/DirectChatService.swift)。自动健康检查已取消生成探测。用模拟请求记录验证 404、405、超时均不触发生成。断开 Mac 后直连仍可用，网关模式另测。

## P2 · 卡顿和慢线路实测

上轮已改 `CodeDiskCache.swift`、`CodeStore.swift`、`CodeSessionView.swift` 等，涉及按主机隔离、异步索引读取、长会话分组复用。模拟慢源时旧版完整等待中位约 252 ms，新版首批约 30 ms 为当时单次记录。两者衡量的完成阶段不同，不能当作真机整体提速倍数。

1. 同一设备、同一 Release 配置、相同数据量和线路，改前改后各至少 3 次，记录中位数。分开测首批可用和全部完成、主线程提交与后台读完。缺少可比旧版时只报当前值。
2. 重点测长对话侧滑返回、取消侧滑、连续进出、生成中返回、冷启动、局域网切换隧道。记录主线程长任务、掉帧和请求次数。模拟索引测试不能替代真机手势验收。
3. 两台模拟主机使用相同会话 ID，检查索引、草稿、未发送队列、图标和迟到响应是否串用。旧队列归属不明确时禁止自动发送。

## 复测与交付

上轮 Python 96 项通过，日志有 SQLite 连接未关闭警告，后续按需定位。Swift 用量、模型偏好、快照刷新、筛选、Chat 与模拟性能检查曾通过。以下为项目根目录下的核心复测命令，输出仅放临时目录。

```zsh
set -e
out=$(mktemp -d /tmp/tokenboard-check.XXXXXX)
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Tests -p 'test_*.py'
common=(TokenBoard/Core/DashboardSnapshot.swift TokenBoard/Features/Code/{CodeModels,T3Mapping,T3ScheduledTaskEdit}.swift)
swiftc -D TOKENBOARD_SNAPSHOT_CHECKS -parse-as-library "${common[@]}" TokenBoard/Features/Code/T3UsageStore.swift Tests/T3UsageChecks.swift -o "$out/usage"
"$out/usage"
swiftc -D TOKENBOARD_SNAPSHOT_CHECKS -parse-as-library "${common[@]}" Tests/T3ModelPreferencesChecks.swift -o "$out/models"
"$out/models"
swiftc -O -D TOKENBOARD_SNAPSHOT_CHECKS -parse-as-library "${common[@]}" TokenBoard/Features/Code/CodeDiskCache.swift Tests/T3NightChecks.swift -o "$out/night"
"$out/night"
git diff --check
```

涉及刷新或 Chat 时另跑 `Tests/SnapshotRefreshChecks.swift`、`Tests/UsageFilteringChecks.swift`、`Tests/DirectChatChecks.swift`。最后检查新增文件和实际差异。若本轮要求安装，使用 `TokenBoard.xcodeproj` 的 `TokenBoard` scheme 做 Release 真机构建，沿用现有签名团队，核对包名、扩展 `com.taoxu.tokenboard.widget` 和双方 `TokenBoardSharedKeychainGroup`。不要把签名材料或设备标识写进文档。

无线安装前用 `xcrun devicectl list devices` 确认实体 iPhone Air（华为畅享 90 Pro Max，iPhone18,4，physical）。上轮错误 4016 时单独重启 CoreDeviceService 无效，经用户确认后同时重启当前用户的 remotepairingd 和 CoreDeviceService 才恢复。此记录仅供排障，不作为例行安装步骤。使用 `devicectl device install app` 覆盖，保留应用数据，再用 `devicectl device info apps` 回读。分别报告测试、构建、网关生效、安装和真机行为，明确列出未验证项。
