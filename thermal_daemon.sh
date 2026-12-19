#!/system/bin/sh
# 用户态 CPU 温控墙 daemon v0.5.0-pre
#
# 设计要点：
# - 不再写死 cpu0/cpu6。按内核实际 cpufreq policy 发现 1..4 个集群，
#   写每个集群自己的 scaling_max_freq 请求；系统冷却/QoS 请求仍由内核取最小值。
# - 温控墙关闭是独立状态（wall_off 文件）：只释放本模块的 max 请求，停止控制，
#   不阻止系统自身温控。与“高性能模式”（boost：请求各集群最高频率、墙仍生效）分离。
# - 近墙/高频时 100ms 采样；温控主循环避免每次读 config、频率表与 fork。
# - CPU 温度只扫描 CPU 结温区；没有 CPU 专区时才回退到 cpuss/soc 并在状态中标注。
#
# 写入 scaling_max_freq 只是本进程的一个 max QoS 请求，不会关闭系统 cooling、
# msm_performance 或安全墙。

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
CEIL_FILE="$DIR/ceilings"
STATE="$DIR/state.json"
PIDFILE="$DIR/daemon.pid"
LOG="$DIR/daemon.log"
ALGO_FILE="$DIR/algo"
BOOST_FILE="$DIR/boost"
LEGACY_UNLOCK_FILE="$DIR/unlock"
WALL_OFF_FILE="$DIR/wall_off"
ZONES_FILE="$DIR/zones.list"
ZONE_KIND_FILE="$DIR/zones.kind"
WAKE_FILE="$DIR/wake"

. "$DIR/thermal_lib.sh"

MIN_WALL=70
MAX_WALL=105
MIN_INTERVAL=1
MAX_INTERVAL=10
DEFAULT_MARGIN_C=1
DEFAULT_STRENGTH=50
DEFAULT_INTERVAL_MS=1000
MIN_INTERVAL_MS=100
MAX_INTERVAL_MS=10000
REASSERT_SEC=30
TIME_PERIOD_MS=2000000000
FAST_BAND_C=8
FAST_SLEEP=0.1
HIGH_FREQ_NUM=4
HIGH_FREQ_DEN=5
FAST_HOLD_MS=1500
CFG_RELOAD_MS=500

WALL_C=95
RELEASE_C=85
INTERVAL=1
INTERVAL_MS=$DEFAULT_INTERVAL_MS
MARGIN_C=$DEFAULT_MARGIN_C
STRENGTH=$DEFAULT_STRENGTH
ALGO="pid"
BOOST=0
WALL_OFF=0
CFG_LAST_MS=-1000000
FORCE_CFG=0

REQ0=0
REQ1=0
REQ2=0
REQ3=0
REQ_TS0=0
REQ_TS1=0
REQ_TS2=0
REQ_TS3=0

PREV_STATE=""
PREV_STATE_SIG=""
STATE_DIRTY=0
STATE_TS=-1000
LAST_EVT_LOG=0
LOG_CHECK_TS=0
T0_MS=0
PREV_ABS_MS=0
ALGO_PREV=""
CTRL_SIG_PREV=""
BIAS=0
SLOPE_F=0
T_FILT_MC=""
T_FILT_MS=0
FAST_UNTIL=0
OFF_DONE=0

log_now() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null
}

# 同类事件 30 秒最多一条
log_event() {
    _now=$(date +%s 2>/dev/null)
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    if [ "$LAST_EVT_LOG" -eq 0 ] || [ $(( _now - LAST_EVT_LOG )) -ge 30 ]; then
        LAST_EVT_LOG=$_now
        log_now "$*"
    fi
}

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

# /proc/uptime 毫秒（内置 read，不 fork）。Android mksh 为 32 位算术，
# 先对秒取模，避免长 uptime 溢出；调用方在回绕时重置相对计时。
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

