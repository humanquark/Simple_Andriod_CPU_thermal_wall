#!/system/bin/sh
# 用户态 CPU 温控墙 ctl v0.5.1-pre2 — WebUI 调用的查询/设置脚本
# 用法:
#   status | set <wall> | set-algo <pid|legacy> | set-boost <on|off>
#   set-interval <ms> | set-pid <target|knee|kp|ki|kd|floor|strength|time> <value>
#   set-strength <0..100>（兼容别名） | reset-pid | reset-temps | repair-governor | set-autogov <on|off>
#   set-wall <on|off> | set-unlock <on|off>（兼容别名，控制 boost）
#   test-start | test-status | test-stop | components | log | diagnostics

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
ALGO_FILE="$DIR/algo"
BOOST_FILE="$DIR/boost"
LEGACY_UNLOCK_FILE="$DIR/unlock"
WALL_OFF_FILE="$DIR/wall_off"
DEVICE_INFO="$DIR/device.info"
ZONES_FILE="$DIR/zones.list"
ZONE_KIND_FILE="$DIR/zones.kind"
WAKE_FILE="$DIR/wake"
TEST_BOOST_FILE="$DIR/test_boost"
TEST_WALL_FILE="$DIR/test_wall"
PREFLIGHT_SCRIPT="$DIR/thermal_preflight.sh"
PREFLIGHT_FILE="$DIR/preflight.json"
PREFLIGHT_STATE_FILE="$DIR/preflight.json"
PREFLIGHT_PATH="$DIR/preflight.json"
MANUAL_FILE="$DIR/wall_manual"
RECENT_FILE="$DIR/daemon_recent.log"
LOOP_FILE="$DIR/startup_loop"
DAEMON_EXIT_FILE="$DIR/daemon_exit"

. "$DIR/thermal_lib.sh"

MIN_WALL=70
MAX_WALL=105
DEFAULT_MARGIN_C=6
DEFAULT_KNEE_MARGIN_C=6
DEFAULT_STRENGTH=35
DEFAULT_TIME_MS=250
DEFAULT_KP=90
DEFAULT_KI=30
DEFAULT_KD=40
DEFAULT_FLOOR=700
DEFAULT_INTERVAL_MS=1000
MIN_INTERVAL_MS=50
MAX_INTERVAL_MS=2000

WALL_C=95
RELEASE_C=85
TARGET_C=90
KNEE_C=85
INTERVAL=1
INTERVAL_MS=$DEFAULT_INTERVAL_MS
MARGIN_C=$DEFAULT_MARGIN_C
KNEE_MARGIN_C=$DEFAULT_KNEE_MARGIN_C
STRENGTH=$DEFAULT_STRENGTH
TIME_MS=$DEFAULT_TIME_MS
KP=$DEFAULT_KP
KI=$DEFAULT_KI
KD=$DEFAULT_KD
FLOOR=$DEFAULT_FLOOR
ALGO="pid"
BOOST=0
WALL_OFF=0
TEST_BOOST=0
TEST_WALL=0
VER="unknown"
DEV_SOC="unknown"
DEV_MODEL="unknown"
DEV_VENDOR="unknown"
DEV_BRAND="unknown"
PROP_MANUFACTURER="unknown"
PROP_BRAND="unknown"
PROP_MODEL="unknown"
PROP_SOC="unknown"
PROP_INCREMENTAL="unknown"
PROP_BOOT_FINGERPRINT="unknown"
PROP_BUILD_FINGERPRINT="unknown"
PROP_BOOT_HARDWARE="unknown"
PROP_BOOT_SKU="unknown"
PROP_VENDOR_INCREMENTAL="unknown"
KERNEL_TRIP_KIND="none"
KERNEL_TRIP_ZONE=""
KERNEL_TRIP_INDEX=""
KERNEL_VER="unknown"
KERNEL_CMD="unknown"
PREFLIGHT_SAFE=0
PREFLIGHT_REASON="missing"
PREFLIGHT_DETAIL=""
PREFLIGHT_TYPE="unknown"
PREFLIGHT_CURRENT_REASON="missing"
PREFLIGHT_CURRENT_DETAIL=""
PREFLIGHT_INPUT="missing"
LAST_PREFLIGHT=""
PREFLIGHT_UNEXPECTED_ZONES=""
PREFLIGHT_UNEXPECTED_COOLING=""
PREFLIGHT_UNEXPECTED_LIMITERS=""
PREFLIGHT_WARNINGS=""
PREFLIGHT_PROFILE="unknown"
WATCHDOG_LOOP=0
DAEMON_EXIT_REASON="none"
PROC_EXTERNAL=0
PROC_NAMES=""
COMP_PROC_NAMES=""
COMP_PROC_STATE=""
CUR_OVER_REQUEST=0
MAX_OVER_REQUEST=0
AFTER_LOOP_REQ=""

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
    [ "$OUT_C" -le -100 ] && return 1
    return 0
}

load_cfg() {
    local w=95 r=85 i=1 m=$DEFAULT_MARGIN_C km=$DEFAULT_KNEE_MARGIN_C k v ms="" s=$DEFAULT_STRENGTH
    local tm=$DEFAULT_TIME_MS kp=$DEFAULT_KP ki=$DEFAULT_KI kd=$DEFAULT_KD fl=$DEFAULT_FLOOR
    if [ -f "$CFG" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                WALL_C)    if is_uint "$v"; then norm_num "$v"; w=$OUT_NUM; fi ;;
                RELEASE_C) if is_uint "$v"; then norm_num "$v"; r=$OUT_NUM; fi ;;
                INTERVAL)  if is_uint "$v"; then norm_num "$v"; i=$OUT_NUM; fi ;;
                INTERVAL_MS) if is_uint "$v"; then norm_num "$v"; ms=$OUT_NUM; fi ;;
                MARGIN_C)  if is_uint "$v"; then norm_num "$v"; m=$OUT_NUM; fi ;;
                KNEE_MARGIN_C) if is_uint "$v"; then norm_num "$v"; km=$OUT_NUM; fi ;;
                STRENGTH)  if is_uint "$v"; then norm_num "$v"; s=$OUT_NUM; fi ;;
                TIME_MS)   if is_uint "$v"; then norm_num "$v"; tm=$OUT_NUM; fi ;;
                KP)        if is_uint "$v"; then norm_num "$v"; kp=$OUT_NUM; fi ;;
                KI)        if is_uint "$v"; then norm_num "$v"; ki=$OUT_NUM; fi ;;
                KD)        if is_uint "$v"; then norm_num "$v"; kd=$OUT_NUM; fi ;;
                FLOOR)     if is_uint "$v"; then norm_num "$v"; fl=$OUT_NUM; fi ;;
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
    if [ -z "$ms" ]; then
        ms=$(( i * 1000 ))
    fi
    [ "$ms" -lt "$MIN_INTERVAL_MS" ] && ms=$MIN_INTERVAL_MS
    [ "$ms" -gt "$MAX_INTERVAL_MS" ] && ms=$MAX_INTERVAL_MS
    [ "$m" -lt 1 ] && m=1
    [ "$m" -gt 10 ] && m=10
    [ "$km" -lt 1 ] && km=1
    [ "$km" -gt 20 ] && km=20
    if [ "$km" -gt $(( w - m - 40 )) ]; then
        km=$(( w - m - 40 ))
        [ "$km" -lt 1 ] && km=1
    fi
    [ "$s" -lt 0 ] && s=0
    [ "$s" -gt 100 ] && s=100
    [ "$tm" -lt 0 ] && tm=0
    [ "$tm" -gt 2000 ] && tm=2000
    [ "$kp" -lt 0 ] && kp=0
    [ "$kp" -gt 300 ] && kp=300
    [ "$ki" -lt 0 ] && ki=0
    [ "$ki" -gt 200 ] && ki=200
    [ "$kd" -lt 0 ] && kd=0
    [ "$kd" -gt 200 ] && kd=200
    [ "$fl" -lt 0 ] && fl=0
    [ "$fl" -gt 1000 ] && fl=1000
    WALL_C=$w
    RELEASE_C=$r
    INTERVAL=$(( (ms + 999) / 1000 ))
    [ "$INTERVAL" -lt 1 ] && INTERVAL=1
    INTERVAL_MS=$ms
    MARGIN_C=$m
    KNEE_MARGIN_C=$km
    STRENGTH=$s
    TIME_MS=$tm
    KP=$kp
    KI=$ki
    KD=$kd
    FLOOR=$fl
}

