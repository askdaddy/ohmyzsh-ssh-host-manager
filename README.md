# ssh-host-manager

一个 zsh 插件：从 `~/.ssh/config` 读取 host 列表，异步检测可达性，支持方向键 / 数字跳转的交互式选择，记忆上次连接的 host。

## 特性

- **异步联通性测试**：列表立即显示，每个 host 在后台并行用 `nc -z` 探测真实 IP:Port，结果出来即刻刷新
- **交互式选择**：方向键 ↑/↓ 移动，数字+Enter 跳转，反相高亮长条标识当前选中
- **视口滚动**：基于 `$LINES` 自动滚动，host 数量超过屏幕高度也无显示问题
- **防闪刷新**：整帧拼接 + 单次 printf + DEC 同步输出协议（2026），支持的终端原子提交，零闪烁
- **记忆上次连接**：连接成功后写入 `~/.cache/ssh-host-manager/last`，下次默认选中
- **SSH 配置兼容**：支持 `Host`、`Include`、行间 `# 注释`（注释会显示在列表里作为说明）

## 依赖

- zsh
- `nc`（macOS / Linux 自带）
- `ssh`（用于 `ssh -G` 解析配置）

## 安装

### 直接 source

```sh
echo 'source /path/to/ssh-host-manager/ssh-host-manager.plugin.zsh' >> ~/.zshrc
```

### oh-my-zsh

```sh
git clone <repo-url> ${ZSH_CUSTOM:-~/.oh-my-zsh/custom}/plugins/ssh-host-manager
# 在 ~/.zshrc 的 plugins=(...) 中加入 ssh-host-manager
```

## 使用

```
ssh-ls       # 启动交互式列表
get-host     # 仅打印 host 名（host#comment 格式），便于脚本消费
```

### 按键

| 键           | 行为                                          |
| ------------ | --------------------------------------------- |
| `↑` / `↓`    | 上下移动选中行（边界停止）                    |
| `0-9`        | 累加到数字缓冲区（首位 0 忽略），同步移动选中 |
| `Backspace`  | 数字缓冲区退一位                              |
| `Enter`      | 连接当前选中（缓冲区有数字时优先用数字）      |
| `q` / `Esc`  | 退出                                          |
| `Ctrl+C`     | 退出（trap 会还原终端）                       |

### 显示元素

```
Available SSH hosts  [5/56]
 1.  [✓] host-a               注释来自 ssh config
 2.  [✗] host-b               另一台
 3.  [✓] host-c               ...
↑↓ move  0-9 jump  ⏎ connect  q quit  #12
```

- `[✓]` 绿色 = TCP 可达
- `[✗]` 红色 = 不可达 / 超时
- `[?]` 黄色 = 检测中

## 配置

通过环境变量调整（在 source 之前设置）：

| 变量                          | 默认值                               | 说明                          |
| ----------------------------- | ------------------------------------ | ----------------------------- |
| `SSH_CONFIG_FILE`             | `~/.ssh/config`                      | SSH 配置文件路径              |
| `SSH_HOST_MANAGER_TIMEOUT`    | `2`                                  | 单 host 联通性探测超时（秒）  |
| `SSH_HOST_MANAGER_LAST_FILE`  | `~/.cache/ssh-host-manager/last`     | 上次连接 host 的记忆文件      |

### DRY_RUN 模式

设置 `DRY_RUN=true` 时，`ssh-ls` 不进入交互模式，等所有探测完成后线性打印整张表，然后返回。适合脚本里用、或在 CI 中验证可达性。

```sh
DRY_RUN=true ssh-ls
```

## SSH 配置示例

```ssh-config
# 树莓派 - 家里
Host pi
    HostName 192.168.1.10
    User pi
    Port 22

# Tokyo CI runner
Host tokyo-ci
    HostName ci.example.com
    User runner
```

`# 树莓派 - 家里` 这种紧贴 `Host` 上方的注释会被采集，作为该 host 的说明显示。

`Include` 指令会被递归展开（支持目录通配 `Include ~/.ssh/configs/*`）。

## 已知限制

- 行宽对齐基于字节数而非显示宽度，CJK 字符可能轻微错位
- 终端必须支持 ANSI 转义序列与 alt-screen（`\e[?1049h`）。绝大多数现代终端都支持
- 同步输出协议（DEC 2026）在不支持的终端上会被忽略，但单次 printf + 隐藏光标也能显著降低闪烁

## 开发

参见 [AGENTS.md](AGENTS.md)。
