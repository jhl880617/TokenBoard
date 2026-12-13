# TokenBoard 安装与连接指南

本指南适用于在全新 **Mac + iPhone** 上部署 TokenBoard：支持 **纯手机独立直连 Chat**（无需 Mac），也支持通过 **零第三方依赖 `tbcode` CLI** 守护同步本机 AI 用量、通用 API 余额 / 流量订阅，并一键配对直连 Mac 上的 **T3** 远程编程。

> **安全约定**：请勿将个人域名、内网 IP、订阅链接或 Bearer Token 写入源码目录；所有个人运行配置均存储在 `~/.config/tokenboard/` 与系统钥匙串。

---

## 一、纯手机直连 Chat（免 Mac 快速模式）

如果只使用 iPhone 独立对话与联网搜索，无需部署任何 Mac 服务：

1. 打开 App 进入 **「设置 → Chat 通道」**，将顶部模式切换为 **「直连 API」**。
2. 点选预设（**OpenAI** / **DeepSeek** / **OpenRouter** / **Anthropic** / **Gemini** / **自定义中转**），填写或核对 **Base URL**、**模型 ID** 与 **API Key**（仅保存在本机 iOS 钥匙串）。
3. 点击 **「保存并测试连接」** 即可开始对话：
   - **OpenAI 官方**：自动调用 Responses API 原生 `web_search_preview`；
   - **Anthropic**：自动开启原生 `web_search_20250305` 与思考流；
   - **Google Gemini**：自动开启原生 `google_search` 接地搜索与来源标注；
   - **OpenRouter**：自动附加 Web 联网插件；
   - **DeepSeek / 通用中转**：自动模式优先使用可选 Tavily Key，未配置时通过零密钥通用网页检索提取来源与摘要。

---

## 二、Mac 端部署 `tbcode`（零第三方依赖）

### 1. 创建免 PEP 668 命令入口

`tbcode` 与后端全套脚本仅使用 **Python 3.10+ 标准库**，无需 `pip install --user`（可完全避开 Homebrew Python 的 `externally-managed-environment` 报错）：

```sh
mkdir -p ~/.local/bin
chmod +x "$(pwd)/scripts/tbcode.py"
ln -sf "$(pwd)/scripts/tbcode.py" ~/.local/bin/tbcode
```

*(若使用 `pipx`，也可执行 `pipx install -e .`；确认 `~/.local/bin` 已加入 Shell `PATH`。)*

### 2. 初始化配置与探测本机 CLI

```sh
tbcode init
```

该命令会完成三件事：
1. 生成 `0600` 权限的访问令牌 `~/.config/tokenboard/native-api-token`；
2. 创建默认配置 `~/.config/tokenboard/code-config.json`（默认仅监听 `127.0.0.1:8766`）；
3. 自动探测本机已安装的 CLI 与本地代理状态（Codex、Claude Code、Pi、Grok、Antigravity、Kiro、WorkBuddy Gateway）。

### 3. 启动守护服务（前台试跑或安装为开机自启）

**前台调试运行：**

```sh
tbcode serve
```

**安装为通用后台 LaunchAgent（`local.tokenboard.agent`）：**

```sh
mkdir -p ~/Library/LaunchAgents
tbcode service print-plist > ~/Library/LaunchAgents/local.tokenboard.agent.plist
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.tokenboard.agent.plist"
```

查看运行健康状态：`curl -s http://127.0.0.1:8766/healthz`（应返回 `{"status":"ok"}`）。

---

## 三、手机 ↔ Mac 连接与扫码配对

| 方案 | 适用场景 | Mac 端命令 |
|---|---|---|
| **A. 局域网直连（LAN）** | 手机与 Mac 在同一 Wi-Fi 下 | `tbcode config --lan on`（按提示 `launchctl kickstart` 重载守护） |
| **B. Tailscale（推荐远程）** | 外出通过 5G / 外部 Wi-Fi 安全访问 | 安装并登录 Tailscale 后执行 `tailscale serve --bg http://127.0.0.1:8766`，`tbcode link` 自动识别 MagicDNS 域名与 `100.x` IP |
| **C. 自定义公网隧道** | 使用 Cloudflare Tunnel / FRP / Caddy / Nginx 反代 | `tbcode config --tunnel-url https://your-domain.example.com --mode auto` |

> **说明**：App「设置 → 连接器」同时预留了 `local.tokenboard.tailscale` 钥匙串槽位（供后续按需集成嵌入式 `Libtailscale`）；当前推荐在手机端开启 Tailscale 客户端，或使用「自定义公网隧道」避免占用系统 VPN 槽位。

