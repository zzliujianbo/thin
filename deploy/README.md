# Thin 服务部署（Linux）

使用 [thin.service](thin.service) 让 Thin 开机自启，并通过内置 SSH 接入。无需修改管理用 sshd 或其 22 端口。

## 安装

在仓库根目录执行。Linux x86_64 安装版需要 Zig 0.17.0、C 编译器、CMake、make、xz，以及 libcurl、OpenSSL 和 zlib 开发包（Ubuntu：`build-essential cmake xz-utils libcurl4-openssl-dev libssl-dev zlib1g-dev`）。只有在线下载私有 libssh 源码包才需要 `curl` 命令；指定离线源码包即可省去这项依赖。它静态链接经校验的私有 libssh，不需要安装或替换系统 libssh。见下方的独立构建与验收。先审阅服务配置：样例以 **root** 运行，监听 **`0.0.0.0:2222`**。获准登录者能以 root 执行工具，**不是沙箱**。只授权可信公钥，并用安全组限制来源；仅需本机访问时，将监听地址改为 `127.0.0.1:2222`。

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

私有 libssh 只进入产品 ELF；系统 OpenSSL、zlib 和 libcurl 为运行时依赖。主推理和登录、目录、额度等辅助 HTTP 请求，无论直连或经过代理，都使用进程内 libcurl；运行 Thin 不需要 `curl` 命令。构建头文件及链接文件须与运行库兼容。要求 libcurl 7.84 或更新版本，并具备 TLS、异步 DNS 和线程安全的全局初始化能力；不支持时返回错误，不切换到命令行传输。libssh 遵循上游 LGPL，重新分发静态链接程序时须保留许可及相应源码/重新链接材料。常规 `zig build` 及 Linux 单元测试仍可使用本机 `libssh-dev`，不下载依赖，也**不保证**系统库支持混合 KEX。Intel macOS 本地版不构建 libssh。

主推理遇到可恢复的建连错误，确认未向源站发送请求时，依次等待 **1 秒、3 秒、5 秒**重试，终端逐次提示。四次尝试都失败后，可按提示输入 `/retry` 重试原请求。请求可能已送达、已收到 HTTP 错误或响应中途断开时，Thin 不会自动重发。断连后可按提示使用 `/retry` 从已保存的消息和工具结果继续，也可以先用 `/resume` 恢复失败会话。手动继续会发起新的推理请求。

`./install.sh` 会先检查 Zig 版本和构建工具，并用实际的 Zig 链接配置编译、运行一个本地依赖探针；它不发送网络请求。若缺少 CMake、libcurl 开发文件等依赖，脚本会在下载或编译私有 libssh 前退出并提示安装哪些软件包，不会更改现有安装。

## 连接与续接

```sh
ssh -p 2222 root@HOST        # 客户端：将 HOST 换成服务器地址
thin --sessions             # 服务器本机：列出当前守护会话
thin -c                     # 服务器项目目录内：续接最近保存的会话
```

通过内置 SSH 登录后，欢迎区会显示 `Connected to Thin via SSH`。`Client IP` 显示服务器看到的连接来源地址，经过跳板机或 NAT 时可能是跳板机或出口地址。`Project` 显示登录时的项目绝对路径，`Mode` 显示运行模式。这些信息随欢迎区一起收起，不写入会话记录。窗口小到无法显示欢迎区时，连接信息会在启动时单独换行显示。纯端口转发（`ssh -N`）不显示这些信息。

用户消息行不会写入用于补齐宽度的尾随空格，以免复制时带出填充。只有终端（包括中间的终端复用器）支持背景色擦除（BCE）时，未写入的行尾才能铺满消息背景；不支持时，文字仍有底色，行尾可能是默认背景。修改 `TERM` 不能给终端增加 BCE 能力。

在 Thin 输入框中输入或粘贴 `/cd `（含空格），即可浏览服务器目录；多按几个空格也可以。输入名称前缀筛选，`↑` / `↓` 选择，`Tab` 展开下一级，`Enter` 切换，`Esc` 关闭菜单。裸 `/cd` 加回车只显示当前目录，`/cd ..` 切到上一级。目录名中间和末尾的空格会保留；要进入以空格开头的目录，可从菜单选择，或输入 `/cd ./ 目录名`。粘贴完整路径命令后请单独按回车。其他命令也一样：粘贴只填入草稿，不会因粘贴末尾的回车执行。审批仍需看清完整命令后手动确认。

服务和本机终端使用同一 Linux 用户时，`thin -c` 和 `/resume` 会按本次启动时的连接状态恢复会话。前台任务结束后，退出原终端中的 Thin，再连接服务即可将原存档恢复为常驻会话。服务停止后，在原项目目录运行 `thin -c` 可回到前台继续。两种模式共用项目中的 `.thin/sessions/` 存档，仍被占用的会话无法重复启动。

