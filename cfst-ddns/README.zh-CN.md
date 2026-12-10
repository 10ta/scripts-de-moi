# cfst-ddns

[English](README.md) · **简体中文**

从你自己的线路找出最快的 Cloudflare（或 CloudFront / Fastly）节点 IP，并让一条 DNS 记录始终指向它。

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
*晚高峰巡检发现当前 IP 变差，复测榜单后换了 IP。*

## 目录

- [为什么是 cfst-ddns？](#-为什么是-cfst-ddns)
- [亮点](#-亮点)
- [快速开始](#-快速开始)
- [安装](#-安装)
- [使用](#-使用)
- [配置](#-配置)
- [更新与维护](#-更新与维护)
- [工作原理](#-工作原理)
- [开发](#-开发)
- [文档地图](#-文档地图)
- [致谢](#-致谢)
- [许可](#-许可)

## 💡 为什么是 cfst-ddns？

哪个 CDN 节点 IP 快，取决于你所在运营商的路由和时段，上午最好的 IP 到晚上九点往往就堵了。cfst-ddns 在你线路上的一台机器上定时运行 [CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest)，通过 Cloudflare API 把胜出的 IP 写进一条灰云记录。

- ✅ 适用：家里一台 Debian，为代理或挂在 Cloudflare / CloudFront 后面的自建站点选优选 IP。
- ❌ 不适用：开了代理（橙云）的记录；或者测速必须在客户端以外的线路上进行。

## ✨ 亮点

- **三级流程**：平时只巡检当前 IP；变差了才复测榜单；每天晚高峰前做一次全量扫描。
- **按时段调度**：晚高峰每 30 分钟巡检一次，其余时间每 2 小时；还可以在高峰中段定时复测（`POOL_AT`）。
- **跨天积累**：排名用近几天同一时段的中位数，晚高峰表现最好的几个 IP 每次复测都在。
- **按下载、上传、延迟或双向选**：由 `RANK_BY` 决定（只看延迟时先比丢包，mixed 比短板）；新 IP 要比当前的好 `SWITCH_MARGIN` 才替换，没有结果或 API 报错时一律不动解析。
- **种子**：公共优选域名和网页里的 IP 会在你的线路上重测，并和官方扫描对比（`stats`）。
- **实例**：`INSTANCES` 里每个实例自己定测哪个 CDN、按什么选、改哪条记录，各有榜单和时间表；同一个 CDN 的实例共用历史和全量扫描。内置 CloudFront、Fastly 的官方 IP 列表。
- **当前 IP 每次都报**：简报和 Sonde 每次都带当前解析 IP 的延迟、丢包、下载、上传，本轮没测的项标出是多久前测的。
- **Telegram 切换**：`/pool` 列出各目标的榜单和按钮，点一下就切过去，并保留 `MANUAL_HOLD` 分钟。

## 🚀 快速开始

需要带 systemd 的 Debian、`curl` 和 `jq`，以 root 运行。先用 **Edit zone DNS** 模板创建一个只限这一个域名的 Cloudflare API Token。

```bash
git clone https://github.com/10ta/scripts-de-moi.git /opt/scripts-de-moi
cd /opt/scripts-de-moi/cfst-ddns
./install.sh
nano /etc/cfst-ddns.env
systemctl start cfst-ddns@full
```

填好 `CF_API_TOKEN`、`CF_ZONE_ID` 和 `CF_RECORD_NAME`，然后手动跑一次全量扫描。用 `journalctl -ft cfst-ddns --output cat` 跟踪，最后会看到 `已更新 <记录> (A): … -> …` 或 `解析保持 …`。然后启用定时：`systemctl enable --now cfst-ddns.timer`。

## 📦 安装

### 前置要求

| 组件 | 版本 | 说明 |
|---|---|---|
| 带 systemd 的 Debian | — | `flock` 属于 util-linux |
| `curl`、`jq` | — | 没有的话 `install.sh` 会装 |
| CloudflareSpeedTest | 最新 release | 首次安装时 `install.sh` 下载 |
| Cloudflare API Token | — | **Edit zone DNS**，只给一个域名；绝不用 Global API Key |

### `install.sh` 会改动什么

- 创建用户 `cfst-ddns`，UID 固定：首次安装时询问（默认 950），记进 env 的 `CFST_UID`；之后每次运行都按它修正用户。
- sing-box TUN 的 `exclude_uid` 没包含这个 UID 时给出警告（不改 sing-box 配置）。
- 把 `cfst` 和脚本装到 `/opt/cfst-ddns/`，单元文件装到 `/etc/systemd/system/`。
- 只在首次安装时把 `cfst-ddns.env.example` 复制成 `/etc/cfst-ddns.env`。
- 启用 `cfst-ddns-netwatch.timer`（常态观测，见下文），env 里写了 `NETWATCH=0` 时停掉；env 里还没有 `NETWATCH_PROXY` 时，找 sing-box 里第一个监听 `127.x`、没被路由规则按入站单独指定去向的 `mixed` / `socks` 入站，追加进 env。
- GitHub 下载慢时设 `GH_PROXY=https://<你的镜像>/`；`UPDATE_CFST=1` 会重新下载 cfst。

### 配合 sing-box TUN

测速必须直连。在 TUN 里排除这个服务用户，API 和 Telegram 请求走本机代理：

```json
{ "type": "tun", "auto_route": true, "exclude_uid": [950] }
```

```bash
API_PROXY=socks5h://127.0.0.1:2080
```

详见[手册 · 配合 sing-box TUN](docs/MANUAL.zh-CN.md#3-配合-sing-box-tun)。

## 🧭 使用

### 立即跑某一级

```bash
systemctl start cfst-ddns@check
systemctl start cfst-ddns@pool
systemctl start cfst-ddns@full:cloudfront
```

`start` 会立即返回，进度看 `journalctl -ft cfst-ddns --output cat`。后面加 `:<目标>` 只跑这一个目标。

### 用 Telegram 切换

```bash
systemctl enable --now cfst-ddns-bot
```

然后给 bot 发 `/pool`：每个目标一条消息，列出排名、机房、延迟、丢包、速度和样本数，每个排名一个按钮。点按钮就切过去，保留 `MANUAL_HOLD` 分钟（240），期间只要它还能用就不会被自动换走；`/use cloudfront 2` 用文字做同样的事，`/auto` 恢复自动。只认 `TG_CHAT_ID` 这个会话。

> [!WARNING]
> bot 用 `getUpdates` 收消息。同一个 bot token 如果已经有别的程序在收消息、或者设了 webhook，两边都会 409 报错：给命令单独建一个 bot，填 `TG_CMD_BOT_TOKEN`。

### 对比种子和官方扫描

```bash
/opt/cfst-ddns/cfst-ddns.sh stats:30
```

按目标、按晚高峰 / 非高峰，打印最近 30 天官方扫描和种子的平均最佳成绩。

### 排查晚高峰断线

```bash
bash /opt/scripts-de-moi/cfst-ddns/tools/peak-report.sh 5 sing-box
```

只读。汇总最近 5 天晚高峰：各机房的延迟 / 丢包 / 速度（来自 `track.csv`）、cfst-ddns 每天的健康 / 变差 / 降级 / 切换 / 失败次数，以及 sing-box 的错误：集体断线（同一秒 ≥5 条 HTTP/2 流一起断，即复用的 xhttp/xmux 底层连接坏了；附这些流已存活多久、同一秒上行是否也被服务端结束）、xmux 熔断和剔除、按出站 × 类型和 10 分钟分桶的错误数。晚高峰按 `/etc/cfst-ddns.env` 的 `TIMEZONE` 算，不看系统时区。第二个参数也可以是 sing-box 的日志文件（支持 `.gz`）。

### 常态观测（netwatch）

```bash
python3 /opt/cfst-ddns/netwatch.py report 5
python3 /opt/cfst-ddns/netwatch.py status
python3 /opt/cfst-ddns/netwatch.py sql "SELECT lt(ts), kind, ob, age FROM sb_err WHERE pk(ts) ORDER BY ts DESC LIMIT 20"
```

`cfst-ddns-netwatch.timer` 每分钟以 `cfst-ddns` 用户运行一次 `netwatch.py collect`（直连探测不经过 TUN），数据存进 `/var/lib/cfst-ddns/netwatch.db`（SQLite，保留 `NETWATCH_DAYS` 天）。只观测：不测速、不改 DNS、不发 Telegram / Sonde。每分钟记下：

- 直连 TCP 握手：每个实例当前的 IP 和榜单前 `NETWATCH_ALT` 名备选，各 `NETWATCH_PINGS` 次（失败数、≥900 ms = SYN 重传过、延迟中位数）；
- 经本机 sing-box 代理（`NETWATCH_PROXY` → `NETWATCH_URL`）的两次请求，以及走的哪个出站；
- sing-box 连到各实例当前 IP 的 TCP 连接（`ss -ti`）：条数、被替换的连接、重传、RTT；
- 本机 TCP 重传率、默认网卡收发速率，以及当时 cfst 是否在测速（这些分钟不计入探测统计）；
- sing-box 的错误（出站、类型、连接存活时长）、xmux 熔断 / 剔除 / 新建连接、上行被服务端结束：增量读 `NETWATCH_SB` 的 journal（或日志文件），第一次运行补读 3 天。

`report` 输出：按小时（晚高峰标 `*`）对比直连丢包和代理失败、H2 断流；各机房晚高峰 / 非高峰的握手丢包；每次集体断线和那一分钟的探测丢包、重传率、流量；每天晚高峰汇总；按出站 × 类型的错误；最差的 15 分钟。`sql` 做只读查询，`lt(ts)` / `lh(ts)` / `ld(ts)` / `pk(ts)` 换成本地时间 / 小时 / 日期 / 是否晚高峰。

### 改时间表

改 `/etc/cfst-ddns.env` 里的 `FULL_AT`、`PEAK_HOURS`、`PEAK_EVERY` 或 `OFFPEAK_EVERY`，下一次触发就生效，不用重启。

## 🔧 配置

配置在 `/etc/cfst-ddns.env`。带注释的完整列表见 [`cfst-ddns.env.example`](cfst-ddns.env.example)，常用的几项：

| 名称 | 必填 | 默认值 | 说明 |
|---|---|---|---|
| `CF_API_TOKEN` | ✅ | — | 有这个域名 DNS 编辑权限的 Token |
| `CF_ZONE_ID` | ✅ | — | Zone ID |
| `CF_RECORD_NAME` | ✅ | — | 专用的、会被反复覆盖的记录，如 `cf.example.com` |
| `INSTANCES` | ❌ | `TARGETS` | 空格分隔的实例名，如 `"cf-up cf-mix cft-down"`；不写 = 旧写法 `TARGETS`（默认 `cloudflare`） |
| `TIMEZONE` | ❌ | `Asia/Taipei` | 时间表和消息用的时区 |
| `FULL_AT` | ❌ | `18:30` | 每天全量扫描的时间 |
| `PEAK_HOURS` / `PEAK_EVERY` / `OFFPEAK_EVERY` | ❌ | `19-24` / `30` / `120` | 晚高峰时段和巡检间隔（分钟） |
| `RANK_BY` | ❌ | `download` | `download`、`upload`、`latency` 或 `mixed`（上下行都测，按短板选） |
| `MIX_DT` | ❌ | `CFST_ARGS` 里的 `-dt` | `mixed` 时每个 IP 下载测几秒 |
| `PROBE_SECONDS` | ❌ | `2` | 当前 IP 本轮没测的方向补测几秒；0 = 显示上次的值 |
| `LAT_SANE` | ❌ | `2` | 延迟中位数（ms）低于它就判定测速被本机代理接管 |
| `LATENCY_SPLIT` / `PICK_PER_GROUP` | ❌ | `0` / `5` | 延迟分段界限（ms）和每段榜单大小 |
| `MIN_SPEED` / `SWITCH_MARGIN` / `HEALTH_RATIO` | ❌ | `0` / `20` / `70` | 达标速度（MB/s）、切换门槛（%）、健康比例（%） |
| `FLOOR_LOSS` / `DEGRADED_SWITCH_MAX` | ❌ | `0.5` / `3` | 没有 IP 达标时：丢包超过多少的不要；6 小时内最多因此切换几次 |
| `SPEED_TOLERANCE` | ❌ | `0` | 速度在最快的这个百分比以内时，先比丢包、再比延迟 |
| `FULL_MIN_GAP` | ❌ | `120` | 全量扫描失败、榜单全不达标后，至少隔这么多分钟才再全量扫描 |
| `POOL_AT` | ❌ | — | 每天几点不管健不健康都复测一次榜单，如 `"20:00 22:00"` |
| `RETEST_PINGS` | ❌ | `0` | 巡检、复测、全量候选每个 IP 测几次延迟（`cfst -t`）；0 = cfst 默认 4 次 |
| `RETEST_ROUNDS` / `RETEST_GAP` | ❌ | `3` / `15` | `RETEST_PINGS` 分几轮测、每轮隔几秒（连续握手太多会被限速，测出假丢包） |
| `SPEED_RECHECK` | ❌ | `3` | 前几名和当前 IP 的速度低于 `MIN_SPEED × (1 + SWITCH_MARGIN%)` 时再测一次、取较好的（`mixed` 看较慢的方向）；0 = 不复测 |
| `HEALTH_LOSS` / `LOSS_MARGIN` | ❌ | `1` / `0.05` | 巡检时丢包率超过多少算变差；`latency` / `mixed` 时丢包率低多少就切换 |
| `TRACK_DAYS` / `PROVEN_KEEP` | ❌ | `7` / `5` | 排名用近几天同一时段的结果；晚高峰最好的几个 IP 每次都复测 |
| `MANUAL_HOLD` | ❌ | `240` | Telegram 手动切换后保留多少分钟 |
| `CFST_ARGS` | ❌ | `-tl 250` | 额外的 cfst 参数；不要写 `-f -o -p -dn -dd` |
| `SEEDS_DNS` / `SEEDS_URL` | ❌ | — | 种子来源 |
| `API_PROXY` | ❌ | 直连 | API 和 Telegram 请求用的代理 |
| `TG_BOT_TOKEN` / `TG_CHAT_ID` / `TG_NOTIFY` | ❌ | — / — / `all` | Telegram 简报（`all`、`change`、`off`） |
| `TG_NOTIFY_CHECK` | ❌ | `off` | 巡检发现当前 IP 健康时也发一条 |
| `TG_CMD_BOT_TOKEN` | ❌ | `TG_BOT_TOKEN` | 命令单独用一个 bot（主 bot 的 token 已被别的程序收消息时） |
| `SONDE_URL` / `SONDE_TOKEN` | ❌ | — | 上报 Sonde 面板 |
| `NETWATCH` / `NETWATCH_DAYS` | ❌ | `1` / `30` | 常态观测开关（`update.sh` 时生效）；保留天数 |
| `NETWATCH_PROXY` / `NETWATCH_URL` | ❌ | 自动找 / `https://www.gstatic.com/generate_204` | 每分钟代理探测用的本机代理和地址；代理留空 = 不探测 |
| `NETWATCH_SB` | ❌ | `sing-box` | sing-box 的 systemd 单元，或日志文件绝对路径；留空 = 不读 |
| `NETWATCH_PINGS` / `NETWATCH_ALT` | ❌ | `10` / `2` | 每个 IP 每分钟握手次数；除当前 IP 外探测榜单前几名 |
| `CFST_UID` | ❌ | `950` | 用户 `cfst-ddns` 的 UID，由 `install.sh` / `update.sh` 读取 |
| `<前缀>_XXX` | ❌ | — | 按实例覆盖；前缀 = 实例名大写、`-` 换成 `_`。新起的实例名要写 `<前缀>_CDN` 和 `<前缀>_RECORD_NAME`，如 `CF_UP_CDN=cloudflare` |

## 🔄 更新与维护

### 更新

```bash
cd /opt/scripts-de-moi
./cfst-ddns/update.sh
```

### 数据与备份

配置：`/etc/cfst-ddns.env`（600）。每个实例的状态在 `/var/lib/cfst-ddns/<实例>/`：`pool.csv`（榜单）、`top.csv`（最近一次排名，`/pool` 用）、`state`（上次运行时间、基准、手动保留）、`history.csv`（`stats` 用）、`colo.cache`、`cfst.log`。同一个 CDN 共用的在 `/var/lib/cfst-ddns/.shared/<cdn>/`：`track.csv`（每个 IP 近 `TRACK_DAYS` 天的测量；旧版每个目标一份的 `track.csv` 会导入一次，改名为 `.imported`）、`scan.csv`（最近一次全量扫描的延迟，30 分钟内共用）。netwatch：`/var/lib/cfst-ddns/netwatch.db` 和 `netwatch.cursor`（journal 读到哪里）。

### 日志

```bash
journalctl -ft cfst-ddns --output cat
journalctl -ft cfst-ddns-bot --output cat
journalctl -t cfst-netwatch --output cat   # netwatch 的问题，同一个问题只记一次
```

定时器每 5 分钟启动一次 `cfst-ddns@auto`；没到时间时几毫秒就退出，所以 journal 里有很短的启动 / 结束记录是正常的。

### 卸载

```bash
./cfst-ddns/uninstall.sh
```

删除定时器、单元（包括 bot 和 netwatch）和 `/opt/cfst-ddns`。配置、历史、`netwatch.db` 和 `cfst-ddns` 用户保留，并打印删除命令。DNS 记录停在最后一次的 IP。

## 🧠 工作原理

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

- **路由几天才变，拥堵按小时变** → 全量延迟扫描一天一次；频繁运行的只是巡检当前 IP。
- **延迟限制由脚本筛，不交给 cfst** → 日志能说清楚一个 IP 是连不上还是超出限制。
- **两轮不会重叠** → `flock` 让新的一轮在上一轮没结束时直接跳过；每次运行最长 30 分钟。
- **晚高峰整体变差不算失败** → `-tl` / `-tlr` / `MIN_SPEED` 是达标线。一个都不达标时改成和当前 IP 比：只去掉丢包超过 `FLOOR_LOSS`、连不上、速度为 0 的，第一名仍要比当前好出 `SWITCH_MARGIN`（丢包看 `LOSS_MARGIN`）才换。当前 IP 还能用时，6 小时内最多这样切换 `DEGRADED_SWITCH_MAX` 次。Telegram 只在进入降级、每次切换和恢复时通知。
- **短时间的一次采样不算数** → `RETEST_PINGS` 分 `RETEST_ROUNDS` 轮、隔开测；门槛附近的速度测两次（`SPEED_RECHECK`）；巡检判定变差前先再测一次。
- **全量扫描失败后不马上重试** → 每 `FULL_MIN_GAP` 最多全量扫描一次，直连坏了也不会每 5 分钟探测几千个 IP。同样的失败 2 小时内只发一次 Telegram。
- **复测不会让榜单变少** → 某一轮暂时连不上的 IP 留在榜单里，到下次全量扫描再重建。
- **一次测量不算数** → 测过的每个 IP 都记进 `track.csv`；排名用近 `TRACK_DAYS` 天同一时段（晚高峰 / 非高峰）的延迟、速度中位数和平均丢包，晚高峰最好的 `PROVEN_KEEP` 个 IP 每次复测都在。现在连不上的 IP，历史再好也不选。
- **上行看丢包** → `RANK_BY=latency` 时先比丢包（低 `LOSS_MARGIN` 以上就赢），再比延迟；`RETEST_PINGS` 让丢包率细到分得清。
- **mixed 比短板** → 每个 IP 的下载、上传各除以本轮该方向的最高值，较小的那个比例就是它的分数，下载快、上传慢的赢不了。
- **多一个实例不多一倍探测** → 同一个 CDN 的实例沿用另一个实例 30 分钟内做的全量扫描，只重测自己的当前 IP、榜单和种子。
- **测速被接管时不动 DNS** → 延迟中位数低于 `LAT_SANE`（TUN 没放行这个用户时约 1ms）就判定失败，写明要放行的 UID，不记历史。
- **种子必须落在该 CDN 的官方网段内** → 被劫持的公共域名混不进别的 IP（除非 `SEED_ALLOW_OUTSIDE=1`）。
- **消息里写机房代码，不写 IP** → Telegram 和 Sonde 里不会出现 IP 和域名。

## 🔨 开发

```bash
bash cfst-ddns/tests/run.sh
```

用假的 cfst 和假的 Cloudflare / Telegram API 离线跑完整流程，不需要 root；最后输出 `通过 62 项，失败 0 项`。正式使用改动之前，再用一条临时记录真实跑一次，看 journal 确认。

## 📚 文档地图

- [docs/MANUAL.zh-CN.md](docs/MANUAL.zh-CN.md)：完整中文手册——选 IP 规则、种子、上传测速、CloudFront / Fastly、排错、流量消耗。
- [cfst-ddns.env.example](cfst-ddns.env.example)：全部配置项和注释。
- [../AGENTS.md](../AGENTS.md)：给 AI 编码代理的约定和检查清单。

## 🙏 致谢

- [XIU2/CloudflareSpeedTest](https://github.com/XIU2/CloudflareSpeedTest)：测速引擎。

## 📄 许可

还没有许可证文件，默认保留所有权利。见[仓库 README](../README.zh-CN.md#-许可)。
