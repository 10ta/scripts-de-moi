#!/usr/bin/env bash
# diskfree：分析 Debian 上可以释放的磁盘空间，默认只读报告；clean 时逐项确认后清理。
# 用法：bash diskfree.sh [-v] [--roots 目录,...] [--age 天]
#       bash diskfree.sh clean [-n] [-y] <ID>... | safe
set -uo pipefail

SYS=${DISKFREE_SYS:-/}; SYS=${SYS%/}          # 测试时把系统目录（/var/...）换到临时目录
PROC=${DISKFREE_PROC:-/proc}
ROOTS="/root,/opt,/var/www,/srv,/home"        # node_modules 和大文件的扫描根目录
AGE=30                                        # node_modules 至少多少天没动过才列出
JOURNAL_KEEP=200M                             # journal 保留大小
BIG_MIN=200M                                  # 大文件门槛
DRY=0 YES=0 VERBOSE=0
IS_ROOT=0; [ "$(id -u)" = 0 ] && IS_ROOT=1

RULES=(vscode vscode-ext pnpm-store pnpm-oldstore pnpm-cache npm pip go gvm-archive nvm node_modules
       apt apt-auto journal docker coredump logs-old tmp-old deleted-open)
SYS_RULES=" apt apt-auto journal docker coredump logs-old tmp-old "   # 需要 root
# 这些目录由各自的规则负责，node_modules / 大文件扫描时跳过
PRUNE=(-path '*/.vscode-server' -o -path '*/.local/share' -o -path '*/.cache' -o -path '*/.npm'
       -o -path '*/.gvm' -o -path '*/.nvm' -o -path '*/go/pkg' -o -path '*/.git')

