# cfst-ddns

**English** · [简体中文](README.zh-CN.md)

Finds the fastest Cloudflare (or CloudFront / Fastly) edge IP from your own line and keeps a DNS record pointed at it.

```text
10-20 21:00 晚高峰（19-24），每 30 分钟巡检
===== 巡检 =====
巡检当前 IP: 104.17.x.x
变差：下载 0.30 MB/s，健康线 5.74 MB/s（基准 8.20 的 70%）
===== 复测榜单 =====
复测榜单: 10 个 IP（含当前 IP）
选中: 104.18.x.x  延迟 170ms（≥150ms 段）  丢包 0.00  下载 6.00MB/s
说明: 当前 IP 只有 0.30 MB/s，低于底线 1
已更新 cf.example.com (A): 104.17.x.x -> 104.18.x.x
```
*An evening-peak check finds the current IP degraded, re-tests the shortlist and switches. Logs are in Chinese.*

## Contents

- [Why cfst-ddns?](#-why-cfst-ddns)
- [Highlights](#-highlights)
- [Quick Start](#-quick-start)
- [Installation](#-installation)
- [Usage](#-usage)
- [Configuration](#-configuration)
- [Update & Maintenance](#-update--maintenance)
- [How It Works](#-how-it-works)
- [Development](#-development)
- [Documentation](#-documentation)
- [Acknowledgements](#-acknowledgements)
- [License](#-license)

## 💡 Why cfst-ddns?

Which CDN edge IP is fast depends on your ISP's routing and the time of day, and the best IP at 10 am is often congested at 9 pm. cfst-ddns runs [CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest) on a schedule from a machine on your line and writes the winner into one DNS-only record through the Cloudflare API.

- ✅ Good fit: a home Debian box that picks preferred IPs for a proxy or a self-hosted site behind Cloudflare / CloudFront.
- ❌ Not a fit: proxied (orange-cloud) records, or when the measurement must run somewhere other than the client's own line.

## ✨ Highlights

- **Three levels of work** — usually only the current IP is checked; the shortlist is re-tested when it degrades; a full scan runs once a day before the evening peak.
- **Peak-aware schedule** — checks every 30 min during peak hours and every 2 h otherwise, plus fixed re-tests at peak (`POOL_AT`).
- **Learns across days** — ranks by the median of recent same-period results and always re-tests the IPs that held up best at peak.
- **Download, upload, latency or mixed** — rank by `RANK_BY` (latency ranks loss first; mixed ranks by the weaker direction); a new IP must beat the current one by `SWITCH_MARGIN`, and no result or an API error never changes the record.
- **Seeds** — public "preferred IP" domains and pages are re-tested on your line and tracked against the official scan (`stats`).
- **Instances** — each instance in `INSTANCES` picks a CDN, a ranking and a record, with its own shortlist and schedule; instances on one CDN share history and the full scan. CloudFront and Fastly IP lists are built in.
- **Current IP always reported** — every message and Sonde report carries the live record's latency, loss, download and upload, with the age of any value not measured this round.
- **Switch from Telegram** — `/pool` lists each shortlist with buttons; a tap switches and holds that IP for `MANUAL_HOLD` minutes.

## 🚀 Quick Start

Requires Debian with systemd, `curl` and `jq`, run as root. Create a Cloudflare API token from the **Edit zone DNS** template, scoped to one zone.

```bash
git clone https://github.com/10ta/scripts-de-moi.git /opt/scripts-de-moi
cd /opt/scripts-de-moi/cfst-ddns
./install.sh
nano /etc/cfst-ddns.env
systemctl start cfst-ddns@full
```

Fill in `CF_API_TOKEN`, `CF_ZONE_ID` and `CF_RECORD_NAME`, then start one full scan. Follow it with `journalctl -ft cfst-ddns --output cat`; it ends with `已更新 <record> (A): … -> …` or `解析保持 …`. Then enable the schedule: `systemctl enable --now cfst-ddns.timer`.

## 📦 Installation

### Requirements

| Component | Version | Notes |
|---|---|---|
| Debian with systemd | — | `flock` is part of util-linux |
| `curl`, `jq` | — | Installed by `install.sh` if missing |
| CloudflareSpeedTest | latest release | Downloaded by `install.sh` on first install |
| Cloudflare API token | — | **Edit zone DNS**, one zone only; never the Global API Key |

### What `install.sh` changes

- Creates the user `cfst-ddns` with a fixed UID: asked on first install (default 950), saved as `CFST_UID` in the env file; later runs change the user to match it.
- Warns when the sing-box TUN `exclude_uid` lacks that UID (it never edits the sing-box config).
- Installs `cfst` and the script to `/opt/cfst-ddns/`, units to `/etc/systemd/system/`.
- Copies `cfst-ddns.env.example` to `/etc/cfst-ddns.env` on first install only.
- Enables `cfst-ddns-netwatch.timer` (continuous observation, see below) unless `NETWATCH=0`; when `NETWATCH_PROXY` is missing from the env it appends the first sing-box `mixed` / `socks` inbound on `127.x` that no route rule targets by inbound.
- Set `GH_PROXY=https://<your-mirror>/` if GitHub downloads are slow; `UPDATE_CFST=1` re-downloads cfst.

### With sing-box TUN

Speed tests must go direct. Exclude the service user from TUN, and send API / Telegram requests through a local proxy:

```json
{ "type": "tun", "auto_route": true, "exclude_uid": [950] }
```

```bash
API_PROXY=socks5h://127.0.0.1:2080
```

Details: [manual § sing-box TUN](docs/MANUAL.zh-CN.md#3-配合-sing-box-tun).

## 🧭 Usage

### Run a level now

```bash
systemctl start cfst-ddns@check
systemctl start cfst-ddns@pool
systemctl start cfst-ddns@full:cloudfront
```

`start` returns at once; progress goes to `journalctl -ft cfst-ddns --output cat`. Add `:<target>` to run a single target.

### Switch from Telegram

```bash
systemctl enable --now cfst-ddns-bot
```

Then send the bot `/pool`: one message per target with rank, colo, ms, loss, MB/s and sample count, plus a button per rank. A tap switches the record and keeps it for `MANUAL_HOLD` minutes (240) unless it stops working; `/use cloudfront 2` does the same by text, `/auto` returns to automatic. Only `TG_CHAT_ID` is obeyed.

> [!WARNING]
> The bot receives with `getUpdates`. If the same bot token is already read by another program or has a webhook, both break with a 409 error: create a separate bot and set `TG_CMD_BOT_TOKEN`.

### Compare seeds with the official scan

```bash
/opt/cfst-ddns/cfst-ddns.sh stats:30
```

Prints, per target and per peak/off-peak, the average best result from the official scan vs. seeds over 30 days.

### Investigate peak-hour disconnects

```bash
bash /opt/scripts-de-moi/cfst-ddns/tools/peak-report.sh 5 sing-box
```

Read-only. For the last 5 days of peak hours it prints per-colo latency / loss / speed from `track.csv`, cfst-ddns events per day (healthy, worse, degraded, switched, failed), and sing-box errors: mass drops (≥5 HTTP/2 streams failing in the same second, i.e. the shared xhttp/xmux connection died, with how long those streams had lived and whether the upload leg was ended by the server in the same second), xmux breaker trips and evictions, errors by outbound × type and by 10-minute bucket. Peak hours follow `TIMEZONE` from `/etc/cfst-ddns.env`, not the system time zone. The second argument may also be a sing-box log file (`.gz` works).

### Continuous observation (netwatch)

```bash
python3 /opt/cfst-ddns/netwatch.py report 5
python3 /opt/cfst-ddns/netwatch.py status
python3 /opt/cfst-ddns/netwatch.py sql "SELECT lt(ts), kind, ob, age FROM sb_err WHERE pk(ts) ORDER BY ts DESC LIMIT 20"
```

`cfst-ddns-netwatch.timer` runs `netwatch.py collect` every minute as the `cfst-ddns` user (so its probes bypass the TUN) and stores everything in `/var/lib/cfst-ddns/netwatch.db` (SQLite, kept `NETWATCH_DAYS`). It only observes: no speed test, no DNS change, no Telegram / Sonde. Each minute it records:

- direct TCP handshakes to each instance's live IP and the next `NETWATCH_ALT` IPs of its ranking (`NETWATCH_PINGS` each: failures, ≥900 ms = a retransmitted SYN, median latency);
- two requests through the local sing-box proxy (`NETWATCH_PROXY` → `NETWATCH_URL`) and which outbound carried them;
- sing-box's TCP connections to each live IP (`ss -ti`): count, replaced connections, retransmissions, RTT;
- host-wide TCP retransmission rate and default-interface throughput, and whether cfst was testing at that moment (those minutes are left out of probe statistics);
- sing-box errors (outbound, type, connection age), xmux breaker trips / evictions / new connections and uploads ended by the server, read incrementally from the journal of `NETWATCH_SB` (or a log file); the first run back-fills 3 days.

`report` shows per hour (peak hours marked `*`) direct loss vs. proxy failures and HTTP/2 drops, per-colo handshake loss at peak vs. off-peak, every mass drop with the probe loss, retransmission rate and throughput of that minute, a per-day peak summary, errors by outbound × type and the 15 worst minutes. `sql` runs read-only queries; `lt(ts)` / `lh(ts)` / `ld(ts)` / `pk(ts)` give local time / hour / date / peak flag.

### Change the schedule

Edit `FULL_AT`, `PEAK_HOURS`, `PEAK_EVERY` or `OFFPEAK_EVERY` in `/etc/cfst-ddns.env`; the next timer tick uses it, nothing to restart.

## 🔧 Configuration

Settings live in `/etc/cfst-ddns.env`. The full commented list is [`cfst-ddns.env.example`](cfst-ddns.env.example); the most used keys:

| Name | Required | Default | Description |
|---|---|---|---|
| `CF_API_TOKEN` | ✅ | — | Token with DNS edit on the zone |
| `CF_ZONE_ID` | ✅ | — | Zone ID |
| `CF_RECORD_NAME` | ✅ | — | Dedicated record to overwrite, e.g. `cf.example.com` |
| `INSTANCES` | ❌ | `TARGETS` | Space-separated instance names, e.g. `"cf-up cf-mix cft-down"`; unset = legacy `TARGETS` (default `cloudflare`) |
| `TIMEZONE` | ❌ | `Asia/Taipei` | Time zone for the schedule and messages |
| `FULL_AT` | ❌ | `18:30` | Daily full-scan time(s) |
| `PEAK_HOURS` / `PEAK_EVERY` / `OFFPEAK_EVERY` | ❌ | `19-24` / `30` / `120` | Peak window and check intervals (min) |
| `RANK_BY` | ❌ | `download` | `download`, `upload`, `latency` or `mixed` (both directions, weaker one ranks) |
| `MIX_DT` | ❌ | `-dt` in `CFST_ARGS` | Download seconds per IP in `mixed` |
| `PROBE_SECONDS` | ❌ | `2` | Seconds to probe directions of the current IP not measured this round; 0 = show the last value |
| `LAT_SANE` | ❌ | `2` | Median latency (ms) below which tests are treated as intercepted by a local proxy |
| `LATENCY_SPLIT` / `PICK_PER_GROUP` | ❌ | `0` / `5` | Latency split (ms) and shortlist size per group |
| `MIN_SPEED` / `SWITCH_MARGIN` / `HEALTH_RATIO` | ❌ | `0` / `20` / `70` | Target speed (MB/s), switch margin (%), health ratio (%) |
| `FLOOR_LOSS` / `DEGRADED_SWITCH_MAX` | ❌ | `0.5` / `3` | When no IP meets the targets: drop IPs above this loss rate; at most this many switches per 6 h |
| `SPEED_TOLERANCE` | ❌ | `0` | Within this % of the fastest, prefer lower loss, then lower latency |
| `FULL_MIN_GAP` | ❌ | `120` | Minutes between full scans after a failed one or a failed shortlist |
| `POOL_AT` | ❌ | — | Daily time(s) to re-test the shortlist regardless of health, e.g. `"20:00 22:00"` |
| `RETEST_PINGS` | ❌ | `0` | Latency probes per IP in checks, re-tests and full-scan candidates (`cfst -t`); 0 = cfst default 4 |
| `RETEST_ROUNDS` / `RETEST_GAP` | ❌ | `3` / `15` | Split `RETEST_PINGS` into rounds, seconds apart (long bursts get rate-limited into fake loss) |
| `SPEED_RECHECK` | ❌ | `3` | Top N and the current IP get a second speed test, best kept, when below `MIN_SPEED × (1 + SWITCH_MARGIN%)` (`mixed`: weaker direction); 0 = off |
| `HEALTH_LOSS` / `LOSS_MARGIN` | ❌ | `1` / `0.05` | Loss rate that fails a check; loss gap that wins a switch when `RANK_BY=latency` or `mixed` |
| `TRACK_DAYS` / `PROVEN_KEEP` | ❌ | `7` / `5` | Days of same-period results used for ranking; best peak IPs always re-tested |
| `MANUAL_HOLD` | ❌ | `240` | Minutes a Telegram-chosen IP is kept |
| `CFST_ARGS` | ❌ | `-tl 250` | Extra cfst flags; never `-f -o -p -dn -dd` |
| `SEEDS_DNS` / `SEEDS_URL` | ❌ | — | Seed sources |
| `API_PROXY` | ❌ | direct | Proxy for API and Telegram requests |
| `TG_BOT_TOKEN` / `TG_CHAT_ID` / `TG_NOTIFY` | ❌ | — / — / `all` | Telegram summaries (`all`, `change`, `off`) |
| `TG_NOTIFY_CHECK` | ❌ | `off` | Also send a message when a check finds the current IP healthy |
| `TG_CMD_BOT_TOKEN` | ❌ | `TG_BOT_TOKEN` | Separate bot for commands, if the main token is read elsewhere |
| `SONDE_URL` / `SONDE_TOKEN` | ❌ | — | Sonde panel reporting |
| `NETWATCH` / `NETWATCH_DAYS` | ❌ | `1` / `30` | Continuous observation on/off (applied by `update.sh`); days kept |
| `NETWATCH_PROXY` / `NETWATCH_URL` | ❌ | detected / `https://www.gstatic.com/generate_204` | Local proxy and URL for the per-minute proxy probe; empty proxy = off |
| `NETWATCH_SB` | ❌ | `sing-box` | sing-box systemd unit, or absolute log-file path; empty = don't read |
| `NETWATCH_PINGS` / `NETWATCH_ALT` | ❌ | `10` / `2` | Handshakes per IP per minute; ranking alternatives probed besides the live IP |
| `CFST_UID` | ❌ | `950` | UID of the `cfst-ddns` user, read by `install.sh` / `update.sh` |
| `<PREFIX>_XXX` | ❌ | — | Per-instance override; prefix = name in upper case, `-` → `_`. `<PREFIX>_CDN` and `<PREFIX>_RECORD_NAME` are needed for new names, e.g. `CF_UP_CDN=cloudflare` |

## 🔄 Update & Maintenance

### Update

```bash
cd /opt/scripts-de-moi
./cfst-ddns/update.sh
```

### Data & backup

Config: `/etc/cfst-ddns.env` (600). Per-instance state in `/var/lib/cfst-ddns/<instance>/`: `pool.csv` (shortlist), `top.csv` (last ranking, used by `/pool`), `state` (last runs, baseline, manual hold), `history.csv` (for `stats`), `colo.cache`, `cfst.log`. Shared per CDN in `/var/lib/cfst-ddns/.shared/<cdn>/`: `track.csv` (per-IP results for `TRACK_DAYS`; an old per-target `track.csv` is imported once and renamed `.imported`) and `scan.csv` (last full-scan latencies, reused for 30 min). netwatch: `/var/lib/cfst-ddns/netwatch.db` plus `netwatch.cursor` (journal position).

### Logs

```bash
journalctl -ft cfst-ddns --output cat
journalctl -ft cfst-ddns-bot --output cat
journalctl -t cfst-netwatch --output cat   # netwatch problems, logged once per new problem
```

The timer starts `cfst-ddns@auto` every 5 minutes; when nothing is due it exits in milliseconds, so short start/stop lines in the journal are normal.

### Uninstall

```bash
./cfst-ddns/uninstall.sh
```

Removes the timers, units (including the bot and netwatch) and `/opt/cfst-ddns`. Config, history, `netwatch.db` and the `cfst-ddns` user are kept, and the delete commands are printed. The DNS record keeps its last IP.

## 🧠 How It Works

```mermaid
flowchart LR
  T[cfst-ddns.timer<br/>every 5 min] --> A[cfst-ddns@auto]
  A -->|FULL_AT reached| F[③ full scan]
  A -->|POOL_AT reached| P
  A -->|check due| C[① check current IP]
  C -->|degraded| P[② re-test shortlist]
  P -->|nothing good| F
  H[(track.csv<br/>days of results)] -.->|medians, proven IPs| P & F
  P & F -->|beats current by SWITCH_MARGIN| D[Cloudflare DNS API]
  B[Telegram /pool<br/>button] -->|use:target| D
  C & P & F --> N[Telegram / Sonde]
```

- **Routes change over days, congestion over hours** → full latency scans once a day; frequent runs only re-check the current IP.
- **Latency limits are applied by the script, not cfst** → logs say whether an IP was unreachable or just over the limit.
- **Runs never overlap** → a `flock` makes a new round skip while one is running; each run is capped at 30 minutes.
- **Peak congestion is not a failure** → `-tl` / `-tlr` / `MIN_SPEED` are targets. When nothing meets them, the run compares against the current IP instead: only IPs above `FLOOR_LOSS` loss, unreachable or at 0 speed are dropped, and the leader must still beat the current IP by `SWITCH_MARGIN` (`LOSS_MARGIN` for loss). At most `DEGRADED_SWITCH_MAX` such switches per 6 h unless the current IP stopped working. Telegram hears about it on entry, on each switch and on recovery only.
- **One short sample is noise** → `RETEST_PINGS` runs in `RETEST_ROUNDS` spaced rounds; speeds near the target are measured twice (`SPEED_RECHECK`), and a check re-measures before calling the current IP worse.
- **A failed full scan waits before retrying** → at most one full scan per `FULL_MIN_GAP`, so a broken direct route does not turn into thousands of probes every 5 minutes. The same failure goes to Telegram once per 2 hours.
- **Re-testing never shrinks the shortlist** → IPs that are unreachable for one round stay until the next full scan.
- **One measurement is noise** → every tested IP is logged to `track.csv`; ranking uses the median latency / speed and mean loss of the last `TRACK_DAYS` days in the same period (peak or off-peak), and the `PROVEN_KEEP` best peak IPs join every re-test. An IP that is unreachable now is never picked for its history.
- **Upload legs care about loss** → with `RANK_BY=latency`, a lower loss rate (by `LOSS_MARGIN`) wins before latency is compared; `RETEST_PINGS` makes the loss rate fine enough to tell.
- **Mixed ranks by the weaker direction** → each IP's download and upload are divided by the round's best in that direction and the smaller ratio is its score, so a fast-download, slow-upload IP cannot win.
- **More instances, not more probes** → instances on one CDN reuse a full scan made by another instance in the last 30 minutes; only their own current IP, shortlist and seeds are probed again.
- **Intercepted tests never touch DNS** → if the median latency is below `LAT_SANE` (a TUN that does not exclude the user answers in ~1 ms), the run fails, names the UID to exclude and logs nothing to history.
- **Seeds must fall inside the CDN's official ranges** → a hijacked public domain cannot inject foreign IPs (unless `SEED_ALLOW_OUTSIDE=1`).
- **Messages show the edge's colo code, not the IP** → Telegram and Sonde never carry IPs or domains.

## 🔨 Development

```bash
bash cfst-ddns/tests/run.sh
```

Runs the whole flow offline with a fake cfst and a fake Cloudflare / Telegram API, no root needed; it ends with `通过 62 项，失败 0 项`. Before relying on a change, also run it once against a throw-away record and watch the journal.

## 📚 Documentation

- [docs/MANUAL.zh-CN.md](docs/MANUAL.zh-CN.md): Full Chinese manual — selection rules, seeds, upload testing, CloudFront/Fastly, troubleshooting, traffic cost.
- [cfst-ddns.env.example](cfst-ddns.env.example): Every config key with comments.
- [../AGENTS.md](../AGENTS.md): Conventions and checks for AI coding agents working on this repo.

## 🙏 Acknowledgements

- [XIU2/CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest) — the speed-test engine.

## 📄 License

No license file yet; all rights reserved by default. See the [repository README](../README.md#-license).
