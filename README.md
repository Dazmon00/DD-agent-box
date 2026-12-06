# Orca 远程 Claude 工作区

Mac 上的 Orca 通过 SSH 隧道连接 VPS 上的 Orca 服务端。Claude 运行在独立的 Bubblewrap 沙箱里，碰不到 SSH 凭据和宿主的其他文件，项目从 VPS 单向同步到 Mac。第一版固定使用一个项目 `demo`。[架构图](docs/远程-Claude-工作区架构.svg)

## 安装

一共三条命令：Mac 上一条，VPS 上一条，再回 Mac 一条。登录 VPS 用平常的 SSH 客户端（比如 XTerminal）即可，不需要在 Mac 上配置 ssh 别名或上传文件。Mac 端只用系统自带的 OpenSSH、rsync 和 launchd。

### 1. Mac：生成专用密钥

在 Mac 的「终端」运行，把地址换成 VPS 的 IP 或域名。SSH 端口不是 22 时，在地址后面加上端口，例如 `init 203.0.113.10 2222`。

```bash
curl -fsSL https://raw.githubusercontent.com/Dazmon00/DD-agent-box/main/scripts/mac/client.sh | bash -s -- init 你的VPS地址
```

它在 `~/.claude-box/` 生成两把专用密钥：一把只能打开 Orca 隧道，一把只能只读拉取项目。结束时打印第 2 步的命令，命令里带的是这两把密钥的**公钥**，可以放心复制到 VPS。

### 2. VPS：一条命令安装

用 XTerminal 以 root 或有 sudo 权限的账号登录 VPS，粘贴运行第 1 步打印的命令。它的样子是：

```bash
curl -fsSL https://raw.githubusercontent.com/Dazmon00/DD-agent-box/main/install.sh | bash -s -- 'ssh-ed25519 AAAA…' 'ssh-ed25519 AAAA…'
```

要求 Debian 12/13 或 Ubuntu 24.04（systemd），内核支持非特权用户命名空间。安装时需要访问 GitHub、Debian 软件源和 Anthropic，首次约需几分钟。它会安装官方 Orca 服务端（按发行清单校验 SHA512）、构建沙箱、创建专用系统账号和服务，检查 sshd 配置无误后才重新加载。Ubuntu 默认用 AppArmor 禁止普通程序创建用户命名空间，安装脚本会为 `/usr/bin/bwrap` 单独添加一份只放开这一项的配置 `/etc/apparmor.d/claude-box-bwrap`。同一条命令可以重复运行，用于修复或更新。

结束时会打印两样东西：第 3 步要在 Mac 上运行的命令，和 Orca 配对链接。

### 3. Mac：启用隧道和同步

回到 Mac 终端，粘贴运行 VPS 打印的命令。它的样子是：

```bash
~/.claude-box/claude-box install 'ssh-ed25519 AAAA…'
```

参数是 VPS 的 SSH 主机公钥，之后 Mac 只连接这台主机。命令会先拉取一次项目，再安装两个随登录自动运行的后台任务：Orca 隧道，以及每 30 秒一次的文件同步。项目副本在 `~/Projects/ClaudeRemote/demo`。

### 4. 配对 Orca

