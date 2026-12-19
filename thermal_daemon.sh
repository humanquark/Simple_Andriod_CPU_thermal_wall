#!/system/bin/sh
# thermal_wall daemon v4.2.0 — userspace CPU 温控
#
# 关键点（与 4.1.0 不同）：
# - scaling_max_freq 写入的是 cpufreq policy 的一个 max QoS 请求，不是硬覆盖。
#   内核会把 policy 自己的请求、系统 cooling（cpufreq-cpu0/6、cpu-cluster 等）、
#   msm_performance、min-freq 约束一起聚合，取最严格的值。
#   所以本守护只需要维护“自己的请求”，不需要（也不应该）把读回的聚合值
#   当成对外部上限的承诺——否则系统 cooling 释放后会把频率永久卡在旧上限。
# - 频率目标先对齐 scaling_available_frequencies，避免内核向下取整被误判。
# - 系统 min-freq 抬高时内核会把 max 夹到 min；读到这种值不重写、不报警失败。
# - 系统独立 QoS 压住有效上限时，每 30s 重把自己的请求写回一次，防止被
#   同节点的直接写入者改掉；系统请求释放后有效上限会自动回到我们的目标。
# - 温度读不到时不做任何写操作（不能把读失败当成已降温）。
# - 只写 cpu0/cpu6 的 scaling_max_freq；不碰 min、governor、WALT、trip、cdev。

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
UNLOCK_FILE="$DIR/unlock"

MIN_WALL=70
MAX_WALL=105
MIN_INTERVAL=1
MAX_INTERVAL=10
DEFAULT_SILVER_CEIL=3532800
DEFAULT_PRIME_CEIL=4320000
DEFAULT_SILVER_MIN=384000
DEFAULT_PRIME_MIN=1017600
REASSERT_SEC=30
TIME_PERIOD_MS=2000000000
FAST_BAND_C=10
FAST_SLEEP=0.2
DEFAULT_MARGIN_C=2

WALL_C=95
RELEASE_C=85
INTERVAL=1
MARGIN_C=$DEFAULT_MARGIN_C
ALGO="pid"
UNLOCK=0
SILVER_CEIL=$DEFAULT_SILVER_CEIL
PRIME_CEIL=$DEFAULT_PRIME_CEIL
C0_MIN=$DEFAULT_SILVER_MIN
C6_MIN=$DEFAULT_PRIME_MIN
TBL0=""
TBL6=""
TBL_TS=0
ZONES=""
REQ0=""
REQ6=""
REQ_TS0=0
REQ_TS6=0
PREV_STATE=""
PREV_T0=""
PREV_T6=""
PREV_M0=""
PREV_M6=""
STATE_TS=0
LAST_EVT_LOG=0
LOG_CHECK_TS=0
T0_MS=0
PREV_ABS_MS=0
ALGO_PREV=""
CTRL_SIG_PREV=""
BIAS=0
SLOPE_F=0
PREV_MC=""
PREV_MS=0

log_now() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null
}

# 限速日志：同类事件 30 秒最多一条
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

# 去掉前导 0，避免 $(( )) 把 095 当八进制
norm_num() {
    OUT_NUM=$1
    while :; do
        _nn=${OUT_NUM#0}
        [ "$_nn" = "$OUT_NUM" ] && break
        OUT_NUM=$_nn
    done
    [ -z "$OUT_NUM" ] && OUT_NUM=0
}

# 读取 /proc/uptime 到毫秒（内置 read，不 fork；避免热循环里每轮 date）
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
    # 08 之类的两位小数不能直接进 $(( ))（会被当八进制），先归一化
    norm_num "$sec"; sec=$OUT_NUM
    norm_num "$frac"; frac=$OUT_NUM
    # mksh 在 Android 上是 32 位算术：先对秒取模再转毫秒，避免 24 天后回绕溢出
    sec=$(( sec % 2000000 ))
    OUT_MS=$(( sec * 1000 + frac * 10 ))
}

