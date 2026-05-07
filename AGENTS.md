# AGENTS.md

面向 AI 编码代理（Claude Code、Cursor、Codex 等）的项目开发指南。修改本仓库前**必读**——这里集中了非显而易见的设计决策、踩坑记录和验证方法，避免重复掉坑。

## 项目概览

单文件 zsh 插件，实现一个交互式 SSH host 选择器。核心约束：

- **纯 zsh 实现**，不引入外部依赖（除系统自带的 `nc` / `ssh` / `awk` / `mktemp`）
- **macOS 与 Linux 都能跑**——优先选用两边都兼容的语法
- **零配置可用**——所有可调项有合理默认值
- **运行时长**：从 `ssh-ls` 到出列表 < 100ms；联通性结果在 `SSH_HOST_MANAGER_TIMEOUT` 秒内陆续填充

## 文件结构

```
ssh-host-manager/
├── ssh-host-manager.plugin.zsh   # 全部代码
├── README.md                     # 用户文档
└── AGENTS.md                     # 本文件
```

只有一个源文件。**不要拆分**——zsh 插件常规是单文件，多文件会增加加载复杂度且无收益。

## 模块划分（在 ssh-host-manager.plugin.zsh 内部）

| 行号区间  | 函数 / 区段                            | 职责                                                                 |
| --------- | -------------------------------------- | -------------------------------------------------------------------- |
| 1–6       | 全局变量与默认值                       | `SSH_CONFIG_FILE` / `SSH_HOST_MANAGER_TIMEOUT` / `SSH_HOST_MANAGER_LAST_FILE` |
| 8–20      | `split_by_hash`                        | 把 `name#comment` 拆成两个变量（用 `eval` 写回调用方变量名）         |
| 22–57     | `parse_ssh_config` / `read_ssh_config` | 递归解析 ssh config，输出 `name#comment` 行                           |
| 60–77     | `_shm_test_host`                       | 单 host 联通性 worker：`ssh -G` → `nc -z`，原子写入结果文件            |
| 81–90     | `_shm_print_line`                      | 渲染单行（DRY_RUN 路径用）                                           |
| 93–103    | `_shm_load_last` / `_shm_save_last`    | 上次连接 host 的持久化                                               |
| 109–153   | `_shm_render_all`                      | **TUI 核心**：整帧拼接 + 视口滚动 + 单次 printf                       |
| 155–292   | `list_ssh_hosts`                       | 主入口：解析 → 起 worker → 交互循环 → 退出 → ssh                      |
| 294–295   | `alias`                                | `get-host` / `ssh-ls`                                                |

## 关键设计决策与"为什么"

### 1. 异步联通性测试通过文件交换状态

**做法**：每个 host 起一个 `&!` 后台子 shell 跑 `_shm_test_host`，结果用原子写（`> tmp.X && mv tmp.X X`）落到 `mktemp -d` 的临时目录。主循环每 50ms 轮询目录里有内容的文件。

**为什么**：

- zsh 后台任务不能直接回传变量到父进程
- 命名管道 / FIFO 在 macOS 上有兼容性坑
- 文件 + 原子 `mv` 保证不会读到半截内容
- 子 shell stderr 重定向到 `/dev/null`：避免 tmpdir 清理后慢吞吞的 nc 还在 `mv` 报错污染输出

### 2. TUI 进入 alt-screen + 全量重绘 + 视口滚动

**做法**：`\e[?1049h` 进入备用屏幕；`_shm_render_all` 拼接整帧；视口高度 = `$LINES - 2`，selection 自动保持在视口内。

**为什么**：

- **早期版本逐行原地刷新**（`\e[NA` 上移光标 + 重写）有一个致命 bug：当 host 数 > 终端可见行数，光标上移会被钳到视口顶部，导致前 N 行全部更新到同一处（用户报：「前面 1～10 只在第一行切换内容」）
- alt-screen 提供独占画布，退出时自动还原，scrollback 不被污染
- 视口滚动方案彻底解决了"行数 > 屏高"的所有定位问题

### 3. 防闪烁的三件套

`_shm_render_all` 同时使用：

1. **整帧拼接 + 单次 printf**：以前 30+ 次 printf 调用，每次都可能触发终端绘制中间帧。现在拼成一个字符串 `$frame` 后用一次 `printf '%s' "$frame"` 输出
2. **DEC 同步输出协议**（`\e[?2026h` / `\e[?2026l`）：包裹整帧。支持的终端（kitty / iTerm2 3.5+ / ghostty / wezterm / foot / 新版 alacritty）会原子提交，**完全无闪**
3. **隐藏光标**（`\e[?25l` / `\e[?25h`）：消除光标在重绘过程中跳动的视觉噪音

不要轻易改回多次 printf 的写法——闪烁会回归。

### 4. 状态符号着色用 `\e[39m` 而非 `\e[0m`

`_shm_print_line` 内部的状态颜色（绿/红/黄）用 `\e[39m` 重置 **仅前景色**：

```sh
printf " %-3s [%s%s\033[39m] ..."
```

**为什么**：选中行外层包了 `\e[7m`（反相）。如果用 `\e[0m` 会把反相也清掉，高亮长条就断在状态符号后面。`\e[39m` 只动 fg，反相属性不受影响。

### 5. 数字输入是缓冲区模式

按 `0-9` 累加到 `numbuf`，Enter 才确认。**不是单字符立即跳转**。

**为什么**：用户配置了 56 个 host，单字符模式无法处理 ≥10 的序号。缓冲区 + Enter 是与多数 TUI 一致的范式。

### 6. 上次 host 记忆通过 host name 而非索引