write_cfg() {
    if printf 'WALL_C=%s\nRELEASE_C=%s\nINTERVAL=%s\nINTERVAL_MS=%s\nMARGIN_C=%s\nKNEE_MARGIN_C=%s\nSTRENGTH=%s\nTIME_MS=%s\nKP=%s\nKI=%s\nKD=%s\nFLOOR=%s\n' \
        "$WALL_C" "$RELEASE_C" "$INTERVAL" "$INTERVAL_MS" "$MARGIN_C" "$KNEE_MARGIN_C" "$STRENGTH" "$TIME_MS" "$KP" "$KI" "$KD" "$FLOOR" > "$CFG.tmp" 2>/dev/null && \
        mv -f "$CFG.tmp" "$CFG" 2>/dev/null; then
        : > "$WAKE_FILE" 2>/dev/null
        return 0
    fi
    rm -f "$CFG.tmp" 2>/dev/null
    return 1
}

wake_daemon() {
    : > "$WAKE_FILE" 2>/dev/null
}

version() {
    VER="unknown"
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

device_info() {
    local k v
    DEV_SOC="unknown"
    DEV_MODEL="unknown"
    DEV_VENDOR="unknown"
    DEV_BRAND="unknown"
    DEV_MANUFACTURER="unknown"
    DEV_PRODUCT_MODEL="unknown"
    DEV_BOOT_HASH="unknown"
    if [ -f "$DEVICE_INFO" ]; then
        while IFS='=' read -r k v; do
            case "$k" in
                SOC) sanitize "$v"; DEV_SOC=$OUT_STR ;;
                MODEL) sanitize "$v"; DEV_MODEL=$OUT_STR ;;
                VENDOR) sanitize "$v"; DEV_VENDOR=$OUT_STR ;;
                BRAND) sanitize "$v"; DEV_BRAND=$OUT_STR ;;
                MANUFACTURER) sanitize "$v"; DEV_MANUFACTURER=$OUT_STR ;;
                PRODUCT_MODEL) sanitize "$v"; DEV_PRODUCT_MODEL=$OUT_STR ;;
                BOOT_HASH) sanitize "$v"; DEV_BOOT_HASH=$OUT_STR ;;
            esac
        done < "$DEVICE_INFO"
    fi
}

read_runtime_attrs() {
    local k v
    PROP_MANUFACTURER="unknown"
    PROP_BRAND="unknown"
    PROP_MODEL="unknown"
    PROP_SOC="unknown"
    PROP_INCREMENTAL="unknown"
    PROP_BOOT_FINGERPRINT="unknown"
    PROP_BUILD_FINGERPRINT="unknown"
    PROP_BOOT_HARDWARE="unknown"
    PROP_BOOT_SKU="unknown"
    PROP_VENDOR_INCREMENTAL="unknown"
    if command -v getprop >/dev/null 2>&1; then
        sanitize "$(getprop ro.product.manufacturer 2>/dev/null)"; PROP_MANUFACTURER=$OUT_STR
        sanitize "$(getprop ro.product.brand 2>/dev/null)"; PROP_BRAND=$OUT_STR
        sanitize "$(getprop ro.product.model 2>/dev/null)"; PROP_MODEL=$OUT_STR
        sanitize "$(getprop ro.soc.model 2>/dev/null)"; PROP_SOC=$OUT_STR
        sanitize "$(getprop ro.build.version.incremental 2>/dev/null)"; PROP_INCREMENTAL=$OUT_STR
        sanitize "$(getprop ro.boot.fingerprint 2>/dev/null)"; PROP_BOOT_FINGERPRINT=$OUT_STR
        sanitize "$(getprop ro.build.fingerprint 2>/dev/null)"; PROP_BUILD_FINGERPRINT=$OUT_STR
        sanitize "$(getprop ro.boot.hardware 2>/dev/null)"; PROP_BOOT_HARDWARE=$OUT_STR
        sanitize "$(getprop ro.boot.sku 2>/dev/null)"; PROP_BOOT_SKU=$OUT_STR
        sanitize "$(getprop ro.vendor.build.version.incremental 2>/dev/null)"; PROP_VENDOR_INCREMENTAL=$OUT_STR
    fi
    KERNEL_VER="unknown"
    if [ -r /proc/version ]; then
        IFS= read -r KERNEL_VER < /proc/version 2>/dev/null || KERNEL_VER="unknown"
        KERNEL_VER=$(printf '%s' "$KERNEL_VER" | sed 's/[^A-Za-z0-9_.:@\/ ()+~#-]/ /g; s/  */ /g' | cut -c1-180)
        [ -n "$KERNEL_VER" ] || KERNEL_VER="unknown"
    fi
    KERNEL_CMD="unknown"
    if [ -r /proc/cmdline ]; then
        IFS= read -r KERNEL_CMD < /proc/cmdline 2>/dev/null || KERNEL_CMD="unknown"
        KERNEL_CMD=$(printf '%s' "$KERNEL_CMD" | sed 's/[^A-Za-z0-9_=,.:\/+~ -]/ /g; s/  */ /g' | cut -c1-220)
        [ -n "$KERNEL_CMD" ] || KERNEL_CMD="unknown"
    fi
}

# 从预检 JSON 中取一个字符串字段；找不到时 OUT_JS 为空。
extract_json_str() {
    local _j=$1 _pat
    _pat="\"$2\":\""
    case "$_j" in
        *"$_pat"*)
            OUT_JS=${_j#*"$_pat"}
            OUT_JS=${OUT_JS%%\"*}
            ;;
        *) OUT_JS="" ;;
    esac
}

run_preflight_now() {
    local out="" safe=0 reason="missing" detail=""
    if [ -f "$PREFLIGHT_SCRIPT" ]; then
        out=$(sh "$PREFLIGHT_SCRIPT" 2>/dev/null)
    fi
    case "$out" in
        *'"safe":1'*) safe=1 ;;
        *) safe=0 ;;
    esac
    case "$out" in
        *'"reason":"'*) reason=${out#*\"reason\":\"}; reason=${reason%%\"*} ;;
    esac
    extract_json_str "$out" reason_detail; detail=$OUT_JS
    if [ -z "$detail" ]; then
        extract_json_str "$out" unknown_zone_names; detail=$OUT_JS
    fi
    [ -n "$reason" ] || reason="unknown"
    PREFLIGHT_SAFE=$safe
    PREFLIGHT_CURRENT_REASON=$reason
    PREFLIGHT_CURRENT_DETAIL=$detail
    PREFLIGHT_DETAIL=$detail
    extract_json_str "$out" unexpected_zones; PREFLIGHT_UNEXPECTED_ZONES=$OUT_JS
    extract_json_str "$out" unexpected_cooling; PREFLIGHT_UNEXPECTED_COOLING=$OUT_JS
    extract_json_str "$out" unexpected_limiters; PREFLIGHT_UNEXPECTED_LIMITERS=$OUT_JS
    extract_json_str "$out" warnings; PREFLIGHT_WARNINGS=$OUT_JS
    extract_json_str "$out" profile; PREFLIGHT_PROFILE=$OUT_JS
    # 运行期实时预检只写 preflight-live.json，绝不覆盖开机安全快照，
    # 避免关闭/重开温控墙时页面突然显示“未预料的温控逻辑”。
    if [ -n "$out" ] && printf '%s\n' "$out" > "$DIR/preflight-live.json.tmp" 2>/dev/null; then
        mv -f "$DIR/preflight-live.json.tmp" "$DIR/preflight-live.json" 2>/dev/null
    fi
}

