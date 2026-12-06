#!/bin/bash
# macOS built-in bash / OpenSSH / rsync / launchd.
set -euo pipefail
umask 077
repo=https://raw.githubusercontent.com/Dazmon00/DD-agent-box/main
state="$HOME/.claude-box"
self="$state/claude-box"
keys="$state/keys"
conf="$state/ssh_config"
copy="$HOME/Projects/ClaudeRemote/demo"
agents="$HOME/Library/LaunchAgents"
domain="gui/$(id -u)"
label=local.ddbox
die() { echo "$*" >&2; exit 1; }
usage() {
  cat <<'TXT'
claude-box init VPS地址 [SSH端口]   生成专用密钥，打印要在 VPS 上运行的安装命令
claude-box install VPS主机公钥      信任这台 VPS，启用 Orca 隧道和每 30 秒的文件同步
claude-box sync                    立即拉取项目
claude-box tunnel                  在前台运行 Orca 隧道
claude-box status | stop           查看或停止后台任务
TXT
}
[[ $(uname -s) == Darwin ]] || die '此客户端适用于 macOS。'
cmd=${1:-help}
shift || true
if [[ $cmd == help || $cmd == --help ]]; then usage; exit 0; fi
if [[ $cmd == init ]]; then
  [[ $# == 1 || $# == 2 ]] || die '用法: init VPS地址 [SSH端口]'
  host=$1 port=${2:-22}
  [[ $host =~ ^[a-zA-Z0-9:][a-zA-Z0-9.:-]*$ ]] || die '请输入 VPS 的 IP 或 DNS 主机名。'
  [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || die '端口无效。'
  mkdir -p "$keys"
  tmp=$(mktemp "$state/.config.XXXXXXXX")
  trap 'rm -f "$tmp" "$self.new"' EXIT
  cat > "$tmp" <<CFG
Host cb-tunnel cb-files
  HostName $host
  Port $port
  HostKeyAlias claude-box
  UserKnownHostsFile "$state/known_hosts"
  ForwardAgent no
  IdentitiesOnly yes
  BatchMode yes
  StrictHostKeyChecking yes
  ServerAliveInterval 20
  ServerAliveCountMax 3
  ConnectTimeout 10
Host cb-tunnel
  User cb-tunnel
  IdentityFile "$keys/tunnel"
Host cb-files
  User cb-sync
  IdentityFile "$keys/sync"
CFG
  if [[ -f $conf ]] && ! cmp -s "$conf" "$tmp"; then
    die "已有另一台 VPS 的配置。请先运行 stop，把 $state 和 $copy 移到别处备份，再重新 init。"
  fi
  if [[ ! -f $conf && -d $copy && -n $(ls -A "$copy") ]]; then
    die "本地目标已有文件，请先将 $copy 移至备份目录。"
  fi
  # Run through curl | bash, there is no script file to copy.
  if [[ -f ${BASH_SOURCE[0]:-} ]]; then
    [[ ${BASH_SOURCE[0]} -ef $self ]] || cp "${BASH_SOURCE[0]}" "$self.new"
  else
    curl -fsSL "$repo/scripts/mac/client.sh" -o "$self.new"
  fi
  for name in tunnel sync; do
    if [[ ! -e $keys/$name ]]; then
      [[ ! -e $keys/$name.pub ]] || die "仅剩公钥 $name.pub，请先恢复对应私钥。"
      ssh-keygen -q -t ed25519 -N '' -C "claude-box-$name" -f "$keys/$name"
    fi
    [[ -s $keys/$name.pub ]] || ssh-keygen -y -f "$keys/$name" > "$keys/$name.pub"
  done
  mv -f "$tmp" "$conf"
  if [[ -e $self.new ]]; then
    chmod 0700 "$self.new"
    mv -f "$self.new" "$self"
  fi
  mkdir -p "$copy"
  printf '\n下一步：用 XTerminal 等 SSH 客户端登录 VPS（root 或有 sudo 权限的账号），运行下面这条命令：\n\n'
  printf "curl -fsSL %s/install.sh | bash -s -- '%s' '%s'\n\n" "$repo" \
    "$(cut -d' ' -f1,2 "$keys/tunnel.pub")" "$(cut -d' ' -f1,2 "$keys/sync.pub")"
  exit
fi
[[ -f $conf && -x $self ]] || die '请先运行 init。'
case "$cmd" in
  transport)
    # rsync splits -e on spaces, so it calls this by name rather than by path.
    exec /usr/bin/ssh -F "$conf" "$@"
    ;;
  tunnel)
    exec /usr/bin/ssh -F "$conf" -NT -o ExitOnForwardFailure=yes \
      -L 127.0.0.1:17668:127.0.0.1:17668 cb-tunnel
    ;;
  sync)
    exec /usr/bin/lockf -k -t 0 "$state/pull.lock" "$self" _pull
    ;;
  _pull)
    # Transfer ordinary files and safe relative links; retain destination-only files.
    export PATH="$state:/usr/bin:/bin"
    [[ -d $copy && ! -L $copy ]] || die "本地副本目录无效: $copy"
    exec /usr/bin/rsync -rlt --safe-links --timeout=60 --exclude=.git '--exclude=.env*' --exclude=node_modules \
      -e 'claude-box transport' cb-files:./ "$copy/"
    ;;
  install)
    if (($#)); then
      read -r kind key _ <<<"$*"
      [[ $kind == ssh-ed25519 && $key =~ ^[A-Za-z0-9+/]+=*$ ]] ||
        die '主机公钥格式不对。请复制 VPS 安装结束时打印的完整命令。'
      printf 'claude-box %s %s\n' "$kind" "$key" > "$state/known_hosts.new"
      ssh-keygen -l -f "$state/known_hosts.new" >/dev/null || die '主机公钥无效。'
      mv -f "$state/known_hosts.new" "$state/known_hosts"
    fi
    [[ -s $state/known_hosts ]] || die '缺少 VPS 主机公钥。请复制 VPS 安装结束时打印的完整命令。'
    echo '拉取项目…'
    "$self" sync || die '拉取失败。请确认 VPS 地址、端口，以及 VPS 上的安装已经完成。'
    "$self" _plists
    for job in tunnel sync; do
      if launchctl print "$domain/$label.$job" >/dev/null 2>&1; then launchctl bootout "$domain/$label.$job"; fi
      launchctl bootstrap "$domain" "$agents/$label.$job.plist"
    done
    for ((i=0; i<15; i++)); do
      if /usr/bin/nc -z 127.0.0.1 17668 2>/dev/null; then
        echo "已启用 Orca 隧道和每 30 秒一次的同步。项目副本: $copy"
        exit
      fi
      sleep 1
    done
    die "后台任务已安装，但隧道还没连上。请查看 $state/logs/tunnel.log。"
    ;;
  _plists)
    mkdir -p "$agents" "$state/logs"
    for job in tunnel sync; do
      plist="$agents/$label.$job.plist"
      tmp=$(mktemp "$agents/.$label.XXXXXXXX")
      /usr/bin/plutil -create xml1 "$tmp"
      /usr/bin/plutil -insert Label -string "$label.$job" "$tmp"
      /usr/bin/plutil -insert ProgramArguments -array "$tmp"
      /usr/bin/plutil -insert ProgramArguments.0 -string "$self" "$tmp"
      /usr/bin/plutil -insert ProgramArguments.1 -string "$job" "$tmp"
      /usr/bin/plutil -insert RunAtLoad -bool YES "$tmp"
      if [[ $job == tunnel ]]; then
        /usr/bin/plutil -insert KeepAlive -bool YES "$tmp"
        /usr/bin/plutil -insert ThrottleInterval -integer 10 "$tmp"
      else
        /usr/bin/plutil -insert StartInterval -integer 30 "$tmp"
      fi
      /usr/bin/plutil -insert StandardErrorPath -string "$state/logs/$job.log" "$tmp"
      /usr/bin/plutil -lint "$tmp" >/dev/null
      mv -f "$tmp" "$plist"
    done
    ;;
  status)
    for job in tunnel sync; do
      echo "$label.$job"
      launchctl print "$domain/$label.$job" 2>/dev/null | grep -E '^[[:space:]]*(state|runs|last exit code) =' ||
        echo '    未安装'
    done
    ;;
  stop)
    for job in tunnel sync; do
      plist="$agents/$label.$job.plist"
      if launchctl print "$domain/$label.$job" >/dev/null 2>&1; then launchctl bootout "$domain/$label.$job"; fi
      [[ ! -e $plist ]] || rm -- "$plist"
    done
    ;;
  *) usage; exit 2 ;;
esac