load_cfg() {
    local w=95 r=85 i=1 m=$DEFAULT_MARGIN_C k v
    if [ -f "$CFG" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                WALL_C)
                    if is_uint "$v"; then norm_num "$v"; w=$OUT_NUM; fi
                    ;;
                RELEASE_C)
                    if is_uint "$v"; then norm_num "$v"; r=$OUT_NUM; fi
                    ;;
                INTERVAL)
                    if is_uint "$v"; then norm_num "$v"; i=$OUT_NUM; fi
                    ;;
                MARGIN_C)
                    if is_uint "$v"; then norm_num "$v"; m=$OUT_NUM; fi
                    ;;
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
    [ "$m" -lt 1 ] && m=1
    [ "$m" -gt 10 ] && m=10
    WALL_C=$w
    RELEASE_C=$r
    INTERVAL=$i
    MARGIN_C=$m
}

load_min() {
    local v0="" v6=""
    IFS= read -r v0 < "$SYS/devices/system/cpu/cpu0/cpufreq/cpuinfo_min_freq" 2>/dev/null
    IFS= read -r v6 < "$SYS/devices/system/cpu/cpu6/cpufreq/cpuinfo_min_freq" 2>/dev/null
    if is_uint "$v0"; then norm_num "$v0"; C0_MIN=$OUT_NUM; else C0_MIN=$DEFAULT_SILVER_MIN; fi
    if is_uint "$v6"; then norm_num "$v6"; C6_MIN=$OUT_NUM; else C6_MIN=$DEFAULT_PRIME_MIN; fi
    [ "$C0_MIN" -le 0 ] && C0_MIN=$DEFAULT_SILVER_MIN
    [ "$C6_MIN" -le 0 ] && C6_MIN=$DEFAULT_PRIME_MIN
}

load_ceil() {
    local c0="" c6="" k v imax0="" imax6=""
    if [ -f "$CEIL_FILE" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                SILVER_CEIL)
                    if is_uint "$v"; then norm_num "$v"; c0=$OUT_NUM; fi
                    ;;
                PRIME_CEIL)
                    if is_uint "$v"; then norm_num "$v"; c6=$OUT_NUM; fi
                    ;;
            esac
        done < "$CEIL_FILE"
    fi
    IFS= read -r imax0 < "$SYS/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq" 2>/dev/null
    IFS= read -r imax6 < "$SYS/devices/system/cpu/cpu6/cpufreq/cpuinfo_max_freq" 2>/dev/null
    if is_uint "$imax0"; then norm_num "$imax0"; imax0=$OUT_NUM; else imax0=""; fi
    if is_uint "$imax6"; then norm_num "$imax6"; imax6=$OUT_NUM; else imax6=""; fi
    if [ -z "$c0" ]; then c0=${imax0:-$DEFAULT_SILVER_CEIL}; fi
    if [ -z "$c6" ]; then c6=${imax6:-$DEFAULT_PRIME_CEIL}; fi
    if [ -n "$imax0" ] && [ "$c0" -gt "$imax0" ]; then c0=$imax0; fi
    if [ -n "$imax6" ] && [ "$c6" -gt "$imax6" ]; then c6=$imax6; fi
    if [ "$c0" -lt "$C0_MIN" ]; then c0=$C0_MIN; fi
    if [ "$c6" -lt "$C6_MIN" ]; then c6=$C6_MIN; fi
    SILVER_CEIL=$c0
    PRIME_CEIL=$c6
}

load_tables() {
    local t=""
    IFS= read -r t < "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_available_frequencies" 2>/dev/null
    [ -n "$t" ] && TBL0=$t
    t=""
    IFS= read -r t < "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_available_frequencies" 2>/dev/null
    [ -n "$t" ] && TBL6=$t
}

# 只收集 cpu-* 结温区；cpuss-* 是 SoC 级传感器，不用于 CPU 限频判断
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
    ZONES=$list
}

# 毫摄氏度 -> 整数摄氏度；负温度向下取整。成功返回 0 并写 OUT_C
to_c() {
    local sg nu
    OUT_C=0
    OUT_RAW=""
    case "$1" in
        ''|-) return 1 ;;
        -*) sg=-1; nu=${1#-} ;;
        *)  sg=1;  nu=$1 ;;
    esac
    case "$nu" in
        ''|*[!0-9]*) return 1 ;;
    esac
    if [ "$sg" = -1 ]; then
        OUT_C=$(( - ((nu + 999) / 1000) ))
    else
        OUT_C=$(( nu / 1000 ))
    fi
    # 未连接的传感器常报 -273，视为无效
    [ "$OUT_C" -le -100 ] && return 1
    OUT_RAW=$1
    return 0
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