load_cfg() {
    local w=95 r=85 i=1 m=$DEFAULT_MARGIN_C k v ms="" s=$DEFAULT_STRENGTH
    if [ -f "$CFG" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                WALL_C)    if is_uint "$v"; then norm_num "$v"; w=$OUT_NUM; fi ;;
                RELEASE_C) if is_uint "$v"; then norm_num "$v"; r=$OUT_NUM; fi ;;
                INTERVAL)  if is_uint "$v"; then norm_num "$v"; i=$OUT_NUM; fi ;;
                INTERVAL_MS) if is_uint "$v"; then norm_num "$v"; ms=$OUT_NUM; fi ;;
                MARGIN_C)  if is_uint "$v"; then norm_num "$v"; m=$OUT_NUM; fi ;;
                STRENGTH)  if is_uint "$v"; then norm_num "$v"; s=$OUT_NUM; fi ;;
            esac
        done < "$CFG"
    fi
    [ "$w" -lt "$MIN_WALL" ] && w=$MIN_WALL
    [ "$w" -gt "$MAX_WALL" ] && w=$MAX_WALL
    [ "$r" -lt 40 ] && r=40
    if [ "$r" -ge "$w" ]; then
        r=$(( w - 10 ))
        [ "$r" -lt 40 ] && r=40
    fi
    [ "$i" -lt "$MIN_INTERVAL" ] && i=$MIN_INTERVAL
    [ "$i" -gt "$MAX_INTERVAL" ] && i=$MAX_INTERVAL
    if [ -z "$ms" ]; then
        ms=$(( i * 1000 ))
    fi
    [ "$ms" -lt "$MIN_INTERVAL_MS" ] && ms=$MIN_INTERVAL_MS
    [ "$ms" -gt "$MAX_INTERVAL_MS" ] && ms=$MAX_INTERVAL_MS
    [ "$m" -lt 1 ] && m=1
    [ "$m" -gt 10 ] && m=10
    [ "$s" -lt 0 ] && s=0
    [ "$s" -gt 100 ] && s=100
    WALL_C=$w
    RELEASE_C=$r
    INTERVAL=$(( (ms + 999) / 1000 ))
    [ "$INTERVAL" -lt 1 ] && INTERVAL=1
    INTERVAL_MS=$ms
    MARGIN_C=$m
    STRENGTH=$s
}

base_sleep() {
    local remaining=$INTERVAL_MS chunk sec frac
    while [ "$remaining" -gt 0 ]; do
        if [ -e "$WAKE_FILE" ]; then
            rm -f "$WAKE_FILE" 2>/dev/null
            FORCE_CFG=1
            return 0
        fi
        chunk=1000
        [ "$remaining" -lt "$chunk" ] && chunk=$remaining
        sec=$(( chunk / 1000 ))
        frac=$(( chunk % 1000 ))
        case "$frac" in
            [0-9]) frac="00$frac" ;;
            [0-9][0-9]) frac="0$frac" ;;
        esac
        sleep "$sec.$frac"
        remaining=$(( remaining - chunk ))
    done
}

read_algo() {
    local a=""
    if [ -f "$ALGO_FILE" ]; then
        IFS= read -r a < "$ALGO_FILE" 2>/dev/null
    fi
    case "$a" in
        pid|legacy) OUT_ALGO=$a ;;
        *) OUT_ALGO=pid ;;
    esac
}

# 标记文件每轮检查，保证顶部开关/性能模式能立即生效（最多一个慢轮询间隔）。
read_markers() {
    BOOST=0
    if [ -e "$BOOST_FILE" ] || [ -e "$LEGACY_UNLOCK_FILE" ]; then BOOST=1; fi
    WALL_OFF=0
    if [ -e "$WALL_OFF_FILE" ]; then WALL_OFF=1; fi
}

