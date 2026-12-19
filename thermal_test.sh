#!/system/bin/sh
# thermal_test.sh v4.2.0 — 内置简易烤机自检
# 由 WebUI 的 test-start 在后台启动；短时满载，测量：
#   - 是否越过用户温度墙
#   - 越墙后多久把有效 max 压到最低（控制响应，目标 500ms）
#   - 温度多久回到墙以下（带载 / 停载后）
# 结果写入 test.json；运行中状态写入 test.status。
# 这是测试工具，不参与日常温控；日常控制仍是 thermal_daemon.sh。

PATH=/system/bin:/system/xbin:/vendor/bin:/odm/bin:$PATH
export PATH

case "$0" in
  /*) MODDIR=${0%/*} ;;
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || MODDIR=$(pwd) ;;
  *) MODDIR=$(pwd) ;;
esac
DIR="$MODDIR"
SYS=${TW_SYS:-/sys}
CFG="$DIR/config"
ALGO_FILE="$DIR/algo"
UNLOCK_FILE="$DIR/unlock"
DAEMON_PID="$DIR/daemon.pid"
TPID="$DIR/test.pid"
STATUS="$DIR/test.status"
RESULT="$DIR/test.json"
LOADPIDS="$DIR/test_load.pid"
LOG="$DIR/test.log"
LOAD_MARK="thermal_wall_stress"

SAMPLE_SLEEP=0.1
HEAT_TIMEOUT_MS=15000
HOLD_MS=2500
RECOVER_AFTER_STOP_MS=5000
MAX_TOTAL_MS=30000
STATUS_EVERY_MS=500
TIME_PERIOD_MS=2000000000
SAFETY_OVER_C=6
SAFETY_ABS_C=103

WALL_C=95
RELEASE_C=85
MARGIN_C=2
ALGO="pid"
TARGET_C=93
START_C=0
PEAK_C=0
PEAK_MC=0
CROSSED=0
CROSS_MS=-1
CONTROL_MS=-1
RECOVER_MS=-1
RECOVER_STOP_MS=-1
STOP_MS=-1
ELAPSED_MS=0
STOPPED=0
SAFETY_ABORT=0
READ_FAIL=0
ALREADY_MIN=0
DAEMON_OK=0
CORES=0
VERDICT=""
REASON=""
ADVICE=""
PHASE="preparing"
T_MC=0
MAX0=0
MAX6=0
MIN0=0
MIN6=0

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

norm_num() {
    OUT_NUM=$1
    while :; do
        _nn=${OUT_NUM#0}
        [ "$_nn" = "$OUT_NUM" ] && break
        OUT_NUM=$_nn
    done
    [ -z "$OUT_NUM" ] && OUT_NUM=0
}

uptime_ms() {
    local up sec frac
    IFS=' ' read -r up _ < /proc/uptime 2>/dev/null
    case "$up" in
        *.*) sec=${up%.*}; frac=${up#*.} ;;
        *) sec=$up; frac=00 ;;
    esac
    case "$sec" in ''|*[!0-9]*) sec=0 ;; esac
    case "$frac" in
        [0-9]) frac="${frac}0" ;;
        [0-9][0-9]) ;;
        *) frac=00 ;;
    esac
    norm_num "$sec"; sec=$OUT_NUM
    norm_num "$frac"; frac=$OUT_NUM
    sec=$(( sec % 2000000 ))
    OUT_MS=$(( sec * 1000 + frac * 10 ))
}

# 两个 uptime 毫秒值的差（32 位取模回绕安全）
ms_diff() {
    local d=$(( $1 - $2 ))
    [ "$d" -lt 0 ] && d=$(( d + TIME_PERIOD_MS ))
    OUT_D=$d
}

read_cfg() {
    local w=95 r=85 m=2 k v
    if [ -f "$CFG" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                WALL_C) if is_uint "$v"; then norm_num "$v"; w=$OUT_NUM; fi ;;
                RELEASE_C) if is_uint "$v"; then norm_num "$v"; r=$OUT_NUM; fi ;;
                MARGIN_C) if is_uint "$v"; then norm_num "$v"; m=$OUT_NUM; fi ;;
            esac
        done < "$CFG"
    fi
    [ "$w" -lt 70 ] && w=70
    [ "$w" -gt 105 ] && w=105
    [ "$r" -lt 40 ] && r=40
    if [ "$r" -ge "$w" ]; then
        r=$(( w - 10 ))
        [ "$r" -lt 40 ] && r=40
    fi
    [ "$m" -lt 1 ] && m=1
    [ "$m" -gt 10 ] && m=10
    WALL_C=$w
    RELEASE_C=$r
    MARGIN_C=$m
}

read_algo() {
    local a=""
    if [ -f "$ALGO_FILE" ]; then
        IFS= read -r a < "$ALGO_FILE" 2>/dev/null
    fi
    case "$a" in
        pid|legacy) ALGO=$a ;;
        *) ALGO=pid ;;
    esac
    if [ "$ALGO" = "pid" ]; then
        TARGET_C=$(( WALL_C - MARGIN_C ))
    else
        TARGET_C=$WALL_C
    fi
}

daemon_alive() {
    local p=""
    [ -f "$DAEMON_PID" ] && IFS= read -r p < "$DAEMON_PID" 2>/dev/null
    is_uint "$p" || return 1
    kill -0 "$p" 2>/dev/null || return 1
    grep -aq -- "thermal_daemon.sh" "/proc/$p/cmdline" 2>/dev/null
}

scan_zones() {
    local list="" z ty
    for z in "$SYS"/class/thermal/thermal_zone*; do
        [ -d "$z" ] || continue
        ty=""
        IFS= read -r ty < "$z/type" 2>/dev/null
        case "$ty" in
            cpu-*) list="$list $z" ;;
        esac
    done
    CPU_ZONES=$list
}

# 读取所有 cpu-* 结温的最高毫摄氏度到 OUT_TMC；成功返回 0
read_temp_max() {
    local z t n best=""
    for z in $CPU_ZONES; do
        t=""
        IFS= read -r t < "$z/temp" 2>/dev/null
        case "$t" in
            ''|-) continue ;;
            -*) n=${t#-}; case "$n" in ''|*[!0-9]*) continue ;; esac ;;
            *) case "$t" in *[!0-9]*) continue ;; esac ;;
        esac
        [ "$t" -le -100000 ] && continue
        if [ -z "$best" ] || [ "$t" -gt "$best" ]; then best=$t; fi
    done
    [ -n "$best" ] || return 1
    OUT_TMC=$best
    return 0
}

read_u() {
    local v=""
    IFS= read -r v < "$1" 2>/dev/null
    is_uint "$v" || return 1
    OUT_U=$v
    return 0
}

stop_load() {
    local p
    if [ -f "$LOADPIDS" ]; then
        while IFS= read -r p; do
            if is_uint "$p" && kill -0 "$p" 2>/dev/null; then kill "$p" 2>/dev/null; fi
        done < "$LOADPIDS"
        sleep 0.2
        while IFS= read -r p; do
            if is_uint "$p" && kill -0 "$p" 2>/dev/null; then kill -9 "$p" 2>/dev/null; fi
        done < "$LOADPIDS"
    fi
    pkill -f "$LOAD_MARK" 2>/dev/null
    pkill -9 -f "$LOAD_MARK" 2>/dev/null
    rm -f "$LOADPIDS" 2>/dev/null
}

cleanup() {
    local p=""
    stop_load
    if [ -f "$TPID" ]; then
        IFS= read -r p < "$TPID" 2>/dev/null
        [ "$p" = "$$" ] && rm -f "$TPID" 2>/dev/null
    fi
    rm -f "$LOADPIDS" 2>/dev/null
}

write_status() {
    printf '{"running":true,"phase":"%s","elapsed_ms":%s,"temp_c":%s,"peak_c":%s,"wall":%s,"max":[%s,%s],"crossed":%s,"control_ms":%s,"recover_ms":%s}\n' \
        "$PHASE" "$ELAPSED_MS" "$(( T_MC / 1000 ))" "$PEAK_C" "$WALL_C" "$MAX0" "$MAX6" \
        "$CROSSED" "$CONTROL_MS" "$RECOVER_MS" > "$STATUS.tmp" 2>/dev/null && \
        mv -f "$STATUS.tmp" "$STATUS" 2>/dev/null
}

write_result() {
    local epoch=""
    epoch=$(date +%s 2>/dev/null)
    case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
    printf '{"running":false,"ts":%s,"verdict":"%s","reason":"%s","advice":"%s","wall":%s,"target":%s,"margin":%s,"algo":"%s","start_c":%s,"peak_c":%s,"crossed":%s,"control_ms":%s,"recover_ms":%s,"recover_after_stop_ms":%s,"stop_ms":%s,"elapsed_ms":%s,"daemon":%s,"already_min":%s,"safety_abort":%s,"cores":%s}\n' \
        "$epoch" "$VERDICT" "$REASON" "$ADVICE" "$WALL_C" "$TARGET_C" "$MARGIN_C" "$ALGO" \
        "$START_C" "$PEAK_C" "$CROSSED" "$CONTROL_MS" "$RECOVER_MS" "$RECOVER_STOP_MS" "$STOP_MS" \
        "$ELAPSED_MS" "$DAEMON_OK" "$ALREADY_MIN" "$SAFETY_ABORT" "$CORES" > "$RESULT.tmp" 2>/dev/null && \
        mv -f "$RESULT.tmp" "$RESULT" 2>/dev/null
}

early_error() {
    VERDICT="error"
    REASON="$1"
    ADVICE="$2"
    ELAPSED_MS=0
    write_result
    echo "early error: $REASON" >> "$LOG"
    exit 0
}

mkdir -p "$DIR" 2>/dev/null
trap 'cleanup' EXIT
trap 'exit 0' TERM INT HUP

# 清理上一轮残留
pkill -f "$LOAD_MARK" 2>/dev/null
rm -f "$LOADPIDS" "$STATUS" "$STATUS.tmp" "$RESULT" "$RESULT.tmp" 2>/dev/null

read_cfg
read_algo

if [ -e "$UNLOCK_FILE" ]; then
    early_error "当前处于最大频率解锁模式，温控墙未启用" "先在 WebUI 关闭“解锁最大频率”，再运行烤机自检。"
fi
if ! daemon_alive; then
    early_error "守护进程未运行，无法测试温控墙" "请在 WebUI 确认守护为运行中；必要时重启模块后再测。"
fi
scan_zones
if [ -z "$CPU_ZONES" ]; then
    early_error "找不到 cpu-* 温度传感器" "请检查设备热区/重启后再试。"
fi
if ! read_temp_max; then
    early_error "读取 CPU 温度失败" "请检查热区/重启后再试；把本报告发给开发者。"
fi
START_C=$(( OUT_TMC / 1000 ))
PEAK_C=$START_C
PEAK_MC=$OUT_TMC
T_MC=$OUT_TMC

WALL_MC=$(( WALL_C * 1000 ))
SAFETY_MC=$(( (WALL_C + SAFETY_OVER_C) * 1000 ))
[ "$SAFETY_MC" -gt $(( SAFETY_ABS_C * 1000 )) ] && SAFETY_MC=$(( SAFETY_ABS_C * 1000 ))
if [ "$START_C" -ge $(( WALL_C - 1 )) ]; then
    early_error "当前温度 ${START_C}℃ 已接近温度墙 ${WALL_C}℃，无法安全测试" "等温度降下来后再试。"
fi
if [ "$SAFETY_MC" -le "$WALL_MC" ]; then
    early_error "温度墙 ${WALL_C}℃ 太高，测试安全上限只有 ${SAFETY_ABS_C}℃，无法安全越墙测试" "请先把温度墙设低一些。"
fi

# 初始 max 快照；系统可能已经在限频
ALREADY_MIN=0
_got=0
if read_u "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_max_freq"; then MAX0=$OUT_U; _got=$(( _got + 1 )); fi
if read_u "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_max_freq"; then MAX6=$OUT_U; _got=$(( _got + 1 )); fi
if read_u "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_min_freq"; then MIN0=$OUT_U; _got=$(( _got + 1 )); fi
if read_u "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_min_freq"; then MIN6=$OUT_U; _got=$(( _got + 1 )); fi
if [ "$_got" -eq 4 ] && [ "$MAX0" -le "$MIN0" ] && [ "$MAX6" -le "$MIN6" ]; then ALREADY_MIN=1; fi
DAEMON_OK=1

echo "test started: wall=$WALL_C target=$TARGET_C algo=$ALGO start=${START_C}C" >> "$LOG"
PHASE="heating"
T_START=0
uptime_ms
T_START=$OUT_MS
LAST_STATUS_MS=-1000
ELAPSED_MS=0
write_status

# 启动满载负载
_cores=${TW_TEST_CORES:-$(nproc 2>/dev/null)}
is_uint "$_cores" || _cores=8
[ "$_cores" -lt 1 ] && _cores=1
[ "$_cores" -gt 16 ] && _cores=16
CORES=$_cores
: > "$LOADPIDS" 2>/dev/null
_i=0
while [ "$_i" -lt "$CORES" ]; do
    sh -c 'while :; do :; done' "$LOAD_MARK" &
    echo $! >> "$LOADPIDS"
    _i=$(( _i + 1 ))
done
if [ ! -s "$LOADPIDS" ]; then
    early_error "无法启动烤机负载进程" "请重启设备后再试；把本报告发给开发者。"
fi

while :; do
    uptime_ms
    NOW=$OUT_MS
    ms_diff "$NOW" "$T_START"
    ELAPSED_MS=$OUT_D

    if ! read_temp_max; then
        READ_FAIL=1
        stop_load
        STOPPED=1
        STOP_MS=$NOW
        PHASE="done"
        break
    fi
    T_MC=$OUT_TMC
    if [ "$T_MC" -gt "$PEAK_MC" ]; then
        PEAK_MC=$T_MC
        PEAK_C=$(( PEAK_MC / 1000 ))
    fi

    _ok=1
    if read_u "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_max_freq"; then MAX0=$OUT_U; else _ok=0; fi
    if read_u "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_max_freq"; then MAX6=$OUT_U; else _ok=0; fi
    if read_u "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_min_freq"; then MIN0=$OUT_U; else _ok=0; fi
    if read_u "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_min_freq"; then MIN6=$OUT_U; else _ok=0; fi

    if [ "$STOPPED" = 0 ] && [ "$T_MC" -ge "$SAFETY_MC" ]; then
        SAFETY_ABORT=1
        stop_load
        STOPPED=1
        STOP_MS=$NOW
        PHASE="done"
        break
    fi

    if [ "$CROSSED" = 0 ] && [ "$T_MC" -ge "$WALL_MC" ]; then
        CROSSED=1
        CROSS_MS=$NOW
        PHASE="holding"
        echo "wall crossed at elapsed=$ELAPSED_MS peak=$PEAK_C" >> "$LOG"
    fi

    if [ "$CROSSED" = 1 ] && [ "$CONTROL_MS" -lt 0 ] && [ "$STOPPED" = 0 ] && [ "$_ok" = 1 ]; then
        if [ "$MAX0" -le "$MIN0" ] && [ "$MAX6" -le "$MIN6" ]; then
            ms_diff "$NOW" "$CROSS_MS"
            CONTROL_MS=$OUT_D
            echo "control applied at ${CONTROL_MS}ms after crossing" >> "$LOG"
        fi
    fi

    if [ "$STOPPED" = 0 ] && [ "$CROSSED" = 1 ] && [ "$RECOVER_MS" -lt 0 ] && [ "$T_MC" -lt "$WALL_MC" ]; then
        ms_diff "$NOW" "$CROSS_MS"
        RECOVER_MS=$OUT_D
        echo "recovered under load at ${RECOVER_MS}ms after crossing" >> "$LOG"
    fi

    if [ "$STOPPED" = 1 ] && [ "$CROSSED" = 1 ] && [ "$RECOVER_STOP_MS" -lt 0 ] && [ "$T_MC" -lt "$WALL_MC" ]; then
        ms_diff "$NOW" "$STOP_MS"
        RECOVER_STOP_MS=$OUT_D
    fi

    ms_diff "$NOW" "$LAST_STATUS_MS"
    if [ "$OUT_D" -ge "$STATUS_EVERY_MS" ]; then
        write_status
        LAST_STATUS_MS=$NOW
    fi

    if [ "$STOPPED" = 0 ] && [ "$CROSSED" = 1 ] && [ "$CONTROL_MS" -ge 0 ] && [ "$RECOVER_MS" -ge 0 ]; then
        stop_load
        STOPPED=1
        STOP_MS=$NOW
        PHASE="done"
        break
    fi

    ms_diff "$NOW" "$CROSS_MS"
    if [ "$STOPPED" = 0 ] && [ "$CROSSED" = 1 ] && [ "$OUT_D" -ge "$HOLD_MS" ]; then
        stop_load
        STOPPED=1
        STOP_MS=$NOW
        PHASE="recovering"
        echo "load stopped after hold; measuring recovery" >> "$LOG"
    fi

    if [ "$STOPPED" = 1 ] && [ "$CROSSED" = 1 ] && [ "$RECOVER_STOP_MS" -ge 0 ]; then
        break
    fi

    ms_diff "$NOW" "$STOP_MS"
    if [ "$STOPPED" = 1 ] && [ "$OUT_D" -ge "$RECOVER_AFTER_STOP_MS" ]; then
        break
    fi

    if [ "$STOPPED" = 0 ] && [ "$CROSSED" = 0 ] && [ "$ELAPSED_MS" -ge "$HEAT_TIMEOUT_MS" ]; then
        stop_load
        STOPPED=1
        STOP_MS=$NOW
        PHASE="done"
        break
    fi

    if [ "$ELAPSED_MS" -ge "$MAX_TOTAL_MS" ]; then
        stop_load
        STOPPED=1
        STOP_MS=$NOW
        PHASE="done"
        break
    fi

    sleep "$SAMPLE_SLEEP"
done

# 结束：清理负载并按情况生成诊断
stop_load
ELAPSED_MS=$(( ELAPSED_MS ))
daemon_alive && DAEMON_OK=1

if [ "$READ_FAIL" = 1 ]; then
    VERDICT="error"
    REASON="测试过程中读取 CPU 温度失败"
    ADVICE="请检查热区/重启后再试；把本报告和 WebUI 诊断数据发给开发者。"
elif [ "$SAFETY_ABORT" = 1 ]; then
    VERDICT="fail"
    REASON="测试中温度超过安全上限，已自动停止负载"
    ADVICE="请确认温控墙/守护状态；不要在高墙值下反复测试；把本报告发给开发者。"
elif [ "$CROSSED" = 1 ]; then
    if [ "$CONTROL_MS" -ge 0 ] && [ "$CONTROL_MS" -le 500 ]; then
        if [ "$RECOVER_MS" -ge 0 ] && [ "$RECOVER_MS" -le 500 ]; then
            VERDICT="pass"
            REASON="越墙后 ${CONTROL_MS}ms 内把有效 max 压到最低，带载 ${RECOVER_MS}ms 回墙"
            ADVICE="温控墙与降频响应在 500ms 内生效。"
        elif [ "$RECOVER_MS" -ge 0 ]; then
            VERDICT="warn"
            REASON="控制 ${CONTROL_MS}ms 内生效，但带载回墙用了 ${RECOVER_MS}ms"
            ADVICE="降频/墙本身生效；回墙超过 500ms 是散热、负载和热惯性的物理限制，可降低墙值或改善散热后重测。"
        elif [ "$RECOVER_STOP_MS" -ge 0 ]; then
            VERDICT="warn"
            REASON="控制 ${CONTROL_MS}ms 内生效；带载 ${HOLD_MS}ms 未回墙，停载后 ${RECOVER_STOP_MS}ms 回墙"
            ADVICE="控制生效；带载回墙慢是物理限制，不是温控墙没生效。"
        else
            VERDICT="warn"
            REASON="控制 ${CONTROL_MS}ms 内生效，但测试结束仍未回墙"
            ADVICE="控制生效；请检查散热、环境温度和墙值；可把本报告发给开发者。"
        fi
    else
        VERDICT="fail"
        REASON="越墙后 500ms 内未把有效 max 压到最低（control_ms=${CONTROL_MS}）"
        ADVICE="温控墙可能未生效：检查守护/权限/是否解锁；把本报告和 WebUI 诊断数据发给开发者；可临时切回旧版线性算法对比。"
    fi
else
    if [ "$PEAK_C" -ge $(( WALL_C - 5 )) ]; then
        VERDICT="pass"
        REASON="满载峰值 ${PEAK_C}℃，未触及墙 ${WALL_C}℃；温度被控制在墙下"
        ADVICE="控制把温度压在墙内，未发生越墙。"
    else
        VERDICT="inconclusive"
        REASON="满载峰值仅 ${PEAK_C}℃，距墙 ${WALL_C}℃ 较远，无法验证越墙响应"
        ADVICE="负载不足以把温度推到墙附近；可降低墙值、延长测试或改善加热条件后重测。"
    fi
fi

if [ "$DAEMON_OK" = 0 ]; then
    VERDICT="fail"
    REASON="测试期间守护进程退出"
    ADVICE="请重启模块/检查 daemon.log；把本报告和 WebUI 诊断数据发给开发者。"
fi

echo "verdict=$VERDICT reason=$REASON" >> "$LOG"
write_result
exit 0
