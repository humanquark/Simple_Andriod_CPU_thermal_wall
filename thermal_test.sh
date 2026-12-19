#!/system/bin/sh
# thermal_test.sh v0.5.0-pre5 — 内置简易烤机自检
# 由 WebUI 的 test-start 在后台启动；短时满载，测量：
#   - 是否越过用户温度墙
#   - 越墙后多久把有效 max 压到最低（控制响应，目标 500ms）
#   - 温度多久回到墙以下（带载 / 停载后）
# 结果写入 test.json；运行中状态写入 test.status。
# v0.4.5：不再因温度超过“安全上限”自动停载；仍有阶段最长时长与用户停止；
# 按实际发现的全部 CPU 集群检测降频控制；关闭温控墙时拒绝测试。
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
. "$DIR/thermal_lib.sh"
CFG="$DIR/config"
ALGO_FILE="$DIR/algo"
WALL_OFF_FILE="$DIR/wall_off"
DAEMON_PID="$DIR/daemon.pid"
TPID="$DIR/test.pid"
STATUS="$DIR/test.status"
RESULT="$DIR/test.json"
LOADPIDS="$DIR/test_load.pid"
LOG="$DIR/test.log"
LOAD_MARK="thermal_wall_stress"
TEST_BOOST_FILE="$DIR/test_boost"
TEST_WALL_FILE="$DIR/test_wall"

SAMPLE_SLEEP=0.1
SAMPLE_EVERY_MS=200
BOOST_WAIT_MS=1500
BOOST_LOW_PCT=90
HEAT_TIMEOUT_MS=15000
HOLD_MS=2500
RECOVER_AFTER_STOP_MS=5000
MAX_TOTAL_MS=30000
STATUS_EVERY_MS=500
TIME_PERIOD_MS=2000000000

WALL_C=95
RELEASE_C=85
MARGIN_C=1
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
MAX_JSON=""
ALL_READ=0
ALL_MIN=0
BOOST_OK=0
BOOST_CHECKED=0
WALL_REDUCED=0
FREQ_CUR=0
TRIP_C=0
LOAD_ON=0
S_JSON=""
LAST_SAMPLE_MS=-1
SAMPLE_COUNT=0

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
    local w=95 r=85 m=1 k v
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
    tw_scan_cpu_zones
}

# 读取已发现 CPU 区的最高毫摄氏度到 OUT_TMC；成功返回 0
read_temp_max() {
    tw_read_cpu_temp || return 1
    OUT_TMC=$OUT_MC
    return 0
}

read_u() {
    local v=""
    IFS= read -r v < "$1" 2>/dev/null
    is_uint "$v" || return 1
    OUT_U=$v
    return 0
}

# 读取所有集群的 scaling_max/min：MAX_JSON 用于 test.status，
# ALL_MIN 只有全部集群都读成功且 max<=min 时才为 1。
read_cluster_snapshot() {
    local i node mx mn cur mj="" allmin=1 maxcur=0
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "node=\$CL_NODE_$i"
        mx=""; mn=""
        IFS= read -r mx < "$node/scaling_max_freq" 2>/dev/null
        IFS= read -r mn < "$node/scaling_min_freq" 2>/dev/null
        if ! is_uint "$mx" || ! is_uint "$mn"; then
            ALL_READ=0
            ALL_MIN=0
            return 1
        fi
        [ "$mx" -gt "$mn" ] && allmin=0
        mj="${mj:+$mj,}$mx"
        cur=""
        IFS= read -r cur < "$node/scaling_cur_freq" 2>/dev/null
        if is_uint "$cur" && [ "$cur" -gt "$maxcur" ]; then maxcur=$cur; fi
        i=$(( i + 1 ))
    done
    MAX_JSON=$mj
    FREQ_CUR=$maxcur
    ALL_READ=1
    ALL_MIN=$allmin
    return 0
}

# 检查测试提速是否真正生效：所有集群有效 max 至少达到硬件最高值的 90%。
boost_effective() {
    local i node mx abs
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "node=\$CL_NODE_$i"
        eval "abs=\$CL_MAX_$i"
        mx=""
        IFS= read -r mx < "$node/scaling_max_freq" 2>/dev/null
        is_uint "$mx" || return 1
        is_uint "$abs" || return 1
        [ "$abs" -gt 0 ] || return 1
        [ $(( mx * 100 )) -ge $(( abs * BOOST_LOW_PCT )) ] || return 1
        i=$(( i + 1 ))
    done
    return 0
}

