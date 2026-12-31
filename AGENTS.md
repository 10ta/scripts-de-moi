# AGENTS.md

## Project overview

- scripts-de-moi: personal Debian server scripts (quota bot, CDT cost fuse, CDN IP selection, WARP upkeep, server setup, diskfree disk-space reclaimer) plus couverture, a French text-difficulty CLI. Human docs: [README.md](README.md).
- Type: collection repo (F). Sub-tools are CLI/timer scripts (A) plus one long-running bot (C).
- Runs on: Debian + systemd, as root. Stack: bash, Python 3 (cdt-guard: stdlib only; traffic-bot: venv with `python-telegram-bot[job-queue]`, `boto3`, `requests`, `oci`), `curl`, `jq`.
- The owner's interactive shell is fish; servers are administered as root.

## Commands

| Task | Command |
|---|---|
| cdt-guard tests (no deps, no network) | `python3 -m unittest discover CDT-Management/tests` |
| traffic-bot tests (needs bot deps) | `/opt/traffic-bot/venv/bin/python -m unittest discover traffic-bot/tests` |
| cfst-ddns tests (offline: fake cfst, fake Cloudflare / Telegram API; no root) | `bash cfst-ddns/tests/run.sh` |
| netwatch tests (stdlib, offline: parsers and the SQLite write path, no network) | `python3 -m unittest discover -s cfst-ddns/tests -p 'test_*.py'` |
| couverture tests (stdlib, offline) | `python3 -m unittest discover couverture/tests` |
| couverture data rebuild (needs Lexique383.txt, wordfreq `large_fr.msgpack.gz`, `msgpack`) | `python3 couverture/build_data.py Lexique383.txt large_fr.msgpack.gz` |
| diskfree tests (offline: fake HOME, `/proc`, `/var`; stubbed pnpm / apt-get / journalctl) | `bash diskfree/tests/run.sh` |
| Syntax-check shell | `bash -n brutal-cn.sh cfst-ddns/cfst-ddns.sh warp-keeper/warp-keeper.sh upsing.sh debian-init.sh diskfree/diskfree.sh */install.sh */update.sh` |
| Syntax-check Python | `python3 -m py_compile traffic-bot/bot.py CDT-Management/cdt_guard.py couverture/couverture.py couverture/build_data.py cfst-ddns/netwatch.py` |
| Deploy on a server | `cd /opt/scripts-de-moi && git am -3 *.patch && rm *.patch && git push && ./update.sh` |
| Deployed vs repo versions | `./update.sh --status` |

No test venv? `python3 -m venv /tmp/v && /tmp/v/bin/pip install "python-telegram-bot[job-queue]" boto3 requests oci`.

## Repository map

- `traffic-bot/bot.py` — the whole bot. One `get_<provider>_data()` per source returns a `Section`; `PROVIDERS` lists them; `collect_sections()` runs them in threads with `PROVIDER_TIMEOUT_SEC`; `evaluate_alerts()` dedups alerts; `sonde_report()` builds the panel payload. Reports go out as Telegram rich messages: each provider fills `Section.rich` (`Rich` blocks) and `Metric.table/short/reset`; `build_rich()` renders them and `send_report()` falls back to plain text (`rich_plain()`) when `sendRichMessage` fails. Alerts are ordinary HTML messages. The env template lives inside `traffic-bot/install.sh` (`write_env`).
- `CDT-Management/cdt_guard.py` — `check()` is the fuse logic; `rpc()` signs Aliyun RPC calls; `get_komari()` / `komari_track()` read Komari and keep the CDT-anchored real-time estimate; `cdt_lag_min()` estimates how far CDT trails; `apply_request()` takes traffic-bot's `/cdt hold|release`; `sonde_due()` throttles Sonde. `init.sh` installs and configures (`init.sh komari` for Komari only).
- `cfst-ddns/cfst-ddns.sh` — `do_check` / `do_pool` / `do_full` are the three levels; `select_and_update` decides and writes DNS; `notify` / `sonde_report` format output; `do_use` and `run_bot` / `bot_*` are the Telegram switch. `cfst-ddns/tools/peak-report.sh` is a read-only peak-hour report (track.csv by colo, cfst-ddns journal events; journal shown in the env `TIMEZONE`; sing-box errors are in `netwatch.py report`), run from the repo clone and not installed; its awk must stay mawk-compatible (no `asorti`, no `{m,n}`).
- `cfst-ddns/netwatch.py` — continuous observation (stdlib only). `collect()` runs every minute from `cfst-ddns-netwatch.timer`: `targets()` (live IP + `top.csv` alternatives) → `tcp_ping`, `e2e_once` (through `NETWATCH_PROXY`), `parse_ss` / `sock_delta`, `/proc` counters, `SbParser` over the sing-box journal (`read_journal`, cursor file) or log file; one transaction into `/var/lib/cfst-ddns/netwatch.db`. `report()` / `status()` / `sql()` open the DB read-only and register `lt` / `lh` / `ld` / `pk`.
- `warp-keeper/warp-keeper.sh` — `cmd_check` is the self-healing ladder; `build_fragment` writes the sing-box JSON.
- `brutal-cn.sh` — config constants at the top; embedded Python (`PY_HELPER`) builds the add/delete plan.
- `couverture/couverture.py` — `analyse()` counts known tokens; `vcita_known()` reads a VCita export; `vocab_test()` is the one-key test (keys `.` / `,` / Backspace / `q`, pseudo-word correction, saves `~/.local/state/couverture/niveau.json`, which `main()` uses as default `--top`). `build_data.py` regenerates `rank_fr.tsv.gz`, `form2lemma.json.gz`, `pseudo.txt`. Not installed; not in `update.sh` / `uninstall.sh`.
- `diskfree/diskfree.sh` — `RULES` lists the items; each `scan_<id>` fills `R_LEVEL` (safe / regen / ask / info), `R_BYTES`, `R_DESC`, `R_PATHS`; an optional `act_<id>` replaces plain `rm_path`. `report()` is read-only; `clean_one()` re-scans before deleting. `DISKFREE_SYS` / `DISKFREE_PROC` redirect `/var` and `/proc` for tests. Not installed; not in `update.sh` / `uninstall.sh`.
- `update.sh`, `uninstall.sh` (root) — iterate over installed tools. `docs/` — pages for the root-level scripts.

