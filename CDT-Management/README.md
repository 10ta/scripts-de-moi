# CDT-Management _(cdt-guard)_

**English** · [简体中文](README.zh-CN.md)

Aliyun CDT traffic and cost fuse for one ECS instance: stops it before the free quota runs out and restarts it next month.

```text
$ python3 /opt/cdt-guard/cdt_guard.py report
☁️ Aliyun CDT · 海外/香港
▓▓▓▓▓▓▓░░░ 75.8%
已用 151.62 / 200 GB · 熔断线 199 GB · 余 47.38 GB
速率 0.00 GB/h
hk-cdt · Running · 203.0.113.10
守护 ✅ 正常
刚刚更新
```
*`report` output (sample instance). Program output is in Chinese.*

## Contents

- [Why cdt-guard?](#-why-cdt-guard)
- [Highlights](#-highlights)
- [Quick Start](#-quick-start)
- [Installation](#-installation)
- [Usage](#-usage)
- [Configuration](#-configuration)
- [Update & Maintenance](#-update--maintenance)
- [How It Works](#-how-it-works)
- [Security](#-security)
- [Development](#-development)
- [Documentation](#-documentation)
- [License](#-license)

## 💡 Why cdt-guard?

Aliyun CDT gives 200 GB of free Hong Kong/overseas traffic a month (20 GB for mainland China); past that you pay per GB, and a runaway bill can hit your card overnight. cdt-guard checks usage and the month's bill every 5 minutes from another machine and stops the instance (or blocks it in the security group) before the line is crossed.

- ✅ Good fit: one personal ECS instance on the CDT free quota, guarded from an always-on Debian box elsewhere.
- ❌ Not a fit: several instances or accounts, or wanting a web panel — see the reference projects in the [manual](docs/MANUAL.zh-CN.md#常见问题).

## ✨ Highlights

- **Traffic fuse** — stops the instance (or adds a drop-all security-group rule) at 199 GB by default.
- **Real-time traffic (Komari)** — CDT's API lags by hours (it once trailed by ~70 GB); with Komari configured the fuse uses a real-time estimate: the latest CDT reading that was ahead of the estimate plus the agent's upload since then. The report also shows roughly how far CDT trails.
- **Early fuse** — projects the current rate 30 minutes ahead (Komari: last hour; CDT only: last 90 minutes).
- **Cost fuse** — stops the instance when this month's bill reaches `COST_LIMIT` (default 5 USD), whatever the mode.
- **Keep-alive** — restarts the instance after a spot reclaim or an accidental stop, after a 10-minute grace period that lets you send `/cdt hold` from Telegram; releases the fuse in the new month.
- **Fail-safe** — if the Aliyun API fails, it does nothing; a sudden low reading mid-month never releases the fuse.
- **Notifications** — Telegram for every action; optional [Sonde](https://github.com/10ta/Sonde) panel; [traffic-bot](../traffic-bot/) shows it without an Aliyun key.
- **No dependencies** — Python standard library plus a systemd timer.

## 🚀 Quick Start

Run as root on an always-on Debian/Ubuntu machine that is **not** the instance being guarded. Have a RAM user AccessKey ready ([how](docs/MANUAL.zh-CN.md#前置准备)).

```bash
curl -fsSL https://raw.githubusercontent.com/10ta/scripts-de-moi/main/CDT-Management/init.sh -o /tmp/cdt-init.sh
bash /tmp/cdt-init.sh
```

The script asks for the AccessKey and region, verifies them on the spot, lists your instances to pick from, then asks for the fuse line, mode, Telegram settings and (optional, recommended) your Komari panel. It ends with a usage report like the one above; the timer is then running every 5 minutes.

## 📦 Installation

### Requirements

| Component | Version | Notes |
|---|---|---|
| Debian / Ubuntu with systemd | Debian 11+ | Must be a different machine from the guarded ECS |
| Python | ≥ 3.8 | Installed by `init.sh` if missing |
| Network | — | Reaches `*.aliyuncs.com`; `api.telegram.org` if notifications are on |
| Aliyun RAM user | — | Least-privilege policy: [`ram-policy.json`](ram-policy.json) |

### From a clone

```bash
git clone https://github.com/10ta/scripts-de-moi.git /opt/scripts-de-moi
cd /opt/scripts-de-moi/CDT-Management
bash init.sh
```

`init.sh` installs to `/opt/cdt-guard/`, writes `/etc/cdt-guard.env` (mode 600), and enables `cdt-guard.timer`. Running it again keeps the existing config and only updates the program files.

### Verify

```bash
systemctl list-timers cdt-guard.timer
# NEXT … LEFT … cdt-guard.timer cdt-guard.service
```

## 🧭 Usage

### Check status

```bash
bash init.sh status
```

Shows the timer, the last 5 log lines and a fresh usage report.

### Pause auto-start before maintenance

```bash
python3 /opt/cdt-guard/cdt_guard.py hold
python3 /opt/cdt-guard/cdt_guard.py release
```

Or send `/cdt hold` / `/cdt release` to traffic-bot; the guard applies it on its next check (≤ 5 min). Send `hold` before stopping the instance. Without it, a stop the guard did not cause triggers a Telegram warning, and the instance is started again after `KEEPALIVE_GRACE_MIN` (10) minutes.

### Real-time traffic from Komari

```bash
bash init.sh komari
```

Asks for the panel address (with its subpath) and, for a hidden node, an API key; lists the nodes to pick from and prints the Komari and CDT readings side by side. The node must have monthly traffic accounting on (the panel shows "RESET 1ST").

### Let traffic through mid-month

Raise `CDT_LIMIT_GB` (or `COST_LIMIT`) in `/etc/cdt-guard.env`, then:

```bash
python3 /opt/cdt-guard/cdt_guard.py unlock
```

Within the same month the fuse only lifts this way; it lifts by itself only after the billing month (Beijing time) changes and the reading drops under the release line.

→ Choosing `stop` vs `sg`, testing keep-alive and spot-instance caveats: [manual](docs/MANUAL.zh-CN.md#熔断方式怎么选).

## 🔧 Configuration

All settings live in `/etc/cdt-guard.env` and take effect on the next check; no restart needed. Template: [`cdt-guard.env.example`](cdt-guard.env.example).

| Name | Required | Default | Description |
|---|---|---|---|
| `ALI_AK` / `ALI_SK` | ✅ | — | RAM user AccessKey |
| `ALI_REGION` | ✅ | — | Instance region, e.g. `cn-hongkong` |
| `ALI_INSTANCE_ID` | ✅ | — | Instance to guard |
| `CDT_LIMIT_GB` | ❌ | `199` | Fuse line for this month's traffic |
| `CDT_QUOTA_GB` | ❌ | `200` / `20` | Free quota; picked from the region's pool |
| `CDT_RELEASE_GB` | ❌ | limit − 10 | Release line, applied only after the month changes |
| `CDT_LOOKAHEAD_MIN` | ❌ | `30` | Early-fuse projection window (minutes) |
| `GUARD_MODE` | ❌ | `stop` | `stop` = shut down; `sg` = drop-all inbound rule |
| `STOP_MODE` | ❌ | `KeepCharging` | Pay-as-you-go only; `StopCharging` frees the IP |
| `SG_ID` | ❌ | first group | Security group for `sg` mode |
| `GUARD_KEEPALIVE` | ❌ | `1` | Start the instance when found stopped |
| `KEEPALIVE_GRACE_MIN` | ❌ | `10` | Wait this long after an unexplained stop before starting; `0` = at once |
| `GUARD_REQUEST_FILE` | ❌ | `/var/lib/traffic-bot/cdt-request.json` | Where traffic-bot writes `/cdt hold` / `/cdt release` |
| `KOMARI_URL` | ❌ | — | Komari panel address, including any subpath; empty = CDT only |
| `KOMARI_UUID` | ❌ | — | The instance's node in Komari (`bash init.sh komari` picks it) |
| `KOMARI_API_KEY` | ❌ | — | Needed only if the node is hidden |
| `COST_LIMIT` | ❌ | `5` | Cost fuse in USD (intl) / CNY (cn); `0` = off |
| `COST_WARN_PCT` | ❌ | `50` | Warn once at this % of `COST_LIMIT` |
| `COST_CHECK_MIN` | ❌ | `30` | Minutes between bill queries |
| `ALI_SITE` | ❌ | `intl` | `intl` or `cn` account site |
| `TG_BOT_TOKEN` / `TG_CHAT_ID` | ❌ | — | Telegram notifications (comma-separated chats) |
| `SONDE_URL` / `SONDE_TOKEN` | ❌ | — | Sonde panel reporting |
| `STATE_DIR` | ❌ | `/var/lib/cdt-guard` | State directory |

## 🔄 Update & Maintenance

### Update

```bash
cd /opt/scripts-de-moi
./CDT-Management/update.sh
```

Or `./update.sh` at the repo root to update every tool installed on this machine.

### Data & backup

| Path | Content |
|---|---|
| `/etc/cdt-guard.env` | Config and AccessKey (root, 600) — back this up |
| `/var/lib/cdt-guard/state.json` | Fuse state and last reading (644, read by traffic-bot) |

### Logs

```bash
journalctl -u cdt-guard -f
```

### Uninstall

```bash
bash init.sh uninstall
```

Removes the timer, service and `/opt/cdt-guard`; in `sg` mode it first deletes its security-group rule. Config and state are kept, and the command to delete them is printed. A stopped instance stays stopped.

## 🧠 How It Works

```mermaid
flowchart LR
  T[cdt-guard.timer<br/>every 5 min] --> C[cdt_guard.py check]
  C -->|CDT + ECS + bill| A[(Aliyun API)]
  C -->|monthly upload| K[(Komari)]
  C -->|over the line| S[Stop instance /<br/>drop-all rule]
  C -->|stopped, not fused| R[Start instance]
  C --> F[state.json]
  F --> B[traffic-bot]
  C --> TG[Telegram] & SO[Sonde]
```

- **Runs on another machine** → a stopped instance cannot start itself.
- **API failure means no action** → a failed query is never read as 0 GB; 3 failures in a row send one alert.
- **Usage = max(CDT, Komari estimate)**, where the estimate is anchored to CDT: each round it is `max(previous estimate + Komari delta, CDT)`. CDT never exceeds true usage and the deltas are real upload, so the estimate is a lower bound — it cannot cause a false fuse. The first reading starts from CDT (an agent without monthly rotation reports upload since boot); in a new month the estimate is not anchored until CDT has dropped below last month's final reading; a delta larger than the instance bandwidth allows is skipped. Komari only ever raises the reading, so a Komari outage falls back to CDT and can never release a fuse or start the instance. The rate uses pure Komari deltas, so a CDT catch-up does not look like a traffic spike.
- **The fuse lifts only in a new month** → an empty or low reading mid-month (API glitch, back-filled data) keeps the fuse on.
- **State-changing calls are sent once** → a timed-out stop or start is not repeated; the next check sees the real state.
- **Time budget** → if the traffic and instance queries take over 60 s, the bill query is skipped that round so the run finishes before systemd's 300 s timeout.
- **Sonde gets changes plus a 15-minute heartbeat** → about 96 reports a day instead of 288.

## 🔒 Security

- Use a RAM user with [`ram-policy.json`](ram-policy.json), not the main account key. `AliyunECSFullAccess` can delete any instance in the account.
- The AccessKey sits only in `/etc/cdt-guard.env` (root, 600).
- `state.json` is world-readable so traffic-bot can read it; it holds the instance ID and public IP.
- Telegram and Sonde messages are scrubbed of IPs, domains, URLs and instance IDs.

## 🔨 Development

```bash
python3 -m unittest discover CDT-Management/tests
```

Tests start a fake Aliyun API through `ALI_ENDPOINT_OVERRIDE`, so no account is needed. They cover the fuse, month change, single-attempt actions, failure counting, the Sonde heartbeat, the Komari estimate (first reading, CDT anchoring, month change, bandwidth cap, rate, CDT lag; a fake Komari answers GET requests on the same server), the keep-alive grace period and Telegram hold requests.

## 📚 Documentation

- [docs/MANUAL.zh-CN.md](docs/MANUAL.zh-CN.md): Full Chinese manual — RAM user setup, fuse modes, cost-fuse caveats, FAQ.
- [cdt-guard.env.example](cdt-guard.env.example): Every config key with comments.
- [ram-policy.json](ram-policy.json): Least-privilege RAM policy.
- [../AGENTS.md](../AGENTS.md): Conventions and checks for AI coding agents working on this repo.

## 📄 License

No license file yet; all rights reserved by default. See the [repository README](../README.md#-license).
