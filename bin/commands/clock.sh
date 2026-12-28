#!/bin/bash

# Description: 前台常驻，定时在安卓手机上模拟 UU 考勤打卡

# 加载全局变量和函数
source $(dirname "$(dirname "$(dirname "${BASH_SOURCE[0]}")")")/lib/globals.sh

# ───────────────────────── 给维护者 ─────────────────────────
#
# 这个命令把两份调试好的脚本整合进 dog：
#   lib/clock/vendor/uu_clock_adb.py  —— 打卡动作层（adb 驱动手机点 UU 的上/下班打卡，
#       带安全闸：前台不是 UU 就停、更新打卡跳过、早退确认框点取消、读不到未打卡不打）。
#       从 ~/Downloads/uu_clock_adb.py 复制，仅改日志目录读环境变量，见该文件顶部注释。
#   本文件 clock.sh                   —— 定时层。原始来源 ~/Downloads/scheduled_run.sh 是
#       靠 launchd 常驻的，能扛睡眠/重启但很复杂、要装 plist 和授权预约唤醒。按用户要求
#       这里简化成「前台常驻」：一个 dog clock 跑着就行，Ctrl-C 或关终端就停。
#
# 【前台常驻的取舍】只在终端开着且 Mac 醒着时有效；关终端/重启/合盖睡眠就停，不自恢复、
#   不叫醒 Mac。好处是零系统改动、看得见、好停。想扛睡眠/关机才需要 launchd，那套不在这。
#
# 【为什么分段 sleep 而不是一次 sleep 到点】macOS 睡眠会挂起 sleep 计时，一觉睡过头
#   会让「sleep 到点」整体延后。所以按 30s 一段轮询，每段醒来按墙上时钟重新判断，
#   Mac 睡醒后能立刻发现已到点（晚了就按 MAX_LATE 决定打还是跳）。CPU 可忽略。
#
# 【caffeinate -i】前台期间阻止系统闲置休眠，保证到点真能打；-i 不阻止息屏，耗电很小。
#   它 -w $$ 绑在本进程上，dog clock 一退出就跟着结束。
#
# 【中文输出】本文件中文都是字面量（echo/log 里直接写），不经 $var 展开，
#   不受 bash 3.2 UTF-8 下「裸 $var 紧跟多字节吞字」那个 bug 影响（见 globals.sh）。
#
# 【date 一律写 /bin/date 】-v / -r / -j 是 macOS BSD date 专用语法，GNU date 不认。
#   本命令在用户交互式 shell 的前台跑，而重度用户常把 coreutils 的 gnubin 排在 PATH 前面
#   （那样 `date` 会解析成 GNU date，-v 直接报错）。写死 /bin/date （macOS 上恒为系统
#   BSD date）绕开 PATH，前台/后台都稳。scheduled_run.sh 当初在 launchd 干净 PATH 下
#   跑才侥幸没踩到这点。

set -uo pipefail

# ── 定位 lib/clock（仓库布局与 brew 装完的布局不同，判据是目标文件存在）──
_clock_cmd_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLOCK_LIB=""
for _cand in "$_clock_cmd_dir/../lib/clock" "$_clock_cmd_dir/../../lib/clock"; do
    if [ -f "$_cand/vendor/uu_clock_adb.py" ]; then
        CLOCK_LIB="$(cd "$_cand" && pwd)"
        break
    fi
done
if [ -z "$CLOCK_LIB" ]; then
    dog_error "找不到 lib/clock（已查 $_clock_cmd_dir 的上一级和上两级）"
    dog_error "若是 brew 安装，试 dog upgrade 重装"
    exit 1
fi
VENDOR_PY="$CLOCK_LIB/vendor/uu_clock_adb.py"

# ── 稳定位置：配置 / 日志在用户目录，dog upgrade 不动 ──
CFG_DIR="$HOME/.config/dog/clock"
CONFIG="$CFG_DIR/config.sh"
LOGDIR="$CFG_DIR/logs"            # 调度日志（按天）
LOG_UU="$CFG_DIR/uu_logs"         # 打卡脚本的日志 + 截图（经 UU_CLOCK_LOG_DIR 传入）