update_kernel_trip() {
    TRIP_C=0
    tw_read_kernel_trip_c 2>/dev/null && TRIP_C=$OUT_TRIP_C
}

append_sample() {
    [ "$SAMPLE_COUNT" -ge 240 ] && return 0
    local pt="[$ELAPSED_MS,$(( T_MC / 1000 )),$FREQ_CUR,$WALL_C,$TRIP_C,$LOAD_ON]"
    if [ -z "$S_JSON" ]; then S_JSON=$pt; else S_JSON="$S_JSON,$pt"; fi
    SAMPLE_COUNT=$(( SAMPLE_COUNT + 1 ))
    LAST_SAMPLE_MS=$ELAPSED_MS
}

stop_load() {
    local p
    LOAD_ON=0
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
    rm -f "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
}

write_status() {
    printf '{"running":true,"phase":"%s","elapsed_ms":%s,"temp_c":%s,"peak_c":%s,"wall":%s,"target":%s,"algo":"%s","max":[%s],"crossed":%s,"control_ms":%s,"recover_ms":%s,"boost_ok":%s,"wall_reduced":%s,"kernel_trip_c":%s,"samples":[%s]}\n' \
        "$PHASE" "$ELAPSED_MS" "$(( T_MC / 1000 ))" "$PEAK_C" "$WALL_C" "$TARGET_C" "$ALGO" "$MAX_JSON" \
        "$CROSSED" "$CONTROL_MS" "$RECOVER_MS" "$BOOST_OK" "$WALL_REDUCED" "$TRIP_C" "$S_JSON" > "$STATUS.tmp" 2>/dev/null && \
        mv -f "$STATUS.tmp" "$STATUS" 2>/dev/null
}

