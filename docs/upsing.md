# upsing

**English** · [简体中文](upsing.zh-CN.md)

Installs or updates sing-box from the official GitHub release `.deb`, and restarts it only when the version actually changed.

```text
$ bash upsing.sh
===== 2026-11-01 02:36:53 开始执行 =====
架构: x86_64 -> linux_amd64
[1/4] 请求 GitHub releases 列表...
[2/4] 最新版本 1.13.0-alpha.9，本机 1.13.0-alpha.9
已是最新版本，不安装、不重启（要重装：FORCE=1 bash upsing.sh）
```
*Run on a machine that is already up to date (sample version). Output is in Chinese.*

## Contents

- [Why upsing?](#-why-upsing)
- [Quick Start](#-quick-start)
- [Usage](#-usage)
- [Limitations & Roadmap](#-limitations--roadmap)
- [License](#-license)

## 💡 Why upsing?

sing-box's newest features (and [warp-keeper](../warp-keeper/)'s requirements) often land in pre-releases that distro repos don't carry. upsing takes the first entry of the GitHub release list, picks the `.deb` for your architecture and installs it, leaving your config alone.

- ✅ Good fit: Debian/Ubuntu servers that track the latest sing-box, including alpha/beta builds.
- ❌ Not a fit: servers that must stay on stable releases only.

## 🚀 Quick Start

Run as root on Debian/Ubuntu (`amd64`, `arm64` or `armv7`):

```bash
curl -fsSL https://raw.githubusercontent.com/10ta/scripts-de-moi/main/upsing.sh -o /tmp/upsing.sh
bash /tmp/upsing.sh
```

It prints the latest and installed versions. If they differ it downloads, installs with `dpkg -i`, and restarts `sing-box` if the service is enabled or running. `sing-box version` then shows the new version.

## 🧭 Usage

### Install or update sing-box-ut

[sing-box-ut](https://github.com/10ta/sing-box-ut) is sing-box with split upload/download for VLESS + XHTTP. Add `ut` and upsing reads that repository instead; everything else works the same.

```bash
bash /tmp/upsing.sh ut
```

Its versions end in `-ut`, so switching between official and ut is just running the other command: the versions differ, so it installs.

### Shortcut command

```bash
bash /tmp/upsing.sh link
```

This copies the script to `/usr/local/bin/upsing`. After that, `upsing` updates the official build and `upsing ut` updates sing-box-ut. After editing or updating `upsing.sh`, run `link` again to refresh the copy.

### Reinstall the same version

```bash
FORCE=1 bash /tmp/upsing.sh
```

Works with `ut` too: `FORCE=1 bash /tmp/upsing.sh ut`.

### Read the last run's log

```bash
cat /var/log/upsing.log
```

## 🚧 Limitations & Roadmap

- The first release in the list may be an **alpha or beta** pre-release.
- sing-box-ut publishes `.deb` files for `amd64` and `arm64` only; on `armv7`, `ut` fails at the download step.
- Only the program is installed. Your config stays in `/etc/sing-box/config.json`; enabling the service is up to you.
- Unauthenticated GitHub API calls are limited to 60 per hour per IP; when that is the cause, the error says so and shows the reset time. `GITHUB_TOKEN=<token> bash /tmp/upsing.sh` raises it to 5000 (the token goes to curl on stdin, not on the command line).
- Downloads go to the first of `$TMPDIR` (default `/tmp`), `/var/tmp`, `/root` with 100 MB free, so a full tmpfs `/tmp` no longer breaks the run. Other curl failures (disk full, timeout, no connection) are reported as such instead of as `HTTP 000`.
- There is no checksum check beyond HTTPS from GitHub.

## 📄 License

No license file yet; all rights reserved by default. See the [repository README](../README.md#-license).
