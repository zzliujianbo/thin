<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/brand/thin-dark.svg">
    <img src="assets/brand/thin.svg" alt="Thin" width="224">
  </picture>
</h1>

Thin 是一个用 Zig 编写的终端编程助手。它可以在当前项目中阅读和修改文件、执行命令、调用模型、管理后台任务并恢复对话。Linux 支持本地前台和常驻会话。Intel macOS 支持本地前台，详见 [macOS 平台说明](docs/macos-support.md)。

## 从源码运行

Linux x86_64 的本地开发构建使用 **Zig 0.17.0**、C 编译工具链、libcurl 和 libssh 的开发文件。Debian 或 Ubuntu 上可安装 `build-essential pkg-config libcurl4-openssl-dev libssh-dev`。libcurl 需为 7.84 或更新版本，支持 TLS、异步 DNS 和线程安全初始化。

```sh
zig version
zig build check -j1
zig build -j1
./zig-out/bin/thin --help
./zig-out/bin/thin
```

在要处理的项目目录里用交互终端启动 Thin。命令和文件工具使用运行账户的权限，建议先在测试目录熟悉操作，审批时核对命令和目标路径。需要安装、使用私有 libssh 或配置 SSH 接入时，请阅读 [Linux 部署说明](deploy/README.md)。

## 文件访问范围

`read_file`、`read_image`、`write_file` 和 `edit_file` 都从启动目录解析相对路径，也支持绝对路径和 `../`。**访问项目外的文件不会额外触发审批。** 启用图片模型后，`read_image` 可以读取 `/tmp/estore.png` 这样的截图，并将图片内容发送给所选的图片辅助模型。

`write_file` 会创建缺失的父目录，覆盖已有文件需要 `overwrite=true`。`edit_file` 只修改已有的 UTF-8 文本文件。这些文件工具拒绝普通符号链接，并保护 Thin 的凭据文件和当前项目的设置文件。当前项目的会话归档只允许读取，项目记忆仍通过 `memory` 工具维护，范围限于当前项目。

如果 `edit_file` 返回 `AmbiguousEdit`，说明某项 `old_text` 在原文件中匹配了多处，本次提交的所有编辑均未写入。错误详情中的 `edit_index` 表示第几项编辑，`match_count` 是匹配总数，`match_lines` 列出前 8 处匹配的起始行号。同一行有多处匹配时行号会重复。编辑序号和行号均从 1 开始。重试时，在 `old_text` 和 `new_text` 中保留同一段能区分目标的上下文，例如所属章节的标题。

## 登录和首次对话

启动新会话时，输入框上方会显示 `>thin` 标志和欢迎信息。首次使用时会提示用 `/login` 登录，已有可用模型时显示项目、模型和服务商。可以直接输入，首条消息被接受后欢迎区会收起。恢复已有会话时跳过欢迎区。空回车和窗口缩放也会让已显示的欢迎区退出。

1. 输入 `/login`，选择服务商，按提示完成登录。只在专用凭据输入框里粘贴密钥。
2. 输入 `/model` 选择模型。切换账号或更新密钥后，重新选中要使用的模型。需要手动更新目录时输入 `/model --refresh`。
3. 发送一条简短消息验证推理。保存凭据、获取目录和发送消息分别涉及本地配置、模型列表和实际模型权限。目录里出现某个模型不保证该账号和区域可以使用它。

