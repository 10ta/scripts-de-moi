# scripts-de-moi

**English** · [简体中文](README.zh-CN.md)

Personal Debian server scripts: quota watchers, a CDT cost fuse, CDN IP selection, WARP upkeep, server setup and a disk-space reclaimer — plus couverture, a French text-difficulty checker.

> [!NOTE]
> Written and tested for my own Debian + systemd machines. Read a script before running it elsewhere. Program output and Telegram messages are in Chinese (couverture: French).

## Contents

- [What & Why](#-what--why)
- [Tools](#-tools)
- [Quick Start](#-quick-start)
- [Update & Maintenance](#-update--maintenance)
- [Project Structure](#-project-structure)
- [Development](#-development)
- [Limitations & Roadmap](#-limitations--roadmap)
- [Documentation](#-documentation)
- [License](#-license)

## 💡 What & Why

Each tool is a single script or a small directory that installs itself as a systemd service or timer, keeps its config in `/etc/<tool>.env`, and can be re-run safely. The tools share conventions: Telegram messages and [Sonde](https://github.com/10ta/Sonde) panel reports are scrubbed of IPs, domains and URLs, and every installed tool updates with one `update.sh`.

- ✅ Good fit: a few personal Debian VPS / home servers run as root.
- ❌ Not a fit: multi-user or production fleets — there is no packaging, no config management and no licence yet.

## 🧰 Tools

| Tool | What it does | Runs as | Docs |
|---|---|---|---|
| traffic-bot | Telegram bot for free-tier usage across BWH, AWS, Cloudflare, Oracle, Aliyun CDT | Service | [traffic-bot/](traffic-bot/README.md) |
| cdt-guard | Aliyun CDT traffic + cost fuse and keep-alive for one ECS instance | Timer, 5 min | [CDT-Management/](CDT-Management/README.md) |
| cfst-ddns | Picks the fastest Cloudflare / CloudFront edge IP and updates a DNS record | Timer, 5 min | [cfst-ddns/](cfst-ddns/README.md) |
| warp-keeper | Keeps a WARP WireGuard endpoint alive inside sing-box | Timer, hourly | [warp-keeper/](warp-keeper/README.md) |
| brutal-cn | TCP Brutal v2 rules for mainland China IP ranges | Timer, 10 min | [docs/brutal-cn.md](docs/brutal-cn.md) |
| debian-init | Modular first-boot setup for Debian 13 | One-off | [docs/debian-init.md](docs/debian-init.md) |
| upsing | Installs / updates sing-box from GitHub release `.deb` | One-off | [docs/upsing.md](docs/upsing.md) |
| couverture | Known-word coverage of French texts / subtitles, one-key vocabulary test | CLI, on demand | [couverture/](couverture/README.md) |
| diskfree | Reports reclaimable disk space (old VS Code servers, caches, stale `node_modules`) and frees it item by item | CLI, on demand | [diskfree/](diskfree/README.md) |

traffic-bot reads cdt-guard's state file, so those two must run on the same machine.

## 🚀 Quick Start

Requires Debian with systemd, run as root. Clone once to a fixed path, then follow the Quick Start of the tool you need:

```bash
git clone https://github.com/10ta/scripts-de-moi.git /opt/scripts-de-moi
cd /opt/scripts-de-moi
```

Every installer is idempotent and keeps an existing `/etc/<tool>.env`. Commands in these docs run as written in bash or fish.

## 🔄 Update & Maintenance

### Update

```bash
cd /opt/scripts-de-moi
./update.sh
```

It refuses to run with uncommitted changes or a diverged branch, fast-forwards, then runs `<tool>/update.sh` for each tool installed here (program file **and** `/etc/<tool>.env` present). `./update.sh --status` only compares repo and deployed versions. brutal-cn, debian-init, upsing, couverture and diskfree are not covered; see their docs.

To apply changes delivered as patches:

```bash
git am -3 *.patch && rm *.patch && git push && ./update.sh
```

### Uninstall

```bash
./uninstall.sh
```

Lists installed tools, lets you pick, asks for `yes`, then removes programs, services and timers. Config, keys, state and service users stay; the command to delete them is printed per tool.

## 📁 Project Structure

```text
.
├── CDT-Management/   # cdt-guard: cdt_guard.py, init.sh, units, RAM policy, tests/
├── traffic-bot/      # bot.py, install.sh (venv + unit + env template), tests/
├── cfst-ddns/        # cfst-ddns.sh, install.sh, units, env template
├── warp-keeper/      # warp-keeper.sh, install.sh, units, env template
├── couverture/       # couverture.py, build_data.py, frequency data, tests/ (no install)
├── diskfree/         # diskfree.sh, tests/ (no install)
├── docs/             # Pages for the root-level scripts below
├── brutal-cn.sh      # TCP Brutal rule sync (config at the top of the file)
├── debian-init.sh    # Debian 13 setup modules
├── upsing.sh         # sing-box .deb installer
├── debian-note.md    # Server notes (Chinese) behind debian-init
├── update.sh         # Update every installed tool
└── uninstall.sh      # Pick and uninstall tools
```

Each tool directory has `README.md`, `README.zh-CN.md`, a Chinese `docs/MANUAL.zh-CN.md`, `update.sh` and an uninstaller (couverture and diskfree install nothing, so they have neither of the last two, and diskfree has no manual).

## 🔨 Development

```bash
python3 -m unittest discover CDT-Management/tests
python3 -m unittest discover couverture/tests
/opt/traffic-bot/venv/bin/python -m unittest discover traffic-bot/tests
bash -n brutal-cn.sh cfst-ddns/cfst-ddns.sh warp-keeper/warp-keeper.sh upsing.sh
bash cfst-ddns/tests/run.sh
bash diskfree/tests/run.sh
```

Conventions, invariants and the pre-commit checklist are in [AGENTS.md](AGENTS.md).

## 🚧 Limitations & Roadmap

### Environment facts and open questions

Facts the code depends on but cannot show. Update this table when one is confirmed or changes.

| Item | Value | Status |
|---|---|---|
| Komari `totalUp` | The agent's monthly upload counter; Komari's own traffic alerts compare it with the node limit | Read from Komari 1.5.0 source (`utils/notifier/traffic.go`, `/api/recent/:uuid`). Needs monthly accounting on the node; cdt-guard accumulates deltas so rotation time does not matter |
| CDT API lag | ≈ 70 GB behind Komari at ≈ 16 GB/h (≥ 4 h) | Observed by owner, 2026-11-16 |
| Sonde storage backend | Cloudflare D1 | Confirmed by owner, 2026-11-01. Sonde code lives in [10ta/Sonde](https://github.com/10ta/Sonde), not here |
| Sonde ingest volume | ≈ 320 reports/day: traffic-bot ≈ 156, cdt-guard ≈ 96, cfst-ddns ≈ 40, warp-keeper 24 per host | Estimated from schedules; D1 free tier is 100k rows written/day, so writes per report decide the headroom — unverified |
| Sonde offline detection | Each report sends `interval` (cdt-guard now 900 s) | Assumed Sonde uses it to mark a source stale — check in the Sonde repo |
| Aliyun CDT empty `TrafficDetails` | Treated as a data error while fused | Whether the API ever returns it is unknown; the guard no longer releases on it |
| Cloudflare API limits | GraphQL 300 / 5 min, REST 1200 / 5 min | From memory of Cloudflare docs, unverified; traffic-bot uses ≈ 10–15 GraphQL calls per 10 min |
| AWS CloudWatch free API calls | 1M / month | From code comments, unverified; traffic-bot uses ≈ 16k / month |
| OCI SDK default retry | 8 attempts / 600 s | Verified with `oci` 2.189.0; traffic-bot now caps it at 3 / 60 s |
| Telegram rich messages (`sendRichMessage`, Bot API 10.1) | traffic-bot reports, warp-keeper and cfst-ddns messages use it (plain-text fallback); tables, `<details>`, `<mark>` and `<footer>` render on the owner's desktop client | Confirmed by owner, 2026-12-14, with `traffic-bot/tools/rich-sample.py`. Mobile clients not checked; `<tg-time>` renders as red English text, so it is not used |
| Performance baseline | None recorded yet | traffic-bot now logs per-provider time each round; collect a day of it |
| cfst-ddns full scan with two targets | Must finish within `RuntimeMaxSec=30min` | Measured by owner, 2026-10-20: Cloudflare 159–189 s, CloudFront 120 s, shortlist re-test ≈ 50 s — about 5 min for both |
| cfst-ddns netwatch on the home box | `ss -ti` run as `cfst-ddns` shows TCP info of sing-box's (root's) sockets; sing-box's xmux debug lines carry `outbound/<type>[<tag>]`; a mixed-inbound request logs `inbound connection to <host>:<port>`; journal readable via the `systemd-journal` group | Assumed from iproute2 / sing-box behaviour, not yet seen on the box — check `netwatch.py status` and the `sock` / `sb_ev` / `e2e.ob` columns after the first day |

### Known limitations

- No automated tests for warp-keeper, brutal-cn and debian-init; changes are verified by hand on a server. cfst-ddns has an offline suite (`cfst-ddns/tests/run.sh`).
- warp-keeper passes its Telegram and Sonde tokens on the `curl` command line, where other local users can see them in the process list. cfst-ddns passes them on stdin.

## 📚 Documentation

- [AGENTS.md](AGENTS.md): Commands, conventions, invariants and gotchas for AI coding agents.
- [traffic-bot/README.md](traffic-bot/README.md): Usage bot; full Chinese manual in `traffic-bot/docs/`.
- [CDT-Management/README.md](CDT-Management/README.md): cdt-guard; RAM setup and FAQ in `CDT-Management/docs/`.
- [cfst-ddns/README.md](cfst-ddns/README.md): Edge IP selection; seeds, upload testing and CloudFront in `cfst-ddns/docs/`.
- [warp-keeper/README.md](warp-keeper/README.md): WARP upkeep; migration from wireproxy in `warp-keeper/docs/`.
- [docs/brutal-cn.md](docs/brutal-cn.md): TCP Brutal rule sync.
- [docs/debian-init.md](docs/debian-init.md): Debian 13 setup.
- [docs/upsing.md](docs/upsing.md): sing-box installer.
- [couverture/README.md](couverture/README.md): French coverage checker; how to read the numbers in `couverture/docs/`.
- [diskfree/README.md](diskfree/README.md): Reclaimable disk space report and cleaner; the rules table.
- [debian-note.md](debian-note.md): Server notes (Chinese) — reinstall, init, tuning, proxies, PVE.

## 📄 License

No license file yet, so all rights are reserved by default.
<!-- TODO: choose a licence (e.g. MIT) and add LICENSE -->