read_preflight() {
    local _p="" _detail=""
    PREFLIGHT_SAFE=0
    PREFLIGHT_REASON="unknown"
    PREFLIGHT_DETAIL=""
    PREFLIGHT_UNEXPECTED_ZONES=""
    PREFLIGHT_UNEXPECTED_COOLING=""
    PREFLIGHT_UNEXPECTED_LIMITERS=""
    PREFLIGHT_WARNINGS=""
    PREFLIGHT_PROFILE="unknown"
    LAST_PREFLIGHT=$(date +%s 2>/dev/null)
    case "$LAST_PREFLIGHT" in ''|*[!0-9]*) LAST_PREFLIGHT=0 ;; esac
    if [ -s "$PREFLIGHT_STATE_FILE" ]; then
        IFS= read -r _p < "$PREFLIGHT_STATE_FILE" 2>/dev/null
        case "$_p" in *'"safe":1'*) PREFLIGHT_SAFE=1 ;; *) PREFLIGHT_SAFE=0 ;; esac
        extract_json_str "$_p" reason; PREFLIGHT_REASON=$OUT_JS
        extract_json_str "$_p" reason_detail; _detail=$OUT_JS
        if [ -z "$_detail" ]; then
            extract_json_str "$_p" unknown_zone_names; _detail=$OUT_JS
        fi
        extract_json_str "$_p" unexpected_zones; PREFLIGHT_UNEXPECTED_ZONES=$OUT_JS
        extract_json_str "$_p" unexpected_cooling; PREFLIGHT_UNEXPECTED_COOLING=$OUT_JS
        extract_json_str "$_p" unexpected_limiters; PREFLIGHT_UNEXPECTED_LIMITERS=$OUT_JS
        extract_json_str "$_p" warnings; PREFLIGHT_WARNINGS=$OUT_JS
        extract_json_str "$_p" profile; PREFLIGHT_PROFILE=$OUT_JS
        PREFLIGHT_DETAIL=$_detail
        LAST_PREFLIGHT=$(stat -c '%Y' "$PREFLIGHT_STATE_FILE" 2>/dev/null)
        case "$LAST_PREFLIGHT" in ''|*[!0-9]*) LAST_PREFLIGHT=0 ;; esac
        [ -n "$PREFLIGHT_REASON" ] || PREFLIGHT_REASON="unknown"
    fi
}

refresh_watchdog_state() {
    WATCHDOG_LOOP=0
    [ -e "$LOOP_FILE" ] && WATCHDOG_LOOP=1
    DAEMON_EXIT_REASON="none"
    if [ -s "$DAEMON_EXIT_FILE" ]; then
        IFS= read -r DAEMON_EXIT_REASON < "$DAEMON_EXIT_FILE" 2>/dev/null || DAEMON_EXIT_REASON="unknown"
        sanitize "$DAEMON_EXIT_REASON"; DAEMON_EXIT_REASON=$OUT_STR
    fi
}