# PID + AIMD（参考 TCP 拥塞控制 / BBR 的可持续速率估计）：
# - P: 以旧版线性斜坡作为基准（离墙越近，基准越低）。
# - I: 在 [墙值 - margin] 处学习"可持续频率"偏差 BIAS（归一化千分比，范围 -1000..1000）。
#     低于目标时加性增大，高于目标时减小；输出饱和时做抗积分饱和。
# - D: 用过滤后的温度斜率提前减小频率，抑制冲墙/振荡。
# - 越墙（>= 墙值）：硬压到最低，并把正的 BIAS 乘性回退 7/8（AIMD 的乘性减）。
# 输出为 0..1000 的归一化频率，两个簇按各自 [min,ceil] 映射。
# 注意：Android mksh 算术是 32 位，所有乘法都控制在不溢出的范围（千分比而非百万分比）。
pid_step() {
    local t_mc=$1 now_ms=$2 wall_c=$3 rel_c=$4 margin_c=$5
    local wall_mc rel_mc target_mc band_c kp_pm_c kd_pm_c ki_pm_c
    local err_mc base dterm out_raw out dt slope_raw delta tmp

    wall_mc=$(( wall_c * 1000 ))
    rel_mc=$(( rel_c * 1000 ))
    target_mc=$(( (wall_c - margin_c) * 1000 ))
    band_c=$(( wall_c - rel_c ))
    [ "$band_c" -lt 1 ] && band_c=1
    kp_pm_c=$(( 1000 / band_c ))
    kd_pm_c=$(( kp_pm_c / 2 ))
    ki_pm_c=$(( kp_pm_c / 10 ))

    dt=0
    if [ -n "$PREV_MC" ]; then
        dt=$(( now_ms - PREV_MS ))
        if [ "$dt" -lt 0 ]; then dt=$(( dt + TIME_PERIOD_MS )); fi
        [ "$dt" -lt 50 ] && dt=50
        [ "$dt" -gt 5000 ] && dt=5000
        slope_raw=$(( (t_mc - PREV_MC) * 1000 / dt ))
        SLOPE_F=$(( (SLOPE_F * 3 + slope_raw) / 4 ))
        [ "$SLOPE_F" -gt 100000 ] && SLOPE_F=100000
        [ "$SLOPE_F" -lt -100000 ] && SLOPE_F=-100000
    else
        SLOPE_F=0
    fi

    if [ "$t_mc" -le "$rel_mc" ]; then
        base=1000
    elif [ "$t_mc" -ge "$wall_mc" ]; then
        base=0
    else
        base=$(( (wall_mc - t_mc) * 1000 / (wall_mc - rel_mc) ))
    fi

    dterm=$(( -(SLOPE_F * kd_pm_c / 1000) ))
    [ "$dterm" -gt 250 ] && dterm=250
    [ "$dterm" -lt -250 ] && dterm=-250
    err_mc=$(( target_mc - t_mc ))

    out_raw=$(( base + BIAS + dterm ))
    out=$out_raw
    [ "$out" -gt 1000 ] && out=1000
    [ "$out" -lt 0 ] && out=0

    if [ "$t_mc" -ge "$wall_mc" ]; then
        out=0
        if [ "$BIAS" -gt 0 ]; then
            BIAS=$(( BIAS * 7 / 8 ))
        else
            BIAS=$(( BIAS - 10 ))
        fi
    elif [ "$dt" -gt 0 ]; then
        if [ "$out_raw" -ge 1000 ] && [ "$err_mc" -gt 0 ]; then
            : # 上限饱和，不继续积分
        elif [ "$out_raw" -le 0 ] && [ "$err_mc" -lt 0 ]; then
            : # 下限饱和，不继续积分
        else
            tmp=$(( ki_pm_c * err_mc / 1000 ))
            delta=$(( tmp * dt / 1000 ))
            BIAS=$(( BIAS + delta ))
        fi
    fi
    [ "$BIAS" -gt 1000 ] && BIAS=1000
    [ "$BIAS" -lt -1000 ] && BIAS=-1000

    PREV_MC=$t_mc
    PREV_MS=$now_ms
    OUT_PM=$out
}

