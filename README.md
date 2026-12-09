# qidian-kindle

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Python 3.11+](https://img.shields.io/badge/Python-3.11%2B-3776AB.svg)](server/pyproject.toml)
[![KOReader Plugin](https://img.shields.io/badge/KOReader-Plugin-222222.svg)](plugin/qidian.koplugin/)
[![Userscript v0.7.6](https://img.shields.io/badge/Userscript-v0.7.6-006837.svg)](https://raw.githubusercontent.com/zjsycwmrbig/qidian-kindle/main/userscript/qidian-kindle-agent.user.js)

在 Kindle（KOReader）上原生阅读**起点中文网**书架、目录、已订阅 VIP 章节与**本章说 / 段评**的局域网桥接方案。

> **一键安装油猴脚本**（已安装 Tampermonkey / Violentmonkey / Userscripts 的浏览器点击即弹出安装界面，并支持后续自动更新）：
>
> 👉 **[点击一键安装 `qidian-kindle-agent.user.js` (v0.7.6)](https://raw.githubusercontent.com/zjsycwmrbig/qidian-kindle/main/userscript/qidian-kindle-agent.user.js)**

---

## 架构概览

```text
Kindle (KOReader 插件) ──HTTP──▶ 局域网桥接服务 (FastAPI, :8765) ◀──长轮询/推送── 浏览器油猴脚本（已登录的起点标签页）
```

**设计原则**：起点网页端采用前端签名与风控校验，本项目不做协议逆向、不绕过验证码、不伪造浏览器，而是直接复用你自己在电脑浏览器里已登录的正常起点标签页：
- 桥接服务负责缓存、限流、多标签页批量任务调度与紧凑打包；
- 油猴脚本只读拦截页面自身已经加载的正文与评论响应，支持开启多个 `+工作页` 并行缓存；
- 遇到验证码仅暂停任务并上报提醒，由你在浏览器中手动完成。

---

## 核心特性

- **墨水屏原生交互（KOReader 插件）**：
  - 扁平墨水屏 UI：书架（封面网格 / 列表视图、阅读进度角标）、完整分卷目录（自动定位当前章）、缓存管理、完整设置页。
  - **段尾评论小标签**：纯数字显示（大于 99 显示 `99+`），未缓存为虚框、已缓存为实框；长按标签或其右侧至屏幕边缘区域（支持 `100ms ~ 500ms` 阈值）即可触发。
  - **零全屏闪烁**：请求评论时在原标签位置局部刷新 `---` 悬浮提示，拉取完成后直接弹出非全宽评论侧栏（可调左/右侧、宽度占比、字号、点击正文或外部关闭）。
- **Mac / PC 端批量缓存与自动同步**：
  - 支持在目录中长按单章按当前评论策略缓存，或按范围（`第 X ~ Y 章` / 整卷 / 剩余全部）交给桥接服务后台多标签页并行缓存。
  - 评论按策略筛选（仅热评 / 阈值 / 热评或阈值 / 全部 / 仅正文），完成后 Kindle 自动静默增量同步。
  - **紧凑存储**：每章评论合并为 1 个紧凑 Lua 文件，大幅减少 FAT32 小文件簇浪费。
- **单页请求复用极速评论引擎 & 子评论/分页浏览（v0.7.0）**：
  - **请求复用引擎（单页高速）**：原模拟点击模式已禁用（代码保留），统一采用同章模板请求复用 + `pageSize` 改写（1~100），间隔最低支持 **`0.1s`**；采用内联 Web Worker 定时器突破浏览器后台标签页 1000ms 节流，配合进章一次性缓存同步与非阻塞批量入库（`/agent/prefetch_batch`），后台预抓提速 5~6 倍。
  - **两阶段节制预缓存**：先高速扫完本章全部一级评论第 1 批，再按顺序补抓含回复评论的子评论第 1 批，绝不递归拉取全部分页；右下角悬浮控件实时展示两阶段进度条。
  - **一级评论分页 + 子评论（楼中楼）浏览**：Kindle 侧栏中含子评论的评论以左侧黑色竖条 + `评 N` 简洁区分，点击整条进入子评论页；首屏回滑自动返回父评论/阅读页，列表末尾提供 **「加载下一页」** 按钮按需追加刷新。
- **动态加密章节单字体合成（v0.7.6）**：浏览器按节点 `order`、`::first-letter` 隐藏状态、`::before/::after` 内容与水平镜像还原 YWQD 混合正文，桥接服务再按字体真实 `cmap` 合并为每章一个内嵌 TTF。标题评论 `segment=-1` 会映射到网页标题节点的索引 0，避免首次请求空等。
- **可轮转本地诊断日志**：
  - 桥接服务与油猴脚本全链路诊断日志（Hook 命中层、气泡定位、点击耗时、重试原因、DOM/内存占用）统一批量写入本地 `server/logs/bridge.log`，总上限默认 **1 MB**（`512 KB × 2` 轮转分卷），自动过滤空闲心跳刷屏。

---

## 快速开始

### 1. 启动局域网桥接服务（Mac / Linux / Windows）

需要 Python 3.11+ 与 [uv](https://github.com/astral-sh/uv)（或常规 `pip`）：

```bash
git clone https://github.com/zjsycwmrbig/qidian-kindle.git
cd qidian-kindle
make setup
QD_TOKEN=your-secret-token make run
```

默认监听 `0.0.0.0:8765`，缓存位于 `server/.cache/`，日志位于 `server/logs/bridge.log`。完整环境变量见 [server/.env.example](server/.env.example)。

### 2. 安装并配置浏览器油猴脚本

1. 在电脑浏览器中安装 [Tampermonkey](https://www.tampermonkey.net/)（或 Violentmonkey / Safari Userscripts）。
2. 点击上方 **[一键安装 `qidian-kindle-agent.user.js`](https://raw.githubusercontent.com/zjsycwmrbig/qidian-kindle/main/userscript/qidian-kindle-agent.user.js)** 完成安装。
3. 打开 [起点中文网](https://www.qidian.com/) 并登录你的账号。
4. 点击油猴菜单：
   - **设置桥接地址**：`http://127.0.0.1:8765`（若浏览器与桥接服务在同一台电脑）
   - **设置 Token**：与 `QD_TOKEN` 一致
5. 保持至少一个起点标签页开启（状态条显示 `在线 · 空闲`）；批量缓存时可点右下角 `+工作页` 加速。

### 3. 部署 Kindle KOReader 插件

- **方式 A（SSH 一键部署）**：

  ```bash
  KINDLE_HOST=192.168.1.50 KINDLE_PORT=2222 make deploy
  ```

- **方式 B（USB 手动拷贝）**：将 `plugin/qidian.koplugin` 整个文件夹拷贝到 Kindle 的 `/mnt/us/koreader/plugins/` 目录下。

重启 KOReader 后，打开顶部菜单 → 工具 → **起点** → **设置 → 连接与保活**，填入电脑局域网地址（如 `http://192.168.1.100:8765`）与相同的 Token 即可使用。

---

## 环境变量说明

| 变量 | 默认值 | 说明 |
|---|---|---|
| `QD_HOST` | `0.0.0.0` | 监听地址 |
| `QD_PORT` | `8765` | 监听端口 |
| `QD_TOKEN` | *(空)* | Kindle 与桥接服务鉴权 Token |
| `QD_AGENT_TOKEN` | 同 `QD_TOKEN` | 油猴脚本独立 Token（可选） |
| `QD_CACHE_DIR` | `.cache` | 持久化磁盘缓存目录 |
| `QD_LOG_FILE` | `logs/bridge.log` | 本地日志文件路径 |
| `QD_LOG_MAX_BYTES` | `524288` (512 KB) | 单个日志文件最大字节数（配合 1 份备份总计 ≤ 1 MB） |
| `QD_LOG_BACKUPS` | `1` | 保留的历史轮转日志数量 |
| `QD_MIN_NAV_INTERVAL` | `2` | 浏览器页面跳转最小间隔（秒） |
| `QD_JOB_TIMEOUT` | `120` | 前台请求超时时间（秒） |

---

## 目录结构

```text
qidian-kindle/
├── server/                 # Python FastAPI 局域网桥接服务 & 单元测试
│   ├── src/qidian_bridge/  # app / relay / parsers / config / errors
│   ├── tests/              # pytest 单元测试
│   └── .env.example        # 环境变量示例
├── userscript/
│   └── qidian-kindle-agent.user.js  # 浏览器油猴脚本（支持 GitHub 一键安装）
├── plugin/
│   └── qidian.koplugin/    # Kindle KOReader 插件 (Lua)
├── scripts/
│   └── deploy.sh           # SSH 部署脚本
├── docs/
│   ├── api.md              # HTTP 接口契约
│   └── cache-design.md     # 缓存架构设计
├── Makefile
└── LICENSE                 # MIT License
```

## 开发与测试

```bash
# 运行服务端单元测试
make test

# 检查油猴脚本语法
node --check userscript/qidian-kindle-agent.user.js
```

## 免责声明

本项目仅供个人在自有电子书设备上阅读**本人合法登录并已订阅**的起点中文网内容使用。请合理控制批量缓存频率，遵守目标网站服务条款，勿用于任何未经授权的爬取、分发或商业用途。