连接服务后，`/resume` 也会列出其他项目已登记的前台存档，`thin --sessions` 仍只列出服务管理的会话。`/resume` 打开时读取一次会话状态。守护任务正在运行或等待审批时显示静态的 `• Running`，有终端控制该会话时显示 `Attached`。两者可以同时出现。两者都没有时不加标记，无法确认时显示 `Unknown`。重新打开列表可刷新状态。

`/resume` 恢复后用 `Resumed: 标题` 标记对话起点。从本版起，存档保留对话中各轮实际记录的文件变更数、工具调用数和耗时；重启后仍显示在对应回合末尾，不会重新执行工具。旧存档没有记录的统计不补算。

内置 SSH 主输入框为空时，空闲按一次 `Ctrl-D` 即可退出；任务运行中，按一次看到断开提示后，在第一次按键的 1 秒内再按一次即可退出 SSH，任务继续运行。超时或按其他键会撤销确认。

斜杠候选菜单以及 `/jobs`、`/usage` 面板中，`Ctrl-D` 与 `Esc` 一样，只取消当前选择或返回对话，不会断开 SSH。登录凭据输入、审批和停止确认保留各自的按键规则。

如果直连 SSH 时文字提前折行，请在**调整窗口前**打开 `/usage`，翻到末页比较终端上报列数、布局列数和输入框可用列数。内置 SSH 还显示本次连接的首次列数、窗口更新次数和最近更新的列数。`Last change columns: none` 表示本次连接尚未收到更新，不是宽度未知。调整窗口后需重新打开面板查看新读数。

`thin --sessions` 按制表符分列。状态为 `idle`、`running`、`waiting for approval` 或 `unknown`；空标题显示为 `-`。

公钥来自服务账户的 `~/.ssh/authorized_keys`。root 服务使用 `/etc/ssh/ssh_host_ed25519_key`；首次连接前可在可信的管理连接里运行 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 核对指纹。需要转发时可用 `ssh -p 2222 -N -L 8080:127.0.0.1:3000 root@HOST`；也支持 `-R`，服务端默认只绑定回环地址。

在空输入框按 `Ctrl-D` 正常退出时，会显示当前渠道最近一次已知的余额或剩余额度。连接守护服务后，启动页即可获取当前账户的余额快照，无须先发消息或创建会话；可用 `/usage` 查看。退出时不联网刷新；过期数据标注 `stale`。查询未完成或失败时显示 `Balance: unavailable`，不表示余额为零。普通 OpenAI API Key 不支持余额查询，退出时会单独说明；ChatGPT 订阅登录显示的是额度窗口，不是账户余额。

渠道余额缓存在 `~/.thin/quota.json`（`version: 1`，`accounts` 按账号摘要索引，不保存凭据）。`~/.thin/quota.lock` 是固定私有锁文件，只在读取、领取刷新或合并结果时短暂加锁；网络请求不持锁。升级后，首次访问某个账号时才迁移它的 `quota-v1-<摘要>/state.json`：已有新记录优先，迁移成功才移除旧数据文件，仅删除空目录。未知文件及冲突的旧副本保留。若遇到不支持的版本号，先将原文完整备份到私有的 `quota.unsupported.json`，不覆盖已有备份；仅当备份成功或已有备份逐字节相同时，才重建 v1，并让当前账号经过一次共享冷却后重新查询。备份内容冲突、缓存损坏或权限不安全时保留原件，不直接发起查询。这些故障均不阻止登录。

SSH 断开不会停止守护任务；重新登录后用 `/resume` 选择会话。列表显示会话标题、项目文件夹名和保存时间，时间按运行 Thin 的服务器时区显示。已提交的斜杠命令在对话区回显；恢复会话时，`Saved commands:` 按执行顺序列出最近 256 条命令。命令名保存在项目 `.thin/sessions/<会话ID>.commands`，不保存路径、模型名、登录输入等用户参数；恢复只展示，不重新执行，也不把命令记录发给模型。**重启或停止服务会中断在途任务，不自动重放。**

客户端、daemon 和 worker 须一起升级到私有协议 v21。该版本支持同步会话 Todo 清单和在空闲时清空清单。版本不匹配时会拒绝连接。请先等待在途任务结束、备份存档，再重启服务。

新版可读取 v2 至 v9 的会话存档内容。含 Todo 清单或待同步的清空标记时使用 v9，其余存档沿用能保存全部信息的最低可写版本。旧版程序无法读取超出其支持版本的存档。如需回滚续接，请保留新存档并使用升级前的备份。

`/model --refresh` 的进行中提示在刷新结束后消失；每次完成单独显示一条结果，部分失败也会提示。定期自动刷新仍在后台静默进行，不因显示状态而增加请求。

模型目录缓存 `~/.thin/model-metadata.json` 升级到 v22，按业务空间区分百炼目录。新版可读取 v16 至 v21 缓存，下次保存时写入 v22。升级后会在下次自动刷新时重新查询原有的百炼目录。如需回滚，请保留升级前的缓存备份。

## 阿里云百炼