# 线性映射：t <= release -> ceil；t >= wall -> min；中间线性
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

# 对齐到频率表：取 <= 目标值的最高可用频率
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

# 维护本守护自己的 max 请求。
# lastreq = 上次写入的请求值（不是读回的聚合值），lastts = 上次写入时间。
apply_cluster() {
    local cpu=$1 target=$2 lastreq=$3 lastts=$4 now=$5
    local node cur mn write new

    OUT_REQ=$lastreq
    OUT_TS=$lastts

    node="$SYS/devices/system/cpu/cpu$cpu/cpufreq/scaling_max_freq"
    if [ ! -e "$node" ]; then
        return 0
    fi

    cur=""
    IFS= read -r cur < "$node" 2>/dev/null
    if ! is_uint "$cur"; then
        log_event "cpu$cpu scaling_max_freq 读取失败，跳过本轮"
        return 0
    fi

    mn=""
    IFS= read -r mn < "${node%/*}/scaling_min_freq" 2>/dev/null

    write=0
    if [ "$lastreq" != "$target" ]; then
        write=1
    elif [ "$cur" -gt "$target" ]; then
        # 有效上限比目标高：只有不是被 min 夹高、且我们的请求可能不是目标时才重写
        if ! is_uint "$mn" || [ "$cur" != "$mn" ]; then
            write=1
        fi
    elif [ "$cur" -lt "$target" ]; then
        # 有效上限低于目标：可能是系统独立 QoS/min，30s 后重申一次请求
        if [ $(( now - lastts )) -ge "$REASSERT_SEC" ]; then
            write=1
        fi
    fi

    if [ "$write" = 1 ]; then
        chmod 644 "$node" 2>/dev/null
        echo "$target" > "$node" 2>/dev/null
        new=""
        IFS= read -r new < "$node" 2>/dev/null
        lastreq=$target
        lastts=$now
        if ! is_uint "$new"; then
            log_event "cpu$cpu 写入 $target 后读取失败"
        elif [ "$new" != "$target" ]; then
            if [ "$new" = "$cur" ]; then
                log_event "cpu$cpu 请求 $target 后有效上限仍为 $new（系统 QoS/min 限制，非写失败）"
            else
                log_event "cpu$cpu 请求 $target 后有效上限为 $new（系统 QoS/min 限制）"
            fi
        fi
    fi

    OUT_REQ=$lastreq
    OUT_TS=$lastts
}

cleanup_pid() {
    local p=""
    IFS= read -r p < "$PIDFILE" 2>/dev/null
    if [ "$p" = "$$" ]; then
        rm -f "$PIDFILE" 2>/dev/null
    fi
}

mkdir -p "$DIR" 2>/dev/null

# 若 PID 文件指向一个真的守护（避免 PID 复用误判），直接退出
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
read_algo
ALGO=$OUT_ALGO
log_now "daemon started (v4.2.0) pid=$$ sys=$SYS algo=$ALGO margin=$DEFAULT_MARGIN_C"

# 首次生成默认配置
if [ ! -f "$CFG" ]; then
    printf 'WALL_C=95\nRELEASE_C=85\nINTERVAL=1\nMARGIN_C=%s\n' "$DEFAULT_MARGIN_C" > "$CFG.tmp" 2>/dev/null && \
        mv -f "$CFG.tmp" "$CFG" 2>/dev/null
fi

# 首次生成默认 ceiling
if [ ! -f "$CEIL_FILE" ]; then
    _v0=""
    _v6=""
    IFS= read -r _v0 < "$SYS/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq" 2>/dev/null
    IFS= read -r _v6 < "$SYS/devices/system/cpu/cpu6/cpufreq/cpuinfo_max_freq" 2>/dev/null
    is_uint "$_v0" || _v0=$DEFAULT_SILVER_CEIL
    is_uint "$_v6" || _v6=$DEFAULT_PRIME_CEIL
    printf 'SILVER_CEIL=%s\nPRIME_CEIL=%s\n' "$_v0" "$_v6" > "$CEIL_FILE.tmp" 2>/dev/null && \
        mv -f "$CEIL_FILE.tmp" "$CEIL_FILE" 2>/dev/null
fi

