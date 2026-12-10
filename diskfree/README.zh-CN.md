# diskfree

[English](README.md) · **简体中文**

找出 Debian 开发机上可以安全释放的磁盘空间（旧的 VS Code Remote 服务端、包管理器缓存、久未使用的 `node_modules`、apt 和 journal 的残留），确认后逐项清理。

```text
$ bash diskfree/diskfree.sh
diskfree：可释放空间分析（只读，不会删除任何东西）  2026-12-09 22:33

  ID             可释放  级别    说明
  vscode            6.8G  安全    VS Code 旧服务端 11 个（保留运行中的 2c33b50）
  go                2.6G  可再生  Go 模块缓存和编译缓存（含 gvm 的 pkgsets），用到时重新下载
  pnpm-oldstore     1.4G  可再生  旧版 pnpm 的存储（当前用 v11），还链接着它的项目要重新 pnpm install
  npm             921.5M  安全    npm 缓存（_cacache、_npx、_logs）
  pnpm-store      758.9M  安全    pnpm 存储里没有项目在用的文件（存储共 1.2G）
  node_modules    757.3M  需确认  30 天没动过的项目 node_modules，要用时重新安装（pnpm 项目还要再清 pnpm-store）
  apt             497.2M  安全    apt 下载的 .deb 包缓存
  ...
  安全项合计 9.8G，全部可清理合计 15.0G（pnpm-store 是估计值）
```
*输出是中文，与本仓库其他工具一致。*

## 目录