scan_external_thermal() {
    PROC_EXTERNAL=0
    PROC_NAMES=""
    COMP_PROC_NAMES=""
    COMP_PROC_STATE=""
    if command -v ps >/dev/null 2>&1; then
        ps -A -o PID,ARGS 2>/dev/null | grep -E 'thermal-engine|thermal-service|mi_thermald|thermal_hal|mi_thermal' | grep -Ev 'grep|thermal_ctl\\.sh|thermal_preflight\\.sh' > "$DIR/.proc_thermal.tmp" 2>/dev/null
        if [ -s "$DIR/.proc_thermal.tmp" ]; then
            PROC_EXTERNAL=1
            COMP_PROC_STATE=$(awk '{print $1}' "$DIR/.proc_thermal.tmp" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
        fi
        ps -A -o PID,ARGS 2>/dev/null | grep -E 'thermal-engine|thermal-service|mi_thermald|thermal_hal|mi_thermal|perfservice|msm_performance|joyose' | grep -Ev 'grep|thermal_ctl\\.sh|thermal_preflight\\.sh' > "$DIR/.proc_all.tmp" 2>/dev/null
        if [ -s "$DIR/.proc_all.tmp" ]; then
            PROC_NAMES=$(awk '{n=$2; sub(".*/", "", n); print n}' "$DIR/.proc_all.tmp" 2>/dev/null | sort -u | tr '\n' ' ')
            COMP_PROC_NAMES=$(awk '{print $1}' "$DIR/.proc_all.tmp" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
        fi
        rm -f "$DIR/.proc_thermal.tmp" "$DIR/.proc_all.tmp" 2>/dev/null
    fi
}

# 兼容性补充数据。只在明确请求诊断时调用，不进入 status 热循环。
# 输出只包含可公开的接口与状态，不包含进程命令行/用户数据。
# 只有确实检测到小米/红米/POCO 时才出现对应厂商标签，其他设备输出通用字段。
collect_compat_diag() {
    local _m _l _c _p _s _src _first _is_xiaomi _eco
    _is_xiaomi=0
    _eco=""
    case "$PROP_BRAND $PROP_MANUFACTURER $DEV_BRAND $DEV_VENDOR $PROP_MODEL $PROP_SOC" in
        *[Xx][Ii][Aa][Oo][Mm][Ii]*|*[Rr][Ee][Dd][Mm][Ii]*|*[Pp][Oo][Cc][Oo]*) _is_xiaomi=1 ;;
    esac
    if [ "$_is_xiaomi" = 1 ]; then _eco=" ecosystem=Xiaomi"; fi
    echo "=== thermal compatibility diagnostic ==="
    echo "vendor=$DEV_VENDOR brand=$DEV_BRAND manufacturer=$PROP_MANUFACTURER product_brand=$PROP_BRAND product_model=$PROP_MODEL soc=$PROP_SOC$_eco"
    echo "thermal_zone_read: type+temp+governor"
    _first=1
    for _z in "$SYS"/class/thermal/thermal_zone*; do
        [ -d "$_z" ] || continue
        _ty=""
        _tv=""
        _tg="unknown"
        IFS= read -r _ty < "$_z/type" 2>/dev/null || _ty=unknown
        if [ -r "$_z/governor" ]; then
            IFS= read -r _tg < "$_z/governor" 2>/dev/null || _tg=unknown
        fi
        _tv=""
        IFS= read -r _tv < "$_z/temp" 2>/dev/null || _tv=?
        sanitize "$_ty"; _ty=$OUT_STR
        sanitize "$_tg"; _tg=$OUT_STR
        echo "zone=$(basename "$_z") type=$_ty temp_raw=${_tv:-?} governor=$_tg"
    done
    echo "external modules:"
    if [ -r /proc/modules ]; then
        grep -E 'thermal|cpufreq|perfservice|msm_performance|mi_thermal|mi_schedule|migt|walt|metis' /proc/modules 2>/dev/null | head -80
    else
        echo "(none)"
    fi
    echo "external related processes:"
    ps -A -o PID,PPID,ARGS 2>/dev/null | \
        grep -E 'thermal|mi_thermald|perfservice|joyose|msm_performance|mi_schedule|migt' | \
        grep -Ev 'grep|thermal_ctl.sh|thermal_preflight.sh|thermal_daemon.sh|thermal_watchdog.sh|PID +PPID' | head -40
    echo "vendor module parameters:"
    for _m in mi_thermal_interface migt msm_performance mi_schedule; do
        if [ -d "/sys/module/$_m/parameters" ]; then
            echo "module=$_m"
            for _p in /sys/module/$_m/parameters/*; do
                [ -f "$_p" ] || continue
                _l=""
                IFS= read -r _l < "$_p" 2>/dev/null || _l="?"
                echo "  $(basename "$_p")=${_l:-?}"
            done
        fi
    done
    echo "cpu frequency vs requested (all discovered clusters):"
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_node=\$CL_NODE_$ci"
        _cur=""; _mx=""; _mn=""; _abs=""
        IFS= read -r _cur < "$_node/scaling_cur_freq" 2>/dev/null || _cur=0
        IFS= read -r _mx < "$_node/scaling_max_freq" 2>/dev/null || _mx=0
        IFS= read -r _mn < "$_node/scaling_min_freq" 2>/dev/null || _mn=0
        IFS= read -r _abs < "$_node/cpuinfo_max_freq" 2>/dev/null || _abs=$_mx
        is_uint "$_cur" || _cur=0
        is_uint "$_mx" || _mx=0
        is_uint "$_mn" || _mn=0
        is_uint "$_abs" || _abs=0
        echo "cluster=$ci cpu=$_cpu cur=$_cur max=$_mx min=$_mn abs_max=$_abs"
        ci=$(( ci + 1 ))
    done
    echo "system_limit_samples:"
    _sl_first=1
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_node=\$CL_NODE_$ci"
        _mx=""; _abs=""
        IFS= read -r _mx < "$_node/scaling_max_freq" 2>/dev/null || _mx=0
        IFS= read -r _abs < "$_node/cpuinfo_max_freq" 2>/dev/null || _abs=$_mx
        is_uint "$_mx" || _mx=0
        is_uint "$_abs" || _abs=0
        if [ "$_abs" -gt 0 ] && [ "$_mx" -gt 0 ] && [ "$_mx" -lt $(( _abs * 95 / 100 )) ]; then
            echo "cluster=$ci cpu=$_cpu effective_max=$_mx cpuinfo_max=$_abs limited=1"
            _sl_first=0
        fi
        ci=$(( ci + 1 ))
    done
    [ "$_sl_first" = 1 ] && echo "(none)"
    echo "active thermal cooling:"
    _first=1
    for _c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$_c" ] || continue
        _ty=""; _cur=""; _mx=""
        IFS= read -r _ty < "$_c/type" 2>/dev/null || _ty=unknown
        IFS= read -r _cur < "$_c/cur_state" 2>/dev/null || _cur=?
        IFS= read -r _mx < "$_c/max_state" 2>/dev/null || _mx=?
        case "$_ty" in
            *cpu*|*cluster*|*pause*|*hotplug*)
                if [ "$_cur" != "0" ] && [ -n "$_cur" ] && [ "$_cur" != "?" ]; then
                    echo "cooling=$(basename "$_c") type=$_ty cur=$_cur max=$_mx"
                    _first=0
                fi
                ;;
        esac
    done
    [ "$_first" = 1 ] && echo "(none)"
    echo "thermal dump:"
    if [ -r /data/vendor/thermal/thermal.dump ]; then
        tail -n 30 /data/vendor/thermal/thermal.dump 2>/dev/null
    else
        echo "(none)"
    fi
    echo "thermal config paths:"
    for _p in /data/vendor/thermal /data/vendor/thermal/config /vendor/etc /odm/etc; do
        [ -e "$_p" ] && echo "$_p"
    done
    _d_now=0
    read_pid "$PIDFILE"
    pid_alive "$OUT_PID" "thermal_daemon.sh" && _d_now=1
    _w_now=0
    read_pid "$WDPID"
    pid_alive "$OUT_PID" "thermal_watchdog.sh" && _w_now=1
    echo "cpu load:"
    cat /proc/loadavg 2>/dev/null || echo "(none)"
    echo "top cpu tasks:"
    if command -v top >/dev/null 2>&1; then
        if command -v timeout >/dev/null 2>&1; then
            timeout 5 top -b -n 1 -m 12 2>/dev/null | head -n 20
        else
            top -b -n 1 -m 12 2>/dev/null | head -n 20
        fi
    else
        echo "(top unavailable)"
    fi
    if command -v dumpsys >/dev/null 2>&1; then
        echo "dumpsys cpuinfo (head):"
        dumpsys cpuinfo 2>/dev/null | head -n 25
    fi
    echo "module process leftovers:"
    ps -A -o PID,PPID,ARGS 2>/dev/null | \
        grep -E 'thermal_(daemon|watchdog|test)\.sh|thermal_wall_stress|kernelink' | \
        grep -v grep | head -n 20
    echo "summary: daemon=$_d_now watchdog=$_w_now daemon_exit=$DAEMON_EXIT_REASON preflight_safe=$PREFLIGHT_SAFE preflight_reason=$PREFLIGHT_REASON manual_enabled=$([ -e "$MANUAL_FILE" ] && echo 1 || echo 0) external_thermal=$PROC_EXTERNAL cpu_limit_detected=$CUR_OVER_REQUEST"
    echo "su_followup_candidates:"
    echo "  name=modules_command cat /proc/modules | grep -Ei \"thermal|cpufreq|perfservice|msm_performance|walt|metis\""
    echo "  name=processes_command ps -A -o PID,PPID,NAME,ARGS | grep -Ei \"thermal|perfservice|joyose|msm_performance\""
    echo "  name=thermal_dump_command tail -n 30 /data/vendor/thermal/thermal.dump"
    echo "  name=thermal_config_command ls -la /data/vendor/thermal/config /data/vendor/thermal 2>/dev/null"
    echo "  name=policy_command for p in /sys/devices/system/cpu/cpufreq/policy*; do echo \$p; cat \$p/scaling_governor \$p/scaling_cur_freq \$p/scaling_max_freq \$p/scaling_min_freq \$p/cpuinfo_max_freq; done"
    if [ "$_is_xiaomi" = 1 ]; then
        echo "  name=xiaomi_modules_command cat /proc/modules | grep -Ei \"mi_thermal|mi_schedule|migt|thermal|cpufreq\""
        echo "  name=xiaomi_processes_command ps -A -o PID,PPID,NAME,ARGS | grep -Ei \"mi_thermald|joyose|perfservice|msm_performance\""
        echo "  name=module_parameters_command for m in mi_thermal_interface migt msm_performance mi_schedule; do echo \$m; ls /sys/module/\$m/parameters; cat /sys/module/\$m/parameters/*; done"
    fi
}

read_runtime_attrs
read_preflight
refresh_watchdog_state
scan_external_thermal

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

read_markers() {
    BOOST=0
    if [ -e "$BOOST_FILE" ] || [ -e "$LEGACY_UNLOCK_FILE" ]; then BOOST=1; fi
    WALL_OFF=0
    if [ -e "$WALL_OFF_FILE" ]; then WALL_OFF=1; fi
    TEST_BOOST=0
    if [ -e "$TEST_BOOST_FILE" ]; then TEST_BOOST=1; fi
    TEST_WALL=0
    if [ -e "$TEST_WALL_FILE" ]; then
        local _tw=""
        IFS= read -r _tw < "$TEST_WALL_FILE" 2>/dev/null
        if is_uint "$_tw"; then
            norm_num "$_tw"; _tw=$OUT_NUM
            if [ "$_tw" -ge "$MIN_WALL" ] && [ "$_tw" -le "$MAX_WALL" ]; then TEST_WALL=$_tw; fi
        fi
    fi
}

target_temp() {
    if [ "$ALGO" = "pid" ]; then
        TARGET_C=$(( WALL_C - MARGIN_C ))
    else
        TARGET_C=$WALL_C
    fi
    KNEE_C=$(( TARGET_C - KNEE_MARGIN_C ))
    [ "$KNEE_C" -lt 40 ] && KNEE_C=40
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
    # 覆盖 cpufreq-cpu* / cpu-cluster* / thermal-cpufreq-* / mtk-cpufreq-* 等。
    tw_cpu_cooling_limited
}

# 优先使用守护写下的 CPU 区列表（省掉每次 status 扫描全部热区 type）。
load_cpu_zones() {
    local f ok=0
    CPU_ZONES=""
    CPU_ZONE_KIND="cpu"
    if [ -s "$ZONES_FILE" ]; then
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            CPU_ZONES="$CPU_ZONES $f"
            [ -e "$f" ] && ok=1
        done < "$ZONES_FILE"
        if [ -s "$ZONE_KIND_FILE" ]; then
            IFS= read -r CPU_ZONE_KIND < "$ZONE_KIND_FILE" 2>/dev/null
        fi
    fi
    if [ "$ok" = 0 ]; then
        tw_scan_cpu_zones
    fi
}

# 关闭温控墙时立刻释放本模块 max 请求；守护在下一轮也会做同样的事。
release_all_max() {
    # 覆盖所有 policy / cpuN 节点，避免聚类发现遗漏导致旧上限残留。
    tw_release_all_max
}

load_cfg
read_algo
read_markers
target_temp
version
device_info
tw_discover_clusters
tw_validate_clusters
tw_load_ceilings "$CEIL_FILE"
load_cpu_zones
kernel_trip=0
KERNEL_TRIP_KIND="none"
KERNEL_TRIP_ZONE=""
KERNEL_TRIP_INDEX=""
if tw_read_kernel_trip_c 2>/dev/null; then
    kernel_trip=$OUT_TRIP_C
    KERNEL_TRIP_KIND=$OUT_TRIP_KIND
    KERNEL_TRIP_ZONE=$OUT_TRIP_ZONE
    KERNEL_TRIP_INDEX=$OUT_TRIP_INDEX
fi

case "$1" in
status)
    now=$(date +%s 2>/dev/null)
    case "$now" in ''|*[!0-9]*) now=0 ;; esac

    # 只返回 CPU 温区，避免每次 UI 轮询扫描 80+ 个 GPU/电池/充电热区
    zjson=""
    _valid=0
    if tw_read_cpu_temp; then
        _valid=1
        tc=$OUT_C
    else
        tc=0
    fi
    first=1
    for zf in $CPU_ZONES; do
        zd=${zf%/temp}
        ty=""
        IFS= read -r ty < "$zd/type" 2>/dev/null
        t=""
        IFS= read -r t < "$zf" 2>/dev/null
        to_c "$t" || continue
        sanitize "$ty"
        ty=$OUT_STR
        if [ "$first" = 1 ]; then
            first=0
            zjson="{\"type\":\"$ty\",\"temp\":$OUT_C}"
        else
            zjson="$zjson,{\"type\":\"$ty\",\"temp\":$OUT_C}"
        fi
    done

    state="unknown"
    _eff_wall=$WALL_C
    _eff_boost=$BOOST
    if [ "$WALL_OFF" = 0 ] && [ "$TEST_WALL" -gt 0 ]; then _eff_wall=$TEST_WALL; fi
    if [ "$WALL_OFF" = 0 ] && [ "$TEST_BOOST" = 1 ]; then _eff_boost=1; fi
    _eff_release=$RELEASE_C
    if [ "$_eff_release" -ge "$_eff_wall" ]; then
        _eff_release=$(( _eff_wall - 10 ))
        [ "$_eff_release" -lt 40 ] && _eff_release=40
    fi
    _eff_target=$_eff_wall
    if [ "$ALGO" = "pid" ]; then _eff_target=$(( _eff_wall - MARGIN_C )); fi
    if [ "$WALL_OFF" = 1 ]; then
        state="off"
    elif [ "$_valid" = 1 ]; then
        if [ "$tc" -ge "$_eff_wall" ]; then
            state="throttling"
        elif [ "$tc" -gt "$_eff_release" ]; then
            state="moderate"
        else
            state="released"
        fi
    fi

    read_pid "$PIDFILE"
    daemon=0
    pid_alive "$OUT_PID" "thermal_daemon.sh" && daemon=1
    read_pid "$WDPID"
    wd=0
    pid_alive "$OUT_PID" "thermal_watchdog.sh" && wd=1
    refresh_watchdog_state

    cool=0
    cooling_limited && cool=1
    kernel_trip=0
    KERNEL_TRIP_KIND="none"
    KERNEL_TRIP_ZONE=""
    KERNEL_TRIP_INDEX=""
    if tw_read_kernel_trip_c 2>/dev/null; then
        kernel_trip=$OUT_TRIP_C
        KERNEL_TRIP_KIND=$OUT_TRIP_KIND
        KERNEL_TRIP_ZONE=$OUT_TRIP_ZONE
        KERNEL_TRIP_INDEX=$OUT_TRIP_INDEX
    fi

    cjson=""
    _gov_first=""
    _gov_same=1
    CUR_OVER_REQUEST=0
    AFTER_LOOP_REQ=""
    _targets=""
    if [ -s "$STATE" ]; then
        _targets=$(sed -n 's/.*"target":\[\([^]]*\)\].*/\1/p' "$STATE" 2>/dev/null | head -n 1)
    fi
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_cpus=\$CL_CPUS_$ci"
        eval "_node=\$CL_NODE_$ci"
        eval "_absmax=\$CL_MAX_$ci"
        eval "_cceil=\$CL_CEIL_$ci"
        _eff=$_cceil
        if [ "$WALL_OFF" = 1 ]; then
            _eff=$_absmax
        elif [ "$_eff_boost" = 1 ]; then
            _eff=$_absmax
        fi
        s_cur=""; s_max=""; s_min=""; s_gov=""
        IFS= read -r s_cur < "$_node/scaling_cur_freq" 2>/dev/null
        IFS= read -r s_max < "$_node/scaling_max_freq" 2>/dev/null
        IFS= read -r s_min < "$_node/scaling_min_freq" 2>/dev/null
        IFS= read -r s_gov < "$_node/scaling_governor" 2>/dev/null
        is_uint "$s_cur" || s_cur=0
        is_uint "$s_max" || s_max=0
        is_uint "$s_min" || s_min=0
        sanitize "$s_gov"; s_gov=$OUT_STR
        if [ -z "$_gov_first" ]; then
            _gov_first=$s_gov
        elif [ "$s_gov" != "$_gov_first" ]; then
            _gov_same=0
        fi
        _cpus=$(printf '%s' "$_cpus" | tr ' ' ',')
        if [ "$ci" -gt 0 ]; then cjson="$cjson,"; fi
        _target_req=0
        _target_req=$(printf '%s' "$_targets" | cut -d, -f$(( ci + 1 )) 2>/dev/null)
        is_uint "$_target_req" || _target_req=0
        _after_loop_req="$_target_req"
        if [ "$s_cur" -gt 0 ] && [ "$s_max" -gt 0 ] && [ "$s_cur" -gt $(( s_max * 98 / 100 )) ]; then
            CUR_OVER_REQUEST=1
        fi
        if [ "$s_max" -lt "$_eff" ] && [ "$_target_req" -gt 0 ] && [ "$s_max" -lt "$_target_req" ]; then
            CUR_OVER_REQUEST=1
        fi
        if [ -n "$AFTER_LOOP_REQ" ]; then AFTER_LOOP_REQ="$AFTER_LOOP_REQ $_after_loop_req"; else AFTER_LOOP_REQ=$_after_loop_req; fi
        cjson="$cjson{\"cpu\":$_cpu,\"cpus\":\"$_cpus\",\"cur\":$s_cur,\"max\":$s_max,\"min\":$s_min,\"ceil\":$_eff,\"base_ceil\":$_cceil,\"abs_max\":$_absmax,\"requested\":$_target_req,\"gov\":\"$s_gov\"}"
        ci=$(( ci + 1 ))
    done

    _gov_lock=0
    if [ "$_gov_same" = 1 ] && [ "$_gov_first" = "powersave" ]; then _gov_lock=1; fi
    _auto_gov=1
    [ -e "$DIR/no_auto_gov" ] && _auto_gov=0
    _manual=0
    [ -e "$MANUAL_FILE" ] && _manual=1
    _user_off=0
    [ -e "$DIR/wall_off_user" ] && _user_off=1
    _off_reason=""
    if [ "$WALL_OFF" = 1 ]; then
        if [ "$_user_off" = 1 ] || [ "$_manual" = 1 ]; then
            _off_reason="user"
        else
            _off_reason="safety"
        fi
    fi
    _loop=0
    [ "$WATCHDOG_LOOP" = 1 ] && _loop=1
    _state_out="$state"
    if [ "$WALL_OFF" = 1 ] && [ "$_manual" = 0 ] && [ "$_user_off" = 0 ]; then _state_out="manual"; fi
    printf '{"ts":%s,"version":"%s","wall":%s,"wall_min":%s,"wall_max":%s,"release":%s,"interval":%s,"interval_ms":%s,"strength":%s,"time_ms":%s,"kp":%s,"ki":%s,"kd":%s,"floor":%s,"algo":"%s","margin":%s,"target":%s,"knee":%s,"knee_margin":%s,"test_boost":%s,"test_wall":%s,"effective_wall":%s,"effective_target":%s,"boost":%s,"wall_off":%s,"manual_enabled":%s,"off_reason":"%s","user_off":%s,"preflight":{"safe":%s,"reason":"%s","detail":"%s","ts":%s,"profile":"%s","unexpected_zones":"%s","unexpected_cooling":"%s","unexpected_limiters":"%s","warnings":"%s"},"startup_loop":%s,"daemon_exit":"%s","external_thermal":%s,"cpu_limit_detected":%s,"daemon":%s,"watchdog":%s,"sensor":%s,"sensor_kind":"%s","cool":%s,"cpu_temp":%s,"kernel_trip_c":%s,"kernel_trip_kind":"%s","kernel_trip_zone":"%s","kernel_trip_index":"%s","state":"%s","governor":"%s","governor_locked":%s,"auto_gov":%s,"device":{"soc":"%s","model":"%s","vendor":"%s","brand":"%s"},"props":{"soc":"%s","manufacturer":"%s","brand":"%s","model":"%s","incremental":"%s"},"clusters":[%s],"zones":[%s]}\n' \
        "$now" "$VER" "$WALL_C" "$MIN_WALL" "$MAX_WALL" "$RELEASE_C" "$INTERVAL" "$INTERVAL_MS" "$STRENGTH" "$TIME_MS" "$KP" "$KI" "$KD" "$FLOOR" "$ALGO" "$MARGIN_C" "$TARGET_C" "$KNEE_C" "$KNEE_MARGIN_C" "$TEST_BOOST" "$TEST_WALL" "$_eff_wall" "$_eff_target" "$BOOST" "$WALL_OFF" "$_manual" "$_off_reason" "$_user_off" "$PREFLIGHT_SAFE" "$PREFLIGHT_REASON" "$PREFLIGHT_DETAIL" "$LAST_PREFLIGHT" "$PREFLIGHT_PROFILE" "$PREFLIGHT_UNEXPECTED_ZONES" "$PREFLIGHT_UNEXPECTED_COOLING" "$PREFLIGHT_UNEXPECTED_LIMITERS" "$PREFLIGHT_WARNINGS" "$_loop" "$DAEMON_EXIT_REASON" "$PROC_EXTERNAL" "$CUR_OVER_REQUEST" "$daemon" "$wd" "$_valid" "$CPU_ZONE_KIND" "$cool" "$tc" "$kernel_trip" "$KERNEL_TRIP_KIND" "$KERNEL_TRIP_ZONE" "$KERNEL_TRIP_INDEX" "$_state_out" "$_gov_first" "$_gov_lock" "$_auto_gov" "$DEV_SOC" "$DEV_MODEL" "$DEV_VENDOR" "$DEV_BRAND" "$PROP_SOC" "$PROP_MANUFACTURER" "$PROP_BRAND" "$PROP_MODEL" "$PROP_INCREMENTAL" "$cjson" "$zjson"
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
    WALL_C=$wall
    RELEASE_C=$rel
    if write_cfg; then
        printf '{"ok":true,"wall":%s,"release":%s,"target":%s}\n' "$wall" "$rel" "$(( wall - MARGIN_C ))"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

set-interval)
    ms=$2
    if ! is_uint "$ms"; then
        printf '{"ok":false,"err":"bad_interval","min":%s,"max":%s}\n' "$MIN_INTERVAL_MS" "$MAX_INTERVAL_MS"
        exit 0
    fi
    norm_num "$ms"
    ms=$OUT_NUM
    if [ "$ms" -lt "$MIN_INTERVAL_MS" ] || [ "$ms" -gt "$MAX_INTERVAL_MS" ]; then
        printf '{"ok":false,"err":"out_of_range","min":%s,"max":%s}\n' "$MIN_INTERVAL_MS" "$MAX_INTERVAL_MS"
        exit 0
    fi
    INTERVAL_MS=$ms
    INTERVAL=$(( (ms + 999) / 1000 ))
    if write_cfg; then
        printf '{"ok":true,"interval_ms":%s}\n' "$ms"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

set-strength)
    st=$2
    if ! is_uint "$st"; then
        printf '{"ok":false,"err":"bad_strength","min":0,"max":100}\n'
        exit 0
    fi
    norm_num "$st"
    st=$OUT_NUM
    if [ "$st" -gt 100 ]; then
        echo '{"ok":false,"err":"out_of_range","min":0,"max":100}'
        exit 0
    fi
    STRENGTH=$st
    if write_cfg; then
        printf '{"ok":true,"strength":%s}\n' "$st"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