# 新控制律：
# - 目标 = 墙值 - margin；在目标下方 1℃ 就恢复满输出，避免旧版从 release 一路
#   线性掉到墙导致的中段频率过低。
# - 目标处仍保留 60% 输出（SOFT_FLOOR），目标到墙之间再线性收到 0。
# - 硬墙仍用原始温度判断，越墙立刻输出最低并乘性回退积分。
# - P 在目标附近纠偏，D 用滤波后的温度斜率提前降频，I 学习可持续频率偏差；
#   低于目标时 I 增长更快，因此停载后回频更快。
# 所有乘法限制在 32 位 mksh 的安全范围（归一化输出 0..1000）。
pid_step() {
    local raw_mc=$1 now_ms=$2 wall_c=$3 margin_c=$4
    local wall_mc rel_mc target_mc knee_mc t dt err pterm dterm ki
    local slope_raw newf out out_raw delta adj

    wall_mc=$(( wall_c * 1000 ))
    target_mc=$(( (wall_c - margin_c) * 1000 ))
    rel_mc=$(( RELEASE_C * 1000 ))
    if [ -z "$T_FILT_MC" ]; then
        T_FILT_MC=$raw_mc
        T_FILT_MS=$now_ms
        SLOPE_F=0
        dt=0
    else
        dt=$(( now_ms - T_FILT_MS ))
        if [ "$dt" -lt 0 ]; then dt=$(( dt + TIME_PERIOD_MS )); fi
        [ "$dt" -lt 50 ] && dt=50
        [ "$dt" -gt 5000 ] && dt=5000
        # 上升快跟、下降平滑：既避免热尖峰滞后，也减少噪声导致的频率抖动
        if [ "$raw_mc" -gt "$T_FILT_MC" ]; then
            newf=$(( (T_FILT_MC * 2 + raw_mc) / 3 ))
        else
            newf=$(( (T_FILT_MC * 3 + raw_mc) / 4 ))
        fi
        slope_raw=$(( (newf - T_FILT_MC) * 1000 / dt ))
        SLOPE_F=$(( (SLOPE_F * 3 + slope_raw) / 4 ))
        [ "$SLOPE_F" -gt 100000 ] && SLOPE_F=100000
        [ "$SLOPE_F" -lt -100000 ] && SLOPE_F=-100000
        T_FILT_MC=$newf
        T_FILT_MS=$now_ms
    fi
    t=$T_FILT_MC

    # 硬墙优先使用原始读数：传感器尖峰也立即压到最低
    if [ "$raw_mc" -ge "$wall_mc" ]; then
        # 只对“正积分”做乘性回退。旧版在墙上一旦 BIAS 为负就每轮再减 10，
        # 高负载持续贴着墙时会把 BIAS 拧到 -1000，降温后要很久才回升——
        # 这正是“频率落过低 / 涨得慢”的主要来源之一。
        if [ "$BIAS" -gt 0 ]; then BIAS=$(( BIAS * 7 / 8 )); fi
        [ "$BIAS" -gt 400 ] && BIAS=400
        [ "$BIAS" -lt -300 ] && BIAS=-300
        OUT_PM=0
        return 0
    fi

    # 基准输出（旧版是 release->墙的 100%->0 直线；现在把回落集中在目标附近）
    knee_mc=$(( target_mc - 1000 ))
    if [ "$target_mc" -le "$rel_mc" ]; then
        knee_mc=$target_mc
        if [ "$t" -le "$target_mc" ]; then
            out_raw=1000
        else
            out_raw=$(( 600 * (wall_mc - t) / (wall_mc - target_mc) ))
        fi
    elif [ "$t" -le "$knee_mc" ]; then
        out_raw=1000
    elif [ "$t" -le "$target_mc" ]; then
        out_raw=$(( 1000 - (t - knee_mc) * 400 / 1000 ))
    else
        out_raw=$(( 600 * (wall_mc - t) / (wall_mc - target_mc) ))
    fi
    # 降频强度：只缩放墙下的基准回落；50 = 旧行为，0 减半回落，100 加大到 1.5 倍。
    # 硬墙分支在此之前已返回，所以不会影响硬墙保护。
    if [ "$STRENGTH" -ne 50 ]; then
        adj=$(( (1000 - out_raw) * (50 + STRENGTH) / 100 ))
        out_raw=$(( 1000 - adj ))
        [ "$out_raw" -lt 0 ] && out_raw=0
    fi

    err=$(( target_mc - t ))
    # 温度已经比目标低 0.3℃ 以上：上一次过热的负积分不再适用，立刻丢弃，
    # 否则负载刚结束时仍会被旧负积分压着，表现为“涨得慢”。
    if [ "$err" -gt 300 ] && [ "$BIAS" -lt 0 ]; then BIAS=0; fi
    pterm=$(( err * 120 / 1000 ))
    [ "$pterm" -gt 300 ] && pterm=300
    [ "$pterm" -lt -300 ] && pterm=-300
    dterm=$(( -(SLOPE_F * 60 / 1000) ))
    [ "$dterm" -gt 200 ] && dterm=200
    [ "$dterm" -lt -200 ] && dterm=-200

    out=$(( out_raw + pterm + dterm + BIAS ))
    [ "$out" -gt 1000 ] && out=1000
    [ "$out" -lt 0 ] && out=0

    # 抗积分饱和；低于目标时增长快，高于目标时缓慢回落
    if [ "$err" -gt 0 ]; then
        ki=60
        if [ "$out" -lt 1000 ] || [ $(( out_raw + pterm + dterm + BIAS )) -lt 1000 ]; then
            delta=$(( ki * err / 1000 * dt / 1000 ))
            BIAS=$(( BIAS + delta ))
        fi
    elif [ "$err" -lt 0 ]; then
        ki=24
        if [ "$out" -gt 0 ] || [ $(( out_raw + pterm + dterm + BIAS )) -gt 0 ]; then
            delta=$(( ki * err / 1000 * dt / 1000 ))
            BIAS=$(( BIAS + delta ))
        fi
    fi
    # 积分只负责修正基准偏差，限制在 [-300, 400]，避免长期贴墙后
    # 负积分过大导致回落过深、回升过慢（上限 400 已足够把目标处顶到满输出）。
    [ "$BIAS" -gt 400 ] && BIAS=400
    [ "$BIAS" -lt -300 ] && BIAS=-300

    OUT_PM=$out
}

