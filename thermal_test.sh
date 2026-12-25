#!/system/bin/sh
# thermal_test.sh v0.5.1-alpha.3 — 内置固定 15 秒烤机自检
#
# 由 WebUI 的 test-start 在后台启动。
# 固定满载观察 15 秒，期间持续采样温度/主频/有效上限：
#   - 是否越过温度墙
#   - 越墙后多久把有效 max 压到最低（控制响应，目标 500ms）
#   - 温度多久回到墙以下（带载回墙）
#   - 回墙后频率是否从最低上限释放出来
# 结果写入 test.json；运行中状态写入 test.status。
# 中途停止（TERM/INT）也会保留已经采到的数据并写出结果。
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
TEST_MODE_FILE="$DIR/test_boost"
TEST_WALL_FILE="$DIR/test_wall"
TEST_MODE="independent"

SAMPLE_SLEEP=0.1
SAMPLE_EVERY_MS=200
TEST_MS=15000
BOOST_ATTEMPTS=3
BOOST_STEP_SLEEP=0.2
BOOST_LOW_PCT=90
MAX_SAMPLES=240
STATUS_EVERY_MS=500
TIME_PERIOD_MS=2000000000

WALL_C=95
ORIGINAL_WALL_C=95
RELEASE_C=85
MARGIN_C=6
KNEE_MARGIN_C=6
ALGO="pid"
TARGET_C=90
KNEE_C=85
START_C=0
PEAK_C=0
PEAK_MC=0
FINAL_C=0
CROSSED=0
CROSS_MS=-1
CONTROL_MS=-1
RECOVER_MS=-1
FREQ_RELEASE_MS=-1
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
VERDICT_SCOPE=""
PHASE="preparing"
T_MC=0
MAX_JSON=""
ALL_READ=0
ALL_MIN=0
BOOST_OK=0
BOOST_CHECKED=0
BOOST_REASON=""
BOOST_ATTEMPTS_DONE=0
BOOST_TEMP_C=0
BOOST_TARGET_C=0
BOOST_KNEE_C=0
BOOST_MAX_JSON=""
BOOST_ABS_JSON=""
GOVERNOR_LOCKED=0
WALL_REDUCED=0
WALL_REDUCED_REASON=""
FREQ_CUR=0
TRIP_C=0
LOAD_ON=0
S_JSON=""
LAST_SAMPLE_MS=-1
SAMPLE_COUNT=0
POST_CONTROL_MAX_C=0
OVER_WALL_AFTER_CONTROL=0
COMPLETE=1
INTERRUPTED=0
PRE_INTERRUPT=0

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
    local w=95 r=85 m=6 km=6 k v
    if [ -f "$CFG" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                WALL_C) if is_uint "$v"; then norm_num "$v"; w=$OUT_NUM; fi ;;
                RELEASE_C) if is_uint "$v"; then norm_num "$v"; r=$OUT_NUM; fi ;;
                MARGIN_C) if is_uint "$v"; then norm_num "$v"; m=$OUT_NUM; fi ;;
                KNEE_MARGIN_C) if is_uint "$v"; then norm_num "$v"; km=$OUT_NUM; fi ;;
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
    [ "$km" -lt 1 ] && km=1
    [ "$km" -gt 20 ] && km=20
    if [ "$km" -gt $(( w - m - 40 )) ]; then
        km=$(( w - m - 40 ))
        [ "$km" -lt 1 ] && km=1
    fi
    ORIGINAL_WALL_C=$w
    WALL_C=$w
    RELEASE_C=$r
    MARGIN_C=$m
    KNEE_MARGIN_C=$km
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
        KNEE_C=$(( TARGET_C - KNEE_MARGIN_C ))
    else
        TARGET_C=$WALL_C
        KNEE_C=$RELEASE_C
    fi
    [ "$KNEE_C" -lt 40 ] && KNEE_C=40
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

# 读取所有集群的 scaling_max/min：MAX_JSON 用于 status，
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

# 所有集群都被外部 governor 锁为 powersave 时返回 0。
all_powersave() {
    local i node gov
    [ "$CL_COUNT" -gt 0 ] || return 1
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "node=\$CL_NODE_$i"
        gov=""
        IFS= read -r gov < "$node/scaling_governor" 2>/dev/null
        [ "$gov" = "powersave" ] || return 1
        i=$(( i + 1 ))
    done
    return 0
}