set-pid)
    key=$2
    val=$3
    if ! is_uint "$val"; then
        echo '{"ok":false,"err":"bad_pid_value"}'
        exit 0
    fi
    norm_num "$val"
    val=$OUT_NUM
    case "$key" in
        target)
            _tmin=$(( WALL_C - 10 ))
            _tmax=$(( WALL_C - 1 ))
            if [ "$val" -lt "$_tmin" ] || [ "$val" -gt "$_tmax" ]; then
                printf '{"ok":false,"err":"out_of_range","min":%s,"max":%s}\n' "$_tmin" "$_tmax"
                exit 0
            fi
            MARGIN_C=$(( WALL_C - val ))
            if [ "$val" -le 40 ]; then
                KNEE_MARGIN_C=1
            elif [ "$KNEE_MARGIN_C" -gt $(( val - 40 )) ]; then
                KNEE_MARGIN_C=$(( val - 40 ))
                [ "$KNEE_MARGIN_C" -lt 1 ] && KNEE_MARGIN_C=1
            fi
            ;;
        knee)
            _target=$(( WALL_C - MARGIN_C ))
            _kmin=40
            [ $(( _target - 20 )) -gt 40 ] && _kmin=$(( _target - 20 ))
            _kmax=$(( _target - 1 ))
            if [ "$_kmin" -gt "$_kmax" ]; then _kmin=$_kmax; fi
            if [ "$val" -lt "$_kmin" ] || [ "$val" -gt "$_kmax" ]; then
                printf '{"ok":false,"err":"out_of_range","min":%s,"max":%s}\n' "$_kmin" "$_kmax"
                exit 0
            fi
            KNEE_MARGIN_C=$(( _target - val ))
            ;;
        kp)
            if [ "$val" -gt 300 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":300}'; exit 0; fi
            KP=$val
            ;;
        ki)
            if [ "$val" -gt 200 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":200}'; exit 0; fi
            KI=$val
            ;;
        kd)
            if [ "$val" -gt 200 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":200}'; exit 0; fi
            KD=$val
            ;;
        floor)
            if [ "$val" -gt 1000 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":1000}'; exit 0; fi
            FLOOR=$val
            ;;
        strength)
            if [ "$val" -gt 100 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":100}'; exit 0; fi
            STRENGTH=$val
            ;;
        time)
            if [ "$val" -gt 2000 ]; then echo '{"ok":false,"err":"out_of_range","min":0,"max":2000}'; exit 0; fi
            TIME_MS=$val
            ;;
        *)
            echo '{"ok":false,"err":"bad_pid_key"}'
            exit 0
            ;;
    esac
    if write_cfg; then
        printf '{"ok":true,"target":%s,"margin":%s,"knee":%s,"knee_margin":%s,"kp":%s,"ki":%s,"kd":%s,"floor":%s,"strength":%s,"time_ms":%s}\n' \
            "$(( WALL_C - MARGIN_C ))" "$MARGIN_C" "$(( WALL_C - MARGIN_C - KNEE_MARGIN_C ))" "$KNEE_MARGIN_C" "$KP" "$KI" "$KD" "$FLOOR" "$STRENGTH" "$TIME_MS"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

