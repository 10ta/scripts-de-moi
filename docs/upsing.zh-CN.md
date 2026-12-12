# upsing

[English](upsing.md) · **简体中文**

从 GitHub Release 安装或更新 sing-box 的官方 `.deb` 包，只有版本真的变了才重启。

```text
$ bash upsing.sh
===== 2026-11-01 02:36:53 开始执行 =====
架构: x86_64 -> linux_amd64
[1/4] 请求 GitHub releases 列表...
[2/4] 最新版本 1.13.0-alpha.9，本机 1.13.0-alpha.9
已是最新版本，不安装、不重启（要重装：FORCE=1 bash upsing.sh）
```
*在已是最新版本的机器上运行（示例版本号）。*

## 目录

- [为什么是 upsing？](#-为什么是-upsing)
- [快速开始](#-快速开始)
- [使用](#-使用)
- [局限与路线](#-局限与路线)
- [许可](#-许可)

## 💡 为什么是 upsing？

sing-box 的新功能（以及 [warp-keeper](../warp-keeper/) 需要的功能）常常先出现在预发布版里，发行版的软件源没有。upsing 取 GitHub Release 列表里的第一个版本，按架构挑出 `.deb` 安装，不碰你的配置。

- ✅ 适用：跟踪最新 sing-box（包括 alpha / beta）的 Debian / Ubuntu 服务器。
- ❌ 不适用：只能用正式版的服务器。

## 🚀 快速开始

在 Debian / Ubuntu（`amd64`、`arm64` 或 `armv7`）上以 root 运行：

```bash
curl -fsSL https://raw.githubusercontent.com/10ta/scripts-de-moi/main/upsing.sh -o /tmp/upsing.sh
bash /tmp/upsing.sh
```

它会打印最新版本和本机版本。不一样就下载、用 `dpkg -i` 安装，服务已启用或在运行时重启 `sing-box`。之后 `sing-box version` 显示新版本。

## 🧭 使用

### 安装或更新 sing-box-ut

[sing-box-ut](https://github.com/10ta/sing-box-ut) 是支持 VLESS + XHTTP 拆分上下行的 sing-box。加上 `ut`，upsing 就改读那个仓库，其余行为完全一样。

```bash
bash /tmp/upsing.sh ut
```

它的版本号以 `-ut` 结尾，所以官方版和 ut 版互相切换只要运行另一个命令：版本不同，就会安装。

### 快捷命令

```bash
bash /tmp/upsing.sh link
```

把脚本复制到 `/usr/local/bin/upsing`。之后 `upsing` 更新官方版，`upsing ut` 更新 sing-box-ut。`upsing.sh` 有改动或更新后，重新运行一次 `link` 刷新这份副本。

### 重装同一个版本

```bash
FORCE=1 bash /tmp/upsing.sh
```

`ut` 也适用：`FORCE=1 bash /tmp/upsing.sh ut`。

### 看上一次运行的日志

```bash
cat /var/log/upsing.log
```

## 🚧 局限与路线

- 列表里的第一个版本可能是 **alpha 或 beta** 预发布版。
- sing-box-ut 只发布 `amd64` 和 `arm64` 的 `.deb`；在 `armv7` 上 `ut` 会在下载步骤失败。
- 只安装程序。配置仍在 `/etc/sing-box/config.json`，服务由你自己启用。
- 未登录的 GitHub API 每个 IP 每小时限 60 次；真是限额时，报错会写明并给出恢复时间。`GITHUB_TOKEN=<token> bash /tmp/upsing.sh` 可提到 5000 次（token 经 stdin 交给 curl，不进命令行）。
- 下载放在 `$TMPDIR`（默认 `/tmp`）、`/var/tmp`、`/root` 中第一个剩 100 MB 的目录，tmpfs 的 `/tmp` 满了也不影响。其他 curl 失败（磁盘满、超时、连不上）照实报告，不再显示成 `HTTP 000`。
- 除了从 GitHub 走 HTTPS 下载，没有额外的校验和检查。

## 📄 许可

还没有许可证文件，默认保留所有权利。见[仓库 README](../README.zh-CN.md#-许可)。