write_result() {
    local epoch=""
    epoch=$(date +%s 2>/dev/null)
    case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
    printf '{"running":false,"ts":%s,"verdict":"%s","reason":"%s","advice":"%s","wall":%s,"target":%s,"margin":%s,"algo":"%s","start_c":%s,"peak_c":%s,"crossed":%s,"control_ms":%s,"recover_ms":%s,"recover_after_stop_ms":%s,"stop_ms":%s,"elapsed_ms":%s,"daemon":%s,"already_min":%s,"safety_abort":%s,"cores":%s,"boost_ok":%s,"wall_reduced":%s,"kernel_trip_c":%s,"samples":[%s]}\n' \
        "$epoch" "$VERDICT" "$REASON" "$ADVICE" "$WALL_C" "$TARGET_C" "$MARGIN_C" "$ALGO" \
        "$START_C" "$PEAK_C" "$CROSSED" "$CONTROL_MS" "$RECOVER_MS" "$RECOVER_STOP_MS" "$STOP_MS" \
        "$ELAPSED_MS" "$DAEMON_OK" "$ALREADY_MIN" "$SAFETY_ABORT" "$CORES" \
        "$BOOST_OK" "$WALL_REDUCED" "$TRIP_C" "$S_JSON" > "$RESULT.tmp" 2>/dev/null && \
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
echo $$ > "$TPID" 2>/dev/null

# 清理上一轮残留
pkill -f "$LOAD_MARK" 2>/dev/null
rm -f "$LOADPIDS" "$STATUS" "$STATUS.tmp" "$RESULT" "$RESULT.tmp" \
      "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null

read_cfg
read_algo
tw_discover_clusters
tw_validate_clusters

if [ -e "$WALL_OFF_FILE" ]; then
    early_error "温控墙已关闭，无法测试降频响应" "先在 WebUI 点顶部状态打开温控墙，再运行烤机自检。"
fi
if ! daemon_alive; then
    early_error "守护进程未运行，无法测试温控墙" "请在 WebUI 确认守护为运行中；必要时重启模块后再测。"
fi
if [ "$CL_COUNT" -eq 0 ]; then
    early_error "找不到可用的 cpufreq 集群" "请把本报告和 WebUI 诊断数据发给开发者，以便补充机型适配。"
fi
scan_zones
if [ -z "$CPU_ZONES" ]; then
    early_error "找不到 CPU 温度传感器" "请检查设备热区/重启后再试；把报告发给开发者以补充机型适配。"
fi
if ! read_temp_max; then
    early_error "读取 CPU 温度失败" "请检查热区/重启后再试；把本报告发给开发者。"
fi
START_C=$(( OUT_TMC / 1000 ))
PEAK_C=$START_C
PEAK_MC=$OUT_TMC
T_MC=$OUT_TMC

WALL_MC=$(( WALL_C * 1000 ))

# 初始 max 快照；系统可能已经在限频
ALREADY_MIN=0
if read_cluster_snapshot; then
    [ "$ALL_MIN" = 1 ] && ALREADY_MIN=1
else
    MAX_JSON=""
fi
DAEMON_OK=1

# 自检期间临时打开测试加速（不是用户的高性能模式开关），优先把 max 拉到硬件上限。
# 如果多次写回后仍有集群明显低于上限，说明系统锁频/独立 QoS 在压频，无法把温度推到墙；
# 此时把测试墙临时降到 70℃，至少能观察模块温控墙的降频响应。
BOOST_CHECKED=1
: > "$TEST_BOOST_FILE" 2>/dev/null
: > "$DIR/wake" 2>/dev/null
PHASE="preparing"
ELAPSED_MS=0
write_status
_waited=0
while [ "$_waited" -lt "$BOOST_WAIT_MS" ]; do
    sleep 0.2
    _waited=$(( _waited + 200 ))
done
if boost_effective; then
    BOOST_OK=1
    echo "test boost check: effective max reaches >=${BOOST_LOW_PCT}% for all clusters" >> "$LOG"
else
    # 如果当前温度已经来到 PID 目标附近，低 max 可能是本模块在主动限频，
    # 不能据此判定为系统锁频；不用降低测试墙。
    read_temp_max
    T_MC=$OUT_TMC
    # PID 在目标下 1℃ 开始回落；旧版线性算法在 RELEASE_C 以下才满频。
    if [ "$ALGO" = "legacy" ]; then
        _knee_mc=$(( RELEASE_C * 1000 ))
    else
        _knee_mc=$(( (TARGET_C - 1) * 1000 ))
    fi
    if [ "$T_MC" -ge "$_knee_mc" ]; then
        BOOST_OK=1
        echo "test boost check: temperature near controller knee; max lowering is module control, skip wall fallback" >> "$LOG"
    else
        BOOST_OK=0
        WALL_REDUCED=1
        printf '70\n' > "$TEST_WALL_FILE" 2>/dev/null
        : > "$DIR/wake" 2>/dev/null
        WALL_C=70
        read_algo
        WALL_MC=$(( WALL_C * 1000 ))
        echo "test boost check: system limited max frequencies; TEST WALL lowered to 70C" >> "$LOG"
        sleep 0.4
    fi
fi

echo "test started: wall=$WALL_C target=$TARGET_C algo=$ALGO start=${START_C}C boost_ok=$BOOST_OK wall_reduced=$WALL_REDUCED" >> "$LOG"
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
LOAD_ON=1
ELAPSED_MS=0
read_cluster_snapshot >/dev/null 2>&1
update_kernel_trip
append_sample

while :; do
    uptime_ms
    NOW=$OUT_MS
    ms_diff "$NOW" "$T_START"
    ELAPSED_MS=$OUT_D

    read_cfg
    if [ "$WALL_REDUCED" = 1 ]; then WALL_C=70; fi
    read_algo
    WALL_MC=$(( WALL_C * 1000 ))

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

    _ok=0
    if read_cluster_snapshot; then _ok=1; fi
    update_kernel_trip
    if [ $(( ELAPSED_MS - LAST_SAMPLE_MS )) -ge "$SAMPLE_EVERY_MS" ]; then
        append_sample
    fi

    if [ "$CROSSED" = 0 ] && [ "$T_MC" -ge "$WALL_MC" ]; then
        CROSSED=1
        CROSS_MS=$NOW
        PHASE="holding"
        echo "wall crossed at elapsed=$ELAPSED_MS peak=$PEAK_C" >> "$LOG"
    fi

    if [ "$CROSSED" = 1 ] && [ "$CONTROL_MS" -lt 0 ] && [ "$STOPPED" = 0 ] && [ "$_ok" = 1 ]; then
        if [ "$ALL_MIN" = 1 ]; then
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
        ADVICE="温控墙可能未生效：检查守护/权限/温控墙是否被关闭；把本报告和 WebUI 诊断数据发给开发者；可临时切回旧版线性算法对比。"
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

if [ "$WALL_REDUCED" = 1 ]; then
    REASON="系统锁频使自动提速无效，测试墙已临时降到70℃；${REASON}"
fi

echo "verdict=$VERDICT reason=$REASON" >> "$LOG"
write_result
exit 0