reset-pid)
    MARGIN_C=$DEFAULT_MARGIN_C
    KNEE_MARGIN_C=$DEFAULT_KNEE_MARGIN_C
    KP=$DEFAULT_KP
    KI=$DEFAULT_KI
    KD=$DEFAULT_KD
    FLOOR=$DEFAULT_FLOOR
    STRENGTH=$DEFAULT_STRENGTH
    TIME_MS=$DEFAULT_TIME_MS
    if write_cfg; then
        printf '{"ok":true,"target":%s,"margin":%s,"knee":%s,"knee_margin":%s,"kp":%s,"ki":%s,"kd":%s,"floor":%s,"strength":%s,"time_ms":%s}\n' \
            "$(( WALL_C - MARGIN_C ))" "$MARGIN_C" "$(( WALL_C - MARGIN_C - KNEE_MARGIN_C ))" "$KNEE_MARGIN_C" "$KP" "$KI" "$KD" "$FLOOR" "$STRENGTH" "$TIME_MS"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

reset-temps)
    MARGIN_C=$DEFAULT_MARGIN_C
    KNEE_MARGIN_C=$DEFAULT_KNEE_MARGIN_C
    if write_cfg; then
        printf '{"ok":true,"target":%s,"margin":%s,"knee":%s,"knee_margin":%s}\n' \
            "$(( WALL_C - MARGIN_C ))" "$MARGIN_C" "$(( WALL_C - MARGIN_C - KNEE_MARGIN_C ))" "$KNEE_MARGIN_C"
    else
        echo '{"ok":false,"err":"write_failed"}'
    fi
    ;;

