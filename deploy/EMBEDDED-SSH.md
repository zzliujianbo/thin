# 直接用 SSH 接入 Thin（Linux）

`thin --ssh-listen 127.0.0.1:2222` 启动一个守护进程，同时提供本机 Unix socket 和指定 TCP 地址的 SSH 入口。只需本机服务时用 `thin --daemon`；两个选项不能组合。此模式使用 libssh，不需要第二个 sshd，不依赖 PAM、系统密码或 `linger`。客户端不需要安装 Thin。

在服务器本机运行 `thin --sessions` 可查看同一账户下当前守护进程的会话 ID、项目路径、状态和标题，无须连接 SSH 或打开 TUI。它不接管会话。可在交互界面用 `/resume` 选择对话，也可在服务器的项目目录中用 `thin -c` 续接最近保存的会话。标题未设置时显示 `—`，状态暂时取不到时显示“未知”。旧版守护服务不支持此命令时会明确提示，不会启动第二个实例。

## 身份、密钥与权限

执行权限属于启动服务的系统用户，不随连接者或钥匙改变。以 root 运行时，所有获准连接者都能通过 Thin 执行 root 权限的工具。只给互相信任的设备授权；TUI 不是沙箱。

服务按照有效 UID 查找系统账户家目录，而不是拿连接者提交的路径或 `$HOME` 选择密钥。SSH 用户名必须匹配此账户。客户端授权来自 `~/.ssh/authorized_keys`（不是 `id_*.pub`，也不会读取客户端私钥）；新连接重新检查名单。移除公钥不追溯终止已有连接。文件必须具有可信的所有者和权限。只识别实现支持的公钥行选项，不认识的选项不能凭该行登录；`no-port-forwarding` 禁止该密钥的 TCP 转发，`no-pty` 不允许进入终端。本入口不是 sshd，不读取 sshd 的 Match、AuthorizedKeysCommand、密码或 CA 配置。

root 默认使用现有的 `/etc/ssh/ssh_host_ed25519_key`，不会覆盖它，也不会为读取它改变权限。普通账户首次启用时生成并保存自己的 `~/.thin/ssh_host_ed25519_key`。仅需隔离测试或自管路径时，可由管理员同时指定 `THIN_SSH_AUTHORIZED_KEYS` 和 `THIN_SSH_HOST_KEY` 两个绝对路径；指定后只使用这些文件，不回退到系统密钥。首次使用或已有信任不匹配时，请通过可信渠道核对指纹；不要关闭主机密钥校验。对于部署在 root 账户的服务，可在管理连接上运行 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`。Mac 曾信任同一主机的**同一把密钥**时通常不必重新确认，但不同主机别名、不同算法或冲突的 2222 记录可能例外。认证名单支持普通 Ed25519、RSA、ECDSA 公钥；证书、硬件安全密钥类型及带 `from=`、`command=`、`restrict` 等未实现策略的行不能用于此入口。

## 使用

以下假设 `dev` 是 Mac 上已有的 SSH 别名，且远端账户与守护进程一致。否则显式指定，例如 `ssh -p 2222 root@dev`。

```sh
ssh -p 2222 dev
ssh -p 2222 -o ExitOnForwardFailure=yes -L 8080:127.0.0.1:3000 dev
ssh -p 2222 -o ExitOnForwardFailure=yes -R 9000:127.0.0.1:5173 dev
ssh -p 2222 -o ExitOnForwardFailure=yes -N -L 8080:127.0.0.1:3000 dev
```

`-L` 的目标从服务器连接，`-R` 的目标从客户端连接。`-R` 默认只在服务端回环地址监听；`0.0.0.0`、`*` 等不能静默对外开放。不要为了让一个开发服务可用就放开所有公网监听。单连接最多 64 条 TCP 通道及 16 个反向监听请求；单次 `-L` 目的地址解析与建连合计最多等待约 1.5 秒。可在同一连接同时打开多个隧道和一个终端；`-N` 不创建会话或发起推理。断线清理该连接的监听端口和隧道；守护服务已有的任务不因断开终端而结束。重连后可通过 `/resume` 选择仍在运行或已保存的会话。关闭守护服务或机器断电**不能保证任务继续**。不开放系统 shell、远程 exec、SFTP 或代理凭据转发。

## 系统级服务（不依赖用户登录）

安装 Zig、libssh 的开发/运行依赖并构建 `./install.sh`。`deploy/thin-ssh.service` 是使用 root、IPv4 `0.0.0.0:2222` 的**显式示例**；按实际授权审阅账户、端口和安全组再安装。换账户时同时设置 `User`、`HOME`、`WorkingDirectory` 和凭据环境文件路径。请勿与另一个守护进程共享活动会话或同时绑定相同端口。

**已安装旧 unit 的升级迁移：**升级二进制时，须同步修改已安装 `thin-ssh.service` 的 `ExecStart`：移除 `--daemon`，保留 `--ssh-listen` 和原监听地址。先执行 `systemctl daemon-reload`，再执行 `systemctl restart thin-ssh.service`；旧写法会被拒绝，不会回退为本机服务。重启会中断此实例的任务，请安排在维护时段。

```sh
install -m 0644 deploy/thin-ssh.service /etc/systemd/system/thin-ssh.service
systemctl daemon-reload
systemctl enable --now thin-ssh.service
systemctl status thin-ssh.service
ss -ltnp 'sport = :2222'
```

服务使用私有运行目录 `/run/thin-embedded`，由系统级 systemd 管理。在服务器上，以服务账户正常登录后直接运行 `thin` 即可：它先找当前运行目录里的守护进程，然后才尝试 `/run/thin-embedded`；两处均无服务时进入独立前台。权限、身份或协议校验失败会报错，不会换实例。自动查找不修改 `XDG_RUNTIME_DIR`；使用隔离的 `HOME` 时只查原运行目录。若要跳过其他实例、明确连接此服务，可用 `XDG_RUNTIME_DIR=/run/thin-embedded thin`。服务不会自动继承交互 shell 里的 API 环境变量，使用该账户的私有配置或单元指定的私有环境文件；不要把凭据写入单元或命令行。公网入站限制由部署者的网络策略负责。

停止并取消开机启动：`systemctl disable --now thin-ssh.service`（会中断此实例的任务）。独立的管理 SSH、`authorized_keys` 和系统主机密钥不需要随此服务安装或卸载而改变。
