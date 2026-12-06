#!/bin/bash
# Run on the VPS, as root or a sudo user:
#   curl -fsSL https://raw.githubusercontent.com/Dazmon00/DD-agent-box/main/install.sh | bash -s -- 'TUNNEL_KEY' 'SYNC_KEY'
# Both arguments are the PUBLIC keys printed by the Mac client's init.
set -euo pipefail
repo=Dazmon00/DD-agent-box
die() { echo "$*" >&2; exit 1; }
as_root() { if [[ $(id -u) == 0 ]]; then "$@"; else sudo -- "$@"; fi; }
main() {
  [[ $(uname -s) == Linux ]] || die '这条命令要在 VPS 上运行。'
  [[ $# == 2 ]] || die '需要两把公钥参数。请复制 Mac 上 init 打印的完整命令。'
  [[ $(id -u) == 0 ]] || command -v sudo >/dev/null || die '当前账号不是 root，系统也没有 sudo。请切换到 root 后重新运行。'
  tmp=$(mktemp -d)
  trap 'rm -rf -- "$tmp"' EXIT
  echo '下载安装文件…'
  curl -fsSL --retry 3 "https://codeload.github.com/$repo/tar.gz/refs/heads/main" | tar -xz -C "$tmp" --strip-components=1
  printf '%s\n' "$1" > "$tmp/tunnel.pub"
  printf '%s\n' "$2" > "$tmp/sync.pub"
  as_root bash "$tmp/scripts/vps/deploy.sh" "$tmp/tunnel.pub" "$tmp/sync.pub" </dev/null
}
# Called last: a download cut off mid-pipe never reaches this line.
main "$@"
