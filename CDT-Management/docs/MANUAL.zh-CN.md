# CDT-Management

> 详细手册（中文）。概览、快速开始和配置速查见 [README.zh-CN.md](../README.zh-CN.md) · [English README](../README.md)

阿里云 CDT 流量熔断 + ECS 保活。不需要 Docker，也不需要安装阿里云 SDK，只用 Python 标准库和 systemd timer。

- **流量熔断**：本月 CDT 流量达到阈值（默认 199GB）后，自动关机，或者在安全组里封禁入站。
- **实时流量（Komari，推荐）**：CDT 接口的数据会滞后好几个小时。配上 Komari 后，按「CDT + 此后 agent 报的上行」的实时估算熔断，见「Komari 实时流量」。
- **提前熔断**：按当前速率预测，如果 30 分钟内会过线，就提前熔断。
- **费用熔断**：本月应付金额（已扣优惠）达到上限（默认 5 USD）就关机，防止因为不明原因一夜刷爆信用卡。
- **自动开机**：实例被停（抢占回收、误关、平台维护）后，先提醒、等 10 分钟再拉起；每月 1 号流量重置后自动解除熔断。
- **Telegram 通知**：熔断、恢复、开机、API 故障都会推送。
- **traffic-bot 集成**：bot 直接读取状态文件，bot 本身不需要阿里云 AK。

```
┌──────────── 你的 Debian（常开）────────────┐            ┌──── 阿里云 ────┐
│ cdt-guard.timer  每 5 分钟                 │  阿里云API  │                │
│   └─ cdt_guard.py check  ─────────────────────────────►  │ CDT 流量查询   │
│        ├─ 超线 → 关机 / 安全组加 drop 规则  │            │ ECS 开关机     │
│        ├─ 被停 → 开机                       │            │ 安全组规则     │
│        └─ 写 /var/lib/cdt-guard/state.json │            └────────────────┘
│                        │                   │
│ traffic-bot ◄──────────┘ 只读，展示 + 额度告警                │
└────────────────────────────────────────────┘
```

---

## 前置准备

开始之前，先确认下面三样东西都准备好了。

### ① 一台阿里云 ECS（被监控的那台）

