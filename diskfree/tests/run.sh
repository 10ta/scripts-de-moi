#!/usr/bin/env bash
# diskfree 离线测试：假 HOME、假 /proc、假系统目录，外部命令（pnpm、apt-get、journalctl、go、dpkg-query）用桩替换。
# 不碰真实文件，不联网。用法：bash diskfree/tests/run.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../diskfree.sh"
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✔ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ✘ %s\n' "$1"; [[ -n "${2:-}" ]] && printf '%s\n' "$2" | sed 's/^/      /'; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "$(tail -n 20 "$T/out.log" 2>/dev/null)"; fi; }

C1=1111111111111111111111111111111111111111   # 正在运行的 VS Code 版本
C2=2222222222222222222222222222222222222222
C3=3333333333333333333333333333333333333333
C4=4444444444444444444444444444444444444444
C9=9999999999999999999999999999999999999999

blob() { mkdir -p "$(dirname "$1")"; truncate -s "$2" "$1"; }   # 指定大小的文件（du -b 按表观大小算）

setup() {
  T=$(mktemp -d); export T
  H=$T/home; S=$T/sys; P=$T/proc
  mkdir -p "$T/bin" "$H" "$S" "$P"
  # VS Code：bin 里两个版本，cli/servers 里两个，运行中的是 C1
  blob "$H/.vscode-server/bin/$C1/node" 1M
  blob "$H/.vscode-server/bin/$C2/node" 2M
  blob "$H/.vscode-server/cli/servers/Stable-$C3/server/node" 3M
  blob "$H/.vscode-server/cli/servers/Stable-$C4/server/node" 4M
  printf '["Stable-%s","Stable-%s"]' "$C3" "$C4" > "$H/.vscode-server/cli/servers/lru.json"
  echo x > "$H/.vscode-server/.$C1.log"; echo x > "$H/.vscode-server/.$C2.log"; echo x > "$H/.vscode-server/.cli.$C3.log"
  fake_proc 100 "$H/.vscode-server/bin/$C1/node" "$H"
  # 扩展：同一扩展两个版本，登记的是新版
  blob "$H/.vscode-server/extensions/pub.ext-1.0.0/a" 1M
  blob "$H/.vscode-server/extensions/pub.ext-1.1.0/a" 1M
  blob "$H/.vscode-server/extensions/pub.new-0.1.0/a" 1M       # 还没登记（正在安装），不能删
  echo '[{"relativeLocation":"pub.ext-1.1.0"}]' > "$H/.vscode-server/extensions/extensions.json"
  # 各种缓存
  blob "$H/.npm/_cacache/x" 5M
  blob "$H/.cache/pip/x" 1M
  blob "$H/.cache/pnpm/x" 1M
  blob "$H/.local/share/pnpm/store/v11/files/a" 1M
  blob "$H/.local/share/pnpm/store/v11/files/b" 1M
  ln "$H/.local/share/pnpm/store/v11/files/b" "$H/.local/share/pnpm/store/v11/files/b-link"   # 有项目在用
  blob "$H/.local/share/pnpm/store/v10/files/c" 2M
  blob "$H/go/pkg/mod/m/x" 1M
  blob "$H/.gvm/pkgsets/go1.22.1/global/pkg/mod/m/x" 1M; chmod -R a-w "$H/.gvm/pkgsets/go1.22.1/global/pkg/mod/m"
  blob "$H/.local/share/nvm/v22.16.0/bin/node" 1M
  blob "$H/.local/share/nvm/v22.17.0/bin/node" 1M
  blob "$H/.local/share/nvm/v24.3.0/bin/node" 1M
  # 项目：一个很久没动，一个刚用过，一个很久没动但有进程在里面运行
  for p in old fresh busy; do blob "$H/proj/$p/node_modules/x/index.js" 1M; echo '{}' > "$H/proj/$p/package.json"; done
  touch -d '60 days ago' "$H/proj/old/node_modules" "$H/proj/old/package.json" "$H/proj/busy/node_modules" "$H/proj/busy/package.json"
  fake_proc 200 "node server.js" "$H/proj/busy"
  blob "$H/proj/fresh/video.mp4" 300M                           # 大文件
  # 系统目录
  blob "$S/var/cache/apt/archives/a.deb" 2M
  blob "$S/var/cache/apt/pkgcache.bin" 1M
  blob "$S/var/log/syslog.1" 1M; blob "$S/var/log/syslog.2.gz" 1M; blob "$S/var/log/syslog" 1M
  blob "$S/var/tmp/old" 1M; touch -a -d '30 days ago' "$S/var/tmp/old"; blob "$S/var/tmp/new" 1M
  blob "$S/var/crash/core.1" 1M
  make_stubs
}

