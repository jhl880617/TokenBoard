# TokenBoard UI 精修交接

给 Gemini · 2026-12-30 · 基于 14 张 Simless 截图

**先改用量详情和 Code 会话列表。** 打开用量详情时，用户应当一眼看懂当前数字对应哪个时间范围。打开 Code 时，用户应当先看见哪条会话在等自己处理。

本轮只调整移动端视觉呈现，沿用现有字体、陶土橙、圆角和原生玻璃组件。遵循[项目开发指南](../AGENTS.md)，保留工作区已有修改。Code 的状态、分组、排序和操作结果继续以 T3 为准。用量统计、计费、额度口径和刷新逻辑保持不变。

| 优先级 | 页面 | 改完后应该看到什么 |
| --- | --- | --- |
| P0 | 详细用量 | 默认只突出一个总量，缩小选区后能分清区间和全周期 |
| P0 | Code 会话列表 | 多条任务同时运行时，待审批、待回答、待确认最醒目 |
| P1 | 单个服务详情 | 名称和套餐不再占用重复的表格行，额度下面更快看到用量 |
| P1 | 订阅额度 | 深色下读得清耗尽状态，Cursor、Windsurf 和中转余额能靠图标区分 |
| P2 | Chat 最近会话 | 比较两种排版，优先保留长标题和多选操作的可读性 |

## P0 · 详细用量

在 `02-usage-detail-top.png` 中，「今日总用量 11.83M」下方又出现橙色的「选中区间 11.83M Token」。默认已选全天，两个醒目的数值让人以为还有另一项指标。主柱状图下方的小图承担区间选择功能，应保留拖动手柄，适当减轻底色和阴影。

| 场景 | 推荐呈现 |
| --- | --- |
| 初次打开、恢复全选 | 保留大号衬线总量与周期标题。选区覆盖全部有效数据时，省去重复的区间总数，保留必要的时间刻度。 |
| 拖动到部分时段 | 把选中时段和对应 Token 数放在一起。全周期总量仍可查，视觉上让位给选区。拖动时保持图表位置稳定，避免手柄上下跳动。 |
| 切换今日、本周、本月或来源 | 标题、数值和选区共同反映新数据。按选区范围判断是否全选，部分时段的合计也可能恰好等于全天总量。 |
| 费用和请求次数 | 保持原有统计范围。如果仍为全周期数据，用「本周估算费用」「本周请求」等短标签明确范围。 |

入口见 [UsageView.swift](../TokenBoard/Features/UsageView.swift) 的 `UsageSummaryCard` 和 `UsageRangeChart`。前者绘制总量，后者把选区传给 [RangeLens.swift](../TokenBoard/ThirdParty/SwiftPieces/RangeLens.swift)。先核对 `readout`、`detail`、`strip` 三部分的职责，优先在页面层处理重复信息。保留范围选择、隐藏金额、无数据和小时分布未更新时的提示。

**验收时**，依次全选、缩小选区、平移、恢复全选，检查数值与时间是否对应，选区操作是否流畅。再用单一服务和全部来源各测一次，确认「使用分析」「模型明细」仍可正常浏览。

## P0 · Code 会话列表

以 `05-code-mixed.png` 为准。截图中「待审批」「● 2:06」「● 运行中」三行都有近似的橙色底、描边和胶囊。第一行需要用户操作，却很容易混进后两行。

| 状态 | 行背景与右侧标记 |
| --- | --- |
| 待审批、待回答、待确认 | 保留整行浅色强调、细描边和明确的文字标签。 |
| 运行中、准备中 | 使用普通行背景，去掉整行描边。右侧保留小圆点和计时，无计时数据时显示「运行中」或「准备中」。优先试无底色的行内标记。 |
| 普通、未读、失败、限额、稍后提醒 | 保留原有标记和操作。继续显示项目、分支与增删行数，避免状态切换造成标题左缘跳动。 |

入口见 [ClaudeCodeModeView.swift](../TokenBoard/Features/ClaudeReplica/ClaudeCodeModeView.swift) 的 `CodeSessionRowLabel.body` 和 `statusTrailing`。当前 `highlightRow` 同时控制底色、描边、行高和内边距，调整时把视觉强调与尺寸分开处理。保留 `effectiveListStatus` 的判定和「进行中」分组。

**验收时**，同屏放一条待审批、两条运行任务（有计时和无计时各一条）、一条普通会话。应当无需逐个读右侧标签就能找到待审批行。模拟运行中 → 待回答 → 恢复运行 → 完成，检查浅色、深色、长标题、置顶和多选状态。

## P1 · 服务详情与订阅额度