在本地 Orca 打开 **Settings → Remote Orca Servers → Add Server**，粘贴第 2 步打印的配对链接。链接相当于远端 Orca 的登录凭据，不要分享。丢了可以在 XTerminal 里重新生成：`sudo -H -u cb-orca orca-ide pair --address 127.0.0.1`。两端的 `127.0.0.1:17668` 由 SSH 隧道连通，VPS 上的 Orca 只监听回环地址，Mac 上这个端口需要空闲。[Orca 远端服务](https://orca.dev/docs/remote-servers)

XTerminal 只用来登录 VPS 执行安装和维护命令。隧道和同步由 Mac 的后台任务负责，与 XTerminal 是否打开无关。

## 使用 Claude

选择已注册的远端文件夹 `/srv/claude-box/projects/demo`，在 Orca 里新建 Claude 智能体即可。部署脚本让 `cb-orca` 的登录 shell 优先找到管理员拥有的入口 `/usr/local/lib/claude-box/bin/claude`，实际的 Claude 可执行文件保存在沙箱内。Orca 的终端模式、Chat 模式，以及它在后台调用的 `claude -p`，都经过这个入口。也可以在这个远端项目的 Orca 终端里直接输入 `claude`。

建议在远端的 **Settings → Agents** 把 Claude 设为 **CLI/Terminal** 方式，这是实测过的路径。Chat 模式传给 Claude 的附件目录位于沙箱外，Claude 读不到附件；登录后的完整 Chat 对话也尚未实测。

首次在终端里按 Claude 提示完成专用账号登录，凭据写入沙箱的持久化家目录。Orca 默认以 `--dangerously-skip-permissions` 启动 Claude，执行命令前不再逐条确认，约束它的是沙箱边界。需要逐条确认时，在 Settings → Agents 修改 Claude 的权限模式。Orca 传入的宿主环境变量、hook 令牌和个人 SSH agent 都不进入沙箱。管理员如需在同一环境安装用户级 CLI，可在 VPS 执行 `sudo -H -u cb-agent /usr/local/lib/claude-box/sandbox shell`。项目代码、测试、构建及项目提供的启动脚本均在这里或 Claude 的沙箱内运行；远端 Orca 普通终端属于控制服务账号。这个版本使用普通文件夹项目，切换到其他 Orca 工作树时启动器会提示路径不匹配。[Orca 智能体设置](https://orca.dev/docs/settings)

## 验证同步和隔离

让 Claude 在项目里新建 `hello.txt`。Mac 登录期间每 30 秒拉取一次，休眠或断网期间的更新会在恢复连接后的下一轮拉取。也可以在 Mac 上手动检查：

```bash
~/.claude-box/claude-box sync
cat ~/Projects/ClaudeRemote/demo/hello.txt
~/.claude-box/claude-box status
```

远端是写入端。同名文件按远端版本更新，本地独有文件保留。默认排除 `.git`、`.env*`、`node_modules`，只接收普通文件、目录和限定在项目内的相对符号链接。比较以 rsync 的大小及修改时间为准。本地修改不会回传。同步账号的强制命令是 `rrsync -ro`，只能读取指定项目。隧道账号只允许转发到 Orca 回环端口。[rrsync 文档](https://download.samba.org/pub/rsync/rrsync.1)

在 XTerminal 里可以随时复验沙箱。检查包括项目写入、宿主标记文件和凭据套接字不可见、独立进程权限、仅回环网卡、阻断直连和拒绝非白名单域名。

```bash
sudo -H -u cb-agent /usr/local/lib/claude-box/sandbox check
sudo systemctl status claude-box-orca.service claude-box-egress.socket
```

## 运行边界与维护

- **文件与进程**：Bubblewrap 只读挂载单独构建的 Debian 根文件系统。持久可写位置为 `/workspace` 和 `/home/claude`，临时目录随会话释放。沙箱与宿主共享 Linux 内核，内核版本等部分信息仍可见。
- **网络**：沙箱只有回环网卡。socat 将沙箱内的本地 HTTP 代理连接转给指定 Unix 套接字，宿主进程按精确域名放行 HTTPS CONNECT 的 443 端口，解析并检查公网目的 IP。nftables 对代理账号另行过滤 IPv4 和 IPv6。初始名单包含 Claude 安装、登录、API 和常用包源。管理员可修改 `/etc/claude-box/domains`（每行一个小写域名）并运行 `sudo systemctl try-restart claude-box-egress.service`。防火墙管理工具如清空整张规则集，应运行 `sudo systemctl restart claude-box-firewall.service` 恢复本项目规则。Claude 提示 `ERR_PROXY_TUNNEL` 时，先确认目标域名在名单中，再确认 VPS 的 DNS 返回公网地址：代理会拒绝解析到内网或 `198.18.0.0/15` 等保留网段的域名。[Anthropic 网络要求](https://code.claude.com/docs/en/network-config)
- **项目内容不能被服务账号执行**：项目目录属于 `cb-agent`，git 的属主检查会拒绝 `cb-orca` 在这里运行 git，所以 Orca 读不到这个项目的 git 状态，这是预期行为。不要为 `cb-orca` 添加 `safe.directory` 例外，否则 Claude 写入 `.git/config` 的钩子命令会以 `cb-orca` 身份在沙箱外执行。同理，不要在 Orca 里批准或手动运行这个项目 `orca.yaml` 中的 setup/archive 脚本。需要查看 git 状态时，在 Claude 的沙箱里运行 git。
- **账号**：`cb-orca` 运行 Orca，`cb-agent` 运行 Claude。两者分开保存登录状态。部署脚本会写入 `/var/lib/cb-orca/.bash_profile`，让 Orca 终端里的 `claude` 指向沙箱入口，重跑时会覆盖这个文件。`cb-sync`、`cb-tunnel` 分别接受客户端两把专用密钥。`cb-egress` 只提供出口代理。重跑第 2 步的命令会保留项目、Claude 家目录、Orca 配对身份及管理员调整的域名列表；换成新公钥重跑会替换相应专用账号的授权。VPS 日志可用 `sudo journalctl -u claude-box-orca -u claude-box-egress -n 80` 查看。
- **Mac 端**：`~/.claude-box/claude-box stop` 停用后台任务，项目副本、密钥和服务器上的会话会保留，日志在 `~/.claude-box/logs/`。用同一地址重跑第 1 步的命令会更新客户端，之后运行 `~/.claude-box/claude-box install` 重新加载后台任务。更换 VPS 时先运行 stop，把 `~/.claude-box` 和项目副本移到别处，再从第 1 步开始。