fake_proc() {   # fake_proc <pid> <命令行> <cwd>
  mkdir -p "$P/$1"; printf '%s\0' $2 > "$P/$1/cmdline"; ln -sfn "$3" "$P/$1/cwd"; echo fake > "$P/$1/comm"
}

make_stubs() {
  cat > "$T/bin/pnpm" <<'EOF'
#!/usr/bin/env bash
echo "pnpm $*" >> "$T/calls"
[ "$*" = "store path" ] && echo "$HOME/.local/share/pnpm/store/v11"
exit 0
EOF
  cat > "$T/bin/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$T/calls"
[ "$1" = -s ] && printf 'Remv oldpkg [1.0]\nRemv linux-image-old [6.1]\n'
exit 0
EOF
  cat > "$T/bin/dpkg-query" <<'EOF'
#!/usr/bin/env bash
echo 1024; echo 2048
EOF
  cat > "$T/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "journalctl $*" >> "$T/calls"
[ "$1" = --disk-usage ] && echo "Archived and active journals take up 300M in the file system."
exit 0
EOF
  cat > "$T/bin/go" <<'EOF'
#!/usr/bin/env bash
case $2 in GOMODCACHE) echo "$HOME/go/pkg/mod" ;; GOCACHE) echo "$HOME/.cache/go-build" ;; esac
EOF
  chmod +x "$T/bin/"*
}

df_() {   # 在隔离环境里运行 diskfree
  HOME=$H DISKFREE_SYS=$S DISKFREE_PROC=$P PATH="$T/bin:/usr/bin:/bin" \
    bash "$SCRIPT" "$@" --roots "$H/proj" > "$T/out.log" 2>&1
}

echo "== 报告"
setup
df_ -v; rc=$?
check "报告正常退出" '[ $rc = 0 ]'
check "列出旧的 VS Code 版本" 'grep -q "bin/$C2" "$T/out.log" && grep -q "Stable-$C3" "$T/out.log" && grep -q "Stable-$C4" "$T/out.log"'
check "不列运行中的版本" '! grep -q "bin/$C1" "$T/out.log"'
check "vscode 合计 9M（2M+3M+4M+.log）" 'grep -E "^  vscode +9\.0M" "$T/out.log" >/dev/null'
check "旧扩展版本列出，新版和未登记的不列" 'grep -q "pub.ext-1.0.0" "$T/out.log" && ! grep -q "pub.ext-1.1.0" "$T/out.log" && ! grep -q "pub.new" "$T/out.log"'
check "pnpm-store 只算没被链接的文件" 'grep -E "^  pnpm-store +1\.0M" "$T/out.log" >/dev/null'
check "pnpm 旧版存储列出" 'grep -q "store/v10" "$T/out.log"'
check "nvm 只列同一大版本里的旧版" 'grep -q "v22.16.0" "$T/out.log" && ! grep -q "nvm/v22.17.0" "$T/out.log" && ! grep -q "nvm/v24.3.0" "$T/out.log"'
check "node_modules：只列过期且没有进程在用的" 'grep -q "proj/old/node_modules" "$T/out.log" && ! grep -q "proj/fresh/node_modules" "$T/out.log" && ! grep -q "proj/busy/node_modules" "$T/out.log"'
check "journal 只算超出 200M 的 100M" 'grep -E "^  journal +100\.0M" "$T/out.log" >/dev/null'
check "apt-auto 用 dpkg 大小估计（3M）" 'grep -E "^  apt-auto +3\.0M" "$T/out.log" >/dev/null'
check "大文件列出" 'grep -q "video.mp4" "$T/out.log"'
check "日志只列轮转出来的" 'grep -q "syslog.1" "$T/out.log" && grep -q "syslog.2.gz" "$T/out.log" && ! grep -qE "var/log/syslog$" "$T/out.log"'
check "/var/tmp 只列久未访问的" 'grep -q "var/tmp/old" "$T/out.log" && ! grep -q "var/tmp/new" "$T/out.log"'
check "报告没有删除任何东西" '[ -d "$H/.vscode-server/bin/$C2" ] && [ -d "$H/.npm/_cacache" ] && [ -f "$S/var/log/syslog.1" ]'

echo "== --age"
df_ -v --age 90
check "--age 90 时 60 天前的项目不列" '! grep -q "proj/old/node_modules" "$T/out.log"'