# 记录所有集群当前 max 和硬件 max，便于报告分析系统锁频。
snapshot_boost_strings() {
    local i node mx abs mj="" aj=""
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "node=\$CL_NODE_$i"
        eval "abs=\$CL_MAX_$i"
        mx=""
        IFS= read -r mx < "$node/scaling_max_freq" 2>/dev/null
        is_uint "$mx" || mx=0
        is_uint "$abs" || abs=0
        mj="${mj:+$mj,}$mx"
        aj="${aj:+$aj,}$abs"
        i=$(( i + 1 ))
    done
    BOOST_MAX_JSON=$mj
    BOOST_ABS_JSON=$aj
}

update_kernel_trip() {
    TRIP_C=0
    tw_read_kernel_trip_c 2>/dev/null && TRIP_C=$OUT_TRIP_C
}

append_sample() {
    [ "$SAMPLE_COUNT" -ge "$MAX_SAMPLES" ] && return 0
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
    printf '{"running":true,"phase":"%s","elapsed_ms":%s,"temp_c":%s,"peak_c":%s,"wall":%s,"original_wall":%s,"target":%s,"knee":%s,"algo":"%s","max":[%s],"crossed":%s,"control_ms":%s,"recover_ms":%s,"freq_release_ms":%s,"boost_ok":%s,"boost_reason":"%s","governor_locked":%s,"wall_reduced":%s,"test_mode":"%s","pid_active_during_test":%s,"kernel_trip_c":%s,"complete":%s,"interrupted":%s,"sample_count":%s,"samples":[%s]}\n' \
        "$PHASE" "$ELAPSED_MS" "$(( T_MC / 1000 ))" "$PEAK_C" "$WALL_C" "$ORIGINAL_WALL_C" "$TARGET_C" "$KNEE_C" "$ALGO" "$MAX_JSON" \
        "$CROSSED" "$CONTROL_MS" "$RECOVER_MS" "$FREQ_RELEASE_MS" "$BOOST_OK" "$BOOST_REASON" "$GOVERNOR_LOCKED" "$WALL_REDUCED" \
        "$TEST_MODE" "0" "$TRIP_C" "$COMPLETE" "$INTERRUPTED" "$SAMPLE_COUNT" "$S_JSON" > "$STATUS.tmp" 2>/dev/null && \
        mv -f "$STATUS.tmp" "$STATUS" 2>/dev/null
}

write_result() {
    local epoch=""
    epoch=$(date +%s 2>/dev/null)
    case "$epoch" in ''|*[!0-9]*) epoch=0 ;; esac
    printf '{"running":false,"ts":%s,"verdict":"%s","reason":"%s","advice":"%s","wall":%s,"original_wall":%s,"target":%s,"knee":%s,"margin":%s,"knee_margin":%s,"algo":"%s","start_c":%s,"peak_c":%s,"final_c":%s,"crossed":%s,"control_ms":%s,"recover_ms":%s,"freq_release_ms":%s,"recover_after_stop_ms":%s,"stop_ms":%s,"elapsed_ms":%s,"duration_target_ms":%s,"complete":%s,"interrupted":%s,"sample_count":%s,"daemon":%s,"already_min":%s,"safety_abort":%s,"cores":%s,"boost_ok":%s,"boost_reason":"%s","governor_locked":%s,"test_mode":"%s","pid_active_during_test":%s,"boost_attempts":%s,"boost_temp":%s,"boost_target":%s,"boost_knee":%s,"boost_max":[%s],"boost_abs":[%s],"wall_reduced":%s,"wall_reduced_reason":"%s","kernel_trip_c":%s,"post_control_max_c":%s,"over_wall_after_control":%s,"verdict_scope":"%s","samples":[%s]}\n' \
        "$epoch" "$VERDICT" "$REASON" "$ADVICE" "$WALL_C" "$ORIGINAL_WALL_C" "$TARGET_C" "$KNEE_C" "$MARGIN_C" "$KNEE_MARGIN_C" "$ALGO" \
        "$START_C" "$PEAK_C" "$FINAL_C" "$CROSSED" "$CONTROL_MS" "$RECOVER_MS" "$FREQ_RELEASE_MS" "$RECOVER_STOP_MS" "$STOP_MS" \
        "$ELAPSED_MS" "$TEST_MS" "$COMPLETE" "$INTERRUPTED" "$SAMPLE_COUNT" "$DAEMON_OK" "$ALREADY_MIN" "$SAFETY_ABORT" "$CORES" \
        "$BOOST_OK" "$BOOST_REASON" "$GOVERNOR_LOCKED" "$TEST_MODE" "0" "$BOOST_ATTEMPTS_DONE" "$BOOST_TEMP_C" "$BOOST_TARGET_C" "$BOOST_KNEE_C" "$BOOST_MAX_JSON" "$BOOST_ABS_JSON" \
        "$WALL_REDUCED" "$WALL_REDUCED_REASON" "$TRIP_C" "$POST_CONTROL_MAX_C" "$OVER_WALL_AFTER_CONTROL" "$VERDICT_SCOPE" "$S_JSON" > "$RESULT.tmp" 2>/dev/null && \
        mv -f "$RESULT.tmp" "$RESULT" 2>/dev/null
}

