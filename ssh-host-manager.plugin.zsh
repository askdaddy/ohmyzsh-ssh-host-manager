# 定义 SSH 配置文件路径
SSH_CONFIG_FILE="${SSH_CONFIG_FILE:-$HOME/.ssh/config}"
# 联通性测试超时时间（秒）
SSH_HOST_MANAGER_TIMEOUT="${SSH_HOST_MANAGER_TIMEOUT:-2}"
# 上次连接的 host 记忆文件
SSH_HOST_MANAGER_LAST_FILE="${SSH_HOST_MANAGER_LAST_FILE:-$HOME/.cache/ssh-host-manager/last}"

function split_by_hash() {
    local input="$1"
    local var1=""
    local var2=""

    # 设置 IFS 为 # 并读取分割后的值到两个变量
    IFS='#' read -r var1 var2 <<< "$input"
    IFS=$' \t\n'

    # 将结果赋值给调用者提供的变量名
    eval "$2='$var1'"
    eval "$3='$var2'"
}

function parse_ssh_config() {
    local config_file="$1"
    latest_comment=""
    while IFS= read -r line; do
        line=$(echo "$line" | xargs)
        if [[ "$line" =~ ^#.*$ ]] || [[ -z "$line" ]]; then
            latest_comment="$line"
            continue
        fi

        if [[ "$line" =~ '^Host ' ]] && [[ ! "$line" =~ '^Host \*' ]]; then
            echo "$(echo "$line" | awk '{print $2}')$latest_comment"
            latest_comment=""
        fi

        if [[ "$line" =~ '^Include' ]]; then
            include_path=$(echo "$line" | awk '{print $2}' | sed "s#^~#$HOME#")
            if [ -f $include_path ]; then
                parse_ssh_config $include_path
                continue
            fi

            include_dir=$(dirname $include_path)
            if [ -d $include_dir ]; then
                for file in $include_dir/*; do
                    if [[ -f "$file" ]]; then
                        parse_ssh_config $file
                    fi
                done
            fi
        fi
    done <$config_file
}
function read_ssh_config() {
    parse_ssh_config "$SSH_CONFIG_FILE"
}

# 异步联通性测试 worker：通过 ssh -G 解析真实 hostname/port，nc -z 测试 TCP 可达
function _shm_test_host() {
    local host_name="$1"
    local result_file="$2"
    local timeout="$SSH_HOST_MANAGER_TIMEOUT"

    local cfg hostname port
    cfg=$(ssh -G "$host_name" 2>/dev/null)
    hostname=$(print -r -- "$cfg" | awk '/^hostname / {print $2; exit}')
    port=$(print -r -- "$cfg" | awk '/^port / {print $2; exit}')
    : ${port:=22}

    local result="FAIL"
    if [[ -n "$hostname" ]] && nc -z -w "$timeout" "$hostname" "$port" >/dev/null 2>&1; then
        result="OK"
    fi
    # 原子写入：避免轮询时读到半截内容
    print -r -- "$result" > "$result_file.tmp" && mv "$result_file.tmp" "$result_file"
}

# 渲染单行（不带换行）。状态符号着色后用 \e[39m 重置 *仅前景*，
# 这样外层若加了高亮背景不会被冲掉。
function _shm_print_line() {
    local num="$1" st="$2" host_name="$3" comment="$4"
    local sym color
    case "$st" in
        OK)   sym="✓"; color=$'\033[32m' ;;
        FAIL) sym="✗"; color=$'\033[31m' ;;
        *)    sym="?"; color=$'\033[33m' ;;
    esac
    printf " %-3s [%s%s\033[39m] %-20s %s" "$num." "$color" "$sym" "$host_name" "$comment"
}

# 读取上次连接的 host 名称
function _shm_load_last() {
    [[ -r "$SSH_HOST_MANAGER_LAST_FILE" ]] && print -r -- "$(<"$SSH_HOST_MANAGER_LAST_FILE")"
}

# 持久化本次连接的 host 名称
function _shm_save_last() {
    local dir
    dir=$(dirname "$SSH_HOST_MANAGER_LAST_FILE")
    [[ -d "$dir" ]] || mkdir -p "$dir" 2>/dev/null
    print -r -- "$1" > "$SSH_HOST_MANAGER_LAST_FILE" 2>/dev/null
}

# 在 alt-screen 中全量重绘视口。
# 关键防闪：整帧拼接成一个字符串 + 单次 printf 输出
# + 同步输出协议（DEC 2026，支持的终端会把整帧原子提交）
# + 渲染时隐藏光标。
function _shm_render_all() {
    local rows=${LINES:-24}
    local visible=$((rows - 2))
    (( visible < 1 )) && visible=1
    (( visible > total )) && visible=$total

    (( selection < top )) && top=$selection
    (( selection >= top + visible )) && top=$((selection - visible + 1))
    (( top < 1 )) && top=1
    if (( top + visible - 1 > total )); then
        top=$((total - visible + 1))
        (( top < 1 )) && top=1
    fi
    local end=$((top + visible - 1))
    (( end > total )) && end=$total

    local frame=$'\e[?2026h\e[?25l\e[H'
    frame+=$'\e[1mAvailable SSH hosts\e[0m  \e[2m['"$selection/$total"$']\e[0m\e[K\n'

    local i h c sym color nstr hnstr cleanc
    for ((i=top; i<=end; i++)); do
        split_by_hash "${hosts[$i]}" h c
        case "${statuses[$i]}" in
            OK)   sym="✓"; color=$'\e[32m' ;;
            FAIL) sym="✗"; color=$'\e[31m' ;;
            *)    sym="?"; color=$'\e[33m' ;;
        esac
        cleanc="${c##[[:space:]]##}"
        nstr="$i."
        nstr="${(r:3:)nstr}"
        hnstr="${(r:20:)h}"
        if (( i == selection )); then
            frame+=$'\e[7m '"$nstr [$color$sym"$'\e[39m'"] $hnstr $cleanc"$'\e[K\e[0m\n'
        else
            frame+=" $nstr [$color$sym"$'\e[39m'"] $hnstr $cleanc"$'\e[0m\e[K\n'
        fi
    done

    local extra=""
    [[ -n "$numbuf" ]] && extra=$'  \e[33m#'"$numbuf"$'\e[39m'
    frame+=$'\e[2m↑↓\e[22m move  \e[2m0-9\e[22m jump  \e[2m⏎\e[22m connect  \e[2mq\e[22m quit'"$extra"
    frame+=$'\e[K\e[J\e[?25h\e[?2026l'

    printf '%s' "$frame"
}

function list_ssh_hosts() {
    IFS=$'\n'
    local hosts=($(read_ssh_config))
    local total=${#hosts[@]}
    if (( total == 0 )); then
        echo "No SSH hosts found."
        return
    fi

    local tmpdir
    tmpdir=$(mktemp -d 2>/dev/null) || { tmpdir="/tmp/shm.$$"; mkdir -p "$tmpdir"; }

    # 默认选中：上次连接的 host
    local last_host selection=1 top=1
    local i host_name host_comment
    last_host=$(_shm_load_last)
    if [[ -n "$last_host" ]]; then
        for ((i=1; i<=total; i++)); do
            split_by_hash "${hosts[$i]}" host_name host_comment
            if [[ "$host_name" == "$last_host" ]]; then
                selection=$i
                break
            fi
        done
    fi

    typeset -A statuses
    for ((i=1; i<=total; i++)); do statuses[$i]="?"; done

    # 立即并行启动所有联通性测试
    for ((i=1; i<=total; i++)); do
        split_by_hash "${hosts[$i]}" host_name host_comment
        ( _shm_test_host "$host_name" "$tmpdir/$i" 2>/dev/null ) &!
    done

    # DRY_RUN：等结果后线性打印列表
    if [[ "$DRY_RUN" =~ 'true' ]]; then
        local done_count=0 poll=0
        local poll_max=$((SSH_HOST_MANAGER_TIMEOUT * 20 + 20))
        while (( done_count < total && poll < poll_max )); do
            done_count=0
            for ((i=1; i<=total; i++)); do
                if [[ "${statuses[$i]}" == "?" && -s "$tmpdir/$i" ]]; then
                    statuses[$i]=$(<"$tmpdir/$i")
                fi
                [[ "${statuses[$i]}" != "?" ]] && ((done_count++))
            done
            (( done_count < total )) && sleep 0.05
            ((poll++))
        done
        echo "Available SSH hosts:"
        for ((i=1; i<=total; i++)); do
            local r="${statuses[$i]}"
            [[ "$r" == "?" ]] && r="FAIL"
            split_by_hash "${hosts[$i]}" host_name host_comment
            _shm_print_line "$i" "$r" "$host_name" "${host_comment##[[:space:]]##}"
            printf '\033[0m\n'
        done
        rm -rf "$tmpdir"
        return
    fi

    # 进入备用屏幕，确保 trap 退出时能还原
    printf '\e[?1049h\e[H\e[2J'
    trap 'printf "\e[?2026l\e[?25h\e[?1049l"; rm -rf "$tmpdir"; trap - INT TERM EXIT; return 130' INT TERM

    local numbuf="" action="" key c1 c2 changed
    _shm_render_all

    while true; do
        # 轮询新结果，有变更就整体重绘
        changed=0
        for ((i=1; i<=total; i++)); do
            if [[ "${statuses[$i]}" == "?" && -s "$tmpdir/$i" ]]; then
                statuses[$i]=$(<"$tmpdir/$i")
                changed=1
            fi
        done
        (( changed )) && _shm_render_all

        # 非阻塞读单键
        if read -sk 1 -t 0.05 key 2>/dev/null; then
            local need_redraw=0
            case "$key" in
                $'\e')
                    if read -sk 1 -t 0.005 c1 2>/dev/null && [[ "$c1" == "[" ]]; then
                        if read -sk 1 -t 0.005 c2 2>/dev/null; then
                            case "$c2" in
                                A) (( selection > 1 ))     && { ((selection--)); numbuf=""; need_redraw=1; } ;;
                                B) (( selection < total )) && { ((selection++)); numbuf=""; need_redraw=1; } ;;
                            esac
                        fi
                    else
                        action="quit"; break
                    fi
                    ;;
                $'\n'|$'\r'|"")
                    if [[ -n "$numbuf" ]] && (( numbuf >= 1 && numbuf <= total )); then
                        selection=$numbuf
                    fi
                    action="connect"; break
                    ;;
                q|Q|$'\x03')  # q / Ctrl+C
                    action="quit"; break
                    ;;
                [0-9])
                    if [[ -z "$numbuf" && "$key" == "0" ]]; then
                        :
                    else
                        numbuf+="$key"
                        (( numbuf >= 1 && numbuf <= total )) && selection=$numbuf
                        need_redraw=1
                    fi
                    ;;
                $'\x7f'|$'\b')
                    if [[ -n "$numbuf" ]]; then
                        numbuf="${numbuf%?}"
                        [[ -n "$numbuf" ]] && (( numbuf >= 1 && numbuf <= total )) && selection=$numbuf
                        need_redraw=1
                    fi
                    ;;
            esac
            (( need_redraw )) && _shm_render_all
        fi
    done

    # 退出 alt-screen（同时确保同步输出/光标已还原）
    printf '\e[?2026l\e[?25h\e[?1049l'
    trap - INT TERM
    rm -rf "$tmpdir"

    if [[ "$action" == "connect" ]]; then
        split_by_hash "${hosts[$selection]}" host_name host_comment
        _shm_save_last "$host_name"
        echo "connect to: [$host_name] $host_comment"
        ssh "$host_name"
    fi
}

alias get-host=read_ssh_config
alias ssh-ls=list_ssh_hosts