log() { echo "[$(/bin/date '+%F %T')] $*" | tee -a "$LOGDIR/$(/bin/date +%Y%m%d).log"; }
fmt() { /bin/date -r "$1" "+%F %a %H:%M:%S"; }

# 当前电源 / 合盖状态，一行。用来在日志里解释「是否因睡眠导致漏打」。
#   电源=AC 时合盖若插电+外接显示器不睡；未插电(Battery)合盖必睡，-i 也拦不住。
power_state() {
    local src lid causes
    src=$(pmset -g batt 2>/dev/null | head -1 | sed -E "s/.*'(.*)'.*/\1/")
    lid=$(ioreg -r -k AppleClamshellState -d 4 2>/dev/null | sed -nE 's/.*"AppleClamshellState" = (Yes|No).*/\1/p' | head -1)
    causes=$(ioreg -r -k AppleClamshellState -d 4 2>/dev/null | sed -nE 's/.*"AppleClamshellCausesSleep" = (Yes|No).*/\1/p' | head -1)
    echo "电源=${src:-?} 合盖=${lid:-否} 合盖会睡=${causes:-?}"
}

ensure_config() {
    mkdir -p "$CFG_DIR" "$LOGDIR"
    if [ ! -f "$CONFIG" ]; then
        cat > "$CONFIG" <<'EOF'
# dog clock 定时打卡配置（可直接编辑，保存后重启 dog clock 生效）
#
# 时间窗："星期 开始 结束"
#   星期：1=周一 … 7=周日，可写 1-5 / 6-7 / 1,3,5
#   开始/结束：HH:MM（24 小时制，开始早于结束，不跨天）；每个窗内随机取一个时间点打一次
RULES=(
  "1-7 09:40 09:58"
  "1-5 23:10 23:30"
  "6-7 18:30 18:50"
)
MAX_LATE=10     # 到点时若因睡眠等错过超过这么多分钟，就跳过本次不补打

# 例外日期：列出的整天都不打卡（请假/休假/出差等，须写明具体日期）。
#   单日：      "2026-12-31"
#   区间(含首尾)："2027-01-01..2027-01-03"
#   留空=没有例外。改完保存后重启 dog clock 生效。
SKIP=(
  # "2027-01-01..2027-01-03"
)
EOF
        chmod 600 "$CONFIG"
        dog_log "已生成默认配置：$CONFIG"
        dog_log "用 dog clock --edit 核对时间窗后再正式用"
    fi
    # shellcheck disable=SC1090
    source "$CONFIG"
    # 旧配置没有 SKIP：兜底成空数组（bash 3.2 下 set -u 展开未定义数组会报错）
    [ -n "${SKIP+x}" ] || SKIP=()
}

validate_rules() {
    local r d s e
    [ "${#RULES[@]}" -gt 0 ] || { dog_error "配置里 RULES 为空：$CONFIG"; return 1; }
    for r in "${RULES[@]}"; do
        read -r d s e <<< "$r"
        [[ "$d" =~ ^([1-7](-[1-7])?)(,[1-7](-[1-7])?)*$ ]] \
            || { dog_error "非法星期：$r"; return 1; }
        [[ "$s" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ && "$e" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ && "$s" < "$e" ]] \
            || { dog_error "非法时间窗（HH:MM，开始早于结束，不跨天）：$r"; return 1; }
    done
}

# 校验 SKIP 例外清单：每项是 YYYY-MM-DD 或 YYYY-MM-DD..YYYY-MM-DD（区间须起<=止）
validate_skip() {
    local item d re='[0-9]{4}-[0-9]{2}-[0-9]{2}'
    for item in ${SKIP[@]+"${SKIP[@]}"}; do
        [ -z "$item" ] && continue
        if [[ "$item" == *".."* ]]; then
            [[ "$item" =~ ^${re}\.\.${re}$ ]] \
                || { dog_error "非法例外区间（应为 YYYY-MM-DD..YYYY-MM-DD）：$item"; return 1; }
            [[ ! "${item%%..*}" > "${item##*..}" ]] \
                || { dog_error "例外区间起始晚于结束：$item"; return 1; }
        else
            [[ "$item" =~ ^${re}$ ]] \
                || { dog_error "非法例外日期（应为 YYYY-MM-DD）：$item"; return 1; }
        fi
        d="${item%%..*}"
        /bin/date -j -f "%Y-%m-%d" "$d" +%s >/dev/null 2>&1 \
            || { dog_error "例外日期不是有效日历日：$item"; return 1; }
    done
}