early_error() {
    VERDICT="error"
    REASON="$1"
    ADVICE="$2"
    ELAPSED_MS=0
    COMPLETE=1
    write_result
    echo "early error: $REASON" >> "$LOG"
    exit 0
}

mkdir -p "$DIR" 2>/dev/null
trap 'cleanup' EXIT
trap 'INTERRUPTED=1' TERM INT HUP
echo $$ > "$TPID" 2>/dev/null

# 清理上一轮残留
pkill -f "$LOAD_MARK" 2>/dev/null
rm -f "$LOADPIDS" "$STATUS" "$STATUS.tmp" "$RESULT" "$RESULT.tmp" \
      "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null

read_cfg
read_algo
tw_discover_clusters
tw_validate_clusters

if [ -e "$DIR/remove" ] || [ -e "$DIR/disable" ]; then
    early_error "模块已停用或等待移除" "重新启用模块并重启后再测试。"
fi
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

# ------------------------------------------------------------
# 自动提速检查：3 次采样，避免一次瞬时读数把模块判成系统锁频。
# ------------------------------------------------------------
BOOST_CHECKED=1
BOOST_TARGET_C=$TARGET_C
BOOST_KNEE_C=$KNEE_C
printf 'independent\n' > "$TEST_BOOST_FILE" 2>/dev/null
: > "$DIR/wake" 2>/dev/null
PHASE="preparing"
ELAPSED_MS=0
write_status
_attempt=0
while [ "$_attempt" -lt "$BOOST_ATTEMPTS" ]; do
    sleep "$BOOST_STEP_SLEEP"
    _attempt=$(( _attempt + 1 ))
    BOOST_ATTEMPTS_DONE=$_attempt
    read_temp_max || true
    T_MC=$OUT_TMC
    BOOST_TEMP_C=$(( T_MC / 1000 ))
    snapshot_boost_strings
    if boost_effective; then
        BOOST_OK=1
        BOOST_REASON="ok"
        break
    fi
    if [ "$INTERRUPTED" = 1 ] || [ -e "$DIR/remove" ] || [ -e "$DIR/disable" ]; then
        INTERRUPTED=1
        PRE_INTERRUPT=1
        break
    fi
done
if [ "$INTERRUPTED" = 1 ]; then PRE_INTERRUPT=1; fi
if all_powersave; then GOVERNOR_LOCKED=1; fi
if [ "$BOOST_OK" = 1 ]; then
    echo "test boost check: effective max reaches >=${BOOST_LOW_PCT}% for all clusters" >> "$LOG"
else
    read_temp_max
    T_MC=$OUT_TMC
    BOOST_TEMP_C=$(( T_MC / 1000 ))
    BOOST_TARGET_C=$TARGET_C
    BOOST_KNEE_C=$KNEE_C
    if [ "$ALGO" = "legacy" ]; then
        _knee_mc=$(( RELEASE_C * 1000 ))
    else
        _knee_mc=$(( KNEE_C * 1000 ))
    fi
    if [ "$T_MC" -ge "$_knee_mc" ]; then
        BOOST_REASON="module_thermal"
        echo "test boost check: temperature >= controller knee; max lowering is module control" >> "$LOG"
    elif all_powersave; then
        GOVERNOR_LOCKED=1
        BOOST_REASON="governor_locked"
        echo "test boost check: all CPU governors are powersave; skip TEST WALL fallback" >> "$LOG"
    else
        BOOST_REASON="system_limit"
        if [ "$ORIGINAL_WALL_C" -gt 70 ]; then
            WALL_REDUCED=1
            WALL_REDUCED_REASON="system_limit_repeated_writeback"
            printf '70\n' > "$TEST_WALL_FILE" 2>/dev/null
            : > "$DIR/wake" 2>/dev/null
            WALL_C=70
            read_algo
            WALL_MC=$(( WALL_C * 1000 ))
            echo "test boost check: repeated writeback stayed below hardware max; TEST WALL lowered to 70C" >> "$LOG"
            sleep 0.4
        else
            WALL_REDUCED_REASON="system_limit_original_wall_70"
            echo "test boost check: system limited; user wall already 70C" >> "$LOG"
        fi
    fi
