#!/bin/bash
# Debian/Ubuntu, systemd, run as root. Arguments are PUBLIC keys only.
set -Eeuo pipefail
trap 'echo "部署中断，行 $LINENO。修复原因后可重新运行。" >&2' ERR
die() { echo "$*" >&2; exit 1; }
step() { printf '\n[%s] %s\n' "$1" "$2"; }
[[ $# == 2 ]] || die "用法: sudo $0 TUNNEL.pub SYNC.pub"
[[ $(id -u) == 0 && -d /run/systemd/system ]] || die '需要使用 systemd 的 Linux VPS 和 root 权限。'
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
pubkey() {
  [[ -f $1 ]] && ssh-keygen -l -f "$1" >/dev/null || die "无效公钥: $1"
  awk 'NR != 1 || $1 != "ssh-ed25519" || $2 !~ /^[A-Za-z0-9+\/=]+$/ {exit 1} {print $1, $2}' "$1"
}
tunnel_key=$(pubkey "$1")
sync_key=$(pubkey "$2")
[[ $sync_key != "$tunnel_key" ]] || die '隧道和同步请使用两把独立的 Ed25519 公钥。'
[[ -r /etc/debian_version ]] || die '此脚本使用 Debian/Ubuntu 的 apt 和 debootstrap。'
base=/srv/claude-box
prefix=/usr/local/lib/claude-box
project=$base/projects/demo
exec 9>/run/lock/claude-box-deploy.lock
flock -n 9 || die '另一个部署正在执行。'
stage=$(mktemp -d /var/tmp/claude-box.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
step 1/5 '安装系统软件包'
apt-get update -qq
apt-get install -y -qq --no-install-recommends bubblewrap debootstrap debian-archive-keyring ca-certificates \
  python3 curl jq nftables openssh-server rsync sudo acl git xvfb xauth >/dev/null
/usr/bin/bwrap --help | grep -F -- '--disable-userns' >/dev/null || die '需要支持 --disable-userns 的 bubblewrap。'
bwrap_ok() { sudo -u nobody /usr/bin/bwrap --unshare-all --unshare-user --disable-userns --ro-bind / / --chdir / true 2>/dev/null; }
if ! bwrap_ok && [[ $(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null) == 1 ]]; then
  # Ubuntu 23.10+ denies unprivileged user namespaces to programs without their own AppArmor profile.
  cat > /etc/apparmor.d/claude-box-bwrap <<'AA'
abi <abi/4.0>,
include <tunables/global>

profile claude-box-bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
}
AA
  apparmor_parser -r /etc/apparmor.d/claude-box-bwrap
fi
bwrap_ok || die '系统不允许 bubblewrap 创建非特权用户命名空间。'
[[ -x /usr/bin/rrsync ]] || die '需要包含 /usr/bin/rrsync 的 rsync 软件包。'
[[ -s /etc/ssh/ssh_host_ed25519_key.pub ]] || die '缺少 SSH 的 Ed25519 主机密钥 /etc/ssh/ssh_host_ed25519_key.pub。'
step 2/5 '准备 Orca 服务端'
if ! command -v orca-ide >/dev/null; then
  if [[ -n ${ORCA_DEB:-} ]]; then
    pkg=$(realpath -e "$ORCA_DEB")
  else
    arch=$(dpkg --print-architecture)
    case $arch in
      amd64) manifest='latest-linux.yml' ;;
      arm64) manifest='latest-linux-arm64.yml' ;;
      *) die "Orca 没有 $arch 的 deb 包。" ;;
    esac
    # The updater manifest has a fixed name, so no rate-limited GitHub API call is needed.
    latest=https://github.com/stablyai/orca/releases/latest/download
    curl -fsSL --retry 3 "$latest/$manifest" -o "$stage/manifest.yml"
    read -r name sha < <(awk -v suffix="_$arch.deb" '
      $1 == "-" && $2 == "url:" { url = $3; next }
      $1 == "sha512:" && substr(url, length(url) - length(suffix) + 1) == suffix { print url, $2; exit }
      { url = "" }' "$stage/manifest.yml") || true
    [[ ${name:-} == orca-ide_*_"$arch".deb && $name =~ ^[A-Za-z0-9._+-]+$ && ${sha:-} =~ ^[A-Za-z0-9+/]{86}==$ ]] ||
      die '发行清单里没有 deb 包及其 SHA512，可通过 ORCA_DEB 传入已经验证的官方 deb。'
    pkg=$stage/orca.deb
    curl -fsSL --retry 3 "$latest/$name" -o "$pkg"
    echo "$(base64 -d <<<"$sha" | od -An -v -tx1 | tr -d ' \n')  $pkg" | sha512sum -c --quiet -
  fi
  apt-get install -y -qq --no-install-recommends "$pkg" >/dev/null
fi
orca=$(command -v orca-ide)
"$orca" serve --help > "$stage/serve-help"
for flag in --bind --refuse-public --no-pairing; do
  grep -q -- "$flag" "$stage/serve-help" || die "请更新 Orca，缺少 $flag"
done

step 3/5 '创建专用账号，准备沙箱根文件系统（首次需要几分钟）'
account() {
  local name=$1 home=$2 shell=$3
  if getent passwd "$name" >/dev/null; then
    [[ $(getent passwd "$name" | cut -d: -f6-7) == "$home:$shell" ]] || die "已有同名账号 $name，配置不匹配。"
  else
    useradd --system --user-group --home-dir "$home" --no-create-home --shell "$shell" "$name"
  fi
}
account cb-orca /var/lib/cb-orca /bin/bash
account cb-agent "$base/home" /usr/sbin/nologin
account cb-egress /nonexistent /usr/sbin/nologin
account cb-tunnel /var/lib/cb-tunnel /bin/dash
account cb-sync /var/lib/cb-sync /bin/dash
getent group cb-read >/dev/null || groupadd --system cb-read
for name in cb-orca cb-sync; do usermod -aG cb-read "$name"; done
install -d -m 0755 "$prefix/bin" /etc/claude-box "$base/projects"
install -d -m 0700 -o cb-orca -g cb-orca /var/lib/cb-orca
install -d -m 0700 -o cb-agent -g cb-agent "$base/home"
install -d -m 2750 -o cb-agent -g cb-read "$project"
setfacl -m d:u::rwx,d:g::r-x,d:o::--- "$project"
touch "$base/host-only"
chmod 0600 "$base/host-only"
if [[ ! -d $base/rootfs ]]; then
  # Prepare outside the live path. An interrupted bootstrap cannot become the runtime.
  find "$base" -maxdepth 1 -name '.rootfs.*' -exec rm -rf --one-file-system {} + || true
  cache=$base/.debootstrap-cache
  install -d -m 0700 "$cache"
  for try in 1 2 3; do
    build=$(mktemp -d "$base/.rootfs.XXXXXXXX")
    if debootstrap --variant=minbase --cache-dir="$cache" \
        --include=bash,ca-certificates,curl,git,jq,python3,socat,ripgrep,libatomic1,libstdc++6,util-linux \
        bookworm "$build" https://deb.debian.org/debian >"$stage/debootstrap.log" 2>&1; then
      break
    fi
    tail -n 5 "$stage/debootstrap.log" >&2
    rm -rf --one-file-system "$build" || true
    ((try < 3)) || die '多次下载 Debian 软件包失败。请检查 VPS 网络后重新运行同一条命令。'
    echo "下载中断，第 $((try + 1)) 次重试…"
  done
  rm -rf "$cache"
  mkdir -p "$build/home/claude" "$build/workspace"
  printf 'claude:x:%s:%s::/home/claude:/bin/bash\n' "$(id -u cb-agent)" "$(id -g cb-agent)" >> "$build/etc/passwd"
  printf 'claude:x:%s:\n' "$(id -g cb-agent)" >> "$build/etc/group"
  # debootstrap can copy the host's hosts/resolver settings. Guest uses only loopback + proxy.
  rm -f "$build/etc/resolv.conf" "$build/etc/hosts" "$build/etc/hostname" "$build/etc/machine-id"
  printf '127.0.0.1 localhost claude-box\n::1 localhost\n' > "$build/etc/hosts"
  printf 'claude-box\n' > "$build/etc/hostname"
  : > "$build/etc/resolv.conf"
  chmod 0755 "$build"
  mv -T "$build" "$base/rootfs"
fi
step 4/5 '安装沙箱入口，配置 SSH 账号和出口代理'
install -m 0755 "$src"/{sandbox,check} "$prefix/"
install -m 0755 "$src/claude-box" "$prefix/bin/claude"
# Orca terminals source /etc/profile, which resets PATH; the sandbox entry must stay first.
printf 'PATH=%s/bin:$PATH\n' "$prefix" > "$stage/profile"
install -m 0644 "$stage/profile" /var/lib/cb-orca/.bash_profile
[[ $(sudo -H -u cb-orca bash -lc 'command -v claude') == "$prefix/bin/claude" ]] ||
  die 'cb-orca 登录 shell 中的 claude 没有指向沙箱入口，请检查 /etc/profile 和 /var/lib/cb-orca/.bash_profile。'
install -m 0644 "$src/egress.py" "$prefix/"
[[ -e /etc/claude-box/domains ]] || install -m 0644 "$src/domains" /etc/claude-box/domains
printf 'cb-orca ALL=(cb-agent) NOPASSWD: %s/sandbox claude *\ncb-orca ALL=(cb-agent) NOPASSWD: %s/sandbox claude\n' "$prefix" "$prefix" > "$stage/sudoers"
visudo -cf "$stage/sudoers" >/dev/null
install -m 0440 "$stage/sudoers" /etc/sudoers.d/claude-box

keyfile() {
  local d=/var/lib/$1/.ssh
  install -d -m 0755 "/var/lib/$1" "$d"
  printf '%s %s\n' "$2" "$3" > "$stage/key"
  install -m 0644 "$stage/key" "$d/authorized_keys"
}
install -d /etc/ssh/sshd_config.d
cat > "$stage/ssh.conf" <<'SSH'
Match User cb-tunnel
    AuthenticationMethods publickey
    AllowTcpForwarding local
    AllowStreamLocalForwarding no
    PermitOpen 127.0.0.1:17668
    MaxSessions 0
Match User cb-sync
    AuthenticationMethods publickey
    DisableForwarding yes
Match all
SSH
ssh_conf=/etc/ssh/sshd_config.d/40-claude-box.conf
[[ ! -f $ssh_conf ]] || cp -p "$ssh_conf" "$stage/ssh.previous"
install -m 0644 "$stage/ssh.conf" "$ssh_conf"
verify_ssh() {
  /usr/sbin/sshd -t &&
    /usr/sbin/sshd -T -C user=cb-tunnel,host=localhost,addr=127.0.0.1 > "$stage/sshd-effective" &&
    grep -qx 'allowtcpforwarding local' "$stage/sshd-effective" &&
    grep -qx 'maxsessions 0' "$stage/sshd-effective" &&
    /usr/sbin/sshd -T -C user=cb-sync,host=localhost,addr=127.0.0.1 > "$stage/sshd-effective" &&
    grep -qx 'disableforwarding yes' "$stage/sshd-effective"
}
if ! verify_ssh || ! systemctl reload ssh; then
  if [[ -e $stage/ssh.previous ]]; then cp -p "$stage/ssh.previous" "$ssh_conf"; else rm -f "$ssh_conf"; fi
  die '已撤回本次 sshd 配置更新。请检查 sshd Include/Match 配置及 ssh 服务状态。'
fi
keyfile cb-sync "restrict,command=\"/usr/bin/rrsync -ro $project\"" "$sync_key"
keyfile cb-tunnel 'restrict,port-forwarding,permitopen="127.0.0.1:17668",command="/bin/false"' "$tunnel_key"

install -m 0755 "$src/firewall" "$prefix/"
cat > /etc/systemd/system/claude-box-firewall.service <<UNIT
[Unit]
Description=Claude egress UID firewall
After=nftables.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$prefix/firewall
UNIT
cat > /etc/systemd/system/claude-box-egress.socket <<'UNIT'
[Unit]
Description=Claude sandbox HTTPS proxy socket
[Socket]
ListenStream=/run/claude-box-egress.sock
SocketUser=root
SocketGroup=cb-agent
SocketMode=0660
[Install]
WantedBy=sockets.target
UNIT
cat > /etc/systemd/system/claude-box-egress.service <<UNIT
[Unit]
Requires=claude-box-firewall.service
After=claude-box-firewall.service
[Service]
User=cb-egress
ExecStart=/usr/bin/python3 -I $prefix/egress.py
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
UNIT
cat > /etc/systemd/system/claude-box-orca.service <<UNIT
[Unit]
Description=Orca remote Claude workspace
After=network.target claude-box-egress.socket
Requires=claude-box-egress.socket
[Service]
User=cb-orca
Group=cb-orca
WorkingDirectory=$project
Environment=HOME=/var/lib/cb-orca
Environment=PATH=$prefix/bin:/usr/local/bin:/usr/bin:/bin
Environment=ORCA_SERVE_RUNTIME=orcad
ExecStart=$orca serve --port 17668 --bind 127.0.0.1 --pairing-address 127.0.0.1 --refuse-public --no-pairing
Restart=on-failure
RestartSec=5
UMask=0077
[Install]
WantedBy=multi-user.target
UNIT
step 5/5 '安装 Claude Code，启动 Orca'
systemctl daemon-reload
systemctl restart claude-box-firewall.service
systemctl enable --now claude-box-egress.socket
systemctl try-restart claude-box-egress.service
sudo -H -u cb-agent "$prefix/sandbox" check
if ! sudo -H -u cb-agent "$prefix/sandbox" claude --version 2>/dev/null; then
  sudo -H -u cb-agent "$prefix/sandbox" install
fi
systemctl enable --now claude-box-orca.service
as_orca() { sudo -H -u cb-orca -- "$orca" "$@"; }
for ((i=0; i<40; i++)); do
  if as_orca repo list --json > "$stage/repos" 2>/dev/null && jq -e '.ok != false' "$stage/repos" >/dev/null; then break; fi
  sleep 1
done
as_orca repo add --path "$project" --kind folder --json > "$stage/repo-add" ||
  { cat "$stage/repo-add" >&2; die '在 Orca 中注册项目目录失败。'; }
hostkey=$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)
printf '\n部署完成。回到 Mac 终端运行下面这条命令，启用 Orca 隧道和文件同步：\n\n'
# shellcheck disable=SC2088 # The Mac shell expands ~.
printf "~/.claude-box/claude-box install '%s'\n" "$hostkey"
printf '\n然后在本地 Orca 打开 Settings → Remote Orca Servers → Add Server，粘贴下面的配对链接。它相当于远端 Orca 的登录凭据，不要分享：\n\n'
if ! as_orca pair --address 127.0.0.1 --json | jq -er .result.pairingUrl; then
  echo '没能生成配对链接。稍后在这里运行: sudo -H -u cb-orca orca-ide pair --address 127.0.0.1'
fi