repair-governor)
    if tw_repair_governor; then
        printf '{"ok":true,"changed":%s,"governor":"%s","min_restored":%s,"max_restored":%s}\n' \
            "$OUT_GOV_CHANGED" "$OUT_GOV_NAME" "$OUT_GOV_MIN" "$OUT_GOV_MAX"
    else
        echo '{"ok":false,"err":"governor_repair_failed"}'
    fi
    ;;

set-autogov)
    v=$2
    case "$v" in
        on|1)
            rm -f "$DIR/no_auto_gov" 2>/dev/null
            if [ -e "$DIR/no_auto_gov" ]; then
                echo '{"ok":false,"err":"remove_failed"}'
            else
                wake_daemon
                echo '{"ok":true,"auto_gov":1}'
            fi
            ;;
        off|0)
            if : > "$DIR/no_auto_gov" 2>/dev/null; then
                wake_daemon
                echo '{"ok":true,"auto_gov":0}'
            else
                echo '{"ok":false,"err":"write_failed"}'
            fi
            ;;
        *)
            echo '{"ok":false,"err":"bad_autogov_switch"}'
            ;;
    esac
    ;;

set-wall)
    v=$2
    case "$v" in
        on|1)
            rm -f "$WALL_OFF_FILE" 2>/dev/null
            if [ -e "$WALL_OFF_FILE" ]; then
                echo '{"ok":false,"err":"remove_failed"}'
            else
                rm -f "$DIR/wall_off_user" "$DIR/wall_off_reason" 2>/dev/null
                : > "$MANUAL_FILE" 2>/dev/null
                rm -f "$LOOP_FILE" "$RECENT_FILE" 2>/dev/null
                wake_daemon
                echo '{"ok":true,"wall_off":0}'
            fi
            ;;
        off|0)
            if test_running; then
                echo '{"ok":false,"err":"test_running"}'
                exit 0
            fi
            if : > "$WALL_OFF_FILE" 2>/dev/null; then
                : > "$DIR/wall_off_user" 2>/dev/null
                printf 'user\n' > "$DIR/wall_off_reason" 2>/dev/null
                rm -f "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
                release_all_max
                wake_daemon
                echo '{"ok":true,"wall_off":1,"off_reason":"user"}'
            else
                echo '{"ok":false,"err":"write_failed"}'
            fi
            ;;
        *)
            echo '{"ok":false,"err":"bad_wall_switch"}'
            ;;
    esac
    ;;