# 旧版线性（保留供对比/回退）
calc_freq() {
    local t=$1 ceil=$2 min=$3 wall=$4 rel=$5
    if [ "$wall" -le "$rel" ] || [ "$t" -le "$rel" ]; then
        OUT_FREQ=$ceil
    elif [ "$t" -ge "$wall" ]; then
        OUT_FREQ=$min
    else
        _ratio=$(( (wall - t) * 100 / (wall - rel) ))
        OUT_FREQ=$(( min + (ceil - min) * _ratio / 100 ))
    fi
}

resolve_freq() {
    local v=$1 tbl=$2 mn=$3 best=0 f
    for f in $tbl; do
        is_uint "$f" || continue
        if [ "$f" -le "$v" ] && [ "$f" -gt "$best" ]; then
            best=$f
        fi
    done
    if [ "$best" -eq 0 ]; then best=$v; fi
    if [ "$best" -lt "$mn" ]; then best=$mn; fi
    OUT_F=$best
}

# 维护本进程自己的 max 请求。lastreq/lastts 只记录本进程写过的值。
apply_cluster() {
    local node=$1 target=$2 lastreq=$3 lastts=$4 now=$5
    local cur mn write new

    OUT_REQ=$lastreq
    OUT_TS=$lastts
    if [ ! -e "$node/scaling_max_freq" ]; then return 0; fi

    cur=""
    IFS= read -r cur < "$node/scaling_max_freq" 2>/dev/null
    if ! is_uint "$cur"; then
        log_event "${node%/cpufreq} scaling_max_freq 读取失败，跳过本轮"
        return 0
    fi
    mn=""
    IFS= read -r mn < "$node/scaling_min_freq" 2>/dev/null

    write=0
    if [ "$lastreq" != "$target" ]; then
        write=1
    elif [ "$cur" -gt "$target" ]; then
        if ! is_uint "$mn" || [ "$cur" != "$mn" ]; then write=1; fi
    elif [ "$cur" -lt "$target" ]; then
        if [ $(( now - lastts )) -ge "$REASSERT_SEC" ]; then write=1; fi
    fi

    if [ "$write" = 1 ]; then
        chmod 644 "$node/scaling_max_freq" 2>/dev/null
        echo "$target" > "$node/scaling_max_freq" 2>/dev/null
        new=""
        IFS= read -r new < "$node/scaling_max_freq" 2>/dev/null
        lastreq=$target
        lastts=$now
        if ! is_uint "$new"; then
            log_event "${node%/cpufreq} 写入 $target 后读取失败"
        elif [ "$new" != "$target" ]; then
            if [ "$new" = "$cur" ]; then
                log_event "${node%/cpufreq} 请求 $target 后有效上限仍为 $new（系统 QoS/min 限制，非写失败）"
            else
                log_event "${node%/cpufreq} 请求 $target 后有效上限为 $new（系统 QoS/min 限制）"
            fi
        fi
    fi
    OUT_REQ=$lastreq
    OUT_TS=$lastts
}

