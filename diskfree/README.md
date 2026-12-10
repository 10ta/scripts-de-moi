# diskfree

**English** · [简体中文](README.zh-CN.md)

Finds the disk space a Debian dev box can safely give back (old VS Code Remote servers, package-manager caches, stale `node_modules`, apt and journal leftovers) and frees it item by item after you confirm.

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
*Output is in Chinese, like the rest of this repo.*

## Contents

- [Why diskfree?](#-why-diskfree)
- [Highlights](#-highlights)
- [Quick Start](#-quick-start)
- [Installation](#-installation)
- [Usage](#-usage)
- [Configuration](#-configuration)
- [How It Works](#-how-it-works)
- [Security](#-security)
- [Development](#-development)
- [Documentation](#-documentation)
- [License](#-license)

## 💡 Why diskfree?

`ncdu` and `gdu` show *where* the space is but not *what is safe to delete*. The tools that do judge it don't fit a Debian dev box: diskard targets macOS, devcull only covers npm and pnpm caches, disk-space-saviour needs Bun. None of them knows which VS Code server build is still running, which was the single biggest item on the owner's machine (≈ 7 GB). diskfree encodes those judgements as a short list of rules.

- ✅ Good fit: a Debian / Ubuntu box used over VS Code Remote-SSH, with Node (npm, pnpm, nvm), Go (gvm), pip and apt.
- ❌ Not a fit: hunting duplicates or arbitrary large files (use `czkawka` or `gdu`), or desktops with browser caches and Trash (use BleachBit).

## ✨ Highlights

- **Report first** — the default run only measures; nothing is deleted without `clean`.
- **Three safety tiers** — 安全 (pure cache), 可再生 (re-downloaded when needed), 需确认 (affects a project; asked per path).
- **Knows what is running** — keeps the VS Code server build that a process is using, node versions in use, and projects with a process inside.
- **Honest numbers** — pnpm counts only store files no project hardlinks; journal counts only what is above 200M.
- **Measures the result** — `clean` prints how much disk usage actually dropped.

## 🚀 Quick Start

```bash
cd /root/scripts-de-moi
bash diskfree/diskfree.sh
bash diskfree/diskfree.sh clean -n vscode
bash diskfree/diskfree.sh clean vscode
```

The first command prints the table above. The second lists the paths it would delete and ends with `[演示] rm -rf …` lines. The third asks `删除以上 N 项？[y/N]`; it ends with `完成，磁盘已用减少 …`.

## 📦 Installation

Nothing to install: run it from the clone with `bash`. It uses only coreutils, findutils and the package managers it cleans. It is not in `update.sh` / `uninstall.sh`, adds no timer and writes no config.

Run it as root to include the system items (apt, journal, `/var/log`, `/var/tmp`, crash dumps, Docker). As another user it reports only that user's home.

## 🧭 Usage

### See what can be freed

```bash
bash diskfree/diskfree.sh
bash diskfree/diskfree.sh -v
```

`-v` lists the paths under each item. Items with nothing to free are not shown. The report also lists files over 200M that no rule covers, and files deleted but still held open (the usual reason `df` and `du` disagree).

### Clean

```bash
bash diskfree/diskfree.sh clean npm pip apt
bash diskfree/diskfree.sh clean safe
bash diskfree/diskfree.sh clean node_modules
```

Each item is re-measured, shown, then confirmed. `safe` takes every 安全 item that has something to free. 需确认 items (`node_modules`, `nvm`, `apt-auto`) ask once per path unless `-y` is given.

### Rules

| ID | Tier | What | How it is freed |
|---|---|---|---|
| `vscode` | 安全 | `~/.vscode-server/bin/*`, `cli/servers/Stable-*` except the running build (newest if none runs) | `rm -rf`, prunes `lru.json` |
| `vscode-ext` | 安全 | Old versions of a registered extension, `data/CachedExtensionVSIXs`, logs older than 7 days | `rm -rf` |
| `pnpm-store` | 安全 | Store files with link count 1 (no project uses them) | `pnpm store prune` |
| `pnpm-oldstore` | 可再生 | Store versions other than the current one (`store/v3`, `v10` …) | `rm -rf` |
| `pnpm-cache` / `npm` / `pip` | 安全 | `~/.cache/pnpm`, `~/.npm/{_cacache,_npx,_logs}`, `~/.cache/pip` | `rm -rf` |
| `go` | 可再生 | `GOMODCACHE`, `GOCACHE`, `~/.gvm/pkgsets/*/*/pkg/mod` | `rm -rf` (read-only files made writable) |
| `gvm-archive` | 安全 | `~/.gvm/archive/*` | `rm -rf` |
| `nvm` | 需确认 | Node versions that are not the newest of their major, the default, or running | `rm -rf` |
| `node_modules` | 需确认 | `node_modules` under `--roots` untouched for `--age` days, no process inside | `rm -rf` |
| `apt` | 安全 | `/var/cache/apt` packages | `apt-get clean` |
| `apt-auto` | 需确认 | `apt-get autoremove` candidates, incl. old kernels | `apt-get autoremove --purge -y` |
| `journal` | 安全 | systemd journal above 200M | `journalctl --vacuum-size=200M` |
| `docker` | 可再生 | Reclaimable images, containers, volumes, build cache | `docker system prune -f` |
| `coredump` / `logs-old` / `tmp-old` | 安全 | Crash dumps, rotated `/var/log` files, `/var/tmp` files unread for 7 days | `rm -f` |
| `deleted-open` | 仅报告 | Deleted files ≥ 1M still open | restart the process |

## 🔧 Configuration

| Option | Default | Meaning |
|---|---|---|
| `-v` | off | List paths under each item in the report |
| `-n` | off | `clean` shows what it would do, deletes nothing |
| `-y` | off | `clean` does not ask |
| `--roots A,B` | `/root,/opt,/var/www,/srv,/home` | Where to look for `node_modules` and large files |
| `--age DAYS` | `30` | Minimum age of a `node_modules` to list it |

Thresholds (journal 200M, large files 200M, 7 days for `/var/tmp` and VS Code logs) are constants at the top of `diskfree.sh`.

## 🧠 How It Works

- **Rules** → one `scan_<id>` function per row of the rules table fills in tier, bytes, description and paths. An `act_<id>` function, where present, replaces plain `rm -rf` with the tool's own command.
- **Sizes** → `du -sxb` per item, so hardlinks count once and other filesystems are skipped. pnpm uses `find -links 1`, because hardlinked store files are freed only when the last project drops them.
- **Running VS Code** → commits are read from `/proc/*/cmdline` of processes under `.vscode-server/`. If such a process exists but matches no build directory, the rule does nothing.
- **Clean** → re-scans the item instead of trusting the earlier report, then compares used space across real filesystems before and after.

## 🔒 Security

Run as root, `clean` deletes files. Guards: the report never deletes. `clean` asks unless `-y`. `rm_path` refuses relative paths, paths fewer than three levels deep, and the home directory itself. Deletions cannot be undone: everything in the 安全 and 可再生 tiers is regenerated on demand, but run `clean -n` first for 需确认 items.

## 🔨 Development

```bash
bash diskfree/tests/run.sh
```

Offline: a fake home, fake `/proc` and fake system directories with stubbed `pnpm`, `apt-get`, `journalctl`, `go` and `dpkg-query`. Covers running-build detection, the give-up case, dry run, unconfirmed runs, every cleaner and the `rm_path` guard.

## 📚 Documentation

- [../README.md](../README.md): The repository overview.
- [../AGENTS.md](../AGENTS.md): Conventions and checks for AI coding agents working on this repo.

## 📄 License

No license file yet; all rights reserved by default. See the [repository README](../README.md#-license).