set-boost|set-unlock)
    v=$2
    case "$v" in
        on|1)
            if : > "$BOOST_FILE" 2>/dev/null; then
                rm -f "$LEGACY_UNLOCK_FILE" 2>/dev/null
                wake_daemon
                printf '{"ok":true,"boost":1,"unlock":1}\n'
            else
                echo '{"ok":false,"err":"write_failed"}'
            fi
            ;;
        off|0)
            rm -f "$BOOST_FILE" "$LEGACY_UNLOCK_FILE" 2>/dev/null
            if [ -e "$BOOST_FILE" ] || [ -e "$LEGACY_UNLOCK_FILE" ]; then
                echo '{"ok":false,"err":"remove_failed"}'
            else
                wake_daemon
                echo '{"ok":true,"boost":0,"unlock":0}'
            fi
            ;;
        *)
            echo '{"ok":false,"err":"bad_boost"}'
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
        wake_daemon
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
    if [ -e "$WALL_OFF_FILE" ]; then
        echo '{"ok":false,"err":"wall_off"}'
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
    rm -f "$TEST_RESULT" "$TEST_RESULT.tmp" "$TEST_STATUS" "$TEST_STATUS.tmp" "$TEST_LOAD" "$TEST_PID" \
          "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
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
    rm -f "$TEST_LOAD" "$TEST_PID" "$TEST_STATUS" "$TEST_STATUS.tmp" "$TEST_BOOST_FILE" "$TEST_WALL_FILE" 2>/dev/null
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
    scan_external_thermal
    echo "=== 用户态 CPU 温控墙 v$VER ==="
    echo "wall=$WALL_C release=$RELEASE_C margin=$MARGIN_C target=$TARGET_C strength=$STRENGTH time_ms=$TIME_MS kp=$KP ki=$KI kd=$KD floor=$FLOOR algo=$ALGO boost=$BOOST wall_off=$WALL_OFF interval_ms=$INTERVAL_MS test_boost=$TEST_BOOST test_wall=$TEST_WALL"
    echo "manual_enabled=$([ -e "$MANUAL_FILE" ] && echo 1 || echo 0) preflight_safe=$PREFLIGHT_SAFE preflight_reason=$PREFLIGHT_REASON startup_loop=$WATCHDOG_LOOP daemon_exit=$DAEMON_EXIT_REASON external_thermal=$PROC_EXTERNAL cpu_limit_detected=$CUR_OVER_REQUEST"
    echo "device=$DEV_SOC model=$DEV_MODEL vendor=$DEV_VENDOR brand=$DEV_BRAND clusters=$CL_COUNT zone_kind=$CPU_ZONE_KIND"
    echo "props: soc=$PROP_SOC manufacturer=$PROP_MANUFACTURER brand=$PROP_BRAND model=$PROP_MODEL incremental=$PROP_INCREMENTAL"
    echo "boot props: fingerprint=$PROP_BOOT_FINGERPRINT build_fingerprint=$PROP_BUILD_FINGERPRINT hardware=$PROP_BOOT_HARDWARE sku=$PROP_BOOT_SKU vendor_incremental=$PROP_VENDOR_INCREMENTAL"
    echo "device info attrs: manufacturer=$DEV_MANUFACTURER product_model=$DEV_PRODUCT_MODEL boot_hash=$DEV_BOOT_HASH"
    echo "kernel: version=$KERNEL_VER cmdline=$KERNEL_CMD"
    echo "preflight.json:"
    if [ -s "$PREFLIGHT_PATH" ]; then
        head -c 4000 "$PREFLIGHT_PATH" 2>/dev/null
        echo
    else
        echo "(none)"
    fi
    echo "preflight.stderr:"
    if [ -s "$DIR/preflight.stderr" ]; then
        tail -n 20 "$DIR/preflight.stderr" 2>/dev/null
    else
        echo "(none)"
    fi
    echo "external/related names:$PROC_NAMES"
    echo "external pids:$COMP_PROC_STATE related pids:$COMP_PROC_NAMES"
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
    echo
    echo "=== clusters (auto-detected) ==="
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_cpus=\$CL_CPUS_$ci"
        eval "_node=\$CL_NODE_$ci"
        eval "_absmax=\$CL_MAX_$ci"
        eval "_amin=\$CL_MIN_$ci"
        eval "_cceil=\$CL_CEIL_$ci"
        if [ "$WALL_OFF" = 1 ] || [ "$BOOST" = 1 ]; then _eff=$_absmax; else _eff=$_cceil; fi
        echo "cluster$ci cpu=$_cpu cpus=[$_cpus] abs_max=$_absmax abs_min=$_amin cfg_ceil=$_cceil eff_ceil=$_eff"
        ci=$(( ci + 1 ))
    done
    echo
    echo "=== cpufreq ==="
    ci=0
    while [ "$ci" -lt "$CL_COUNT" ]; do
        eval "_cpu=\$CL_CPU_$ci"
        eval "_node=\$CL_NODE_$ci"
        gov=""; cur=""; mx=""; mn=""; imax=""; imin=""
        IFS= read -r gov < "$_node/scaling_governor" 2>/dev/null
        IFS= read -r cur < "$_node/scaling_cur_freq" 2>/dev/null
        IFS= read -r mx < "$_node/scaling_max_freq" 2>/dev/null
        IFS= read -r mn < "$_node/scaling_min_freq" 2>/dev/null
        IFS= read -r imax < "$_node/cpuinfo_max_freq" 2>/dev/null
        IFS= read -r imin < "$_node/cpuinfo_min_freq" 2>/dev/null
        echo "cpu$_cpu gov=$gov cur=$cur max=$mx min=$mn cpuinfo_max=$imax cpuinfo_min=$imin"
        ci=$(( ci + 1 ))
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

    echo "=== CPU zones trips ==="
    _lows=0
    _lowex=""
    _seen_types=""
    for zf in $CPU_ZONES; do
        zd=${zf%/temp}
        ty=""
        IFS= read -r ty < "$zd/type" 2>/dev/null
        case " $_seen_types " in *" $ty "*) continue ;; esac
        _seen_types="$_seen_types $ty"
        t=""
        IFS= read -r t < "$zf" 2>/dev/null
        to_c "$t" && _tstr="${OUT_C}C" || _tstr="?"
        _zpath=${zd##*/thermal_zone}
        _zgov=""
        IFS= read -r _zgov < "$zd/governor" 2>/dev/null
        echo "[$ty] zone=$_zpath governor=${_zgov:-unknown} temp=$_tstr"
        for tp in "$zd"/trip_point_*_temp; do
            [ -f "$tp" ] || continue
            _idx=${tp##*trip_point_}
            _idx=${_idx%_temp}
            _val=""
            IFS= read -r _val < "$tp" 2>/dev/null
            _tty=""
            IFS= read -r _tty < "${tp%_temp}_type" 2>/dev/null
            if to_c "$_val"; then
                echo "  trip$_idx=${OUT_C}C type=${_tty:-?}"
                tw_lower "$_tty"
                case "$OUT_LOWER" in
                    passive|*passive*)
                        if [ "$OUT_C" -lt "$WALL_C" ]; then
                            _lows=$(( _lows + 1 ))
                            [ -z "$_lowex" ] && _lowex="$ty=${OUT_C}C"
                        fi
                        ;;
                esac
            fi
        done
    done
    echo

    echo "=== kernel trip (selected) ==="
    if [ "$KERNEL_TRIP_KIND" != "none" ]; then
        echo "kernel_trip_c=$kernel_trip kind=$KERNEL_TRIP_KIND zone=thermal_zone$KERNEL_TRIP_ZONE trip$KERNEL_TRIP_INDEX (passive only; critical/reset ignored)"
    else
        echo "kernel_trip_c=0 kind=none (no passive trip found; critical/reset ignored)"
    fi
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
        grep -E 'thermal-engine|thermal-service|mi_thermald|thermal_hal|perfservice|perf2-hal|performance-V1|sm8750\.tuner|thermal_daemon|thermal_watchdog' | \
        grep -v grep | head -20
    echo

    echo "=== thermal zone governor / class scan ==="
    for c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$c" ] || continue
        _cty=""
        _ccur=""
        IFS= read -r _cty < "$c/type" 2>/dev/null
        IFS= read -r _ccur < "$c/cur_state" 2>/dev/null
        case "$_cty" in
            *cpu*|*cluster*|*thermal-pause*|*hotplug*)
                echo "active-check $(basename "$c") type=$_cty state=${_ccur:-?}"
                ;;
        esac
    done
    echo

    echo "=== known performance / dangerous modules ==="
    for m in uperf encore thermal_restore_16; do
        if [ -d "${TW_MODS:-/data/adb/modules}/$m" ]; then
            if [ -e "${TW_MODS:-/data/adb/modules}/$m/disable" ]; then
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
    if [ "$CL_COUNT" -eq 0 ]; then
        echo "[!] 未发现可用 cpufreq policy：请把本报告发给开发者以补充机型适配。"
        _alert=1
    fi
    if [ "$CPU_ZONE_KIND" = "none" ]; then
        echo "[!] 未发现 CPU 温度区（cpu-*/cpuN*/mtktscpu 或 cpuss 回退）：本模块不会写入频率。"
        _alert=1
    fi
    if [ "$_lows" -gt 0 ]; then
        echo "[!] $_lows 个 CPU passive trip 低于温度墙 ${WALL_C}C（例：$_lowex）。可能由系统或第三方调校程序动态写入；critical/reset trip 不计入。"
        _alert=1
    fi
    if [ -n "$_cpu_cool" ]; then
        echo "[!] 系统 cpufreq cooling 正在限频：$_cpu_cool（本模块会遵守，不会抬高）"
        _alert=1
    fi
    if [ "$WALL_OFF" = 1 ]; then
        echo "[!] 温控墙已关闭（wall_off）：本模块停止调节；系统自身温控仍生效。"
        _alert=1
    fi
    if [ "$BOOST" = 1 ]; then
        echo "[i] 高性能模式开启：请求各集群最高频，温度墙仍生效。"
    fi
    if [ "$CPU_ZONE_KIND" = "fallback" ]; then
        echo "[!] 未发现 CPU 专用结温区，正在使用 cpuss/soc 回退传感器；请把本报告发给开发者以补充机型支持。"
        _alert=1
    fi
    if [ -f "$DIR/web_server.sh" ]; then
        echo "[!] 旧版 web_server.sh 仍存在（将被 service.sh 清理）"
        _alert=1
    fi
    if [ -d "${TW_MODS:-/data/adb/modules}/thermal_restore_16" ] && [ ! -e "${TW_MODS:-/data/adb/modules}/thermal_restore_16/disable" ]; then
        echo "[!] thermal_restore_16 已启用：可能导致卡第二屏，请卸载后再测试本模块"
        _alert=1
    fi
    [ "$_alert" = 0 ] && echo "ok"
    echo
    ;;

diagnostics)
    echo "=== diagnostic single report v$VER ==="
    collect_compat_diag
    if [ -s "$PREFLIGHT_PATH" ]; then
        echo "### preflight ###"
        head -c 4000 "$PREFLIGHT_PATH" 2>/dev/null
        echo
    fi
    echo "### status ###"
    sh "$0" status 2>/dev/null
    echo "### components ###"
    sh "$0" components 2>/dev/null
    echo "### log ###"
    sh "$0" log 2>/dev/null
    echo "### fix guidance ###"
    if [ "$PREFLIGHT_SAFE" = 0 ]; then
        _pr="$PREFLIGHT_CURRENT_REASON"
        [ -z "$_pr" ] && _pr=$PREFLIGHT_REASON
        echo "preflight safe=0 reason=$_pr detail=${PREFLIGHT_CURRENT_DETAIL:-see preflight.json}; inspect preflight.json zones/clusters/cooling and fix discovery before auto-enable."
    fi
    if [ -e "$MANUAL_FILE" ]; then echo "manual_enabled=1 marker present; user confirmed safety mode."; fi
    if [ "$WATCHDOG_LOOP" = 1 ]; then echo "startup_loop=1 marker present; keep module wall_off and review daemon_recent.log/daemon.log before restart."; fi
    if [ "$DAEMON_EXIT_REASON" != "none" ]; then echo "last_daemon_exit=$DAEMON_EXIT_REASON; if signal/timeout was used by watchdog, verify timeout is not wrapping the long-running daemon."; fi
    echo "next: compare props/kernel with preflight cluster paths, zone types/cooling and cluster max-request observations."
    ;;

log)
    scan_external_thermal
    echo "=== preflight.json ==="
    if [ -s "$PREFLIGHT_PATH" ]; then cat "$PREFLIGHT_PATH" 2>/dev/null; else echo "(none)"; fi
    echo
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
    echo
    echo "=== startup loop ==="
    if [ -e "$LOOP_FILE" ]; then echo "guard=1"; else echo "guard=0"; fi
    if [ -s "$RECENT_FILE" ]; then tail -n 12 "$RECENT_FILE" 2>/dev/null; else echo "(none)"; fi
    ;;

*)
    echo "usage: thermal_ctl.sh status|set <wall>|set-algo <pid|legacy>|set-boost <on|off>|set-wall <on|off>|set-interval <ms>|set-pid <target|knee|kp|ki|kd|floor|strength|time> <value>|reset-pid|reset-temps|repair-governor|set-autogov <on|off>|set-strength <0..100>|test-start|test-status|test-stop|components|log|diagnostics"
    ;;
esac