cleanup_pid() {
    local p=""
    IFS= read -r p < "$PIDFILE" 2>/dev/null
    if [ "$p" = "$$" ]; then rm -f "$PIDFILE" 2>/dev/null; fi
}

set_device_info() {
    local soc="" model=""
    if command -v getprop >/dev/null 2>&1; then
        soc=$(getprop ro.soc.model 2>/dev/null)
        model=$(getprop ro.product.vendor.model 2>/dev/null)
        [ -z "$model" ] && model=$(getprop ro.product.model 2>/dev/null)
    fi
    case "$soc" in *[!A-Za-z0-9_.-]*) soc=unknown ;; esac
    case "$model" in *[!A-Za-z0-9_.-]*) model=unknown ;; esac
    [ -z "$soc" ] && soc=unknown
    [ -z "$model" ] && model=unknown
    printf 'SOC=%s\nMODEL=%s\n' "$soc" "$model" > "$DIR/device.info.tmp" 2>/dev/null && \
        mv -f "$DIR/device.info.tmp" "$DIR/device.info" 2>/dev/null
}

# WebUI 的 status 每 3s 调用一次；把 CPU 区列表缓存下来，避免每次重新读 80+ 个
# thermal_zone 的 type。守护启动/重扫时原子更新。
write_zone_cache() {
    local _f _tmp="$ZONES_FILE.tmp"
    : > "$_tmp" 2>/dev/null || return 0
    for _f in $CPU_ZONES; do
        printf '%s\n' "$_f" >> "$_tmp" 2>/dev/null
    done
    mv -f "$_tmp" "$ZONES_FILE" 2>/dev/null
    printf '%s\n' "${CPU_ZONE_KIND:-none}" > "$ZONE_KIND_FILE.tmp" 2>/dev/null && \
        mv -f "$ZONE_KIND_FILE.tmp" "$ZONE_KIND_FILE" 2>/dev/null
}

mkdir -p "$DIR" 2>/dev/null

# 防止 PID 复用误判
if [ -f "$PIDFILE" ]; then
    _old=""
    IFS= read -r _old < "$PIDFILE" 2>/dev/null
    if is_uint "$_old" && [ "$_old" != "$$" ] && kill -0 "$_old" 2>/dev/null && \
       grep -aq -- "thermal_daemon.sh" "/proc/$_old/cmdline" 2>/dev/null; then
        log_now "another daemon is running (pid $_old), exit"
        exit 0
    fi
fi

trap 'cleanup_pid' EXIT
trap 'exit 0' TERM INT HUP

echo $$ > "$PIDFILE" 2>/dev/null
set_device_info

# 发现 CPU 集群；不再依赖特定 SoC/簇数量
tw_discover_clusters
tw_validate_clusters
if [ "$CL_COUNT" -eq 0 ]; then
    log_now "ERROR: no usable cpufreq cluster under $SYS; daemon idle"
    while :; do sleep 30; done
fi

read_algo
ALGO=$OUT_ALGO
load_cfg

if [ ! -f "$CFG" ]; then
    printf 'WALL_C=95\nRELEASE_C=85\nINTERVAL=1\nINTERVAL_MS=1000\nMARGIN_C=%s\nSTRENGTH=50\n' "$DEFAULT_MARGIN_C" > "$CFG.tmp" 2>/dev/null && \
        mv -f "$CFG.tmp" "$CFG" 2>/dev/null
fi
if [ ! -f "$CEIL_FILE" ]; then
    tw_write_default_ceilings "$CEIL_FILE"