# 某个日期（YYYY-MM-DD）是否在 SKIP 例外清单里（单日相等，或落在闭区间内）
date_skipped() {
    local d="$1" item lo hi
    for item in ${SKIP[@]+"${SKIP[@]}"}; do
        [ -z "$item" ] && continue
        if [[ "$item" == *".."* ]]; then
            lo="${item%%..*}"; hi="${item##*..}"
            [[ ! "$d" < "$lo" && ! "$d" > "$hi" ]] && return 0
        else
            [ "$d" == "$item" ] && return 0
        fi
    done
    return 1
}

# 星期规格（1-5 / 6-7 / 1,3,5）是否包含 $2
day_match() {
    local part a b parts
    IFS=, read -ra parts <<< "$1"
    for part in "${parts[@]}"; do
        if [[ "$part" =~ ^([1-7])-([1-7])$ ]]; then
            a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
            (( $2 >= a && $2 <= b )) && return 0
        elif [[ "$part" =~ ^[1-7]$ ]]; then
            (( $2 == part )) && return 0
        fi
    done
    return 1
}

# 结束晚于 $1 的第一个时间窗，输出 "开始epoch 结束epoch"（算不出则无输出）。
# 跳过 SKIP 例外清单里的整天；向后多看些天，以便跨过较长的请假/休假区间。
next_window() {
    local after=$1 n day wd r d s e ws we
    for n in $(seq 0 60); do
        day=$(/bin/date -r "$after" -v+"${n}"d +%Y-%m-%d); wd=$(/bin/date -r "$after" -v+"${n}"d +%u)
        date_skipped "$day" && continue
        for r in "${RULES[@]}"; do
            read -r d s e <<< "$r"
            day_match "$d" "$wd" || continue
            ws=$(/bin/date -j -f "%Y-%m-%d %H:%M:%S" "$day $s:00" +%s)
            we=$(/bin/date -j -f "%Y-%m-%d %H:%M:%S" "$day $e:00" +%s)
            (( we > after )) && echo "$ws $we"
        done
    done | sort -n | head -n 1
}

# 选定要打卡的手机，并 export ANDROID_SERIAL（adb 所有命令自动只认这台，vendored
# python 不用改）。每次运行都重新检测、重新指定，不记忆、不留文件——这样不会把设备记错、
# 也省去手动清理。规则：只有一台直接用；多台弹菜单让你选一次。选定后本次运行锁定这台，
# 中途掉线由 do_run 等它重连、绝不中途换台。复用 globals 的 dog_select_adb_device
# （send/recv 同款），它设 DOG_SELECTED_ADB_DEVICE。
resolve_device() {
    if dog_select_adb_device "打卡"; then
        export ANDROID_SERIAL="$DOG_SELECTED_ADB_DEVICE"
        log "打卡设备：$ANDROID_SERIAL"
        return 0
    fi
    return 1
}

# 指定序列号的设备当前是否在线（状态 device）
device_online() {
    adb devices 2>/dev/null | awk 'NR>1 && $2=="device"{print $1}' | grep -qx "$1"
}

