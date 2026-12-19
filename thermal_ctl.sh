#!/system/bin/sh
# thermal_ctl.sh v4.2.0 — WebUI 调用的查询/设置脚本
# 用法: thermal_ctl.sh status | set <wall> | set-algo <pid|legacy> | set-unlock <on|off> | test-start | test-status | test-stop | components | log

PATH=/system/bin:/system/xbin:/vendor/bin:/odm/bin:$PATH
export PATH

case "$0" in
  /*) MODDIR=${0%/*} ;;
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || MODDIR=$(pwd) ;;
  *) MODDIR=$(pwd) ;;
esac
DIR="$MODDIR"
SYS=${TW_SYS:-/sys}
MODS=${TW_MODS:-/data/adb/modules}
CFG="$DIR/config"
CEIL_FILE="$DIR/ceilings"
PIDFILE="$DIR/daemon.pid"
WDPID="$DIR/watchdog.pid"
STATE="$DIR/state.json"
LOG="$DIR/daemon.log"
MODPROP="$DIR/module.prop"
TEST_SCRIPT="$DIR/thermal_test.sh"
TEST_PID="$DIR/test.pid"
TEST_STATUS="$DIR/test.status"
TEST_RESULT="$DIR/test.json"
TEST_LOAD="$DIR/test_load.pid"
TEST_LOG="$DIR/test.log"
LOAD_MARK="thermal_wall_stress"

MIN_WALL=70
MAX_WALL=105
DEFAULT_SILVER_CEIL=3532800
DEFAULT_PRIME_CEIL=4320000
DEFAULT_SILVER_MIN=384000
DEFAULT_PRIME_MIN=1017600
DEFAULT_MARGIN_C=2

WALL_C=95
RELEASE_C=85
INTERVAL=1
MARGIN_C=$DEFAULT_MARGIN_C
ALGO="pid"
ALGO_FILE="$DIR/algo"
UNLOCK=0
UNLOCK_FILE="$DIR/unlock"
SILVER_CEIL=""
PRIME_CEIL=""
C0_MIN=$DEFAULT_SILVER_MIN
C6_MIN=$DEFAULT_PRIME_MIN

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

sanitize() {
    case "$1" in
        ''|*[!A-Za-z0-9_.-]*) OUT_STR="unknown" ;;
        *) OUT_STR=$1 ;;
    esac
}

to_c() {
    local sg nu
    OUT_C=0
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
    return 0
}

load_cfg() {
    local w=95 r=85 i=1 m=$DEFAULT_MARGIN_C k v
    if [ -f "$CFG" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                WALL_C) if is_uint "$v"; then norm_num "$v"; w=$OUT_NUM; fi ;;
                RELEASE_C) if is_uint "$v"; then norm_num "$v"; r=$OUT_NUM; fi ;;
                INTERVAL) if is_uint "$v"; then norm_num "$v"; i=$OUT_NUM; fi ;;
                MARGIN_C) if is_uint "$v"; then norm_num "$v"; m=$OUT_NUM; fi ;;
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
    [ "$i" -lt 1 ] && i=1
    [ "$i" -gt 10 ] && i=10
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
                SILVER_CEIL) if is_uint "$v"; then norm_num "$v"; c0=$OUT_NUM; fi ;;
                PRIME_CEIL) if is_uint "$v"; then norm_num "$v"; c6=$OUT_NUM; fi ;;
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

version() {
    VER=""
    if [ -f "$MODPROP" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                version) VER=$v ;;
            esac
        done < "$MODPROP"
    fi
    sanitize "$VER"
    VER=$OUT_STR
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
}

target_temp() {
    if [ "$ALGO" = "pid" ]; then
        TARGET_C=$(( WALL_C - MARGIN_C ))
    else
        TARGET_C=$WALL_C
    fi
}

read_unlock() {
    if [ -e "$UNLOCK_FILE" ]; then UNLOCK=1; else UNLOCK=0; fi
}

pid_alive() {
    local p="$1" pat="$2"
    is_uint "$p" || return 1
    kill -0 "$p" 2>/dev/null || return 1
    [ -r "/proc/$p/cmdline" ] || return 1
    grep -aq -- "$pat" "/proc/$p/cmdline" 2>/dev/null
}

read_pid() {
    local pf="$1"
    OUT_PID=""
    if [ -f "$pf" ]; then
        IFS= read -r OUT_PID < "$pf" 2>/dev/null
    fi
}

test_running() {
    read_pid "$TEST_PID"
    pid_alive "$OUT_PID" "thermal_test.sh"
}

# 系统 cpufreq cooling 是否处于激活状态
cooling_limited() {
    local c ty cs
    for c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$c" ] || continue
        ty=""
        IFS= read -r ty < "$c/type" 2>/dev/null
        case "$ty" in
            cpufreq-cpu*|cpu-cluster*)
                cs=""
                IFS= read -r cs < "$c/cur_state" 2>/dev/null
                case "$cs" in
                    ''|*[!0-9]*) ;;
                    *) [ "$cs" -gt 0 ] && return 0 ;;
                esac
                ;;
        esac
    done
    return 1
}

load_min
load_ceil
load_cfg
read_algo
read_unlock
target_temp
version

case "$1" in
status)
    now=$(date +%s 2>/dev/null)
    case "$now" in ''|*[!0-9]*) now=0 ;; esac

    zjson=""
    first=1
    maxt=""
    sensor=0
    for z in "$SYS"/class/thermal/thermal_zone*; do
        [ -d "$z" ] || continue
        ty=""
        IFS= read -r ty < "$z/type" 2>/dev/null
        t=""
        IFS= read -r t < "$z/temp" 2>/dev/null
        to_c "$t" || continue
        sanitize "$ty"
        ty=$OUT_STR
        case "$ty" in
            cpu-*)
                if [ "$sensor" = 0 ] || [ "$OUT_C" -gt "$maxt" ]; then
                    maxt=$OUT_C
                fi
                sensor=1
                ;;
        esac
        if [ "$first" = 1 ]; then
            first=0
            zjson="{\"type\":\"$ty\",\"temp\":$OUT_C}"
        else
            zjson="$zjson,{\"type\":\"$ty\",\"temp\":$OUT_C}"
        fi
    done

    tc=0
    state="unknown"
    if [ "$sensor" = 1 ]; then
        tc=$maxt
        if [ "$tc" -ge "$WALL_C" ]; then
            state="throttling"
        elif [ "$tc" -gt "$RELEASE_C" ]; then
            state="moderate"
        else
            state="released"
        fi
    fi
    if [ "$UNLOCK" = 1 ]; then state="unlocked"; fi

    read_pid "$PIDFILE"
    daemon=0
    pid_alive "$OUT_PID" "thermal_daemon.sh" && daemon=1
    read_pid "$WDPID"
    wd=0
    pid_alive "$OUT_PID" "thermal_watchdog.sh" && wd=1

    cool=0
    cooling_limited && cool=1

    s_cur=""; s_max=""; s_min=""; s_gov=""
    IFS= read -r s_cur < "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq" 2>/dev/null
    IFS= read -r s_max < "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_max_freq" 2>/dev/null
    IFS= read -r s_min < "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_min_freq" 2>/dev/null
    IFS= read -r s_gov < "$SYS/devices/system/cpu/cpu0/cpufreq/scaling_governor" 2>/dev/null
    p_cur=""; p_max=""; p_min=""; p_gov=""
    IFS= read -r p_cur < "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_cur_freq" 2>/dev/null
    IFS= read -r p_max < "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_max_freq" 2>/dev/null
    IFS= read -r p_min < "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_min_freq" 2>/dev/null
    IFS= read -r p_gov < "$SYS/devices/system/cpu/cpu6/cpufreq/scaling_governor" 2>/dev/null
    : "${s_cur:=0}" "${s_max:=0}" "${s_min:=0}"
    : "${p_cur:=0}" "${p_max:=0}" "${p_min:=0}"
    is_uint "$s_cur" || s_cur=0
    is_uint "$s_max" || s_max=0
    is_uint "$s_min" || s_min=0
    is_uint "$p_cur" || p_cur=0
    is_uint "$p_max" || p_max=0
    is_uint "$p_min" || p_min=0
    sanitize "$s_gov"; s_gov=$OUT_STR
    sanitize "$p_gov"; p_gov=$OUT_STR

    printf '{"ts":%s,"version":"%s","wall":%s,"wall_min":%s,"wall_max":%s,"release":%s,"interval":%s,"algo":"%s","margin":%s,"target":%s,"unlock":%s,"daemon":%s,"watchdog":%s,"sensor":%s,"cool":%s,"cpu_temp":%s,"state":"%s","freq":{"silver":{"cur":%s,"max":%s,"min":%s,"ceil":%s,"gov":"%s"},"prime":{"cur":%s,"max":%s,"min":%s,"ceil":%s,"gov":"%s"}},"zones":[%s]}\n' \
        "$now" "$VER" "$WALL_C" "$MIN_WALL" "$MAX_WALL" "$RELEASE_C" "$INTERVAL" "$ALGO" "$MARGIN_C" "$TARGET_C" "$UNLOCK" "$daemon" "$wd" "$sensor" "$cool" "$tc" "$state" \
        "$s_cur" "$s_max" "$s_min" "$SILVER_CEIL" "$s_gov" \
        "$p_cur" "$p_max" "$p_min" "$PRIME_CEIL" "$p_gov" "$zjson"
    ;;

set)
    wall=$2
    if ! is_uint "$wall"; then
        printf '{"ok":false,"err":"bad_wall","min":%s,"max":%s}\n' "$MIN_WALL" "$MAX_WALL"
        exit 0
    fi
    norm_num "$wall"
    wall=$OUT_NUM
    if [ "$wall" -lt "$MIN_WALL" ] || [ "$wall" -gt "$MAX_WALL" ]; then
        printf '{"ok":false,"err":"out_of_range","min":%s,"max":%s}\n' "$MIN_WALL" "$MAX_WALL"
        exit 0
    fi
    rel=$(( wall - 10 ))
    [ "$rel" -lt 40 ] && rel=40
    if printf 'WALL_C=%s\nRELEASE_C=%s\nINTERVAL=%s\nMARGIN_C=%s\n' "$wall" "$rel" "$INTERVAL" "$MARGIN_C" > "$CFG.tmp" 2>/dev/null && \
       mv -f "$CFG.tmp" "$CFG" 2>/dev/null; then
        printf '{"ok":true,"wall":%s,"release":%s}\n' "$wall" "$rel"
    else
        rm -f "$CFG.tmp" 2>/dev/null
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

set-unlock)
    u=$2
    case "$u" in
        on|1)
            if : > "$UNLOCK_FILE" 2>/dev/null; then
                echo '{"ok":true,"unlock":1}'
            else
                echo '{"ok":false,"err":"write_failed"}'
            fi
            ;;
        off|0)
            rm -f "$UNLOCK_FILE" 2>/dev/null
            if [ -e "$UNLOCK_FILE" ]; then
                echo '{"ok":false,"err":"remove_failed"}'
            else
                echo '{"ok":true,"unlock":0}'
            fi
            ;;
        *)
            echo '{"ok":false,"err":"bad_unlock"}'
            ;;
    esac
    ;;

set-algo)
    a=$2
    case "$a" in
        pid|legacy) ;;
        *) echo '{"ok":false,"err":"bad_algo"}'; exit 0 ;;
    esac
    if printf '%s\n' "$a" > "$ALGO_FILE.tmp" 2>/dev/null && \
       mv -f "$ALGO_FILE.tmp" "$ALGO_FILE" 2>/dev/null; then
        printf '{"ok":true,"algo":"%s"}\n' "$a"
    else
        rm -f "$ALGO_FILE.tmp" 2>/dev/null
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

test-start)
    read_pid "$PIDFILE"
    if ! pid_alive "$OUT_PID" "thermal_daemon.sh"; then
        echo '{"ok":false,"err":"daemon_down"}'
        exit 0
    fi
    if [ -e "$UNLOCK_FILE" ]; then
        echo '{"ok":false,"err":"unlock_on"}'
        exit 0
    fi
    if test_running; then
        echo '{"ok":false,"err":"already_running"}'
        exit 0
    fi
    if [ ! -f "$TEST_SCRIPT" ]; then
        echo '{"ok":false,"err":"no_test_script"}'
        exit 0
    fi
    rm -f "$TEST_RESULT" "$TEST_RESULT.tmp" "$TEST_STATUS" "$TEST_STATUS.tmp" "$TEST_LOAD" "$TEST_PID" 2>/dev/null
    if command -v nohup >/dev/null 2>&1; then
        nohup sh "$TEST_SCRIPT" >> "$TEST_LOG" 2>&1 &
    else
        sh "$TEST_SCRIPT" >> "$TEST_LOG" 2>&1 &
    fi
    tp=$!
    echo "$tp" > "$TEST_PID" 2>/dev/null
    printf '{"ok":true,"started":true,"pid":%s}\n' "$tp"
    ;;

test-stop)
    was=0
    if test_running; then
        was=1
        kill "$OUT_PID" 2>/dev/null
        _i=0
        while [ "$_i" -lt 20 ]; do
            test_running || break
            sleep 0.2
            _i=$(( _i + 1 ))
        done
        if test_running; then kill -9 "$OUT_PID" 2>/dev/null; fi
    fi
    pkill -f "$LOAD_MARK" 2>/dev/null
    pkill -9 -f "$LOAD_MARK" 2>/dev/null
    if [ -f "$TEST_LOAD" ]; then
        while IFS= read -r _lp; do
            if is_uint "$_lp" && kill -0 "$_lp" 2>/dev/null; then kill -9 "$_lp" 2>/dev/null; fi
        done < "$TEST_LOAD"
    fi
    rm -f "$TEST_LOAD" "$TEST_PID" "$TEST_STATUS" "$TEST_STATUS.tmp" 2>/dev/null
    if [ "$was" = 1 ] && [ ! -s "$TEST_RESULT" ]; then
        _epoch=$(date +%s 2>/dev/null)
        case "$_epoch" in ''|*[!0-9]*) _epoch=0 ;; esac
        printf '{"running":false,"ts":%s,"verdict":"cancelled","reason":"用户停止测试","advice":"如需验证请重新开始测试。","wall":%s,"target":%s,"margin":%s,"algo":"%s","start_c":0,"peak_c":0,"crossed":0,"control_ms":-1,"recover_ms":-1,"recover_after_stop_ms":-1,"stop_ms":-1,"elapsed_ms":0,"daemon":0,"already_min":0,"safety_abort":0,"cores":0}\n' \
            "$_epoch" "$WALL_C" "$TARGET_C" "$MARGIN_C" "$ALGO" > "$TEST_RESULT.tmp" 2>/dev/null && \
            mv -f "$TEST_RESULT.tmp" "$TEST_RESULT" 2>/dev/null
    fi
    printf '{"ok":true,"stopped":%s}\n' "$was"
    ;;

test-status)
    if [ -s "$TEST_RESULT" ]; then
        cat "$TEST_RESULT" 2>/dev/null
    elif test_running; then
        if [ -s "$TEST_STATUS" ]; then
            cat "$TEST_STATUS" 2>/dev/null
        else
            echo '{"running":true,"phase":"starting"}'
        fi
    elif [ -f "$TEST_STATUS" ]; then
        echo '{"running":false,"verdict":"error","reason":"测试进程异常退出","advice":"请重新测试；把 test.log 发给开发者。"}'
    else
        echo '{"running":false,"verdict":"none"}'
    fi
    ;;

components)
    echo "=== thermal_wall v$VER ==="
    echo "wall=$WALL_C release=$RELEASE_C margin=$MARGIN_C target=$TARGET_C algo=$ALGO unlock=$UNLOCK interval=$INTERVAL"
    read_pid "$PIDFILE"
    if pid_alive "$OUT_PID" "thermal_daemon.sh"; then
        echo "daemon=$OUT_PID (running)"
    else
        echo "daemon=${OUT_PID:-none} (not running)"
    fi
    read_pid "$WDPID"
    if pid_alive "$OUT_PID" "thermal_watchdog.sh"; then
        echo "watchdog=$OUT_PID (running)"
    else
        echo "watchdog=${OUT_PID:-none} (not running)"
    fi
    echo "ceil: silver=$SILVER_CEIL prime=$PRIME_CEIL"
    for c in 0 6; do
        _node="$SYS/devices/system/cpu/cpu$c/cpufreq/scaling_max_freq"
        if [ -e "$_node" ]; then
            _perm=$(stat -c '%a %U:%G' "$_node" 2>/dev/null)
            echo "cpu$c scaling_max_freq perm=${_perm:-unknown}"
        fi
    done
    echo

    echo "=== cooling devices ==="
    _cpu_cool=""
    for c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$c" ] || continue
        cn=${c##*/}
        ty=""
        cur=""
        mx=""
        IFS= read -r ty < "$c/type" 2>/dev/null
        IFS= read -r cur < "$c/cur_state" 2>/dev/null
        IFS= read -r mx < "$c/max_state" 2>/dev/null
        echo "$cn type=$ty cur=${cur:-?}/${mx:-?}"
        case "$ty" in
            cpufreq-cpu*|cpu-cluster*)
                case "$cur" in
                    ''|*[!0-9]*) ;;
                    *) [ "$cur" -gt 0 ] && _cpu_cool="$_cpu_cool ${ty}=${cur}/${mx}" ;;
                esac
                ;;
        esac
    done
    echo

    echo "=== cpu zones trips ==="
    _lows=0
    _lowex=""
    for z in "$SYS"/class/thermal/thermal_zone*; do
        [ -d "$z" ] || continue
        ty=""
        IFS= read -r ty < "$z/type" 2>/dev/null
        case "$ty" in
            cpu-*)
                t=""
                IFS= read -r t < "$z/temp" 2>/dev/null
                to_c "$t" && _tstr="${OUT_C}C" || _tstr="?"
                echo "[$ty] temp=$_tstr"
                for tp in "$z"/trip_point_*_temp; do
                    [ -f "$tp" ] || continue
                    _idx=${tp##*trip_point_}
                    _idx=${_idx%_temp}
                    _val=""
                    IFS= read -r _val < "$tp" 2>/dev/null
                    _tty=""
                    IFS= read -r _tty < "${tp%_temp}_type" 2>/dev/null
                    if to_c "$_val"; then
                        echo "  trip$_idx=${OUT_C}C type=${_tty:-?}"
                        if [ "$_idx" = 0 ] && [ "$OUT_C" -lt "$WALL_C" ]; then
                            _lows=$(( _lows + 1 ))
                            [ -z "$_lowex" ] && _lowex="$ty=${OUT_C}C"
                        fi
                    fi
                done
                ;;
        esac
    done
    echo

    echo "=== cpufreq ==="
    for c in 0 6; do
        gov=""; cur=""; mx=""; mn=""; imax=""; imin=""
        IFS= read -r gov < "$SYS/devices/system/cpu/cpu$c/cpufreq/scaling_governor" 2>/dev/null
        IFS= read -r cur < "$SYS/devices/system/cpu/cpu$c/cpufreq/scaling_cur_freq" 2>/dev/null
        IFS= read -r mx < "$SYS/devices/system/cpu/cpu$c/cpufreq/scaling_max_freq" 2>/dev/null
        IFS= read -r mn < "$SYS/devices/system/cpu/cpu$c/cpufreq/scaling_min_freq" 2>/dev/null
        IFS= read -r imax < "$SYS/devices/system/cpu/cpu$c/cpufreq/cpuinfo_max_freq" 2>/dev/null
        IFS= read -r imin < "$SYS/devices/system/cpu/cpu$c/cpufreq/cpuinfo_min_freq" 2>/dev/null
        echo "cpu$c gov=$gov cur=$cur max=$mx min=$mn cpuinfo_max=$imax cpuinfo_min=$imin"
    done
    echo

    echo "=== thermal related modules ==="
    while IFS= read -r _l; do
        case "$_l" in
            *thermal*|*walt*|*cpufreq*|*msm_performance*)
                echo "$_l"
                ;;
        esac
    done < /proc/modules
    echo

    echo "=== related processes ==="
    ps -A -o PID,ARGS 2>/dev/null | \
        grep -E 'thermal-engine|thermal-service|perfservice|perf2-hal|performance-V1|sm8750\.tuner|thermal_daemon|thermal_watchdog' | \
        grep -v grep | head -20
    echo

    echo "=== known performance / dangerous modules ==="
    for m in uperf encore thermal_restore_16; do
        if [ -d "$MODS/$m" ]; then
            if [ -e "$MODS/$m/disable" ]; then
                echo "$m: installed, disabled"
            else
                echo "$m: installed, ENABLED"
            fi
        else
            echo "$m: not installed"
        fi
    done
    echo

    echo "=== alerts ==="
    _alert=0
    if [ "$_lows" -gt 0 ]; then
        echo "[!] $_lows 个 cpu-* 温区 trip0 低于温度墙 ${WALL_C}C（例：$_lowex）。可能由系统或第三方调校程序动态写入，可能导致比本模块更早的限频。"
        _alert=1
    fi
    if [ -n "$_cpu_cool" ]; then
        echo "[!] 系统 cpufreq cooling 正在限频：$_cpu_cool（本模块会遵守，不会抬高）"
        _alert=1
    fi
    if [ -f "$DIR/web_server.sh" ]; then
        echo "[!] 旧版 web_server.sh 仍存在（将被 service.sh 清理）"
        _alert=1
    fi
    if [ -d "$MODS/thermal_restore_16" ] && [ ! -e "$MODS/thermal_restore_16/disable" ]; then
        echo "[!] thermal_restore_16 已启用：可能导致卡第二屏，请卸载后再测试本模块"
        _alert=1
    fi
    [ "$_alert" = 0 ] && echo "ok"
    echo
    ;;

log)
    echo "=== daemon.log (last 60) ==="
    if [ -s "$LOG" ]; then
        tail -n 60 "$LOG" 2>/dev/null
    else
        echo "(empty)"
    fi
    echo
    echo "=== state.json ==="
    if [ -f "$STATE" ]; then
        cat "$STATE" 2>/dev/null
    else
        echo "(none)"
    fi
    echo
    echo "=== test.json ==="
    if [ -s "$TEST_RESULT" ]; then
        cat "$TEST_RESULT" 2>/dev/null
    else
        echo "(none)"
    fi
    echo
    echo "=== test.log (last 30) ==="
    if [ -s "$TEST_LOG" ]; then
        tail -n 30 "$TEST_LOG" 2>/dev/null
    else
        echo "(none)"
    fi
    ;;

*)
    echo "usage: thermal_ctl.sh status|set <wall>|set-algo <pid|legacy>|set-unlock <on|off>|test-start|test-status|test-stop|components|log"
    ;;
esac