接入阿里云百炼时，在 `/login` 中选择 **Alibaba Cloud Bailian**。在 `Workspace ID` 处按回车使用北京公共地址，或填入业务空间 ID 使用专属地址。确认地址后输入[北京地域的百炼 API Key](https://help.aliyun.com/zh/model-studio/get-api-key)，再用 `/model bailian/qwen-plus` 选择模型。按 `Shift+Tab` 切换当前型号支持的思考档位。也可[配置环境变量 `DASHSCOPE_API_KEY`](deploy/README.md#阿里云百炼)。内置连接使用 [Chat Completions 兼容接口](https://help.aliyun.com/zh/model-studio/compatibility-of-openai-with-dashscope/)，不适用于 [Coding Plan 等套餐专属密钥](https://help.aliyun.com/zh/model-studio/error-code)。

OpenRouter 的完整名称由本地连接名和上游模型 ID 组成。例如 `/model openrouter/meta/muse-ember-1.1:free` 会保留上游 ID 中的斜杠和后缀。可用性以当次服务响应为准。

| 现象 | 处理方法 |
| --- | --- |
| 登录成功后还没选模型 | 打开 `/model`，等待目录刷新后选择 |
| 出现 `models.dev` 提示 | 这是部分服务商使用的辅助目录。仅刷新百炼或 OpenRouter 时不会请求 models.dev |
| HTTP 401 | 核对选中的连接及其凭据，然后重新选择模型 |
| HTTP 403 明确提示区域不可用 | 用 `/model` 换一个可用模型。重复保存同一密钥无法解除区域限制 |
| HTTP 429 或 5xx | 查看限流或上游故障提示，确认请求状态后再决定是否重试 |
| `Connection lost.` | 连接中断，服务端可能已收到请求。看到 `/retry` 提示后，可从已保存的进度继续。 |

OpenRouter 使用 Chat Completions 的 [reasoning.exclude 选项](https://openrouter.ai/docs/guides/best-practices/reasoning-tokens) 请求可直接回放的输出。该选项不关闭模型内部推理，推理用量仍可计费。如果服务仍返回无法完整回放的推理片段，Thin 会在执行该轮工具前报错。

### 下一条输入建议

主任务成功结束后，Thin 会根据本轮问答、最近的补充要求和部分历史对话，在后台生成一条简短的下一步建议。输入框为空时，按 Tab 把灰色建议填入草稿，确认后按 Enter 发送。任务已经完成或没有明确下一步时，输入框会保持空白。

已生成的灰色建议随当前会话保存在项目的 `.thin/sessions/` 里。用 `thin -c` 或 `/resume` 恢复该会话时，Thin 会直接显示已保存的建议，无需再次请求生成。未发送的建议不会进入对话历史。发送新消息或重新设置建议来源后，当前会话的旧建议会失效。退出时仍在生成的建议不会保存。

新版 Thin 可以读取旧会话。含输入建议的会话至少需要 v6 存档格式，含 Todo 清单的会话需要 v9。清空 Todo 后，存档会保留清空标记，直至下一次新请求或成功压缩。旧版 Thin 无法恢复超出其支持版本的存档。

在 `/settings` 的 `Suggestion model` 中选择建议的来源。生成建议会把上述对话摘录发给所选服务，可能产生额外用量。

- `Use current task model` 默认跟随主任务。使用 DeepSeek 官方 `deepseek-v4-pro` 时，Thin 优先用同一账号的 `deepseek-flash`。如果模型目录中 Flash 不可用或两者的代理路径不同，仍用 Pro。
- 手动指定的建议模型始终优先。要固定使用 Flash，可直接选择 `deepseek/deepseek-flash`。切换主模型不会改变这个选择。

DeepSeek 官方 Chat 的建议请求会关闭思考、要求 JSON 输出，并将生成上限设为 128 个 token。主任务的思考设置保持不变。建议请求最多等待 8 秒，用户设置的请求超时更短时以该值为准。仅在确认请求尚未发出、且出现临时连接故障或连接超时时重试一次，重试共用同一时限。

用 `THIN_SUGGESTION_DEBUG=1 thin` 启动终端可查看建议缺失的原因，包括没有明确后续、空响应、格式不符、超时、请求失败或内容被过滤。诊断默认关闭，只显示本地预设提示，不显示原始回复、对话摘录或密钥。

## 配置和数据

`/login` 会把配置写入 `~/.thin/config.json`。也可使用环境变量提供 API 密钥。下面是一个独立的最小配置示例，已有配置请合并需要的字段。运行会话的进程应能读取 `OPENROUTER_API_KEY`。示例模型可能按用量收费。

```json
{
  "llm": {
    "default": "openrouter/openai/gpt-4o-mini",
    "providers": {
      "openrouter": {
        "kind": "openrouter",
        "base_url": "https://openrouter.ai/api/v1",
        "api_key_env": "OPENROUTER_API_KEY"
      }
    }
  }
}
```

配置使用严格 JSON，字段和取值见 [config.zig](src/core/config.zig)。用户目录的 `~/.thin/model-metadata.json` 保存模型目录缓存。项目的 `.thin/sessions/` 保存会话记录和恢复信息，`.thin/memory/` 保存项目记忆。配置、会话、Memory 和诊断日志都可能包含敏感内容。分享问题时只提供版本、模型名、状态码与脱敏后的错误描述。

### 排查模型请求断连

确认请求尚未发出时，Thin 会对临时建连故障自动重试最多 3 次，依次等待 1 秒、3 秒、5 秒。耗尽次数后，在当前会话输入 `/retry` 可以重试原请求。

请求已放行或回复中途断开时，Thin 不会自动重发。输入 `/retry` 会从最后保存的消息继续，保留已完成的工具结果，丢弃不完整的回复和工具参数。服务端可能已处理过上次请求，继续会发起新请求，可能产生额外费用。

退出后可用 `/resume` 恢复失败会话，再输入 `/retry`。旧会话只有在最后一轮标记为失败且仍有待回复的消息时才能继续。旧记录无法证明上一次请求是否送达。

在项目根目录运行以下命令，按时间查看最近的传输失败。命令只选取诊断字段，无需分享完整会话。

```bash
jq -nc '[inputs | select(.event == "diagnostic" and .data.transport_diagnostic != null)
  | {timestamp_ms,turn,stage:.data.stage,transport:.data.transport_diagnostic}]
  | sort_by(.timestamp_ms)[-10:][]' .thin/sessions/*.jsonl
```

`pool_idle_ms` 记录距上次放行的请求结束过了多久。模型要求调用工具后，连接空闲达到 5 秒就会在下次发送前重建，其他请求保留 30 秒上限。`connection_reused` 表示首次放行时是否复用了连接，`null` 表示未知。`replay_blocked=true` 表示 Thin 拦下了重复发送。即使没有收到响应头，也无法据此判断服务端是否处理了首次请求。

## 终端配色和提示

在 `/settings` 中打开 **Display（显示偏好）**，用 ↑ 或 ↓ 选择主题、动画、完成提示音、默认思考显示、工具输出详略或界面语言。按 Enter 切换并保存，← 返回，Esc 关闭。偏好保存在 `~/.thin/display.json`。启动时 `THIN_THEME` 和 `THIN_BELL` 优先于保存的对应选项。按 `Ctrl+R` 可临时切换思考显示。

默认配色适合深色终端。在浅色终端中可以用以下方式启动，选项只影响这个客户端。正文使用终端前景色，Thin 不更改整个终端的背景。

```bash
THIN_THEME=light thin
```

欢迎页标志、输入提示符和菜单选中项使用橙色。浅色主题会加深橙色，方便在亮背景上辨认。深色主题保留暖沙色标题、淡紫色命令和雾蓝色工具名，执行中的命令用灰色渐变提示进度。

输入框在项目目录名后显示上下文已用比例，例如 `@thin:46%>`。空白新会话显示 `0%`。提交第一条内容后，估算值会包含系统提示词、工具说明和会话历史。输入框和 `/usage` 优先使用下一次请求的估算值，缺少估算时使用最近一次请求的上报值。可在 `/usage` 查看具体的 Token 数量和比例。

百分比按整数显示，最高显示 `100%`，未知时显示 `--%`。数字随占用增加从灰色渐变到沙黄色和柔红色。窗口不足 44 列时自动隐藏。

点阵动画只出现在终端窗口标题和输入框。主任务运行时，标题在项目目录名前显示点阵，例如 `⠋ thin`，每 100 毫秒切换一帧，给 Ghostty 等终端留出显示时间。调整窗口大小后，即使正文暂时没有新内容，标题点阵也会继续转动。输入框的点阵每 60 毫秒切换一帧。主任务结束后，标题恢复为目录名，即使后台作业仍在运行或正在生成输入建议。

等待回复时，状态栏显示 `Waiting for response`，空间不足时简写为 `Waiting`。正在接收参数的工具行上，灰色小点 `·` 会轻轻明暗交替，浅蓝色流光扫过工具名。工具名尚未收全时，流光扫过 `Tool…`。文件路径和增删行数保持原色。工具开始执行后，状态栏显示 `Running tool`，工具行开始计时。

工具和批量命令用符号表示状态，`·` 等待、`•` 和 `◦` 运行、`✓` 成功、`✗` 失败、`–` 取消。`!` 表示审批被拒绝或批量命令部分失败。前台工具在橙色小圆点 `•` 和暖白色小空心圈 `◦` 之间渐变，每 0.96 秒循环一次。浅色主题下空心圆为深灰色。命令文字保留流光和实时计时。

后台作业不显示圆点。`Background` 标题每 3 秒有一道灰白色流光从左往右扫过，`active` 的亮度随之缓慢变化。子任务编号前的灰白色小空心圈 `◦` 每 1.6 秒完成一次明暗变化，各任务错开节奏。当前操作有淡淡的流光，等待时 `Thinking...` 的三个点依次亮起。操作或任务刚完成时，绿色 `✓` 短暂高亮。两个面板的总耗时均靠右显示，按秒更新。连接中断时，子任务暂停动画并隐藏实时计时，重连后按原始开始时间计算耗时。

当前会话的主任务成功完成时，Thin 会向连接中的终端发送一次响铃信号（BEL）。声音或闪烁效果取决于终端设置。恢复历史、任务失败、暂停或取消、后台作业结束时都不会响铃。用 `THIN_BELL=0 thin` 启动可关闭当前客户端的提醒。

审批时用方向键选择，Enter 确认，Esc 拒绝。预览不完整时只能拒绝。若模型列表中的完整模型名显示不下，拉宽窗口后再确认。

任务执行中，按 Enter 补充当前任务（`S`，Steering），按 Alt+Enter 将消息排到下一轮（`F`，Follow-up）。对话下方最多预览最近三条排队消息。标签保持正体，排队正文使用灰色斜体。撤回到输入框或进入正式对话后恢复原样。不支持斜体的终端仍可通过字母和颜色区分两类消息。

收到 `S` 消息后，Thin 会跳过当前批次中尚未开始的工具调用，并显示 `skipped after new input`。例如，带有这个标记的 `write_file` 没有写入文件。已经开始的操作不会因此回滚。想让当前任务先完成，可以用 Alt+Enter 将消息排到下一轮。

Thin 会要求模型在下一次回复中先用一两句话回答追加的问题，或说明新增要求和纠正意见会怎样影响当前任务，再继续调用工具。简单确认或要求继续时可以直接执行。回应随正常请求生成，无需等到阶段汇报，也不会额外请求模型。

任务取消或中断后，`not started` 表示这次调用尚未执行。`result unknown, check before retrying` 表示调用已经开始，但没有收到结果。恢复会话只会重现记录。重试前请先检查文件或命令的实际执行情况，以免重复操作。

本地命令和压缩过程中只能排到下一轮。消息是否送达尚未确认时，先检查原会话，按失败提示使用 `/retry`。

每轮结束摘要只占一行。窗口变窄时会优先保留耗时，缩短标签并省略放不下的统计。可显示工具调用次数、执行的命令数、测试命令的成功和失败次数，以及本轮对话和压缩请求的 Token 用量。只有能识别的独立测试命令（如 `zig build test`、`go test ./...`、`pytest`）才按退出状态计数。一次测试命令可能运行多个用例。

文件数只统计 `write_file` 和 `edit_file` 成功上报的不同路径。行数按每次编辑累加，`~`、`+`、`-` 分别表示修改、新增、删除。同一行改两次会计两次。若有编辑缺少行数，整轮省略此项。Bash 和其他程序造成的文件改动不计入这两项。

## 会话和常用命令

输入 `/` 浏览命令。菜单显示当前位置、候选总数、分类和按键提示。用 ↑ 或 ↓ 浏览，Tab 补全，Enter 选择，Esc 收起。输入 `/help` 可以搜索命令和快捷键。搜索框为空时，按 Tab 在命令和快捷键之间跳转。也可以直接输入 `/help Ctrl`。按 Ctrl+U 清空搜索词。

输入 `/resume` 后可按标题、项目路径或会话 ID 搜索，支持中文和部分 ID。多个关键词用空格分隔。选中后按 Enter 恢复，Esc 取消。输入 `/rename 排查超时` 可修改当前已保存会话的标题，最多 64 个字符。会话 ID 和对话内容保持不变。

空闲时按 `Ctrl+P` 搜索当前会话的输入历史。最近提交的内容排在前面。Enter 将结果填回草稿，按第二次 Enter 才发送。Esc 取消搜索，保留原草稿。

`/login` 和 `/logout` 会标注当前服务商和已知的凭据来源（API Key、OAuth 或环境变量），不显示凭据值。普通输入框会显示命令和参数。登录时请单独输入 `/login`，等专用的密钥输入框出现后再粘贴密钥。以 `/Users/demo/截图.png`、`/tmp/log.txt` 这类路径开头的文字可以直接发送，也可以在任务运行时排队。

空闲时输入 `/logout`，用 ↑ 或 ↓ 选择已登录的服务商配置，按 Enter 确认，Esc 取消。Thin 会从 `~/.thin/config.json` 中移除所选配置的 API 密钥、环境变量引用或 Codex 登录凭据，保留模型配置和对话历史。退出当前服务商后，可用 `/login` 重新登录，或用 `/model` 切换到其他已登录的服务商。退出不会修改系统环境变量或在服务商端撤销密钥，其他已打开的会话可能仍在使用原密钥。

用户消息与下方的思考、正文或工具行之间留一行空白。阶段汇报上下各留一行空白，连续工具调用紧排。手动取消任务时，`Task canceled` 与上方的工具行和下方的任务统计各隔一行。调用工具后，最终答复从开始输出时就与工具行隔开一行。答复完成后，首行用绿色粗体显示。长答复的开头若已滚入终端历史，则突出显示末行。普通问答和 `/q` 保持原有配色。

输入框正上方固定显示状态，状态上方留一行空白。排队消息（S/F）、后台任务、子任务和 Todo 清单按这个顺序显示在对话与状态之间，组间各留一行。空间不足时优先保留输入、状态和任务内容，按可用高度折叠或分页。

思考、正文和工具预览共用当前行。连续调用工具时，窗口滚动显示最近三条普通工具结果。窗口已满时，新思考出现会暂时保留最近两条结果，第三行显示思考，随后原位切换到工具预览，输入框保持在原行。工具名还没收全时会显示 `Tool…`，随后原位更新为带编号的工具行。

思考用灰蓝色在一行内滚动显示。普通正文会用浅青色开始显示，换行、识别出 Markdown 格式或回答结束后，沿用常规排版。已经输出的阶段汇报会保留，临时思考和占位文字不会留在滚屏历史里。

| 入口 | 用途 |
| --- | --- |
| `thin -c` 或 `thin --continue` | 续接当前项目最近保存的会话 |
| `/login` 和 `/logout` | 登录或退出指定的服务商配置 |
| `/help [关键词]` | 搜索命令和快捷键 |
| `/resume` | 搜索并恢复会话 |
| `/rename 新标题` | 重命名当前已保存的会话 |
| `Ctrl+P` | 搜索历史输入并回填草稿 |
| `/settings` | 设置全局选项和界面显示偏好 |
| `/todo` 和 `Ctrl+T` | 查看完整清单，或用快捷键折叠和展开输入框上方的清单 |
| `/todo clear` | 在任务空闲时清空当前会话的清单，保留对话历史 |
| `/agents` | 查看当前会话中子任务的命令、结果和文字摘要 |
| `/memory` | 浏览和搜索项目记忆，查看最近一次召回，检查或重建索引 |
| `/q 问题` | 随时插问一次，在当前终端逐步显示回答 |
| `/jobs` 和 `/usage` | 查看后台任务、用量及终端信息 |
| `/retry` | 重试确认未发出的请求，或从断连前保存的进度继续，支持 `/resume` 恢复的失败会话 |
| `thin --daemon` | Linux 上启动仅使用本地 Unix 套接字的常驻服务 |
| `thin --sessions` | Linux 上列出常驻服务管理的会话 |

例如，主任务在运行测试时，可以输入 `/q 刚才那个测试为什么要等锁？`，也可以问无关的问题。快问沿用主任务的模型和思考设置，随问题发送精简的近期对话和工具状态，单独产生用量。它不会调用工具、打断主任务或加入任务队列。每次快问相互独立，问答只留在当前终端，不写入会话，也不会传给后续请求。

快问用青绿色斜体显示，浅色主题下颜色会加深。整组问答上下各留一行，问题与回答之间不空行。等回答结束后即可再次使用 `/q`。

光标在输入框开头时，按 ↑ 或 ↓ 可以在普通输入和已提交的 `/q 问题` 之间切换。按 ↓ 回到最新一条之后，会恢复未发送的草稿。快问历史只在当前终端的当前会话中可用。

### Todo 清单

新会话遇到包含三个或更多实质步骤的复杂任务时，Thin 会按需调用 `todo_write` 维护清单。简单问答可以直接完成。每次更新提交完整清单，最多 16 项，每项限单行 192 个 UTF-8 字节。只有主任务可以更新清单。

```text
Todo  2/5
✓ 读取配置
✓ 定位问题
● 修改输入框
○ 运行测试
! 等待设备验证
```

分子是已完成项数。`●` 标记唯一的当前步骤，`○` 表示待处理，`!` 表示受阻。面板默认展开，最多显示当前步骤附近的五项。高度不足时收为一行。全部完成后，完成提示显示约两秒，之后仍可用 `/todo` 查看。更新清单不占用最近三条工具记录的位置。

清单随会话保存。手动取消、上下文压缩、`/resume` 和 SSH 重连都会保留最近一次成功更新。恢复清单不会自动启动未完成的任务。

### 常驻会话与任务进度

常驻会话在前端断开后可以继续执行任务。重启服务会中断在途任务，恢复存档不会重新执行旧的工具调用。Todo 同步和清空使用通信协议 v21，客户端、守护进程和工作进程需要一起升级。遇到版本不匹配时会拒绝连接。请等在途任务结束后再切换版本。

新会话根据实际工具生成主任务和子任务指令。只读审查默认不更新项目记忆，子任务将需要保留的偏好报告给主任务。恢复旧会话时，Thin 会更新能识别的内置进度与引导规则，其余指令沿用检查点中的内容。

没有正文时，终端直接显示工具行，失败原因跟在对应行下方。Thin 不再为工具调用自动插入开场白或次数汇总。恢复旧会话时也会跳过这些自动生成的文字，保留原有的阶段汇报。

长任务的阶段汇报会说明新发现、阻碍或计划变化，以及下一步要做什么。每执行 5 次工具，或有新结果且已过 60 秒，Thin 会在输入预算允许时随下一次普通请求附加进度提醒，不额外发起请求。发出提醒或收到实质性正文后重新计时和计数。没有新信息时可以继续执行，不必汇报。

长命令运行期间，工具行实时显示耗时。满一分钟后，单条命令标出 `running`，批量命令还会在宽度允许时显示已结束的命令数和总数。只有收到执行结果后才会统计成功和失败。

启动子任务和收取报告不占用工具行和显示编号，实际调用仍计入任务统计。等待报告时，状态栏显示 `Waiting for subtask`。子任务区第一行显示编号、名称和耗时，第二行优先显示当前工具或最近一次操作。文件操作优先显示文件名。文字预览仅显示完整短句，没有可用内容时显示 `Thinking...`。成功后收起为一行，失败或受阻时保留原因。主任务收取报告后，该子任务移出面板。自动收取的报告显示一次摘要，主动收取的报告可在 `/agents` 中查看。

`/agents` 展示打开时的快照，包含未收取的任务和最近 16 个已收取的任务，每个任务最多保留 8 条近期记录。长输出会截短，敏感内容会隐藏，文件读取只显示统计信息。快照仅保留在当前会话的工作进程中。

## 项目记忆

输入 `/memory`，用方向键和 Enter 或数字 1 至 6 选择操作。详情页按退格键返回菜单，按 Esc 关闭。也可以直接输入下列命令。面板在本机工作，打开、搜索和重建都不会向模型发送请求。斜杠命令历史只记录 `/memory`，省略搜索词和主题名。

| 命令 | 用途 |
| --- | --- |
| `/memory browse` 和 `/memory recent` | 浏览可见主题，或查看最近修改的 20 个主题 |
| `/memory search TUI表格` | 按名称和正文搜索，支持中英文混排、文件名和代码标识符 |
| `/memory read project-build` | 查看主题预览、类别、创建时间、修改时间和最近召回时间 |
| `/memory recall` | 查看本会话最近一次召回的主题、估算 token 数和耗时 |
| `/memory maintenance` | 列出重复、过期和无效记录，保留所有原文件 |
| `/memory rebuild` | 从 Markdown 重新生成本地索引 |

每个任务开始时，Thin 读取当前项目的 `.thin/memory/`。核心约定放在 `core.md`，最多使用约 500 个 token。其余记录按 BM25 相关度排序，主题名匹配加权，正文相同的条目只取一次。动态部分最多选 5 条，共约 1,500 个 token。长记录优先保留命中词附近的片段。“继续”“可以”等简短回复沿用近期用户任务。召回的内容会作为参考资料随正常对话发给模型。启动时设置 `THIN_MEMORY_DEBUG=1` 可以在任务结束后查看召回统计。

主题名使用小写英文字母、数字和连字符，最长 64 个字符。推荐使用 `preferences-`、`project-`、`architecture-`、`environment-`、`solutions-` 或 `pitfalls-` 前缀。环境信息超过 30 天、解决办法和踩坑记录超过 90 天会降低排序权重。临时记录（`temporary-`）不自动召回。系统不会按时间自动删除记忆。

模型可以通过 `memory` 工具的 `search`、`stats`、`list` 和 `read` 查询记忆。保存时可用 `applies_when` 和 `verified_by` 记录适用条件和验证方法。`append` 追加正文，`merge` 只补充缺少的行，`update` 要求 `old_text` 只出现一次。`write` 会替换整条记忆。新建主题时省略 `revision`，覆盖已有主题或删除前先让模型调用 `memory` 工具的 `read`，再传入返回的 `revision`。

`ReadMemoryBeforeReplacing` 表示同名主题已存在，本次操作缺少可用版本。带不带 `.md` 后缀都指向同一主题。面板的 `/memory read` 预览和自动召回都不提供写入所需的版本。如果收到 `MemoryConflictReadAgain`，应重新读取并核对最新内容后再更新。

Markdown 是原始记录。`.index` 缓存主题名、文件标记和词项哈希，`.hits` 按内容哈希记录最近召回时间。两者都可重新生成，丢失后历史召回时间或手写记录的创建时间可能无法恢复。手写记录缺少创建时间时使用文件修改时间估算。索引损坏会自动重建，旧版 V1 和 V2 文件保留在原处并跳过检索。请勿把密钥写入项目记忆。

## Bash 和后台服务

Thin 通过 `/bin/bash -c` 执行命令。整条脚本会出现在 Shell 的进程参数中，`pkill -f` 的匹配范围可能包括正在执行脚本的 Shell。停止外部进程前，先核实目标 PID。工具结果中的 `signal` 和 `signal_name` 记录终止信号，无法据此确定发送方。排查时也要查看 `timed_out` 和 `canceled`。

后台任务区的标题显示运行数量，例如 `Background · 2 active`。完成通知沿用任务名称或命令摘要，缺少可用名称时显示简短编号。完整任务 ID 可在 `/jobs` 中查看。

前台 Shell 退出时，Thin 会清理同一进程组的剩余进程。需要持续运行浏览器或开发服务器时，在支持后台任务的会话里让模型用 `bash` 的 `background=true` 直接启动服务，省去 `nohup` 和末尾的 `&`。随后用返回的任务 ID 调用 `background` 工具查看状态、读取日志或停止该服务。

## 代码导览

交互请求从 [入口](src/main.zig) 进入 [客户端](src/daemon/client.zig)，通过本地 IPC 到达工作进程。每个工作进程有一个 [SessionHost](src/app/session_host.zig)。它串行处理控制请求，管理任务、审批和提交回执。执行期间 [Runtime](src/core/runtime.zig) 经 Bridge 发布事件，前端消费快照和增量事件，绘制后确认。连接中断时，客户端保留待确认提交的标识，避免自动重复发送。

| 修改场景 | 代码入口与应保持的约定 |
| --- | --- |
| 子任务、后台作业与耗时 | [task_panel](src/ui/task_panel.zig)、[jobs_panel](src/ui/jobs_panel.zig)、[elapsed](src/ui/elapsed.zig) 只读取有界视图 |
| 界面状态与交互 | [tui](src/ui/tui.zig) 持有状态并调度事件循环。[keys](src/ui/tui/keys.zig) 分派输入，[menus](src/ui/tui/menus.zig)、[settings](src/ui/tui/settings.zig)、[login](src/ui/tui/login.zig) 和 [navigation](src/ui/tui/navigation.zig) 处理各自的交互 |
| 提交和异步请求 | [submission](src/ui/tui/submission.zig) 分派命令和任务。[queue](src/ui/tui/queue.zig) 处理输入历史、排队和取消。[requests](src/ui/tui/requests.zig) 按请求编号关联回执与草稿 |
| 事件和显示确认 | [events](src/ui/tui/events.zig)、[tools](src/ui/tui/tools.zig)、[notices](src/ui/tui/notices.zig) 更新记录。[replay](src/ui/tui/replay.zig) 恢复历史。[delivery](src/ui/tui/delivery.zig) 跟踪已实际显示的序号范围 |
| 终端绘制 | [record](src/ui/record.zig) 维护记录布局。[draw](src/ui/tui/draw.zig) 先整理正文和工具行，再用 [frame_layout](src/ui/frame_layout.zig) 分配可见区域，最后用 [frame_renderer](src/ui/frame_renderer.zig) 绘制并编码 |
| 帧写入与历史 | [frames](src/ui/tui/frames.zig) 处理缩放、分段写入和整帧确认。仅重绘底部且历史行没有变化时，[tail_frame](src/ui/tail_frame.zig) 允许待写帧借用历史，整帧写完且仍然有效时才转移所有权 |
| 远程协议 | [client_snapshot](src/daemon/client_snapshot.zig) 与 [client_settings](src/daemon/client_settings.zig) 解析数据，跨帧保留的内容必须拥有独立存储。[client_receipt](src/daemon/client_receipt.zig) 将重试标识绑定到会话和输入 |
| 事件与回执 | [session_events](src/app/session_events.zig) 分开保留历史、未确认事件和草稿。[submission_ledger](src/app/submission_ledger.zig) 按请求标识、任务类型和内容摘要去重 |
| 会话异步工作 | [Session](src/app/session.zig) 管理选择和结果发布。[登录](src/app/codex_login_job.zig)、[目录](src/app/metadata_job.zig) 和 [建议](src/app/suggestion_job.zig) 各自管理后台任务，回收后才能释放其借用的数据 |
| 推理和工具 | Runtime 协调请求、用量和历史。[协议层](src/core/protocol.zig) 在执行工具前检查响应，[压缩策略](src/core/compaction_policy.zig) 判断是否需要摘要，[工具执行层](src/core/tool_execution.zig) 处理准备、进度和取消。服务协议适配在 [src/llm](src/llm/) |

## 本地验证

测试需要 Python 3，格式和语法检查还需要 Node.js，完整离线测试需要 OpenSSL 命令行工具等夹具依赖。从仓库根目录运行，完整测试和其他计时测试应分开执行。

```sh
python3 -B tests/run.py preflight
python3 -B tests/run.py fast
python3 -B tests/run.py focus --filter OpenRouter
python3 -B tests/run.py full
```

`preflight` 检查语法和格式。`full` 运行离线单元、HTTP、终端和平台夹具，无需真实模型密钥。生产代码放在 `src/`，测试片段放在 `tests/unit/`，新增模块同步登记 [tests/layout.json](tests/layout.json)。分组、缓存和失败日志位置见 [测试工作流](tests/README.md)。

使用 `python3 -B tests/run.py cache-status` 查看空间占用。测试脚本自动回收超过 4 GiB 的闲置测试构建缓存，保留最近 10 次运行记录和 3 份订阅失败现场。用 `clean --dry-run` 预览常规清理，`clean-all --dry-run` 预览彻底清理。去掉 `--dry-run` 执行。彻底清理也会删除受管理的报告和失败现场，下次测试需要重新编译。

项目许可见 [LICENSE](LICENSE)。