# 执行一次打卡（前台，输出可见；同时写日志文件）
do_run() {
    mkdir -p "$LOG_UU"
    # 开打前确认选定设备在线。无人值守时绝不切到别的手机（怕打错号）：只认记住的那台。
    # 断开了就等它回来——USB 瞬断通常几秒重连；最多等 60s，还没回就跳过本窗、不乱打。
    local waited=0
    until device_online "${ANDROID_SERIAL:-}"; do
        if (( waited >= 60 )); then
            log "⚠ 选定设备 ${ANDROID_SERIAL:-?} 未连接，本次打卡跳过（插回该手机，下个窗口会照常）"
            return 1
        fi
        (( waited == 0 )) && log "选定设备 ${ANDROID_SERIAL:-?} 暂不在线，等待重连…（最多 60s）"
        sleep 5; waited=$(( waited + 5 ))
    done
    (( waited > 0 )) && log "设备已重连，继续打卡"

    log "开始打卡（$(power_state)）"
    local rc=0
    UU_CLOCK_LOG_DIR="$LOG_UU" python3 "$VENDOR_PY" || rc=$?
    log "打卡流程结束 exit=${rc}（详细见 $LOG_UU/uu_clock.log）"
}

run_loop() {
    ensure_config
    validate_rules || exit 1
    validate_skip || exit 1
    dog_ensure_adb "打卡" || exit 1
    # 启动时检测一轮设备、选定并记住（多台会在此交互选一次，之后不再问）
    resolve_device || exit 1

    trap 'echo; log "已停止（Ctrl-C）"; exit 130' INT TERM

    # 前台期间阻止系统闲置休眠，保证到点能打；-w $$ 绑本进程，退出即止
    /usr/bin/caffeinate -i -w $$ &

    log "dog clock 启动，Ctrl-C 停止。配置：$CONFIG"
    log "电源/合盖：$(power_state)"
    [[ "$(power_state)" == *"电源=Battery"* ]] && log "⚠ 当前未插电：合盖会睡眠（-i 拦不住），睡过整个时间窗会漏打"
    local after target ws we now remain seg before elapsed slept
    after=$(/bin/date +%s)
    while true; do
        read -r ws we <<< "$(next_window "$after")"
        if [ -z "${ws:-}" ]; then
            log "⚠ 算不出下一个时间窗，检查 RULES；60 秒后重试"
            sleep 60
            after=$(/bin/date +%s)
            continue
        fi
        # 窗内随机取一点（不早于当前）
        local lo=$(( ws > after ? ws : after ))
        target=$(( lo + (RANDOM * 32768 + RANDOM) % (we - lo + 1) ))
        log "下次打卡 $(fmt "$target")（窗 $(/bin/date -r "$ws" +%H:%M)–$(/bin/date -r "$we" +%H:%M)）"

        # 分段等待，按墙上时钟判断（睡醒后能立刻发现到点）。
        # 顺带检测系统睡眠：sleep 在系统睡眠期间被挂起，醒来后实际耗时会远超设定值，
        # 据此判定「刚才睡过去了」并连同电源/合盖状态记进日志——这样漏打时能看出是不是睡眠所致。
        slept=0
        while :; do
            now=$(/bin/date +%s)
            (( now >= target )) && break
            remain=$(( target - now ))
            seg=$(( remain < 30 ? remain : 30 ))
            before=$(/bin/date +%s)
            sleep "$seg"
            elapsed=$(( $(/bin/date +%s) - before ))
            if (( elapsed > seg + 20 )); then
                slept=$(( slept + elapsed - seg ))
                log "⚠ 检测到系统睡眠约 $(( elapsed - seg )) 秒（$(power_state)）——期间无法打卡"
            fi
        done

        now=$(/bin/date +%s)
        if (( now - target > MAX_LATE * 60 )); then
            log "⚠ 错过 $(fmt "$target")（晚 $(( (now - target) / 60 )) 分钟 > MAX_LATE=${MAX_LATE}），跳过本次$( ((slept>0)) && echo "；主因：等待期间系统睡眠约 $(( slept / 60 )) 分钟（$(power_state)）" )"
        else
            (( slept > 0 )) && log "注意：等待期间曾睡眠约 $(( slept / 60 )) 分钟，但醒来仍在容忍范围内，照常打卡"
            do_run
        fi
        after=$(( we + 1 ))   # 下一窗从本窗结束之后找，避免同一窗重复打
    done
}