| 截图依据 | 调整方向 | 验收重点 |
| --- | --- | --- |
| `02-usage-service-detail.png` 中 Antigravity 出现三次，Pro 出现两次 | 保留导航标题和带图标的服务卡。去掉下方「详情」里已展示的名称、套餐。若只剩更新时间，可作为卡片尾注。 | 重置次数、到期时间、数据暂不可用等信息仍有位置。共享详情组件的余额页面、横屏布局不丢字段。 |
| `01-usage-home-dark.png` 中耗尽的 100% 是暗红色，比正常的 48% 更难看清 | 给耗尽状态单独适配深色文字和进度条颜色。保留横条、套餐位置和右侧百分比对齐。 | 对照正常、接近耗尽、已用 100%、暂时未知四种状态。区分未知和零值，同时检查首页与详情。 |
| `01-usage-home-scrolled.png` 和 `01-usage-home-balances.png` 中 Cursor、Windsurf 与中转余额共用云朵 | 核对可用品牌资源，给两家服务独立映射。已有 `CodeHarnessCursor` 可先核对图形是否适合复用。保留中转余额和未知服务的兜底图标。 | 检查浅色、深色下的尺寸和辨识度。核对小组件的独立图标映射与资源可用性，不改变服务选择。 |

入口见 [DashboardView.swift](../TokenBoard/Features/DashboardView.swift) 的 `ProviderCard`、`ProviderDetailsCard`、`CompactQuotaRow`、`QuotaRow`，以及 [UsageView.swift](../TokenBoard/Features/UsageView.swift) 的服务与余额分支。颜色、服务图标见 [BoardTheme.swift](../TokenBoard/UI/BoardTheme.swift)，小组件见 [WidgetContent.swift](../TokenBoard/Core/WidgetContent.swift)。

## P2 · Chat 最近会话

参考 `04-chat-recent-list.png`。先比较现有两行布局与去掉重复气泡图标的版本，再单独试时间右对齐。用中英文长标题、不同长度的相对时间和一屏以上的记录对照。若右置时间让标题更早截断，保留时间在第二行。多选时保留选择圆圈，检查搜索、长按预览和归档入口。

入口见 [ClaudeBrowseView.swift](../TokenBoard/Features/ClaudeReplica/ClaudeBrowseView.swift) 的 `row(icon:title:subtitle:projectIcon:selected:)`。本项仅针对「最近」页面，不联动修改侧栏和项目列表。

## 看图后决定保留的设计

- **用量首页**。带底栏的 `05-usage-dock.png` 仍能看到五行来源和首个服务的三项额度读数。保留衬线总数、迷你趋势图、构成明细和现有导航。第三根进度条贴近悬浮底栏，复查能否滚动看全即可。
- **Chat 与 Code 对话详情**。保留正文和标题字号、代码块、工具调用摘要、审批卡片、输入框与空白新对话。静态截图无法验证玻璃折射、动效和手势手感。

## 复现与交付

本轮基线为 Simless 的 iPhone 默认字号、804 × 1748 像素、模拟数据。原图暂存于 `/tmp/tb-simless-20261230/shots/`，完整包为 `/tmp/tb-simless-20261230/tokenboard-simless-all.zip`。临时目录可能清空，届时按下表复现。补拍图使用原生底栏和默认标签顺序，仅验证布局。

| 场景 | 复现方式 |
| --- | --- |
| 用量与服务详情 | 在临时副本的 [SimlessFixtures.swift](../TokenBoard/Simless/SimlessFixtures.swift) 中接入 [ManySubscriptionsProofRepository](../TokenBoard/Core/DemoSnapshotRepository.swift)。分别展示用量首页、全部来源详情、Antigravity 详情。首页按 [ClaudeReplicaRootView.swift](../TokenBoard/Features/ClaudeReplica/ClaudeReplicaRootView.swift) 挂载原生底栏。 |
| Code 混合状态 | 以 [CodeDemoFixtures.demoSessions](../TokenBoard/Features/Code/CodeModels.swift) 为基础。保留 `demo-pi-code-1` 待审批，将第 2、3 条 Pi 会话设为 `working`，仅一条提供 `activityStartedAt`。保留 Antigravity 普通行。 |
| Chat | 使用 [ClaudeDemoFixtures](../TokenBoard/Features/ClaudeReplica/ClaudeChatModels.swift) 的 `proofSessions` 和 `demoMessages`。在模拟数据中补足长标题及多条记录。 |

交付时附同设备、同数据、同滚动位置的改前与改后截图，优先给出用量全选、局部选区、Code 混合状态和深色额度。列出实际修改文件、已验证场景和未验证项，分别说明编译、Simless 与真机结果。全程使用模拟数据，避免改动真实会话和偏好。