- [为什么用 diskfree？](#-为什么用-diskfree)
- [亮点](#-亮点)
- [快速开始](#-快速开始)
- [安装](#-安装)
- [使用](#-使用)
- [配置](#-配置)
- [工作原理](#-工作原理)
- [安全](#-安全)
- [开发](#-开发)
- [文档地图](#-文档地图)
- [许可](#-许可)

## 💡 为什么用 diskfree？

`ncdu`、`gdu` 只告诉你空间在**哪里**，不告诉你**哪些能删**。会做判断的工具又不适合 Debian 开发机：diskard 面向 macOS，devcull 只管 npm 和 pnpm 缓存，disk-space-saviour 要装 Bun。它们都不知道哪个 VS Code 服务端版本还在运行，而这恰好是这台机器上最大的一项（约 7 GB）。diskfree 把这些判断写成一张简短的规则表。

- ✅ 适合：通过 VS Code Remote-SSH 使用的 Debian / Ubuntu 机器，装有 Node（npm、pnpm、nvm）、Go（gvm）、pip 和 apt。
- ❌ 不适合：找重复文件或任意大文件（用 `czkawka` 或 `gdu`）；清理桌面系统的浏览器缓存和回收站（用 BleachBit）。

## ✨ 亮点

- **先报告** — 默认只测量，不加 `clean` 什么都不删。
- **三档安全级别** — 安全（纯缓存）、可再生（用到时重新下载）、需确认（影响项目，逐个路径询问）。
- **知道什么在运行** — 保留进程正在用的 VS Code 服务端版本、正在用的 node 版本、有进程在里面运行的项目。
- **数字可信** — pnpm 只算没有任何项目硬链接的存储文件；journal 只算超出 200M 的部分。
- **报告实际效果** — `clean` 结束时显示磁盘已用实际减少了多少。

## 🚀 快速开始

```bash
cd /root/scripts-de-moi
bash diskfree/diskfree.sh
bash diskfree/diskfree.sh clean -n vscode
bash diskfree/diskfree.sh clean vscode
```

第一条输出上面那张表。第二条列出将要删除的路径，最后是若干行 `[演示] rm -rf …`。第三条会问 `删除以上 N 项？[y/N]`，结束时显示 `完成，磁盘已用减少 …`。

## 📦 安装

无需安装：在仓库目录里用 `bash` 运行即可。只依赖 coreutils、findutils，以及它要清理的那些包管理器。不在 `update.sh` / `uninstall.sh` 里，不加定时任务，不写配置文件。

以 root 运行才会检查系统项（apt、journal、`/var/log`、`/var/tmp`、崩溃转储、Docker）；普通用户只报告自己家目录下的项。

## 🧭 使用

### 查看可释放的空间

```bash
bash diskfree/diskfree.sh
bash diskfree/diskfree.sh -v
```

`-v` 在每项下面列出路径。没有可释放空间的项不显示。报告还会列出不属于任何规则、大于 200M 的文件，以及已删除但仍被进程打开的文件（`df` 和 `du` 对不上的常见原因）。

### 清理

```bash
bash diskfree/diskfree.sh clean npm pip apt
bash diskfree/diskfree.sh clean safe
bash diskfree/diskfree.sh clean node_modules
```

每一项都会重新测量、列出，再确认。`safe` 选中所有有空间可释放的“安全”级项。“需确认”的项（`node_modules`、`nvm`、`apt-auto`）每个路径单独询问，除非加了 `-y`。

### 规则

| ID | 级别 | 内容 | 清理方式 |
|---|---|---|---|
| `vscode` | 安全 | `~/.vscode-server/bin/*`、`cli/servers/Stable-*`，运行中的版本除外（都没运行就留最新的） | `rm -rf`，同时更新 `lru.json` |
| `vscode-ext` | 安全 | 已登记扩展的旧版本、`data/CachedExtensionVSIXs`、7 天前的日志 | `rm -rf` |
| `pnpm-store` | 安全 | 链接数为 1 的存储文件（没有项目在用） | `pnpm store prune` |
| `pnpm-oldstore` | 可再生 | 当前版本以外的存储（`store/v3`、`v10` …） | `rm -rf` |
| `pnpm-cache` / `npm` / `pip` | 安全 | `~/.cache/pnpm`、`~/.npm/{_cacache,_npx,_logs}`、`~/.cache/pip` | `rm -rf` |
| `go` | 可再生 | `GOMODCACHE`、`GOCACHE`、`~/.gvm/pkgsets/*/*/pkg/mod` | `rm -rf`（只读文件先改成可写） |
| `gvm-archive` | 安全 | `~/.gvm/archive/*` | `rm -rf` |
| `nvm` | 需确认 | 不是本大版本最新、不是默认、也没在运行的 node 版本 | `rm -rf` |
| `node_modules` | 需确认 | `--roots` 下 `--age` 天没动过、没有进程在里面运行的 `node_modules` | `rm -rf` |
| `apt` | 安全 | `/var/cache/apt` 里的包 | `apt-get clean` |
| `apt-auto` | 需确认 | `apt-get autoremove` 会删的包，包括旧内核 | `apt-get autoremove --purge -y` |
| `journal` | 安全 | systemd 日志超过 200M 的部分 | `journalctl --vacuum-size=200M` |
| `docker` | 可再生 | 可回收的镜像、容器、卷、构建缓存 | `docker system prune -f` |
| `coredump` / `logs-old` / `tmp-old` | 安全 | 崩溃转储、`/var/log` 轮转出的旧文件、`/var/tmp` 里 7 天没读过的文件 | `rm -f` |
| `deleted-open` | 仅报告 | 已删除但仍被打开、≥ 1M 的文件 | 重启对应进程 |

## 🔧 配置

| 选项 | 默认值 | 含义 |
|---|---|---|
| `-v` | 关 | 报告里列出每项的路径 |
| `-n` | 关 | `clean` 只显示要做什么，不删除 |
| `-y` | 关 | `clean` 不再询问 |
| `--roots A,B` | `/root,/opt,/var/www,/srv,/home` | 在哪里找 `node_modules` 和大文件 |
| `--age DAYS` | `30` | `node_modules` 至少多少天没动过才列出 |

阈值（journal 200M、大文件 200M、`/var/tmp` 和 VS Code 日志 7 天）是 `diskfree.sh` 开头的常量。

## 🧠 工作原理

- **规则** → 规则表里每一行对应一个 `scan_<id>` 函数，填写级别、字节数、说明和路径。有 `act_<id>` 函数的项用工具自己的命令代替直接 `rm -rf`。
- **大小** → 每项用 `du -sxb` 统计，硬链接只算一次，不跨文件系统。pnpm 用 `find -links 1`，因为被硬链接的存储文件要等最后一个项目不再用它才会释放。
- **运行中的 VS Code** → 从 `.vscode-server/` 下进程的 `/proc/*/cmdline` 里读取 commit。如果有这样的进程，却一个版本目录都没匹配上，这条规则什么也不做。
- **清理** → 不沿用之前的报告，重新扫描该项；前后各统计一次真实文件系统的已用空间并比较。

## 🔒 安全

以 root 运行时，`clean` 会删除文件。防护措施：报告永远不删除；`clean` 默认逐项询问（`-y` 除外）；`rm_path` 拒绝相对路径、不到三层深的路径，以及家目录本身。删除无法撤销：“安全”和“可再生”级的内容用到时都会重新生成，但“需确认”的项请先跑一次 `clean -n`。

## 🔨 开发

```bash
bash diskfree/tests/run.sh
```

离线运行：假的家目录、假的 `/proc`、假的系统目录，`pnpm`、`apt-get`、`journalctl`、`go`、`dpkg-query` 都用桩替换。覆盖运行中版本的识别、认不出时放弃、演示模式、不确认时不删、每个清理命令，以及 `rm_path` 的保护。

## 📚 文档地图

- [../README.zh-CN.md](../README.zh-CN.md)：仓库总览。
- [../AGENTS.md](../AGENTS.md)：给 AI 编码代理的约定和检查清单。

## 📄 许可

暂无许可文件，默认保留所有权利。见[仓库 README](../README.zh-CN.md#-许可)。