load_min
load_ceil
load_tables
uptime_ms
T0_MS=$OUT_MS
PREV_ABS_MS=$OUT_MS
TBL_TS=0
scan_zones
[ -z "$ZONES" ] && log_now "warning: no cpu-* thermal zone found under $SYS"

while :; do
    uptime_ms
    # /proc/uptime 毫秒是 32 位取模值；跨回绕时重置相对计时和控制器状态
    if [ "$OUT_MS" -lt "$PREV_ABS_MS" ]; then
        T0_MS=$OUT_MS
        TBL_TS=0
        STATE_TS=0
        LOG_CHECK_TS=0
        REQ_TS0=0
        REQ_TS6=0
        PREV_MS=0
        PREV_MC=""
        SLOPE_F=0
        BIAS=0
        log_now "uptime ms wrapped; timers/controller state reset"
    fi
    PREV_ABS_MS=$OUT_MS
    _rel_ms=$(( OUT_MS - T0_MS ))
    _now=$(( _rel_ms / 1000 ))

    load_cfg
    load_ceil

    read_algo
    ALGO=$OUT_ALGO
    if [ -e "$UNLOCK_FILE" ]; then UNLOCK=1; else UNLOCK=0; fi
    _sig="$WALL_C:$RELEASE_C:$MARGIN_C:$ALGO:$UNLOCK"
    if [ "$ALGO" != "$ALGO_PREV" ] || [ "$_sig" != "$CTRL_SIG_PREV" ]; then
        BIAS=0
        SLOPE_F=0
        PREV_MC=""
        PREV_MS=0
        ALGO_PREV=$ALGO
        CTRL_SIG_PREV=$_sig
        log_now "control reset: algo=$ALGO wall=$WALL_C release=$RELEASE_C margin=$MARGIN_C unlock=$UNLOCK"
    fi

    if [ -z "$ZONES" ]; then
        scan_zones
    fi

    # 频率表/最低频偶尔刷新；读失败时保留旧表
    if [ -z "$TBL0" ] || [ -z "$TBL6" ] || [ $(( _now - TBL_TS )) -ge 60 ]; then
        load_tables
        load_min
        TBL_TS=$_now
        load_ceil
    fi

    # 读 CPU 结温（只读缓存好的 cpu-* 区）；保留毫摄氏度供 PID 使用
    _valid=0
    _maxmc=""
    if [ -n "$ZONES" ]; then
        for _z in $ZONES; do
            _t=""
            IFS= read -r _t < "$_z/temp" 2>/dev/null
            if to_c "$_t"; then
                if [ -z "$_maxmc" ] || [ "$OUT_RAW" -gt "$_maxmc" ]; then
                    _maxmc=$OUT_RAW
                fi
                _valid=1
            fi
        done
    fi
    _maxt=""
    [ "$_valid" = 1 ] && _maxt=$(( _maxmc / 1000 ))

    _state="unknown"
    _t0=0
    _t6=0
    _m0=0
    _m6=0

    if [ "$_valid" = 1 ]; then
        _tc=$_maxt

        if [ "$UNLOCK" = 1 ]; then
            # 解锁本模块的温控墙：把本模块 max 请求抬到 ceiling；系统独立 QoS 仍会生效
            _raw0=$SILVER_CEIL
            _raw6=$PRIME_CEIL
        elif [ "$ALGO" = "pid" ]; then
            pid_step "$_maxmc" "$_rel_ms" "$WALL_C" "$RELEASE_C" "$MARGIN_C"
            _out0=$OUT_PM
            _r0=$(( SILVER_CEIL - C0_MIN ))
            _r6=$(( PRIME_CEIL - C6_MIN ))
            # 拆分乘法，避免 mksh 32 位溢出（等价于 range * out / 1000）
            _raw0=$(( C0_MIN + (_r0 / 1000) * _out0 + ((_r0 % 1000) * _out0) / 1000 ))
            _raw6=$(( C6_MIN + (_r6 / 1000) * _out0 + ((_r6 % 1000) * _out0) / 1000 ))
        else
            calc_freq "$_tc" "$SILVER_CEIL" "$C0_MIN" "$WALL_C" "$RELEASE_C"
            _raw0=$OUT_FREQ
            calc_freq "$_tc" "$PRIME_CEIL" "$C6_MIN" "$WALL_C" "$RELEASE_C"
            _raw6=$OUT_FREQ
        fi

        if [ -n "$TBL0" ]; then
            resolve_freq "$_raw0" "$TBL0" "$C0_MIN"
            _t0=$OUT_F
        else
            _t0=$_raw0
        fi
        if [ -n "$TBL6" ]; then
            resolve_freq "$_raw6" "$TBL6" "$C6_MIN"
            _t6=$OUT_F
        else
            _t6=$_raw6
        fi

        apply_cluster 0 "$_t0" "$REQ0" "$REQ_TS0" "$_now"
        REQ0=$OUT_REQ
        REQ_TS0=$OUT_TS
        apply_cluster 6 "$_t6" "$REQ6" "$REQ_TS6" "$_now"
        REQ6=$OUT_REQ
        REQ_TS6=$OUT_TS

        if [ "$UNLOCK" = 1 ]; then
            _state="unlocked"
        elif [ "$_tc" -ge "$WALL_C" ]; then
            _state="throttling"
        elif [ "$_tc" -gt "$RELEASE_C" ]; then
            _state="moderate"
        else
            _state="released"
        fi

        IFS= read -r _m0 < "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_max_freq" 2>/dev/null
        IFS= read -r _m6 < "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_max_freq" 2>/dev/null
        is_uint "$_m0" || _m0=0
        is_uint "$_m6" || _m6=0
    else
        # 读不到温度：绝对不做任何频率写操作；保持现状
        log_event "没有可用的 cpu-* 温度读数，本轮不调整频率"
        PREV_MC=""
        SLOPE_F=0
        PREV_MS=0
        IFS= read -r _m0 < "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_max_freq" 2>/dev/null
        IFS= read -r _m6 < "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_max_freq" 2>/dev/null
        is_uint "$_m0" || _m0=0
        is_uint "$_m6" || _m6=0
    fi

    # state.json 只作为事件快照，避免每秒写闪存：
    # 状态/目标/有效上限变化时写，且最多 10 秒一次。
    if [ "$_state" != "$PREV_STATE" ] || [ "$_t0" != "$PREV_T0" ] || \
       [ "$_t6" != "$PREV_T6" ] || [ "$_m0" != "$PREV_M0" ] || \
       [ "$_m6" != "$PREV_M6" ]; then
        if [ "$_state" != "$PREV_STATE" ] || [ $(( _now - STATE_TS )) -ge 10 ]; then
            _epoch=$(date +%s 2>/dev/null)
            case "$_epoch" in ''|*[!0-9]*) _epoch=0 ;; esac
            printf '{"ts":%s,"temp":%s,"wall":%s,"release":%s,"margin":%s,"algo":"%s","unlock":%s,"bias":%s,"slope":%s,"state":"%s","sensor":%s,"target":[%s,%s],"max":[%s,%s]}\n' \
                "$_epoch" "${_maxt:-0}" "$WALL_C" "$RELEASE_C" "$MARGIN_C" "$ALGO" "$UNLOCK" "$BIAS" "$SLOPE_F" "$_state" "$_valid" \
                "$_t0" "$_t6" "$_m0" "$_m6" > "$STATE.tmp" 2>/dev/null && \
                mv -f "$STATE.tmp" "$STATE" 2>/dev/null
            STATE_TS=$_now
        fi
        PREV_STATE=$_state
        PREV_T0=$_t0
        PREV_T6=$_t6
        PREV_M0=$_m0
        PREV_M6=$_m6
    fi

    # 日志超过 128KB 时截断（限速后日志增长很慢）
    if [ $(( _now - LOG_CHECK_TS )) -ge 60 ]; then
        LOG_CHECK_TS=$_now
        _sz=$(wc -c < "$LOG" 2>/dev/null)
        case "$_sz" in
            ''|*[!0-9]*) ;;
            *) [ "$_sz" -gt 131072 ] && : > "$LOG" ;;
        esac
    fi

    # 墙附近自适应快轮询（0.2s），远离墙时按 INTERVAL 慢轮询，降低常驻开销
    if [ "$UNLOCK" = 0 ] && [ "$_valid" = 1 ] && [ "$_tc" -ge $(( WALL_C - FAST_BAND_C )) ]; then
        sleep "$FAST_SLEEP"
    else
        sleep "$INTERVAL"
    fi
done