## Conventions

- User-facing text (logs, Telegram, prompts, comments) is Chinese; README.md / AGENTS.md are English with `README.zh-CN.md` mirrors. Exception: couverture's output and comments are French (part of the owner's French-learning routine).
- Commit messages: Chinese, first line `<tool>：<what changed>`, body as bullet list.
- Changes are delivered to the owner as `git format-patch` files, applied with `git am -3`.
- Shell commands in docs must run unchanged in fish: no `$(…)` in command position, no `<(…)`, no heredocs, no `export A=1 B=2`; wrap bash-only snippets in `bash -c '…'`. Don't prefix with `sudo`.
- Every installer is idempotent and never overwrites an existing `/etc/<tool>.env`.
- The block between `==== 公共部分 v2` and `==== 公共部分结束` is identical in every `*/update.sh` (and in the owner's other repos). Change it in all copies or not at all.

## Architecture & invariants

- **No IPs, domains or URLs in Telegram or Sonde output.** Each tool has its own scrub (`scrub()` in bot.py and the shell tools, `_redact()` in cdt_guard.py); keep the IPv4, IPv6, URL and domain patterns in sync (bot.py's IPv6 pattern is stricter on purpose: its reports contain `HH:MM:SS` times). Only exception: warp-keeper shows the WARP exit IP in Telegram (not in Sonde).
- **cdt-guard is fail-safe.** A failed query means no action; a reading is never treated as 0 on error; the traffic fuse lifts only when `bill_cycle()` differs from `lock_cycle` **and** usage < release; stop/start/security-group calls use `ecs_once()` (no retry).
- **cdt-guard usage = max(CDT, Komari estimate).** CDT's API lags by hours, so Komari may only raise the reading: a Komari failure falls back to CDT and must never release a fuse or start the instance. The estimate (`komari_track`) must stay a lower bound: `max(previous + delta, CDT)` — add the delta before taking the max with CDT. Never use the agent's raw `totalUp` as a monthly value (first reading starts from CDT); in a new month don't anchor to CDT until it drops below last month's final reading; skip deltas above `bw_out × elapsed`. Rate uses `komari.real` (pure deltas), never the anchored estimate.
- **Keep-alive waits `KEEPALIVE_GRACE_MIN` after a stop it did not cause** (warns once), except right after a fuse lifts. traffic-bot may only write the hold/release request file; it never gets an Aliyun key or stop/start power.
- **cdt-guard must finish within `TimeoutStartSec=300`**: two queries ≈ 65 s each worst case, bill query skipped past `QUERY_BUDGET`.
- **traffic-bot never calls paid AWS APIs**: CloudWatch `GetMetricStatistics` / `ListMetrics` only — never `GetMetricData` or Cost Explorer.
- **CPU P90 metrics use `notify=False`**: they fluctuate around the limit; only 24 h breaches and killed calls alert.
- **Sonde runs on Cloudflare D1** (owner-confirmed). Budget writes: cdt-guard reports on change + 15 min heartbeat; traffic-bot once per alert round. Don't add per-minute reporters.
- warp-keeper must `sing-box check` before every reload and keep `fragment.prev` for rollback. Temp files in the sing-box config dir must not end in `.json`.
- warp-keeper instances (`-i <name>`): env `/etc/warp-keeper-<name>.env`, state `/var/lib/warp-keeper-<name>/`, fragment fixed to `00-warp-keeper-<name>.json`, units `warp-keeper@.service/.timer`. All instances share `/run/warp-keeper.lock` (they reload the same sing-box). An instance may never share WARP_NAME / WARP_TAG / LOCAL_PORT with the main one (`inst_guard`).
- warp-keeper `SYSTEM_IFACE` endpoints need an IP peer (domain peers start after inbounds, so `bind_interface` inbounds would fail), and `remove` / interface renames refuse while another config file binds the interface (`iface_change_guard`): a missing interface stops sing-box from starting.
- cfst-ddns: speed tests must go direct (service user UID = `CFST_UID` in `/etc/cfst-ddns.env`, default 950, must be in sing-box TUN `exclude_uid`); API calls may use `API_PROXY`. `install.sh` creates / `usermod`s the user to that UID and only warns about the sing-box config, never edits it. `lat_filter` fails the run (no DNS change, no history) when the median latency is below `LAT_SANE` — that is what an intercepted test looks like.
- cfst-ddns instances: `INSTANCES` (fallback `TARGETS`) lists instance names; `load_target` resolves `<PREFIX>_KEY` > `preset(<cdn>, KEY)` > global, where `<cdn>` = `<PREFIX>_CDN` (`cdn_of`). `RECORD_NAME` is never inherited by an instance not named `cloudflare`. State is per instance (`$STATE_DIRECTORY/<instance>`); `$SHARED` = `$STATE_DIRECTORY/.shared/<cdn>` holds the shared `track.csv` and `scan.csv` (`shared_scan` reuses another instance's full scan for `SHARE_TTL`). All instances run sequentially inside one unit, so their total must fit `RuntimeMaxSec=30min`.
- cfst-ddns: at most one full scan per `FULL_MIN_GAP`, including when there is no shortlist yet (`full_due`); a broken route must never turn into a full scan every timer tick. Shortlist re-tests keep members that failed latency (`keep_pool_members`); only `do_full` rebuilds `pool.csv`.
- cfst-ddns: `-tl` / `-tlr` / `MIN_SPEED` are targets, not pass/fail. When nothing meets them (`LAT_RELAXED` or the pick is below `MIN_SPEED`), `select_and_update` sets `DEGRADED`: only IPs above `FLOOR_LOSS`, unreachable or at speed 0 are dropped, the leader must still beat the current IP by `SWITCH_MARGIN` / `LOSS_MARGIN`, at most `DEGRADED_SWITCH_MAX` switches per 6 h while the current IP still works, and it is never a failure. A degraded pool escalates to full only when `full_gap_ok`. Telegram is muted for unchanged degraded rounds (`DEG_REPEAT`); entry, switches and recovery (`RECOVERED`) are sent. All-zero speed still fails.
- cfst-ddns: `RETEST_PINGS` runs through `ping_rounds` (`RETEST_ROUNDS` rounds, `RETEST_GAP` s apart, merged by sent/received); `speed_recheck` re-measures top `SPEED_RECHECK` + current below `RECHECK_BELOW` and keeps the max (`mixed`: judged on the weaker direction, each direction keeps its own max). In download mode cfst re-pings during the download test, so `result.csv` loss comes from that 4-probe pass, not from `ping_rounds`.
- cfst-ddns: `$TRACK` (schema `ts,peak,ip,lat,loss,dl,ul`) holds every measurement (`track_add`, `probe_current`); `track_smooth` rewrites `result.csv` with same-period medians (col 8 = samples) before sorting, but never for an IP unreachable / zero-speed this round. `result.csv` col 6 = the ranked speed (download or upload); in `mixed` col 6 = download, col 9 = upload, col 10 = weakest-direction score (`mix_score`). `RANK_BY=latency` compares loss (`LOSS_MARGIN`) before latency. `top.csv` (`IP,colo,lat,loss,speed,src,n,dl,ul`) is the ranking snapshot that `/pool` and `use:` read; its first line carries a timestamp that buttons must match.
- cfst-ddns: every message and Sonde report must carry the live record's latency / loss / dl / ul (`cur_collect` in `finish`, `cur_line`, `data.current` with `*_age`), including failures that keep the current IP. Values not measured this round come from a `PROBE_SECONDS` probe or the shared history with their age; `finish` must never `die`, so the probe calls cfst directly.
- cfst-ddns bot (`cfst-ddns.sh bot`, `cfst-ddns-bot.service`): obeys only `TG_CHAT_ID`, never shows IPs, switches via `cfst-ddns.sh use:<instance>` (same lock as tests; exit 75 = busy). A manual pick (`MANUAL_IP`/`MANUAL_UNTIL` in `state`) is kept by `select_and_update` while it still works. Failures in `use` mode are answered by the bot, not by `notify` / Sonde.
- cfst-ddns netwatch only observes: no speed test, DNS write, Telegram or Sonde. It runs as the `cfst-ddns` user (direct probes bypass the TUN via `exclude_uid`; journal via `SupplementaryGroups=systemd-journal`) and must finish a normal round well inside 60 s (pings ≤ 20 per IP, threads joined after 50 s). `install.sh` enables its timer on every run unless `NETWATCH=0`, and appends `NETWATCH_PROXY` only when the key is absent. The journal cursor moves only after the DB commit; without a cursor (first run, invalid cursor, or a read cut off after `READ_BUDGET` s during the 3-day back-fill) it resumes from `sb_last_ts`, so events are never inserted twice.
- Telegram messages from warp-keeper and cfst-ddns (`notify`, `send_summary`) are rich messages (`sendRichMessage`, `skip_entity_detection`); on failure they resend the same content as plain text (`rich_plain`). The cfst bot (`/pool`, buttons) still uses `sendMessage`.
- cfst-ddns: tokens reach `curl` through `-K -` on stdin (`cf`, `tg_send`, `tg_rich`, `sonde_report`, `bot_api`), never on the command line; the test suite fails if a token shows up in argv. The same failure reason is sent to Telegram at most once per `FAIL_QUIET` (2 h).

## Do not

- Do not commit secrets; config goes in `/etc/<tool>.env` (templates: `*.env.example`, `traffic-bot/install.sh`).
- Do not add backward-compatibility shims for old env names or old file layouts; the owner redeploys from the latest repo.
- Do not make cdt-guard release a fuse, start an instance or retry a stop on uncertain data.
- Do not reload or restart sing-box from anything except warp-keeper's existing paths and `upsing.sh`.
- Do not break the `00-` fragment naming or the `-C` config-dir assumption in warp-keeper.

## Config & secrets

- Each tool reads `/etc/<tool>.env` (brutal-cn and debian-init: constants at the top of the script). Full tables: each tool's README → Configuration.
- Tests need no secrets: cdt-guard tests use a fake API via `ALI_ENDPOINT_OVERRIDE`; bot tests mock `requests` and providers.

## Deployment & environments

- Servers clone the repo to `/opt/scripts-de-moi` and run `./update.sh`, which updates each tool whose program file and env both exist.
- traffic-bot and cdt-guard share one machine (the bot reads `/var/lib/cdt-guard/state.json`); cfst-ddns runs on a home Debian box; warp-keeper runs on the overseas VPS with sing-box.
- Rollback: `git revert <sha>` and `./update.sh`.

## Before you finish

- [ ] All test suites pass (cdt-guard, traffic-bot, cfst-ddns, netwatch, couverture, diskfree); `bash -n` and `py_compile` are clean.
- [ ] Docs synced: changed a command, config key, default or behavior → update the tool's `README.md` **and** `README.zh-CN.md`, its `docs/MANUAL.zh-CN.md`, the env template, and this file if an invariant moved.
- [ ] New env key → add it to the env template (`*.env.example` or `install.sh`) and the README config table.
- [ ] Output still scrubbed (no IP / domain / URL in Telegram or Sonde).
- [ ] A fact you could not verify goes into the README table "Environment facts and open questions".

## Gotchas

- `asyncio.run()` waits for leftover executor threads on exit; time async code inside the loop in tests.
- `scrub()`'s IPv6 pattern in the shell tools and cdt-guard also matches `h:m:s` times with two colons; keep `HH:MM` in messages.
- `CDT-Management/update.sh` and the other tools' `update.sh` are executable; root `update.sh` calls them via `bash` anyway.
- GitHub's API and most websites are unreachable from sandboxed agents; `upsing.sh` can only be tested with a stubbed releases file.