- 已经开通 [CDT](https://cdt.console.aliyun.com/)。免费额度是每月**香港+海外合计 200GB**，**中国内地 20GB**，两池分开计算。
- 记下它的**地域**，例如 `cn-hongkong`，在 ECS 控制台的实例详情里可以看到。

### ② 一个 RAM 用户 + AccessKey

不要用主账号的 AccessKey。

1. 打开 [RAM 控制台 → 用户](https://ram.console.aliyun.com/users)，点 **创建用户**。
   - **登录名称**随便填，例如 `cdt-guard`。
   - 页面下方的 **访问配置**：只勾选右边的 **「使用永久 AccessKey 访问」**，左边的「使用控制台访问」不要勾。
   - 点 **确定**。
2. 跳转到「创建用户」结果页后，在 AccessKey 一列**马上复制 AccessKey ID 和 AccessKey Secret**，或者点 **保存结果** 下载 CSV。页面关掉之后 Secret 就再也看不到了。
   - 如果这一列显示「AccessKey 没有设置」，说明上一步漏勾了，不用删掉用户重建。直接到 **用户** 列表 → 点这个用户名 → **认证管理** 标签 → **创建 AccessKey** 补一个就行。
3. 给这个用户授权：在结果页勾选这个用户 → **新增授权**，或者在用户列表那一行点 **添加权限**。资源范围选 **账号级别**，然后二选一：
   - **推荐：自定义最小权限。**
     先到左侧 **权限管理 → 权限策略** → **创建权限策略** → **脚本编辑** 标签，把本目录的 [`ram-policy.json`](../ram-policy.json) 整段粘进去，名称填 `cdt-guard`，保存。
     然后回到授权面板，把策略类型切到 **自定义策略**，搜索 `cdt-guard`，勾选并确认。
     这条策略只能查 CDT 流量、查本月账单总额、查询和启停 ECS、改安全组规则。
     如果只用关机模式，可以删掉最后一段（安全组）；如果不用费用熔断，可以删掉 `bss:DescribeBillList` 那一段。
   - 省事：在授权面板的搜索框分别搜 `CDT`、`ECS`、`BSS`，勾选系统策略 `AliyunCDTFullAccess`、`AliyunECSFullAccess` 和 `AliyunBSSReadOnlyAccess`（费用熔断要用）。
     `AliyunBSSReadOnlyAccess` 能读整个账号的账单、余额和订单，不只是本月总额。
     ⚠️ ECSFullAccess 可以**删除或创建整个账号下的任何实例**，一旦 AK 泄露，影响的是整个账号，不只是这一台机器。

### ③ 另一台常开的 Debian / Ubuntu

- 守护程序**不能装在被监控的那台 ECS 上**：它一关机，就没人能把它开起来了。家里的服务器、别家的 VPS 都可以。
- 需要 root、systemd、Python 3.8 及以上。Debian 11/12 自带，没有的话脚本会自动装。
- 机器要能访问 `*.aliyuncs.com` 和 `api.telegram.org`。

### ④（可选）Telegram Bot

如果这台机器上已经跑着 traffic-bot，安装时会自动沿用它的 token 和 chat id，这一步可以跳过。

---

## 安装

在第 ③ 步那台 Debian 上，用 root 执行下面任意一种方式。

```bash
# 方式 A：直接下载运行（bash / zsh / fish 都能用）
curl -fsSL https://raw.githubusercontent.com/10ta/scripts-de-moi/main/CDT-Management/init.sh -o /tmp/cdt-init.sh && bash /tmp/cdt-init.sh

# 方式 B：先 clone 再运行
git clone https://github.com/10ta/scripts-de-moi.git
cd scripts-de-moi/CDT-Management
bash init.sh
```

> 也可以写成 `bash -c "$(curl -fsSL https://raw.githubusercontent.com/10ta/scripts-de-moi/main/CDT-Management/init.sh)"`，bash、zsh 和 fish 3.4 及以上都支持。
> 但不要用 `bash <(curl …)`，fish 不支持这种写法；也不要用 `curl … | bash`，脚本中途调用 apt 时可能会把管道里剩下的脚本内容吃掉。

脚本会依次完成以下步骤：

1. 把程序装到 `/opt/cdt-guard/`，把 systemd 单元装到 `/etc/systemd/system/`。
2. 问你要 AccessKey 和地域，**当场验证**，然后列出该地域的实例让你选择。
3. 问熔断线（默认 199GB）、熔断方式（默认关机），以及 Telegram 通知设置。
4. 把配置写入 `/etc/cdt-guard.env`（权限 600），先运行一次，确认没问题后再启用定时器。

最后会打印一份当前用量报告，看到报告就说明安装成功了。

---

## 熔断方式怎么选

| | `stop`（默认） | `sg` |
|---|---|---|
| 做法 | 关机 | 在安全组加一条优先级 1 的 drop-all 入站规则 |
| 公网 IP | 不变（KeepCharging） | 不变 |
| 熔断期间登录 | 不能 | 可以通过控制台 VNC / Workbench 登录 |
| 注意 | — | **该安全组下的所有实例都会断网**，建议给这台实例单独建一个安全组；已经建立的长连接可能不会立刻断，上线前先手动测一次 |

关于按量付费实例的停机模式 `STOP_MODE`：

- `KeepCharging`（默认）：保留公网 IP，开机一定能成功。
- `StopCharging`：停机期间不收算力费，但[固定公网 IP 会被释放，开机后 IP 会变，而且开机可能因为库存不足失败](https://help.aliyun.com/zh/ecs/user-guide/economical-mode)。

包年包月实例不涉及这个选项。

---

## 运行逻辑

每 5 分钟执行一次：

| 情况 | 动作 |
|---|---|
| 用量（CDT 和 Komari 实时估算取大值）≥ 熔断线，或按速率 30 分钟内会过线 | 熔断（关机 / 加规则）+ 通知 |
| 熔断中有人手动开机或删了规则 | 再执行一次熔断 |
| 熔断中换了账单月（北京时间），且流量掉回熔断线 −10GB 以下 | 解除熔断、开机 + 通知 |
| 熔断中、同一个月里读数突然变低（接口返回空列表、数据补算） | 按数据异常处理，保持熔断，只记一行日志 |
| 未熔断时实例处于 Stopped | 先推一条提醒，等 `KEEPALIVE_GRACE_MIN`（10）分钟再开机；收到 `/cdt hold` 就不开 |
| 读不到 Komari | 退回只用 CDT；连续 3 次通知一次 |
| 本月应付 ≥ 费用熔断线的 50% | 通知一次 |
| 本月应付 ≥ 费用熔断线 | **不管熔断方式是什么，都关机** + 通知；本账单月内不再自动开机 |
| 新的账单月（北京时间 1 号） | 自动解除费用熔断 |
| 开机失败（库存不足等） | 只通知第一次，之后每 10 分钟静默重试，开起来后不再报错 |
| 查询阿里云失败 | **什么都不做**；连续失败 3 次通知一次 |

流量按 CDT 的两个池分开统计：香港和海外算一池，中国内地算一池。只统计实例所在的那一池。

---

## Komari 实时流量

**为什么要配**：2026-11-16 实测，Komari 已经显示 211 GB 时，CDT 接口只报 140.5 GB，落后约 70 GB（按当时约 16 GB/h 算，滞后 4 小时以上）。只靠 CDT，熔断要等超额很久之后才会触发。

**怎么配**：`bash init.sh komari`。要求：

- 实例上装了 Komari agent，面板上这个节点开了月度流量统计（显示「RESET 1ST」）。
- 跑 cdt-guard 的机器能访问 Komari 面板。地址要带子路径。
- 节点设为隐藏时，要在 Komari 后台 → 设置里生成 API 密钥。

**怎么算**：每轮读 agent 报的 `totalUp`，取和上一轮的增量：

- 估算 = max(上轮估算 + 本轮增量, CDT)。CDT 读数不会超过真实用量，增量是真实上行，所以估算只会偏低、不会虚高，不会误熔断。同一个流量池里还有别的实例时，它们的流量随 CDT 带进来，本机最近的流量由 Komari 补上。
- 第一次接入从 CDT 起算，不用 `totalUp` 原值（agent 不按月轮换时那是开机以来的总量）。代价是第一次接入那一刻少算一个滞后窗口。
- 新的账单月从 0 起算。月初 CDT 可能还显示上个月的总量，要等 CDT 低于上月最后的读数，才开始和它取大。
- 一轮的增量超过实例出网带宽在这段时间里能跑出的量（agent 重装、统计的网卡变了）：本轮不计，日志里记一条。
- agent 重启、月度计数轮换都不会丢已经累计的量；实例关机时没有上报，就沿用最后的值。
- 速率只用 Komari 增量算：CDT 一次补上一大批时，估算会跟着抬高，但不会被当成流量暴涨而提前熔断。
- 报告和 traffic-bot 里的「CDT 滞后约 N 小时」：估算比 CDT 多出的量是 Komari 最近多久跑出来的。流量太少时算不出，就不显示。

Komari 只会把读数往上抬：读不到时退回 CDT，绝不会因此解除熔断或开机。

Komari 数的是网卡上行，包括少量不收费的内网流量，所以通常比 CDT 略大。这是偏安全的方向。

---

## 费用熔断说明

- 账单按小时生成，有几个小时延迟；程序每 30 分钟查一次。所以它是**兜底**，不是实时刹车。实时刹车靠流量熔断，以及下面提到的带宽上限。
- 关机只能止住 ECS 算力费和公网流量。云盘、快照、EIP 保有费、OSS 都**不会**因为关机而停止计费。熔断后，要去控制台「费用与成本 → 账单详情」查清楚是哪一项涨了。
- **未绑定实例的 EIP 会按小时收 IP 保有费。** 不用的 EIP 记得释放。
- 想放行的话，把 `COST_LIMIT` 调高，再执行 `unlock`。只执行 `unlock`，下次检查发现仍然超线，会再次熔断。流量熔断同理：月中想放行，调高 `CDT_LIMIT_GB` 再 `unlock`。
- 建议在控制台**同时**设置阿里云自带的消费预警或预算提醒，作为第二道保险。
- 真正封顶的手段是**限制实例的公网带宽**（ECS 控制台 → 更改带宽）。带宽决定了每小时最多能跑多少流量，流量熔断再慢，最坏情况也有上限。

---

## 验证自动开机

可以手动关机测试，不用等真的出事：

1. ECS 控制台 → 实例 → 停止。弹窗里**选「普通停机」**，不要选节省停机。
   节省停机会释放算力，抢占式实例重新开机可能遇到库存不足；没有 EIP 的话，公网 IP 还会变。
2. 等到实例状态变成「已停止」，在 Debian 上立刻执行一次检查，不用等定时器：
   ```bash
   systemctl start cdt-guard.service && journalctl -u cdt-guard -n 5 --no-pager -o cat
   ```
   应该看到「实例处于停机，已发送开机指令」，Telegram 也会收到通知。
   默认要等 10 分钟宽限（`KEEPALIVE_GRACE_MIN`），第一轮先收到「检测到实例停机，10 分钟后自动开机」。测试时可以临时设成 `0`。
3. 再测一下 hold：先在 Telegram 发 `/cdt hold`（或执行 `cdt_guard.py hold`），再关机，再执行检查。这次应该**不会**开机。测完发 `/cdt release`。

**抢占式实例要注意「中断模式」。**

- 如果创建时选的是**释放**，实例被回收就直接没了，自动开机救不回来。cdt-guard 会连续报查询失败（找不到实例）。
- 只有**节省停机**模式，被回收后才能重新开机。
- 中断模式只能在创建时设置，创建后无法修改。在实例详情页可以看到当前是哪种。

---

## 日常命令

```bash
bash init.sh status         # 定时器状态 + 最近日志 + 当前用量
bash init.sh reconfigure    # 重新填写配置（没问到的设置，比如 SONDE_*、KOMARI_*，原样保留）
bash init.sh uninstall      # 卸载（sg 模式会先删掉安全组里的规则；配置和状态保留，会打印彻底删除的命令）

# 程序本身
python3 /opt/cdt-guard/cdt_guard.py report     # 立刻查一次
python3 /opt/cdt-guard/cdt_guard.py hold       # 暂停自动开机（手动关机维护前用）
python3 /opt/cdt-guard/cdt_guard.py release    # 恢复自动开机
python3 /opt/cdt-guard/cdt_guard.py unlock     # 手动解除熔断（如果仍超线，下次检查会再熔断）
journalctl -u cdt-guard -f                     # 看日志
```

> **手动关机维护前，先在 Telegram 发 `/cdt hold`（或执行 `hold`）。** 忘了也有 10 分钟宽限：收到「检测到实例停机」的提醒后再发也来得及。

更多参数见 `/opt/cdt-guard/cdt-guard.env.example`，例如：

- `CDT_LOOKAHEAD_MIN`：预测窗口，默认 30 分钟。
- `CDT_RELEASE_GB`：解除熔断的阈值。
- `GUARD_KEEPALIVE=0`：关闭保活。

改完 `/etc/cdt-guard.env` 后不用重启任何服务，下一轮检查会自动生效。

---

## 和 traffic-bot 一起用

traffic-bot 和 cdt-guard 装在同一台机器上，**不用给 bot 加任何配置**：

- bot 发现 `/var/lib/cdt-guard/state.json` 存在，就会在报告里显示 🟧 Aliyun CDT 一栏。
- 新增命令 `/aliyun`（或 `/cdt`），单独查看这一栏。
- 用量越过告警线（默认 80% / 95%）时，沿用 bot 现有的告警推送。
- 如果 cdt-guard 超过 15 分钟没有更新状态（说明熔断可能已经失效），bot 每天提醒一次。

分工是这样的：bot 只读文件，不持有阿里云 AK，也不能开关机；熔断、开机这些动作只由 cdt-guard 执行，并由它自己推送通知。

---

## Sonde 面板（可选）

在 `/etc/cdt-guard.env` 里填上 [Sonde](https://github.com/10ta/Sonde) 的 API 地址和上报密钥，下一次检查（5 分钟内）起开始上报：熔断、运行状态、出错情况有变化时马上报，否则每 15 分钟报一次（面板按 15 分钟判断是否离线）。网页上就会出现这里的状态：

```bash
SONDE_URL=https://sonde-api.example.com
SONDE_TOKEN=<Sonde 的 .sonde.env 里的 INGEST_TOKEN>
```

上报内容和 Telegram 消息一样脱敏（不含 IP、域名、网址、实例 ID）；不填就不上报，上报失败只记一行日志，不影响本来的工作。

## 文件说明

| 文件 | 作用 |
|---|---|
| `init.sh` | 安装、重新配置、查看状态、卸载 |
| `cdt_guard.py` | 主程序（零依赖） |
| `cdt-guard.service` / `.timer` | systemd 单元，每 5 分钟运行一次 |
| `cdt-guard.env.example` | 全部配置项的说明 |
| `ram-policy.json` | RAM 最小权限策略 |

## 常见问题

**为什么熔断线不直接设成 200？**
CDT 数据有延迟，而且是成批补上来的。以 100Mbps 跑满计算，1GB 大约 1.5 分钟就用完了。所以除了留 1GB 余量，程序还会按速率提前熔断。如果你的带宽很大，建议把熔断线再调低一些。

**流量是每月几号重置？账单上写的「次月 3 日 12 点出账」是什么？**
这是两回事。「3 日 12 点」是上个月账单**最终定稿**的时间。CDT 免费额度按自然月计算，官方公告的时间都用北京时间，所以按北京时间每月 1 号 0 点计。
cdt-guard 要同时满足两个条件才解除熔断：已经换了账单月（北京时间），并且读数回落到解除线以下。所以实际重置晚了几个小时不会误放行；同一个月里接口偶尔返回空数据，也不会被当成重置。
另外，CDT 免费额度从 2025 年 6 月起是每月 220GB：中国内地 20GB，非中国内地 200GB。香港和海外实例对应 200GB 这一池，默认配置不用改。

**一个账号下有多台实例？**
CDT 额度是**整个账号共享**的，所有实例的流量加在一起算。程序目前只守护一台实例；如果需要守护多台，可以复制配置、多装一份，或者提 issue。

**参考项目**
[wang4386/CDT-Monitor](https://github.com/wang4386/CDT-Monitor)、[lillinlin/AliCDT-Manager](https://github.com/lillinlin/AliCDT-Manager)：功能更全（Web 面板、多账号、账单），但需要 Docker。