fi

echo "test started: original_wall=$ORIGINAL_WALL_C wall=$WALL_C target=$TARGET_C knee=$KNEE_C algo=$ALGO mode=independent pid_active=0 start=${START_C}C boost_ok=$BOOST_OK boost_reason=$BOOST_REASON wall_reduced=$WALL_REDUCED" >> "$LOG"

if [ "$PRE_INTERRUPT" = 0 ]; then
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
        FINAL_C=$(( T_MC / 1000 ))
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

        # 控制之后、温度回到墙下时，观察频率是否从最低上限释放。
        if [ "$CROSSED" = 1 ] && [ "$CONTROL_MS" -ge 0 ] && [ "$T_MC" -lt "$WALL_MC" ] &&
           [ "$FREQ_RELEASE_MS" -lt 0 ] && [ "$_ok" = 1 ] && [ "$ALL_MIN" = 0 ]; then
            ms_diff "$NOW" "$CROSS_MS"
            FREQ_RELEASE_MS=$OUT_D
            echo "frequency released at ${FREQ_RELEASE_MS}ms after crossing" >> "$LOG"
        fi

        if [ "$CROSSED" = 1 ] && [ "$CONTROL_MS" -ge 0 ]; then
            _tc=$(( T_MC / 1000 ))
            if [ "$_tc" -gt "$POST_CONTROL_MAX_C" ]; then POST_CONTROL_MAX_C=$_tc; fi
            if [ "$T_MC" -ge "$WALL_MC" ]; then
                OVER_WALL_AFTER_CONTROL=$(( OVER_WALL_AFTER_CONTROL + 1 ))
            fi
        fi

        ms_diff "$NOW" "$LAST_STATUS_MS"
        if [ "$OUT_D" -ge "$STATUS_EVERY_MS" ]; then
            write_status
            LAST_STATUS_MS=$NOW
        fi

        if [ "$INTERRUPTED" = 1 ] || [ -e "$DIR/remove" ] || [ -e "$DIR/disable" ]; then
            INTERRUPTED=1
            stop_load
            STOPPED=1
            STOP_MS=$NOW
            PHASE="done"
            echo "test interrupted/ module removed at elapsed=$ELAPSED_MS; preserving partial result" >> "$LOG"
            break
        fi

        if [ "$ELAPSED_MS" -ge "$TEST_MS" ]; then
            stop_load
            STOPPED=1
            STOP_MS=$NOW
            PHASE="done"
            echo "fixed test window finished at ${ELAPSED_MS}ms" >> "$LOG"
            break
        fi

        sleep "$SAMPLE_SLEEP"
    done
else
    # 在准备阶段被停止：把已有初始值写进结果。
    ELAPSED_MS=0
    STOPPED=1
    COMPLETE=0
    INTERRUPTED=1
    PHASE="done"
fi

# 结束：清理负载并按情况生成诊断
stop_load
daemon_alive && DAEMON_OK=1

if [ "$READ_FAIL" = 1 ]; then
    VERDICT="error"
    REASON="测试过程中读取 CPU 温度失败"
    ADVICE="请检查热区/重启后再试；把本报告和 WebUI 诊断数据发给开发者。"
elif [ "$INTERRUPTED" = 1 ]; then
    COMPLETE=0
    INTERRUPTED=1
    if [ "$SAMPLE_COUNT" -gt 0 ] || [ "$ELAPSED_MS" -gt 0 ]; then
        VERDICT="incomplete"
        REASON="测试被中断，已保留 ${ELAPSED_MS}ms、${SAMPLE_COUNT} 个采样"
        if [ "$CONTROL_MS" -ge 0 ]; then REASON="$REASON；控制响应 ${CONTROL_MS}ms"; fi
        if [ "$RECOVER_MS" -ge 0 ]; then REASON="$REASON；带载回墙 ${RECOVER_MS}ms"; fi
        if [ "$FREQ_RELEASE_MS" -ge 0 ]; then REASON="$REASON；频率释放 ${FREQ_RELEASE_MS}ms"; fi
        ADVICE="重新测试并等待完整 15 秒，结果更可靠。"
    else
        VERDICT="cancelled"
        REASON="测试在准备阶段被停止"
        ADVICE="如需验证请重新开始测试。"
    fi