fi
tw_load_ceilings "$CEIL_FILE"
tw_scan_cpu_zones
write_zone_cache

log_now "daemon started (v0.5.0-pre) pid=$$ sys=$SYS clusters=$CL_COUNT sensors=$(printf '%s' "$CPU_ZONES" | wc -w) kind=$CPU_ZONE_KIND interval_ms=$INTERVAL_MS strength=$STRENGTH"

uptime_ms
T0_MS=$OUT_MS
PREV_ABS_MS=$OUT_MS

while :; do
    uptime_ms
    if [ "$OUT_MS" -lt "$PREV_ABS_MS" ]; then
        T0_MS=$OUT_MS
        STATE_TS=-1000
        LOG_CHECK_TS=0
        REQ_TS0=0; REQ_TS1=0; REQ_TS2=0; REQ_TS3=0
        PREV_STATE_SIG=""
        STATE_DIRTY=0
        CTRL_SIG_PREV=""
        T_FILT_MC=""; T_FILT_MS=0; SLOPE_F=0; BIAS=0; FAST_UNTIL=0
        log_now "uptime ms wrapped; timers/controller state reset"
    fi
    PREV_ABS_MS=$OUT_MS
    _rel_ms=$(( OUT_MS - T0_MS ))
    _now=$(( _rel_ms / 1000 ))

    # 标记文件每轮查；配置/算法/上限每 500ms 刷新即可，避免热循环里反复打开 5+ 文件
    read_markers
    if [ "$CFG_LAST_MS" -lt 0 ] || [ "$FORCE_CFG" = 1 ] || [ $(( _rel_ms - CFG_LAST_MS )) -ge "$CFG_RELOAD_MS" ]; then
        load_cfg
        tw_load_ceilings "$CEIL_FILE"
        read_algo
        ALGO=$OUT_ALGO
        CFG_LAST_MS=$_rel_ms
        FORCE_CFG=0
    fi

    _sig="$WALL_C:$RELEASE_C:$MARGIN_C:$STRENGTH:$ALGO:$BOOST:$WALL_OFF"
    if [ "$ALGO" != "$ALGO_PREV" ] || [ "$_sig" != "$CTRL_SIG_PREV" ]; then
        BIAS=0
        SLOPE_F=0
        T_FILT_MC=""
        T_FILT_MS=0
        FAST_UNTIL=0
        OFF_DONE=0
        ALGO_PREV=$ALGO
        CTRL_SIG_PREV=$_sig
        log_now "control reset: algo=$ALGO wall=$WALL_C release=$RELEASE_C margin=$MARGIN_C strength=$STRENGTH boost=$BOOST wall_off=$WALL_OFF clusters=$CL_COUNT"
    fi

    if [ -z "$CPU_ZONES" ]; then
        tw_scan_cpu_zones
        write_zone_cache
    fi

    # 读取 CPU 结温（只读已发现 CPU 区，不扫描 GPU/电池/全部热区）
    _valid=0
    _maxmc=""
    if [ -n "$CPU_ZONES" ]; then
        if tw_read_cpu_temp; then
            _valid=1
            _maxmc=$OUT_MC
            _maxt=$OUT_C
        fi
    fi
    [ "$_valid" = 1 ] || _maxt=0

    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "TGT_$i=0"
        i=$(( i + 1 ))
    done

    _state="unknown"

    if [ "$WALL_OFF" = 1 ]; then
        # 独立“关闭温控墙”：只把本模块 max 请求释放到各集群最高频，之后不再调节。
        if [ "$OFF_DONE" = 0 ]; then
            i=0
            while [ "$i" -lt "$CL_COUNT" ]; do
                eval "_node=\$CL_NODE_$i"
                eval "_max=\$CL_MAX_$i"
                eval "_lastreq=\$REQ$i"
                eval "_lastts=\$REQ_TS$i"
                apply_cluster "$_node" "$_max" "$_lastreq" "$_lastts" "$_now"
                eval "REQ$i=\$OUT_REQ"
                eval "REQ_TS$i=\$OUT_TS"
                eval "TGT_$i=\$_max"
                i=$(( i + 1 ))
            done
            OFF_DONE=1
            log_now "wall disabled: released module max requests, control paused"
        else
            i=0
            while [ "$i" -lt "$CL_COUNT" ]; do
                eval "_max=\$CL_MAX_$i"
                eval "TGT_$i=\$_max"
                i=$(( i + 1 ))
            done
        fi
        _state="off"
    elif [ "$_valid" = 1 ]; then
        _tc=$_maxt
        if [ "$ALGO" = "pid" ]; then
            pid_step "$_maxmc" "$_rel_ms" "$WALL_C" "$MARGIN_C"
            _pm=$OUT_PM
            i=0
            while [ "$i" -lt "$CL_COUNT" ]; do
                eval "_node=\$CL_NODE_$i"
                eval "_max=\$CL_MAX_$i"
                eval "_min=\$CL_MIN_$i"
                eval "_tbl=\$CL_TBL_$i"
                if [ "$BOOST" = 1 ]; then _ceil=$_max; else eval "_ceil=\$CL_CEIL_$i"; fi
                _r=$(( _ceil - _min ))
                _raw=$(( _min + (_r / 1000) * _pm + ((_r % 1000) * _pm) / 1000 ))
                if [ -n "$_tbl" ]; then resolve_freq "$_raw" "$_tbl" "$_min"; else OUT_F=$_raw; fi
                _t0=$OUT_F
                eval "TGT_$i=\$_t0"
                eval "_lastreq=\$REQ$i"
                eval "_lastts=\$REQ_TS$i"
                apply_cluster "$_node" "$_t0" "$_lastreq" "$_lastts" "$_now"
                eval "REQ$i=\$OUT_REQ"
                eval "REQ_TS$i=\$OUT_TS"
                i=$(( i + 1 ))
            done
        else
            i=0
            while [ "$i" -lt "$CL_COUNT" ]; do
                eval "_node=\$CL_NODE_$i"
                eval "_max=\$CL_MAX_$i"
                eval "_min=\$CL_MIN_$i"
                eval "_tbl=\$CL_TBL_$i"
                if [ "$BOOST" = 1 ]; then _ceil=$_max; else eval "_ceil=\$CL_CEIL_$i"; fi
                calc_freq "$_tc" "$_ceil" "$_min" "$WALL_C" "$RELEASE_C"
                _raw=$OUT_FREQ
                if [ "$_tc" -lt "$WALL_C" ] && [ "$STRENGTH" -ne 50 ]; then
                    _red=$(( _ceil - _raw ))
                    _red=$(( _red * (50 + STRENGTH) / 100 ))
                    _raw=$(( _ceil - _red ))
                    [ "$_raw" -lt "$_min" ] && _raw=$_min
                fi
                if [ -n "$_tbl" ]; then resolve_freq "$_raw" "$_tbl" "$_min"; else OUT_F=$_raw; fi
                _t0=$OUT_F
                eval "TGT_$i=\$_t0"
                eval "_lastreq=\$REQ$i"
                eval "_lastts=\$REQ_TS$i"
                apply_cluster "$_node" "$_t0" "$_lastreq" "$_lastts" "$_now"
                eval "REQ$i=\$OUT_REQ"
                eval "REQ_TS$i=\$OUT_TS"
                i=$(( i + 1 ))
            done
        fi

        if [ "$_tc" -ge "$WALL_C" ]; then
            _state="throttling"
        elif [ "$_tc" -gt "$RELEASE_C" ]; then
            _state="moderate"
        else
            _state="released"
        fi
    else
        # 没有温度读数时不写任何 max QOS（wall_off 分支除外）
        log_event "没有可用的 CPU 温度读数，本轮不调整频率"
        T_FILT_MC=""
        SLOPE_F=0
    fi

    # 状态快照：只在状态/目标/有效上限变化时写，且状态变化或间隔>=10s
    _tgts=""
    _maxs=""
    _msig=""
    i=0
    while [ "$i" -lt "$CL_COUNT" ]; do
        eval "_tgt=\$TGT_$i"
        _tgts="${_tgts:+$_tgts,}$_tgt"
        eval "_node=\$CL_NODE_$i"
        _m=""
        IFS= read -r _m < "$_node/scaling_max_freq" 2>/dev/null
        is_uint "$_m" || _m=0
        _maxs="${_maxs:+$_maxs,}$_m"
        _msig="$_msig$_tgt:$_m|"
        i=$(( i + 1 ))
    done
    _state_sig="$_state|$_valid|$STRENGTH|$_msig"
    if [ "$_state_sig" != "$PREV_STATE_SIG" ]; then
        STATE_DIRTY=1
        PREV_STATE_SIG=$_state_sig
    fi
    if [ "$STATE_DIRTY" = 1 ]; then
        if [ "$_state" != "$PREV_STATE" ] || [ $(( _now - STATE_TS )) -ge 10 ]; then
            _epoch=$(date +%s 2>/dev/null)
            case "$_epoch" in ''|*[!0-9]*) _epoch=0 ;; esac
            printf '{"ts":%s,"temp":%s,"wall":%s,"release":%s,"margin":%s,"strength":%s,"interval_ms":%s,"algo":"%s","boost":%s,"off":%s,"bias":%s,"slope":%s,"state":"%s","sensor":%s,"clusters":%s,"target":[%s],"max":[%s]}\n' \
                "$_epoch" "${_maxt:-0}" "$WALL_C" "$RELEASE_C" "$MARGIN_C" "$STRENGTH" "$INTERVAL_MS" "$ALGO" "$BOOST" "$WALL_OFF" \
                "$BIAS" "$SLOPE_F" "$_state" "$_valid" "$CL_COUNT" "$_tgts" "$_maxs" > "$STATE.tmp" 2>/dev/null && \
                mv -f "$STATE.tmp" "$STATE" 2>/dev/null
            STATE_TS=$_now
            STATE_DIRTY=0
        fi
    fi
    PREV_STATE=$_state

    # 日志 128KB 截断（限速后增长慢）
    if [ $(( _now - LOG_CHECK_TS )) -ge 60 ]; then
        LOG_CHECK_TS=$_now
        _sz=$(wc -c < "$LOG" 2>/dev/null)
        case "$_sz" in
            ''|*[!0-9]*) ;;
            *) [ "$_sz" -gt 131072 ] && : > "$LOG" ;;
        esac
    fi

    # 自适应轮询：
    # - 距墙 <= 8℃、或任一集群实际频率 >= 绝对最高频 80% 时，100ms；
    # - 高频触发后保持 1.5s，避免刚降频就退回 1s 而错过回温/回升。
    # - 关闭温控墙时 1..10s 慢轮询，只等待重新开启。
    _fast=0
    if [ "$WALL_OFF" = 0 ] && [ "$_valid" = 1 ]; then
        if [ "$_maxt" -ge $(( WALL_C - FAST_BAND_C )) ]; then
            _fast=1
        fi
        i=0
        while [ "$i" -lt "$CL_COUNT" ]; do
            eval "_node=\$CL_NODE_$i"
            eval "_absmax=\$CL_MAX_$i"
            _curf=""
            IFS= read -r _curf < "$_node/scaling_cur_freq" 2>/dev/null
            if is_uint "$_curf" && [ "$_absmax" -gt 0 ]; then
                if [ $(( _curf * HIGH_FREQ_DEN )) -ge $(( _absmax * HIGH_FREQ_NUM )) ]; then
                    _fast=1
                fi
            fi
            i=$(( i + 1 ))
        done
        if [ "$_fast" = 1 ]; then
            FAST_UNTIL=$(( _rel_ms + FAST_HOLD_MS ))
        fi
        if [ "$_rel_ms" -lt "$FAST_UNTIL" ]; then _fast=1; fi
    fi

    if [ "$WALL_OFF" = 1 ]; then
        # 关闭墙时只等待重新开启，固定 1s，避免用户把查询间隔设得很长后关墙→开墙反应迟钝。
        sleep 1
    elif [ "$_fast" = 1 ]; then
        sleep "$FAST_SLEEP"
    else
        base_sleep
    fi
done