### 一键配对 iPhone

首次使用可直接执行 `tbcode link`，由它生成令牌和配对配置。若没有配置远程通道，首次配对会启用局域网。已经执行过 `tbcode config --lan off` 的设备保留该设置。命令会检查网关的 `/healthz`，按终端提示启动或重载网关后即可扫码。`tbcode pair` 仍可使用。

```sh
# 在终端输出高对比度配对二维码
tbcode link

# 如需生成可复制的配对链接（含明文 Token），追加 --show-token
tbcode link --show-token
```

在 iPhone 打开 App 后，首次启动会先进入 **引导页**：在 **「扫码连接 Mac」** 扫描终端二维码，或用 **「粘贴链接配对」** 粘贴配对 URL，App 将自动写入三路路由与钥匙串令牌。已经配对过的设备可直接在「**用量**」页、「**Code**」页或「**设置 → 连接器**」重新配对。

**首次启动门禁**：在连上 `tbcode` 之前只显示引导页，不会进入主界面。配对成功后 App 会自动依次打通用量、Chat 与 Code；随后选择 Chat 的提供方与模型、填写称呼并挑一个头像（或从照片库上传），点「进入 TokenBoard」才进入主界面。中途可「暂时跳过」资料。Mac 上 T3 未安装或未运行时，Code 一项显示警告但不阻塞。

**如果 Mac 上装了 T3 并正在运行，这一次扫码会顺带把 Code 页也连上。** `tbcode` 会在扫码后由 App 通过已认证的网关现取一枚 T3 配对码，并把这些线路一起交给 App：

- `http://<Mac 主机名>.local:3773`（默认优先）
- `http://<局域网 IP>:3773`
- T3 的公网隧道（自动读取 `~/.cloudflared/config.yml` 中指向 3773 的域名，或用 `tbcode config --t3-tunnel-url https://...` 指定）
- 如果 Tailscale 在线，再自动追加 Tailscale 线路

配对码在扫码当下生成，不在二维码里，所以不会遇到静态二维码里的码过期问题。T3 未安装或未运行时，扫码只连 TokenBoard 网关，Code 页仍可稍后手动配对。

查看自动发现的 T3 状态与线路：

```sh
tbcode config            # 显示 T3 是否运行、端口、已发现线路
tbcode config --t3-port 3773
tbcode config --t3-tunnel-url https://t3.example.com
```

---

## 四、管理余额来源、机场订阅与模型定价

### 命令行快捷管理

```sh
# 立即检查本机所有 CLI 用量与额度输出
tbcode usage

# 自动探测 API 余额端点与币种（预览不落盘）
tbcode sources probe --base-url https://api.deepseek.com --api-key "sk-..." --name "DeepSeek"

# 添加 API 余额来源或 VPN 订阅链接
tbcode sources add --kind api_balance --name "DeepSeek" --base-url https://api.deepseek.com --api-key "sk-..."
tbcode sources add --kind vpn_subscription --name "我的机场" --vpn-url "https://..."

# 立即同步最新官方模型价格表（LiteLLM + OpenRouter 兜底）
tbcode prices sync
```

也可在 iPhone App「**设置 → 连接器 → 余额与订阅来源**」或 **用量页模型定价明细** 中直接可视化探测、扫码导入订阅或补填「价格待填写」的模型单价。

---

## 五、Code 页连接 T3

iPhone `</> Code` 页直接连接 Mac 上正在运行的 T3，不再经过 `tbcode` 终端同屏。

**首选：随 `tbcode link` 扫码自动完成。** 前提是 Mac 上 T3 已安装（`~/.t3/bin/t3`）并正在运行；App 会自动拿到配对码与全部线路，无需再扫第二次。

**备用：手动配对。** T3 没开、或想换一台 T3 时，仍可在 Code 页点「连接 T3」，手动填入 Mac 地址（如 `http://192.168.1.10:3773`）和一次性配对码：

```sh
# 在 Mac 的 T3 里生成一次性配对码（默认 20 分钟内有效）
~/.t3/bin/t3 auth pairing create --json --ttl 20m --label "TokenBoard"
```

线路管理里会同时保留「配对带来」和「自动发现」的地址；T3 连上后只刷新自动发现线路，不会冲掉扫码带来的隧道地址。

连接后可以：
- 查看与搜索 Mac 上的全部会话，新建会话；
- 发消息、插话（steer）、排队发送，中断正在跑的回合；
- 处理审批请求，查看工具调用与代码差异；
- 在用量页查看 T3 统计的模型用量与费用。