```sh
# 保存
print -r -- "$host_name" > "$SSH_HOST_MANAGER_LAST_FILE"

# 加载时遍历当前 host 列表找匹配
for ((i=1; i<=total; i++)); do
    if [[ "$host_name" == "$last_host" ]]; then
        selection=$i; break
    fi
done
```

**为什么**：ssh config 增删 host 后索引会失效，name 是稳定标识符。找不到就静默回退到 selection=1。

### 7. trap 必须还原所有终端模式

退出路径（正常退出、Ctrl+C、信号）都要发送：

```
\e[?2026l   # 结束同步输出
\e[?25h     # 显示光标
\e[?1049l   # 退出 alt-screen
```

**为什么**：少一个，用户的终端就废了——光标消失、屏幕错乱。中途崩溃要靠 trap 兜底。

## zsh 特定坑（已踩过）

### `local var` 在循环里第二次执行会打印 `name=value`

```sh
# WRONG: 第二次循环开始, local 表现为 typeset, 会输出 "result=OK" 到 stdout
while ...; do
    local result
    result=$(<file)
    ...
done

# CORRECT: 把 local 提到循环外
local result
while ...; do
    result=$(<file)
    ...
done
```

### `status` 是只读特殊变量

```sh
local status="OK"   # zsh: read-only variable: status
```

用其他名字（`st`、`result`、`state`）。

### 数字字符串带前导 0 在 `(( ))` 里被当八进制

```sh
(( 08 ))   # zsh: bad math expression
```

通过禁止首位为 0 规避：

```sh
[[ -z "$numbuf" && "$key" == "0" ]] && continue
```

### `(( var >= 1 && var <= total ))` 里 var 是字符串也能用

zsh 在算术上下文自动把字符串当数字。但若字符串非数字（如空串 / 字母）会出错——所以条件分支前要保证 numbuf 已通过数字校验。

### `&!` = 后台 + disown

```sh
( cmd ) &!
```

后台启动且不在 jobs 列表里——主进程退出时不会等也不会复活。比 `&; disown` 更简洁。

### macOS / Linux `mktemp` 差异

```sh
# 两边都 work：
tmpdir=$(mktemp -d 2>/dev/null) || { tmpdir="/tmp/shm.$$"; mkdir -p "$tmpdir"; }
```

不要写 `mktemp -d -t prefix.XXXXXX`（macOS 模板语法不同）。

## 测试方式

### 语法检查

```sh
zsh -n ssh-host-manager.plugin.zsh
```

### DRY_RUN 烟测（无 TTY 也能跑）

```sh
DRY_RUN=true zsh -c 'source ./ssh-host-manager.plugin.zsh && list_ssh_hosts' 2>&1 | head -20
```

应该看到所有 host 带状态符号 `[✓]` / `[✗]` 线性打印。任何 stderr 噪音（`result=OK`、`no such file or directory`）都是回归。

### 交互模式

只能在真终端里手测：

```sh
source ./ssh-host-manager.plugin.zsh && ssh-ls
```

回归测试清单：

- [ ] 列表立即显示，状态从 `[?]` 渐变为 `[✓]` / `[✗]`
- [ ] ↑/↓ 边界处停止（不绕回）
- [ ] 数字输入：单位数 → 立即跳；多位数 → Enter 确认
- [ ] Backspace 退一位
- [ ] q / Esc / Ctrl+C 退出且终端正常（光标可见、无残留）
- [ ] 连接成功后，下次 `ssh-ls` 默认选中该 host
- [ ] 把终端缩到只有 5 行高，操作仍正常（视口滚动）
- [ ] 整个交互过程**无可见闪烁**

## 加新功能时的注意事项

### 添加按键

在 `list_ssh_hosts` 的 `case "$key"` 分支里加。注意：

- 如果改了选中位置 / numbuf / 任何显示状态，**必须** `need_redraw=1`
- 转义序列（如功能键 / 方向键）按 `\e [ X` 三字节读，参考现有 ↑/↓ 实现

### 改 TUI 渲染

只改 `_shm_render_all`。**保持单次 printf 输出**——分多次 printf 会引入闪烁。所有 ANSI 序列拼到 `$frame` 里。

### 改联通性测试方法

`_shm_test_host` 是唯一测试逻辑入口。当前用 `nc -z` 测 TCP 可达。如果要换成 SSH 实际握手测试（更准确但更慢），改这里。**保持原子写**模式（`> tmp && mv`）。

### 添加配置项

新增环境变量遵循现有命名 `SSH_HOST_MANAGER_*`，在文件顶部声明默认值：

```sh
SSH_HOST_MANAGER_FOO="${SSH_HOST_MANAGER_FOO:-default}"
```

并同步更新 [README.md](README.md) 的配置表。

## 不要做的事

- ❌ 改回多次 printf 渲染（闪烁回归）
- ❌ 用 `\e[NA` 之类的相对光标移动做行级更新（host 数 > 屏高时会错位）
- ❌ 拆成多个文件（zsh 插件惯例是单文件）
- ❌ 引入额外依赖（fzf、jq 等）——保持纯 zsh + 系统工具
- ❌ 在 `_shm_print_line` / `_shm_render_all` 里用 `\e[0m` 重置（会破坏外层高亮属性）
- ❌ 用 bash 特有语法（`printf -v`、`mapfile` 等）

## 风格约定

- 中文注释（与现有代码一致）
- 私有/内部函数前缀 `_shm_`，对外别名/函数无前缀
- 缩进 4 空格
- 函数签名：`function name() { ... }`（`function` 关键字 + `()` 都保留）
- 变量优先 `local`，避免污染调用方作用域