echo "== 清理 vscode"
df_ clean -n vscode
check "-n 不删除" '[ -d "$H/.vscode-server/bin/$C2" ] && [ -d "$H/.vscode-server/cli/servers/Stable-$C3" ]'
df_ clean vscode < /dev/null
check "没有 -y、读不到确认时不删除" '[ -d "$H/.vscode-server/bin/$C2" ]'
df_ clean -y vscode
check "-y 删掉旧版本" '[ ! -e "$H/.vscode-server/bin/$C2" ] && [ ! -e "$H/.vscode-server/cli/servers/Stable-$C3" ] && [ ! -e "$H/.vscode-server/cli/servers/Stable-$C4" ]'
check "保留运行中的版本和它的文件" '[ -f "$H/.vscode-server/bin/$C1/node" ] && [ -f "$H/.vscode-server/.$C1.log" ]'
check "删掉旧版本的 .log" '[ ! -e "$H/.vscode-server/.$C2.log" ] && [ ! -e "$H/.vscode-server/.cli.$C3.log" ]'
check "lru.json 去掉了已删的版本" '[ "$(cat "$H/.vscode-server/cli/servers/lru.json")" = "[]" ]'
rm -rf "$T"

echo "== 认不出运行中的版本"
setup
printf '%s\0' "$H/.vscode-server/bin/$C9/node" > "$P/100/cmdline"
df_
check "报告里提醒并跳过" 'grep -q "vscode：有 VS Code 服务端在运行" "$T/out.log"'
df_ clean -y vscode
check "一个版本都不删" '[ -d "$H/.vscode-server/bin/$C1" ] && [ -d "$H/.vscode-server/bin/$C2" ] && [ -d "$H/.vscode-server/cli/servers/Stable-$C3" ]'
rm -rf "$P/100"
df_ clean -y vscode
check "没有服务端在跑时保留最新的一个" '[ $(ls -d "$H"/.vscode-server/bin/* "$H"/.vscode-server/cli/servers/Stable-* 2>/dev/null | wc -l) = 1 ]'
rm -rf "$T"

echo "== 清理其他项"
setup
df_ clean -y npm apt pnpm-store journal
check "npm 缓存删除" '[ ! -e "$H/.npm/_cacache" ]'
check "apt 用 apt-get clean" 'grep -qx "apt-get clean" "$T/calls"'
check "pnpm 用 store prune" 'grep -qx "pnpm store prune" "$T/calls"'
check "journal 用 --vacuum-size=200M" 'grep -qx "journalctl --vacuum-size=200M" "$T/calls"'
df_ clean -y go pnpm-oldstore
check "只读的 Go 模块缓存也删掉" '[ ! -e "$H/go/pkg/mod" ] && [ ! -e "$H/.gvm/pkgsets/go1.22.1/global/pkg/mod" ]'
check "pnpm 旧存储删除，当前的保留" '[ ! -e "$H/.local/share/pnpm/store/v10" ] && [ -d "$H/.local/share/pnpm/store/v11" ]'
df_ clean -y safe
check "safe 清理日志、/var/tmp、崩溃转储、pip" '[ ! -e "$S/var/log/syslog.1" ] && [ ! -e "$S/var/tmp/old" ] && [ ! -e "$S/var/crash/core.1" ] && [ ! -e "$H/.cache/pip" ]'
check "safe 不碰当前日志和新文件" '[ -f "$S/var/log/syslog" ] && [ -f "$S/var/tmp/new" ]'
check "safe 不碰需确认的项" '[ -d "$H/proj/old/node_modules" ] && [ -d "$H/.local/share/nvm/v22.16.0" ]'
check "safe 不执行 autoremove" '! grep -q "autoremove --purge" "$T/calls"'
df_ clean -y node_modules
check "node_modules 只删过期的" '[ ! -e "$H/proj/old/node_modules" ] && [ -d "$H/proj/fresh/node_modules" ] && [ -d "$H/proj/busy/node_modules" ]'
df_ clean -y bogus; rc=$?
check "未知 ID 报错" '[ $rc != 0 ] && grep -q "没有这个 ID" "$T/out.log"'
df_ -x; rc=$?
check "未知选项报错" '[ $rc != 0 ]'

echo "== rm_path 的保护"
out=$(HOME=$H bash -c 'source "$1"; rm_path /var; rm_path /root/; rm_path "$HOME"; rm_path relative/path/x' _ "$SCRIPT" 2>&1)
check "拒绝浅路径、家目录和相对路径" '[ $(grep -c "拒绝删除\|不是绝对路径" <<<"$out") = 4 ] && [ -d "$H" ]'
rm -rf "$T"

echo
echo "通过 $PASS，失败 $FAIL"
[ "$FAIL" = 0 ]