usage() {
    cat <<'HELP'
dog clock —— 前台常驻，定时在安卓手机上模拟 UU 考勤打卡

先连好手机（USB + USB 调试）。打卡由 adb 驱动手机上的 UU 完成，本机负责定时。
它是前台常驻：跑着就一直在，Ctrl-C 或关掉终端就停（不扛睡眠/重启，别让 Mac 睡）。

用法
  dog clock              启动常驻，按配置的时间窗自动打卡，一直运行直到你停它
  dog clock --dry-run    立即只走一次「识别但不点」，看它认得对不对，然后退出（首次必测）
  dog clock --once       立即真打一次卡，然后退出（手动补打用）
  dog clock --edit       编辑配置：时间窗 / 例外日期 / 错过容忍（首次自动生成默认）
  dog clock --status     看配置、例外日期、下一个时间窗、连接的设备、最近日志
  dog clock -h           显示本帮助

多台手机
  每次运行都重新检测、重新指定（不记忆）：只有一台直接用；多台会让你选一次。
  想换手机：直接插上要用的那台再运行即可，不用清理任何文件。

配置（时间窗、错过容忍、例外日期）
  ~/.config/dog/clock/config.sh    —— dog clock --edit 打开它，保存后重启 dog clock
  例外日期 SKIP：列出的整天都不打卡（请假/休假/出差）。单日 "2026-12-31"，
    区间 "2027-01-01..2027-01-03"（含首尾）。--status 可核对下一个时间窗是否已跳过。

日志与截图
  ~/.config/dog/clock/logs/        调度日志（按天，dog clock --status 会 tail 今天的）
  ~/.config/dog/clock/uu_logs/     打卡脚本日志 uu_clock.log + 每次结果截图

安全
  打卡脚本带多重闸：前台不是 UU 就停、按钮是「更新打卡」跳过、弹「早退打卡」点取消。
  第一次务必先 dog clock --dry-run 确认识别无误，再正式常驻。
HELP
}

mkdir -p "$CFG_DIR" "$LOGDIR"

case "${1:-}" in
    -h|--help) usage ;;

    "") run_loop ;;

    --dry-run)
        ensure_config
        dog_ensure_adb "打卡" || exit 1
        resolve_device || exit 1
        mkdir -p "$LOG_UU"
        UU_CLOCK_LOG_DIR="$LOG_UU" python3 "$VENDOR_PY" --dry-run
        exit $?
        ;;

    --once)
        ensure_config
        dog_ensure_adb "打卡" || exit 1
        resolve_device || exit 1
        mkdir -p "$LOG_UU"
        UU_CLOCK_LOG_DIR="$LOG_UU" python3 "$VENDOR_PY"
        exit $?
        ;;

    --edit)
        ensure_config
        if [ -n "${EDITOR:-}" ]; then "$EDITOR" "$CONFIG"; else open -t "$CONFIG"; fi
        dog_log "保存后重启 dog clock 生效"
        ;;

    --status)
        ensure_config
        validate_rules || exit 1
        validate_skip || exit 1
        print_color "$CYAN" "配置：$CONFIG"
        echo "时间窗："
        for r in "${RULES[@]}"; do echo "  $r"; done
        if (( ${#SKIP[@]} )); then
            echo "例外日期（整天不打卡）："
            for s in ${SKIP[@]+"${SKIP[@]}"}; do [ -n "$s" ] && echo "  $s"; done
        else
            echo "例外日期：无（dog clock --edit 里的 SKIP 可添加）"
        fi
        read -r ws we <<< "$(next_window "$(/bin/date +%s)")"
        [ -n "${ws:-}" ] && echo "下一个时间窗：$(/bin/date -r "$ws" '+%F %a %H:%M')–$(/bin/date -r "$we" +%H:%M)（已跳过例外日期）"
        echo "当前连接的设备（每次运行时重新检测、重新指定；多台会让你选一次）："
        adb devices 2>/dev/null | awk 'NR>1 && $2=="device"{print "  "$1}' | grep . || echo "  （无，插上手机再跑）"
        echo "电源/合盖：$(power_state)"
        echo "── 最近日志 ──"
        tail -n 15 "$LOGDIR/$(/bin/date +%Y%m%d).log" 2>/dev/null || echo "（暂无今日日志）"
        ;;

    *)
        dog_error "未知参数: $1"
        usage >&2
        exit 1
        ;;
esac
