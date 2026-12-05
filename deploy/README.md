# Thin 服务部署（Linux）

使用 [thin.service](thin.service) 让 Thin 开机自启，并通过内置 SSH 接入。无需修改管理用 sshd 或其 22 端口。

## 安装

在仓库根目录执行。Linux x86_64 安装版需要 Zig 0.17.0、C 编译器、CMake、make、curl、xz、OpenSSL 和 zlib 开发包（Ubuntu：`build-essential cmake curl xz-utils libssl-dev zlib1g-dev`）。它静态链接经校验的私有 libssh，不需要安装或替换系统 libssh。见下方的独立构建与验收。先审阅服务配置：样例以 **root** 运行，监听 **`0.0.0.0:2222`**。获准登录者能以 root 执行工具，**不是沙箱**。只授权可信公钥，并用安全组限制来源；仅需本机访问时，将监听地址改为 `127.0.0.1:2222`。

```sh
./install.sh
sudo install -m 0644 deploy/thin.service /etc/systemd/system/thin.service
sudo systemctl daemon-reload
sudo systemctl enable --now thin.service
sudo systemctl status thin.service
```

`install.sh` 只安装二进制，不会自动启用服务。若已有自定义 unit，请先备份并保留其设置。若从旧名 `thin-ssh.service` 迁移，先等任务结束、断开隧道，再用 `sudo systemctl disable --now thin-ssh.service` 停用旧实例，避免两个服务争用同一端口。

## 私有 libssh 与握手验收

Linux `install.sh` 对产品启用 `-Dprivate-libssh=true`。[构建步骤](build-libssh.sh) 从[官方发布目录](https://www.libssh.org/files/0.12/) 获取 [0.12.2 安全补丁版](https://www.libssh.org/2026/07/28/libssh-0-12-2-security-release/)，解包和执行 CMake **之前**验证固定 SHA-256：`49560f677d96e3706a904ac2de1116e25f3680937d51e5c92198fcba4a1c1e9f`。更新固定版本时，先以[官方公布的完整发布密钥指纹](https://www.libssh.org/get-it/) `88A228D89B07C2C77D0C780903D5DF8CFDD3E8E7` 在隔离 GnuPG 目录验证对应 `.tar.xz.asc`；本版已核验，摘要也与 [FreeBSD distinfo](https://github.com/FreeBSD/freebsd-ports/commit/9f01fd383c9d04b2f2612feb07a19554a76e047c) 一致。离线安装可指定 `THIN_LIBSSH_TARBALL=/absolute/path/libssh-0.12.2.tar.xz`，仍须通过同一哈希，不会退回旧系统库。

以下只构建并测试，不安装服务。使用原生 x86_64 Linux、OpenSSH 客户端和 Python 3。夹具使用临时 HOME、临时主机及授权密钥和随机回环端口，不需要模型凭据。第一条连接不指定 KEX；`--force` 另开连接只允许指定算法。两次均须有真实公钥认证成功和协商记录。

```sh
out=$(mktemp -d)
zig build -j1 -Doptimize=small -Dprivate-libssh=true --prefix "$out"
# 离线构建：在上行追加 -Dlibssh-tarball=/absolute/path/libssh-0.12.2.tar.xz
python3 tests/product/ssh_pq.py "$out/bin/thin" --force sntrup761x25519-sha512@openssh.com
# 对同一发布文件验收 Ctrl-D、复用及转发；模型服务为夹具自己的回环 mock。
python3 tests/product/ssh_mock.py "$out/bin/thin"
```

私有库只进入产品 ELF；系统 OpenSSL、zlib 仍为运行时依赖。libssh 遵循上游 LGPL，重新分发静态链接程序时须保留许可及相应源码/重新链接材料。常规 `zig build` 及 Linux 单元测试仍可使用本机 `libssh-dev`，不下载依赖，也**不保证**系统库支持混合 KEX。Intel macOS 本地版不构建 libssh。

## 连接与续接

```sh
ssh -p 2222 root@HOST        # 客户端：将 HOST 换成服务器地址
thin --sessions             # 服务器本机：列出当前守护会话
thin -c                     # 服务器项目目录内：续接最近保存的会话
```

通过内置 SSH 登录并进入交互界面后，`Connected to Thin via SSH` 表示输入框已就绪。`Client IP` 是服务器看到的连接来源地址，不是服务器地址；经过跳板机或 NAT 时，它可能是跳板机或出口地址。`Project` 显示登录时的项目目录。纯端口转发（`ssh -N`）不显示这些信息。

在 Thin 输入框中手打 `/cd` 再按空格，即可浏览服务器目录；多按几个空格也可以。输入名称前缀筛选，`↑` / `↓` 选择，`Tab` 展开下一级，`Enter` 切换，`Esc` 关闭菜单。裸 `/cd` 加回车只显示当前目录，`/cd ..` 切到上一级。目录名中间和末尾的空格会保留；要进入以空格开头的目录，可从菜单选择，或输入 `/cd ./ 目录名`。粘贴完整路径命令后请单独按回车。

`thin --sessions` 按制表符分列。状态为 `idle`、`running`、`waiting for approval` 或 `unknown`；空标题显示为 `-`。

公钥来自服务账户的 `~/.ssh/authorized_keys`。root 服务使用 `/etc/ssh/ssh_host_ed25519_key`；首次连接前可在可信的管理连接里运行 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 核对指纹。需要转发时可用 `ssh -p 2222 -N -L 8080:127.0.0.1:3000 root@HOST`；也支持 `-R`，服务端默认只绑定回环地址。

在空输入框按 `Ctrl-D` 正常退出时，会显示当前渠道最近一次已知的余额或剩余额度。退出时不联网刷新；过期数据标注 `stale`，没有余额数据则显示 `Balance: unavailable`，不是余额为零。

SSH 断开不会停止守护任务；重新登录后用 `/resume` 选择会话。**重启或停止服务会中断在途任务，不自动重放。**

客户端、daemon 和 worker 的私有 IPC 必须同版本。v15 为本地命令标明来源，并在会话快照中传递模型目录刷新的代次、来源、阶段和结果；不与 v14 混连。升级前请等任务结束并备份会话存档，再重启服务。新版可读取 v2 存档，后续保存会写为 v3；旧版不能读取 v3。如需回滚并续接这些会话，须恢复升级前的备份，仅换回旧二进制不够。

`/model --refresh` 的进行中提示在刷新结束后消失；每次完成单独显示一条结果，部分失败也会提示。定期自动刷新仍在后台静默进行，不因显示状态而增加请求。

## 运维

| 操作 | 命令 |
| --- | --- |
| 查看日志 | `sudo journalctl -u thin.service -f` |
| 重启服务 | `sudo systemctl restart thin.service` |
| 停止并取消自启 | `sudo systemctl disable --now thin.service` |

服务所需的环境变量可放在 `/root/.config/thin/daemon.env`（权限 `0600`），见 [变量样例](daemon.env.example)。仅需本机 Unix socket 时可改用 `thin --daemon`，见 [用户服务样例](thin-daemon.service)。若需要由 OpenSSH 而非 Thin 接入，见 [独立 sshd 配置](sshd_config.thin) 和 [配套服务](sshd-thin.service)；不要与内置 SSH 共用端口。