elif [ "$CROSSED" = 1 ]; then
    if [ "$CONTROL_MS" -ge 0 ] && [ "$CONTROL_MS" -le 500 ]; then
        if [ "$RECOVER_MS" -ge 0 ] && [ "$RECOVER_MS" -le 500 ]; then
            if [ "$FREQ_RELEASE_MS" -lt 0 ]; then
                VERDICT="warn"
                REASON="温度在 ${RECOVER_MS}ms 回墙，但频率未从最低上限释放"
                ADVICE="温度控制生效；若长期停在最低频，可能是系统 cooling/QoS 仍压低上限。请查看诊断并等待下一次采样。"
            elif [ "$FINAL_C" -ge "$WALL_C" ]; then
                VERDICT="warn"
                REASON="控制 ${CONTROL_MS}ms、回墙 ${RECOVER_MS}ms 生效，但 15 秒结束时温度 ${FINAL_C}℃ 仍不低于墙"
                ADVICE="温度已进入控制，但带载稳态仍贴着墙；可降低墙值或改善散热后重测。"
            else
                VERDICT="pass"
                REASON="15 秒固定测试：越墙后 ${CONTROL_MS}ms 内把有效 max 压到最低，带载 ${RECOVER_MS}ms 回墙，${FREQ_RELEASE_MS}ms 后频率释放"
                ADVICE="温控墙、降频响应和恢复在 15 秒观察窗口内均通过。"
            fi
        elif [ "$RECOVER_MS" -ge 0 ]; then
            VERDICT="warn"
            REASON="控制 ${CONTROL_MS}ms 内生效，但带载回墙用了 ${RECOVER_MS}ms"
            ADVICE="降频/墙本身生效；回墙超过 500ms 是散热、负载和热惯性的物理限制，可降低墙值或改善散热后重测。"
        else
            VERDICT="warn"
            REASON="控制 ${CONTROL_MS}ms 内生效，但 15 秒内仍未回墙"
            ADVICE="控制生效；请检查散热、环境温度和墙值；可把本报告发给开发者。"
        fi
    else
        VERDICT="fail"
        REASON="越墙后 500ms 内未把有效 max 压到最低（control_ms=${CONTROL_MS}）"
        ADVICE="温控墙可能未生效：检查守护/权限/温控墙是否被关闭；把本报告和 WebUI 诊断数据发给开发者；可临时切回旧版线性算法对比。"
    fi
else
    if [ "$GOVERNOR_LOCKED" = 1 ]; then
        VERDICT="inconclusive"
        REASON="CPU governor 被外部锁定为 powersave，无法验证温度墙响应"
        ADVICE="请检查 uperf/Scene 是否处于 powersave 模式或系统省电模式；可在 WebUI 摘要卡片尝试恢复 governor。本模块没有修改 governor，也没有把测试墙降到 70℃。"
    elif [ "$PEAK_C" -ge $(( WALL_C - 5 )) ]; then
        VERDICT="pass"
        REASON="15 秒满载峰值 ${PEAK_C}℃，未触及墙 ${WALL_C}℃；温度被控制在墙下"
        ADVICE="控制把温度压在墙内，未发生越墙。"
    else
        VERDICT="inconclusive"
        REASON="15 秒满载峰值仅 ${PEAK_C}℃，距墙 ${WALL_C}℃ 较远，无法验证越墙响应"
        ADVICE="负载不足以把温度推到墙附近；可降低墙值或改善散热后重测。"
    fi
fi

if [ "$DAEMON_OK" = 0 ] && [ "$VERDICT" != "incomplete" ] && [ "$VERDICT" != "cancelled" ]; then
    VERDICT="fail"
    REASON="测试期间守护进程退出"
    ADVICE="请重启模块/检查 daemon.log；把本报告和 WebUI 诊断数据发给开发者。"
fi

if [ "$WALL_REDUCED" = 1 ]; then
    if [ "$VERDICT" = "pass" ]; then
        VERDICT_SCOPE="reduced_wall_70"
        REASON="降墙后通过：系统锁频使自动提速无效，测试墙临时降到 70℃；${REASON}"
    else
        VERDICT_SCOPE="reduced_wall_70"
        REASON="系统锁频使自动提速无效，测试墙临时降到 70℃；${REASON}"
    fi
elif [ "$BOOST_OK" = 0 ] && [ "$BOOST_REASON" = "module_thermal" ]; then
    VERDICT_SCOPE="user_wall"
fi
if [ -z "$VERDICT_SCOPE" ]; then VERDICT_SCOPE="user_wall"; fi

echo "verdict=$VERDICT reason=$REASON elapsed=$ELAPSED_MS samples=$SAMPLE_COUNT" >> "$LOG"
write_result
exit 0