在 `/login` 选择 **Alibaba Cloud Bailian**。`Workspace ID` 留空按回车使用北京公共地址，填写业务空间 ID 时使用北京专属地址。只填 ID，例如 `llm-abc`。核对下一屏的地址，在密钥输入框粘贴[北京地域的百炼 API Key](https://help.aliyun.com/zh/model-studio/get-api-key)。保存后用 `/model bailian/qwen-plus` 或 `/model bailian/qwen3-coder-flash` 选择模型。

也可以配置环境变量。按下面的示例合并 `~/.thin/config.json`，并确保运行 Thin 的服务进程能读取 `DASHSCOPE_API_KEY`。更改登录终端的环境变量不会更新已经运行的服务。只在希望百炼作为启动模型时修改已有的 `llm.default`。

```json
{
  "llm": {
    "default": "bailian/qwen-plus",
    "providers": {
      "bailian": {
        "kind": "bailian",
        "base_url": "https://dashscope.aliyuncs.com/compatible-mode/v1",
        "api_key_env": "DASHSCOPE_API_KEY"
      }
    }
  }
}
```

内置连接使用[北京地域的 OpenAI 兼容接口](https://help.aliyun.com/zh/model-studio/compatibility-of-openai-with-dashscope/)。请使用该地域的常规 API Key。套餐专属密钥需配合对应的专用地址。

首次刷新前可选择[内置型号](../src/core/bailian.zig)，包括千问、DeepSeek、GLM、Kimi 和 MiniMax。更换业务空间或密钥后，重新选择要使用的型号。当前对话会保留原连接，直到重新选择。

`/model --refresh` 保留当前接口返回的所有 ID。公共地址查询 `/compatible-mode/v1/models`，使用本地预设的协议和上下文大小。专属地址分页查询[业务空间目录](https://help.aliyun.com/zh/model-studio/list-models)，还可选择目录明确支持文本生成、工具调用且提供上下文大小的新型号。目录中的向量、图像等条目也会显示，缺少对话协议或上下文信息的条目无法选中。确认支持 [Function Calling](https://help.aliyun.com/zh/model-studio/qwen-function-calling) 后，可在连接的 `models` 中手动声明原始 ID、协议和上下文大小。

手动配置[其他地域或业务空间专属域名](https://help.aliyun.com/zh/model-studio/base-url)时，在 `llm.providers` 下单独添加连接，填写对应的地址、密钥来源和型号。这些连接不使用北京公共地址的凭据和目录。如果希望北京专属地址也能自动发现型号，请在下面的连接中添加 `"kind": "bailian"`。例如，将下方的 `ws-example` 换成实际业务空间 ID，设置 `DASHSCOPE_WORKSPACE_KEY`，再用 `/model work/qwen-plus` 选择。

```json
{
  "work": {
    "base_url": "https://ws-example.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
    "api_key_env": "DASHSCOPE_WORKSPACE_KEY",
    "models": {
      "qwen-plus": { "protocol": "chat", "context_tokens": 1000000 }
    }
  }
}
```

Thin 会显示流式回复、回传工具结果并统计接口返回的 token 用量。按 `Shift+Tab` 循环选择当前型号支持的[思考档位](https://help.aliyun.com/zh/model-studio/qwen-api-via-openai-chat-completions)。例如 `qwen4-max` 支持关闭、低、高、超高。`qwen-plus` 等按思考预算控制，低、中、高档分别限制为 4096、8192、16384 个 token，最高档使用服务默认预算。仅支持开关的型号用高档开启。始终思考的型号不提供关闭选项。历史中的 `reasoning_content` 会随工具结果回传。当前不提供百炼余额查询。

## OpenRouter

在 `/login` 选择 **OpenRouter** 并输入 OpenRouter API key；登录不会自动切换当前模型。用 `/model` 选择模型，或用 `/model --refresh` 更新官方公开目录。只列入支持文本输入、文本输出和工具调用的目录模型。选择器例如 `openrouter/openai/gpt-4o-mini`，发给 OpenRouter 的 ID 是完整的 `openai/gpt-4o-mini`。

使用环境变量时，在 `~/.thin/config.json` 的 `llm.providers` 中加入 `"openrouter": {"base_url": "https://openrouter.ai/api/v1", "api_key_env": "OPENROUTER_API_KEY"}`，并把变量提供给实际运行 Thin 的进程。推理走该渠道的 Chat Completions，不借用其他渠道的密钥。当前支持普通流式文本和工具调用，不提供思考档位或 OpenRouter 余额查询。若模型返回需要原样回传的原生思考内容（如 `reasoning_details`），Thin 会报错，不会带着残缺的历史继续执行工具。

## 运维

| 操作 | 命令 |
| --- | --- |
| 查看日志 | `sudo journalctl -u thin.service -f` |
| 重启服务 | `sudo systemctl restart thin.service` |
| 停止并取消自启 | `sudo systemctl disable --now thin.service` |

`thin.service` 从 `/root/.config/thin/daemon.env`（权限 `0600`）加载服务环境变量，见 [变量样例](daemon.env.example)。仅需本机 Unix socket、不需要内置 SSH 时，可使用 `thin --daemon`。