die()  { echo "diskfree：$*" >&2; exit 1; }
warn() { echo "  ! $*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }
hum()  { local b=${1:-0}; if [ "$b" -lt 1024 ]; then echo "${b}B"; else numfmt --to=iec --round=nearest --format=%.1f "$b"; fi; }
sizeof() {                                    # 多个路径合计字节数（硬链接只算一次）
  [ $# -gt 0 ] || { echo 0; return; }
  du -sxbc -- "$@" 2>/dev/null | tail -n1 | cut -f1
}
sum_col() { awk '{s+=$1} END {print s+0}'; }
mtime() { stat -c %Y -- "$@" 2>/dev/null | sort -n | tail -n1; }

# ---------- 规则 ----------
# 每个 scan_<id> 填写：R_LEVEL safe|regen|ask|info、R_BYTES、R_DESC、R_PATHS（要删的路径）、
# R_SHOW（不是路径时的展示行）、R_HOW（有 act_<id> 时显示的命令）、R_WARN（报告里要提醒的话）。
reset() { R_LEVEL=safe R_BYTES=0 R_DESC= R_HOW= R_WARN= R_PATHS=() R_SHOW=(); unset R_SEEN; declare -gA R_SEEN=(); }
add() { local p; for p; do [ -e "$p" ] || [ -L "$p" ] || continue; [ -n "${R_SEEN[$p]:-}" ] && continue; R_SEEN[$p]=1; R_PATHS+=("$p"); done; }
total() { R_BYTES=$(sizeof "${R_PATHS[@]}"); }

vscode_running() {                            # VS_PROCS = 服务端进程数，VS_RUN = 它们命令行里的 commit
  VS_PROCS=0 VS_RUN=
  local f cl
  for f in "$PROC"/[0-9]*/cmdline; do
    cl=$(tr '\0' ' ' 2>/dev/null < "$f") || continue      # 进程可能刚退出
    case $cl in *.vscode-server/*) ;; *) continue ;; esac
    VS_PROCS=$((VS_PROCS + 1))
    VS_RUN+=$(grep -oE '[0-9a-f]{40}' <<<"$cl")$'\n'
  done
}

scan_vscode() {
  R_DESC="VS Code 旧服务端"
  local vs=$HOME/.vscode-server d c f keep= cands=() n=0
  [ -d "$vs" ] || return 0
  for d in "$vs"/bin/* "$vs"/cli/servers/Stable-*; do
    c=${d##*/}; c=${c#Stable-}
    [ -d "$d" ] && [[ $c =~ ^[0-9a-f]{40}$ ]] && cands+=("$d")
  done
  [ ${#cands[@]} -gt 0 ] || return 0
  vscode_running
  if [ "$VS_PROCS" -gt 0 ]; then
    for d in "${cands[@]}"; do c=${d##*/}; c=${c#Stable-}; grep -qx "$c" <<<"$VS_RUN" && keep+="$c"$'\n'; done
    if [ -z "$keep" ]; then                   # 有服务端在跑却认不出版本：宁可不删
      R_LEVEL=info R_WARN="有 VS Code 服务端在运行，但没有匹配到任何版本目录，为安全起见跳过"
      R_HOW=$R_WARN; return 0
    fi
    R_DESC+="（保留运行中的"
  else
    d=$(ls -td -- "${cands[@]}" | head -n1); c=${d##*/}; keep=${c#Stable-}$'\n'
    R_DESC+="（没有在运行，保留最新的"
  fi
  R_DESC+=" $(head -n1 <<<"$keep" | cut -c1-7)）"
  for d in "${cands[@]}"; do
    c=${d##*/}; c=${c#Stable-}
    grep -qx "$c" <<<"$keep" || { add "$d"; n=$((n + 1)); }
  done
  for f in "$vs"/.[0-9a-f]*.* "$vs"/.cli.*.log; do      # 旧版本留下的 .<commit>.log/pid/token
    c=${f##*/}; c=${c#.}; c=${c#cli.}; c=${c%%.*}
    [[ $c =~ ^[0-9a-f]{40}$ ]] && ! grep -qx "$c" <<<"$keep" && add "$f"
  done
  R_DESC="${R_DESC/旧服务端/旧服务端 $n 个}"
  R_HOW="删除以上旧版本，lru.json 只留还在的版本"
  total
}
act_vscode() {
  local p lru=$HOME/.vscode-server/cli/servers/lru.json d names=
  for p in "${R_PATHS[@]}"; do rm_path "$p"; done
  [ -f "$lru" ] || return 0
  for d in "$HOME"/.vscode-server/cli/servers/Stable-*; do
    [ -d "$d" ] && grep -q "\"${d##*/}\"" "$lru" && names+="${names:+,}\"${d##*/}\""
  done
  printf '[%s]' "$names" > "$lru"             # lru.json 里只留还在的版本
}

scan_vscode_ext() {
  R_DESC="VS Code 旧扩展版本、扩展安装包缓存、7 天前的日志"
  local vs=$HOME/.vscode-server ext=$HOME/.vscode-server/extensions reg= ids= d b id n=0
  [ -d "$vs" ] || return 0
  if [ -f "$ext/extensions.json" ]; then
    reg=$(grep -oE '"relativeLocation":"[^"]+"' "$ext/extensions.json" | cut -d'"' -f4)
    ids=$(sed -E 's/-[0-9]+(\.[0-9]+)+.*$//' <<<"$reg")
    for d in "$ext"/*/; do
      d=${d%/}; b=${d##*/}; id=$(sed -E 's/-[0-9]+(\.[0-9]+)+.*$//' <<<"$b")
      # 只删“同一个扩展已登记了另一个版本”的目录，正在安装的新扩展不碰
      if ! grep -qxF "$b" <<<"$reg" && grep -qxF "$id" <<<"$ids"; then add "$d"; n=$((n + 1)); fi
    done
  fi
  add "$vs"/data/CachedExtensionVSIXs/*
  [ -d "$vs/data/logs" ] && while IFS= read -r d; do add "$d"; done \
    < <(find "$vs/data/logs" -mindepth 1 -maxdepth 1 -mtime +7)
  [ $n -gt 0 ] && R_DESC="VS Code 旧扩展版本 $n 个、扩展安装包缓存、7 天前的日志"
  total
}

PNPM=
find_pnpm() {
  if have pnpm; then PNPM=pnpm
  elif [ -x "${PNPM_HOME:-$HOME/.local/share/pnpm}/pnpm" ]; then PNPM=${PNPM_HOME:-$HOME/.local/share/pnpm}/pnpm
  fi
}
scan_pnpm_store() {
  local store= all
  find_pnpm
  [ -n "$PNPM" ] && store=$("$PNPM" store path 2>/dev/null)
  [ -n "$store" ] && [ -d "$store" ] || store=$HOME/.local/share/pnpm/store
  [ -d "$store" ] || return 0
  # pnpm 把包硬链接进各项目的 node_modules；链接数为 1 的文件没有任何项目在用，prune 能删掉
  R_BYTES=$(find "$store" -xdev -type f -links 1 -printf '%s\n' 2>/dev/null | sum_col)
  all=$(sizeof "$store")
  R_DESC="pnpm 存储里没有项目在用的文件（存储共 $(hum "$all")）"
  R_SHOW=("$store") R_HOW="pnpm store prune"
}
act_pnpm_store() {
  [ -n "$PNPM" ] || { warn "找不到 pnpm，跳过"; return 1; }
  "$PNPM" store prune
}

scan_pnpm_oldstore() {                        # 旧版 pnpm 留下的 store/v3、v10……，当前 pnpm 不再用
  R_LEVEL=regen
  local cur= d
  find_pnpm
  [ -n "$PNPM" ] && cur=$("$PNPM" store path 2>/dev/null)
  [ -n "$cur" ] && [ -d "$cur" ] || return 0   # 不知道当前用哪个版本就不动
  for d in "${cur%/*}"/v*; do [ -d "$d" ] && [ "$d" != "$cur" ] && add "$d"; done
  [ ${#R_PATHS[@]} -gt 0 ] || return 0
  R_BYTES=$(find "${R_PATHS[@]}" -xdev -type f -links 1 -printf '%s\n' 2>/dev/null | sum_col)
  R_DESC="旧版 pnpm 的存储（当前用 ${cur##*/}），还链接着它的项目要重新 pnpm install"
}

scan_pnpm_cache() { R_DESC="pnpm 元数据缓存 ~/.cache/pnpm"; add "$HOME"/.cache/pnpm; total; }
scan_npm() { R_DESC="npm 缓存（_cacache、_npx、_logs）"; add "$HOME"/.npm/_cacache "$HOME"/.npm/_npx "$HOME"/.npm/_logs; total; }
scan_pip() { R_DESC="pip 下载缓存 ~/.cache/pip"; add "$HOME"/.cache/pip; total; }

scan_go() {
  R_LEVEL=regen R_DESC="Go 模块缓存和编译缓存（含 gvm 的 pkgsets），用到时重新下载"
  local mod= cache=
  if have go; then mod=$(go env GOMODCACHE 2>/dev/null); cache=$(go env GOCACHE 2>/dev/null); fi
  add "${mod:-${GOPATH:-$HOME/go}/pkg/mod}" "${cache:-$HOME/.cache/go-build}" "$HOME"/.gvm/pkgsets/*/*/pkg/mod
  total
}
scan_gvm_archive() { R_DESC="gvm 下载的 Go 源码包 ~/.gvm/archive"; add "$HOME"/.gvm/archive/*; total; }

scan_nvm() {
  R_LEVEL=ask R_DESC="nvm 里每个大版本只留最新一个 node"
  local dirs=() d v keep= def= major
  for d in "${NVM_DIR:-$HOME/.nvm}"/versions/node/v* "${nvm_data:-$HOME/.local/share/nvm}"/v*; do
    [ -d "$d" ] && [[ ${d##*/} =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && dirs+=("$d")
  done
  [ ${#dirs[@]} -gt 0 ] || return 0
  # 保留：每个大版本的最新版、默认版本、正在运行的版本
  for major in $(printf '%s\n' "${dirs[@]##*/}" | cut -d. -f1 | sort -u); do
    keep+=$(printf '%s\n' "${dirs[@]##*/}" | grep "^$major\." | sort -V | tail -n1)$'\n'
  done
  [ -f "${NVM_DIR:-$HOME/.nvm}/alias/default" ] && def=$(cat "${NVM_DIR:-$HOME/.nvm}/alias/default")
  [ -f "$HOME/.config/fish/fish_variables" ] && def+=$'\n'$(sed -n 's/^SETUVAR nvm_default_version://p' "$HOME/.config/fish/fish_variables")
  keep+=$def$'\n'
  for d in "${dirs[@]}"; do
    v=${d##*/}
    grep -qxF "$v" <<<"$keep" && continue
    grep -qxF "${v#v}" <<<"$keep" && continue
    grep -q "/$v/" "$PROC"/[0-9]*/cmdline 2>/dev/null && continue
    add "$d"
  done
  total
}

scan_node_modules() {
  R_LEVEL=ask R_DESC="$AGE 天没动过的项目 node_modules，要用时重新安装（pnpm 项目还要再清 pnpm-store）"
  local roots=() r d proj t now cwds
  IFS=, read -ra r <<<"$ROOTS"; for d in "${r[@]}"; do [ -d "$d" ] && roots+=("$d"); done
  [ ${#roots[@]} -gt 0 ] || return 0
  now=$(date +%s)
  cwds=$(for d in "$PROC"/[0-9]*/cwd; do readlink "$d"; done 2>/dev/null | sort -u)
  while IFS= read -r d; do
    proj=${d%/node_modules}
    t=$(mtime "$d" "$d/.modules.yaml" "$d/.package-lock.json" "$proj/package.json" "$proj/pnpm-lock.yaml" "$proj/package-lock.json")
    [ $((now - ${t:-$now})) -ge $((AGE * 86400)) ] || continue
    grep -qE "^$(sed 's/[][\.*^$/]/\\&/g' <<<"$proj")(/|$)" <<<"$cwds" && continue   # 有进程在这个项目里运行
    add "$d"
  done < <(find "${roots[@]}" -xdev \( "${PRUNE[@]}" \) -prune -o -type d -name node_modules -prune -print 2>/dev/null)
  total
}

scan_apt() {
  R_DESC="apt 下载的 .deb 包缓存"
  add "$SYS"/var/cache/apt/archives/*.deb "$SYS"/var/cache/apt/archives/partial/* "$SYS"/var/cache/apt/*.bin
  total; R_HOW="apt-get clean"
}
act_apt() { if have apt-get; then apt-get clean; else local p; for p in "${R_PATHS[@]}"; do rm_path "$p"; done; fi; }

scan_apt_auto() {
  R_LEVEL=ask R_DESC="apt 不再需要的包（autoremove，含旧内核）"
  have apt-get || return 0
  local pkgs
  pkgs=$(apt-get -s autoremove 2>/dev/null | awk '/^Remv /{print $2}')
  [ -n "$pkgs" ] || return 0
  # shellcheck disable=SC2086
  R_BYTES=$(( $(dpkg-query -W -f='${Installed-Size}\n' $pkgs 2>/dev/null | sum_col) * 1024 ))
  mapfile -t R_SHOW <<<"$pkgs"
  R_DESC="apt 不再需要的包 ${#R_SHOW[@]} 个（autoremove，含旧内核）"
  R_HOW="apt-get autoremove --purge -y"
}
act_apt_auto() { apt-get autoremove --purge -y; }

scan_journal() {
  R_DESC="systemd 日志超过 $JOURNAL_KEEP 的部分"
  have journalctl || return 0
  local used keep
  used=$(journalctl --disk-usage 2>/dev/null | sed -nE 's/.* ([0-9.]+[KMGTP]?)B? .*/\1/p' | head -n1)
  [ -n "$used" ] || return 0
  used=$(numfmt --from=iec "$used" 2>/dev/null) || return 0
  keep=$(numfmt --from=iec "$JOURNAL_KEEP")
  [ "$used" -gt "$keep" ] && R_BYTES=$((used - keep))
  R_HOW="journalctl --vacuum-size=$JOURNAL_KEEP"
}
act_journal() { journalctl --vacuum-size="$JOURNAL_KEEP"; }

scan_docker() {
  R_LEVEL=regen R_DESC="Docker 可回收的镜像、容器、卷和构建缓存"
  have docker && docker info >/dev/null 2>&1 || return 0
  R_BYTES=$(docker system df --format '{{.Reclaimable}}' 2>/dev/null | awk '
    { v = $1; n = v + 0; u = v; sub(/^[0-9.]+/, "", u)
      f = (u == "kB" || u == "KB") ? 1e3 : (u == "MB") ? 1e6 : (u == "GB") ? 1e9 : (u == "TB") ? 1e12 : 1
      s += n * f }
    END { printf "%d", s }')
  R_HOW="docker system prune -f"
}
act_docker() { docker system prune -f; }

scan_coredump() { R_DESC="程序崩溃转储"; add "$SYS"/var/lib/systemd/coredump/* "$SYS"/var/crash/*; total; }
scan_logs_old() {
  R_DESC="/var/log 下轮转后的旧日志（*.gz、*.1、*.old）"
  local f
  [ -d "$SYS/var/log" ] && while IFS= read -r f; do add "$f"; done < <(find "$SYS/var/log" -xdev -type f \
    \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.[0-9].log' -o -name '*.old' \) 2>/dev/null)
  total
}
scan_tmp_old() {
  R_DESC="/var/tmp 里 7 天没访问的文件"
  local f
  [ -d "$SYS/var/tmp" ] && while IFS= read -r f; do add "$f"; done < <(find "$SYS/var/tmp" -xdev -mindepth 1 -type f \
    -atime +7 -not -path '*/systemd-private-*' 2>/dev/null)
  total
}

scan_deleted_open() {
  R_LEVEL=info R_DESC="已删除但仍被进程打开的文件（df 和 du 对不上的常见原因）"
  R_HOW="重启这些进程后才会释放"
  local fd l key sz pid seen=" "
  while IFS=$'\t' read -r fd l; do
    case $l in /memfd:*|/dev/*|/run/*|/proc/*) continue ;; esac
    [ "$(stat -L -f -c %T "$fd" 2>/dev/null)" = tmpfs ] && continue
    key=$(stat -L -c '%d:%i' "$fd" 2>/dev/null) || continue
    case $seen in *" $key "*) continue ;; esac
    seen+="$key "
    sz=$(stat -L -c %s "$fd" 2>/dev/null) || continue
    [ "$sz" -ge 1048576 ] || continue          # 小于 1M 的不值得提
    pid=${fd#"$PROC"/}; pid=${pid%%/*}
    R_BYTES=$((R_BYTES + sz))
    R_SHOW+=("$(hum "$sz")  ${l% (deleted)}  （进程 $(cat "$PROC/$pid/comm" 2>/dev/null) $pid）")
  done < <(find "$PROC"/[0-9]*/fd -maxdepth 1 -type l -lname '* (deleted)' -printf '%p\t%l\n' 2>/dev/null)
}

run_scan() {                                  # run_scan <id>：返回 1 = 本用户不能运行
  reset
  if [ $IS_ROOT = 0 ] && [[ $SYS_RULES == *" $1 "* ]]; then return 1; fi
  "scan_${1//-/_}"
}

# ---------- 报告 ----------
lvl() { case $1 in safe) echo "安全  " ;; regen) echo "可再生" ;; ask) echo "需确认" ;; *) echo "仅报告" ;; esac; }
show_items() {                                # 展示 R_SHOW 或 R_PATHS（带大小），最多 $1 行
  local max=$1 i=0 p
  if [ ${#R_SHOW[@]} -gt 0 ]; then
    for p in "${R_SHOW[@]}"; do i=$((i + 1)); [ $i -le "$max" ] && echo "      $p"; done
  else
    for p in "${R_PATHS[@]}"; do i=$((i + 1)); [ $i -le "$max" ] && printf '      %7s  %s\n' "$(hum "$(sizeof "$p")")" "$p"; done
  fi
  [ $i -gt "$max" ] && echo "      …… 共 $i 项"
}

big_files() {
  local roots=() r d
  IFS=, read -ra r <<<"$ROOTS"; for d in "${r[@]}"; do [ -d "$d" ] && roots+=("$d"); done
  [ ${#roots[@]} -gt 0 ] || return 0
  find "${roots[@]}" -xdev \( "${PRUNE[@]}" -o -name node_modules \) -prune -o -type f -size +"$BIG_MIN" \
    -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -n 10
}

report() {
  local id rows=() safe=0 all=0 held=0 skipped= b
  declare -A L D S
  echo "diskfree：可释放空间分析（只读，不会删除任何东西）  $(date '+%F %H:%M')"
  [ $IS_ROOT = 1 ] || echo "（不是 root：只看当前用户的目录，系统项跳过）"
  for id in "${RULES[@]}"; do
    run_scan "$id" || { skipped+=" $id"; continue; }
    [ -n "$R_WARN" ] && echo "  ! $id：$R_WARN"
    [ "$R_BYTES" -gt 0 ] || continue
    L[$id]=$R_LEVEL D[$id]=$R_DESC
    [ $VERBOSE = 1 ] && S[$id]=$(show_items 15)
    rows+=("$R_BYTES $id")
    case $R_LEVEL in
      info) held=$((held + R_BYTES)) ;;
      safe) safe=$((safe + R_BYTES)); all=$((all + R_BYTES)) ;;
      *) all=$((all + R_BYTES)) ;;
    esac
  done
  echo
  if [ ${#rows[@]} -eq 0 ]; then echo "  没有找到可以释放的空间。"; else
    printf '  %-14s %7s  %s  %s\n' ID 可释放 "级别  " 说明
    while read -r b id; do
      printf '  %-14s %7s  %s  %s\n' "$id" "$(hum "$b")" "$(lvl "${L[$id]}")" "${D[$id]}"
      [ $VERBOSE = 1 ] && [ -n "${S[$id]}" ] && echo "${S[$id]}"
    done < <(printf '%s\n' "${rows[@]}" | sort -rn)
  fi
  echo
  echo "  安全项合计 $(hum $safe)，全部可清理合计 $(hum $all)（pnpm-store 是估计值）"
  [ $held -gt 0 ] && echo "  另有 $(hum $held) 被已删除的文件占着，重启相关进程才会释放（-v 看是哪些进程）"
  [ -n "$skipped" ] && [ $IS_ROOT = 0 ] && echo "  需要 root 才能检查：$skipped"
  local big; big=$(big_files)
  if [ -n "$big" ]; then
    echo; echo "  大文件（不属于以上各项，只列出不清理）："
    while IFS=$'\t' read -r b id; do printf '  %7s  %s\n' "$(hum "$b")" "$id"; done <<<"$big"
  fi
  echo
  df -h --output=target,used,size,pcent,avail -x tmpfs -x devtmpfs -x overlay 2>/dev/null | sed 's/^/  /'
  echo
  echo "  清理：diskfree.sh clean <ID>...  所有安全项：clean safe  只演示不删：clean -n <ID>  明细：-v"
  have gdu || have ncdu || echo "  想交互浏览目录占用可以装 gdu：apt install gdu"
}

# ---------- 清理 ----------
rm_path() {                                   # 只删绝对路径、至少三层深、不是家目录
  local p=${1%/} d
  [[ $p == /* ]] || { warn "不是绝对路径，跳过：$p"; return 1; }
  d=${p//[^\/]/}
  if [ ${#d} -lt 3 ] || [ "$p" = "${HOME%/}" ] || [ "$p" = "$SYS" ]; then warn "路径太浅，拒绝删除：$p"; return 1; fi
  rm -rf -- "$p" 2>/dev/null || { chmod -R u+w -- "$p" 2>/dev/null; rm -rf -- "$p"; }   # Go 模块缓存是只读的
}
confirm() {
  [ $YES = 1 ] || [ $DRY = 1 ] && return 0
  local a; read -r -p "  $1 [y/N] " a || return 1
  [[ $a == [yY]* ]]
}
used_bytes() { df -B1 --output=used -x tmpfs -x devtmpfs -x overlay 2>/dev/null | awk 'NR > 1 {s += $1} END {print s + 0}'; }

clean_one() {
  local id=$1 p fn=act_${1//-/_}
  run_scan "$id" || { echo "== $id：需要 root，跳过"; return 0; }
  if [ "$R_LEVEL" = info ]; then
    echo "== $id：只报告，不能自动清理。$R_HOW"; [ "$R_BYTES" -gt 0 ] && show_items 30; return 0
  fi
  if [ "$R_BYTES" -le 0 ] && [ ${#R_PATHS[@]} -eq 0 ]; then echo "== $id：没有可清理的"; return 0; fi
  echo "== $id [$(lvl "$R_LEVEL" | tr -d ' ')] $R_DESC  可释放 $(hum "$R_BYTES")"
  show_items 30
  if declare -F "$fn" >/dev/null; then
    echo "     执行：$R_HOW"
    confirm "清理 $id？" || { echo "     跳过"; return 0; }
    if [ $DRY = 1 ]; then echo "     [演示] 没有执行"; else "$fn" || warn "$id 清理出错"; fi
    return 0
  fi
  if [ "$R_LEVEL" = ask ] && [ $YES = 0 ] && [ $DRY = 0 ]; then     # 需确认的项逐个问
    for p in "${R_PATHS[@]}"; do confirm "删除 $p？" && rm_path "$p"; done
    return 0
  fi
  confirm "删除以上 ${#R_PATHS[@]} 项？" || { echo "     跳过"; return 0; }
  for p in "${R_PATHS[@]}"; do
    if [ $DRY = 1 ]; then echo "     [演示] rm -rf $p"; else rm_path "$p"; fi
  done
}

clean() {
  [ $# -gt 0 ] || die "clean 需要至少一个 ID（或 safe），先不带参数运行看报告"
  local ids=() id a before after
  for a; do
    if [ "$a" = safe ]; then
      for id in "${RULES[@]}"; do run_scan "$id" && [ "$R_LEVEL" = safe ] && [ "$R_BYTES" -gt 0 ] && ids+=("$id"); done
    elif [[ " ${RULES[*]} " == *" $a "* ]]; then ids+=("$a")
    else die "没有这个 ID：$a（可用：${RULES[*]}）"
    fi
  done
  [ ${#ids[@]} -gt 0 ] || { echo "没有可清理的安全项"; return 0; }
  before=$(used_bytes)
  for id in "${ids[@]}"; do clean_one "$id"; done
  after=$(used_bytes)
  [ $DRY = 1 ] || echo "完成，磁盘已用减少 $(hum $(( before > after ? before - after : 0 )))"
}

usage() {
  cat <<'EOF'
diskfree：分析可以释放的磁盘空间，默认只报告不删除。
  bash diskfree.sh [-v]                    报告（-v 列出每项的路径）
  bash diskfree.sh clean <ID>...           逐项确认后清理
  bash diskfree.sh clean safe              清理所有“安全”级的项
选项：
  -n            只演示，不删除        -y   不再逐项确认
  --roots A,B   node_modules / 大文件的扫描目录（默认 /root,/opt,/var/www,/srv,/home）
  --age 天      node_modules 至少多久没动过才列出（默认 30）
EOF
}

main() {
  local cmd=report args=()
  while [ $# -gt 0 ]; do
    case $1 in
      clean) cmd=clean ;;
      -n|--dry-run) DRY=1 ;;
      -y|--yes) YES=1 ;;
      -v|--verbose) VERBOSE=1 ;;
      --roots) [ $# -ge 2 ] || die "--roots 需要参数"; ROOTS=$2; shift ;;
      --roots=*) ROOTS=${1#*=} ;;
      --age) [ $# -ge 2 ] || die "--age 需要参数"; AGE=$2; shift ;;
      --age=*) AGE=${1#*=} ;;
      -h|--help) usage; exit 0 ;;
      -*) die "未知选项：$1（-h 看用法）" ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  [[ $AGE =~ ^[0-9]+$ ]] || die "--age 要是天数：$AGE"
  if [ $cmd = clean ]; then clean "${args[@]}"
  else [ ${#args[@]} -eq 0 ] || die "未知命令：${args[0]}（-h 看用法）"; report
  fi
}

[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"   # 测试里可以 source
