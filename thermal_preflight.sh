#!/system/bin/sh
# thermal_preflight.sh v0.5.0-pre8 — 保守硬件预检（只读）
#
# 只读 sysfs / proc / getprop，不写任何 scaling、policy、cooling、thermal 节点。
#
# pre7 重新实现要点：
# - 先识别设备族（小米/红米/POCO 与 Redmi Note 12 Turbo SM7475 档案）；
# - 已知温区名（cpu-0-0、cpu-1-0、cpu-0-0-usr、cpuN、cpu_therm 等）不再当未知；
# - 已知 CPU cooling（thermal-cpufreq-*、cpu0/cpu4/cpu7、cpu-hotplug* 等）视为
#   系统既有温控，与模块共存，不再阻断开机启用；
# - 已有系统限频在已知设备上只记警告，不阻断，因为小米系统会常态保留上限；
# - 关键状态连采两次，避免一次瞬时读数造成“发现未预料温控逻辑”的误报；
# - 所有未预料项写入 unexpected_* 字段，供 WebUI 红字折叠区展示。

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

SAFE=1
REASON="ok"
REASON_DETAIL=""
WARNINGS=""
CLUSTERS_JSON=""
ZONES_JSON=""
COOLING_JSON=""
UNEXPECTED_ZONES=""
UNEXPECTED_COOLING=""
UNEXPECTED_LIMITERS=""
EXTERNAL_NAMES=""
UNKNOWN_ZONE_COUNT=0
UNKNOWN_ZONE_NAMES=""
ACTIVE_CPU_COOLING=""
ACTIVE_UNKNOWN_LIMITER=0
EXTERNAL_THERMAL=0
LIMIT_DETAIL=""
LIMIT_DETAIL2=""

# JSON 字符串只去掉双引号、反斜杠和换行；保留空格与分号便于阅读。
psan() {
    case "$1" in
        '') OUT_S="" ;;
        *) OUT_S=$(printf '%s' "$1" | tr -d '\r\n' | sed 's/["\\]/ /g' 2>/dev/null) ;;
    esac
}

add_warning() {
    psan "$1"
    if [ -z "$WARNINGS" ]; then WARNINGS=$OUT_S; else WARNINGS="$WARNINGS; $OUT_S"; fi
}

add_unexpected_zone() {
    psan "$1"
    if [ -z "$UNEXPECTED_ZONES" ]; then UNEXPECTED_ZONES=$OUT_S; else UNEXPECTED_ZONES="$UNEXPECTED_ZONES,$OUT_S"; fi
}

add_unexpected_cooling() {
    psan "$1"
    if [ -z "$UNEXPECTED_COOLING" ]; then UNEXPECTED_COOLING=$OUT_S; else UNEXPECTED_COOLING="$UNEXPECTED_COOLING,$OUT_S"; fi
}

add_unexpected_limiter() {
    psan "$1"
    if [ -z "$UNEXPECTED_LIMITERS" ]; then UNEXPECTED_LIMITERS=$OUT_S; else UNEXPECTED_LIMITERS="$UNEXPECTED_LIMITERS; $OUT_S"; fi
}

tw_detect_profile
tw_discover_clusters
tw_validate_clusters
CL=$CL_COUNT
i=0
while [ "$i" -lt "$CL" ]; do
    eval "_n=\$CL_NODE_$i"
    eval "_mx=\$CL_MAX_$i"
    eval "_mn=\$CL_MIN_$i"
    eval "_rel=\$CL_CPUS_$i"
    _cpus=$(printf '%s' "$_rel" | tr ' ' ',')
    if [ "$i" -gt 0 ]; then CLUSTERS_JSON="$CLUSTERS_JSON,"; fi
    CLUSTERS_JSON="${CLUSTERS_JSON}{\"idx\":$i,\"path\":\"$_n\",\"max\":${_mx:-0},\"min\":${_mn:-0},\"cpus\":\"$_cpus\"}"
    i=$(( i + 1 ))
done

if [ "$CL" -lt 1 ]; then
    SAFE=0; REASON="no_cluster"; REASON_DETAIL="no usable cpufreq policy"
elif [ "$CL" -gt 4 ]; then
    SAFE=0; REASON="too_many_clusters"; REASON_DETAIL="clusters=$CL"
else
    i=0
    while [ "$i" -lt "$CL" ]; do
        eval "_mx=\$CL_MAX_$i"
        eval "_mn=\$CL_MIN_$i"
        if ! tw_is_uint "$_mx" || [ "$_mx" -le 0 ]; then
            SAFE=0; REASON="invalid_cluster_max"; REASON_DETAIL="cluster=$i max=${_mx:-?}"
        fi
        if ! tw_is_uint "$_mn" || [ "$_mn" -lt 0 ]; then
            SAFE=0; REASON="invalid_cluster_min"; REASON_DETAIL="cluster=$i min=${_mn:-?}"
        fi
        i=$(( i + 1 ))
    done
fi

# ---------- CPU 温区 ----------
tw_scan_cpu_zones
ZONE_KIND=${CPU_ZONE_KIND:-none}
first=1
for zf in $CPU_ZONES; do
    zd=${zf%/temp}
    ty=""
    IFS= read -r ty < "$zd/type" 2>/dev/null
    psan "$ty"; ty=$OUT_S
    gov="unknown"
    if [ -r "$zd/governor" ]; then
        IFS= read -r gov < "$zd/governor" 2>/dev/null || gov="unknown"
        psan "$gov"; gov=$OUT_S
    fi
    if [ "$first" = 1 ]; then first=0; else ZONES_JSON="$ZONES_JSON,"; fi
    ZONES_JSON="${ZONES_JSON}{\"path\":\"$zd\",\"type\":\"$ty\",\"governor\":\"$gov\"}"
    tw_classify_zone "$ty"
    case "$OUT_ZCLASS" in
        unknown)
            UNKNOWN_ZONE_COUNT=$(( UNKNOWN_ZONE_COUNT + 1 ))
            if [ -z "$UNKNOWN_ZONE_NAMES" ]; then UNKNOWN_ZONE_NAMES=$ty; else UNKNOWN_ZONE_NAMES="$UNKNOWN_ZONE_NAMES,$ty"; fi
            add_unexpected_zone "$ty"
            ;;
    esac
done

if [ -z "$CPU_ZONES" ]; then
    SAFE=0; REASON="no_cpu_zone"; REASON_DETAIL="no CPU thermal zone discovered"
elif [ "$ZONE_KIND" = "fallback" ]; then
    add_warning "zone_kind=fallback(cpuss/soc)"
    if [ "$TW_PROFILE_KNOWN" != 1 ]; then
        SAFE=0; REASON="fallback_zone"; REASON_DETAIL="cpuss/soc fallback on unknown device"
    fi
elif [ "$ZONE_KIND" = "vendor" ]; then
    add_warning "zone_kind=vendor(cpu_therm)"
    if [ "$TW_PROFILE_KNOWN" != 1 ]; then
        SAFE=0; REASON="unknown_zone_kind"; REASON_DETAIL="vendor weighted zone on unknown device"
    fi
elif [ "$ZONE_KIND" != "cpu" ]; then
    SAFE=0; REASON="unknown_zone_kind"; REASON_DETAIL="zone_kind=$ZONE_KIND"
fi

if [ "$UNKNOWN_ZONE_COUNT" -gt 0 ]; then
    SAFE=0; REASON="unexpected_zone_naming"; REASON_DETAIL="unexpected_zones=$UNKNOWN_ZONE_NAMES"
fi

# ---------- cooling 组件：连采两次，只有两次都活跃才认定 ----------
pass=1
U1=""; U2=""; K1=""
while [ "$pass" -le 2 ]; do
    _u=""; _k=""; _first=1
    for c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$c" ] || continue
        ty=""; cur=""; mx=""
        IFS= read -r ty < "$c/type" 2>/dev/null
        IFS= read -r cur < "$c/cur_state" 2>/dev/null
        IFS= read -r mx < "$c/max_state" 2>/dev/null
        case "$cur" in ''|*[!0-9]*) cur=0 ;; esac
        case "$mx" in ''|*[!0-9]*) mx=0 ;; esac
        psan "$ty"; ty=$OUT_S
        tw_classify_cooling "$ty"
        if [ "$pass" = 1 ]; then
            if [ "$_first" = 1 ]; then _first=0; else COOLING_JSON="$COOLING_JSON,"; fi
            COOLING_JSON="${COOLING_JSON}{\"type\":\"$ty\",\"cur\":$cur,\"max\":$mx}"
        fi
        if [ "$cur" -gt 0 ]; then
            case "$OUT_CCLASS" in
                known_cpu) _k="$_k $ty" ;;
                unknown_cpu) _u="$_u $ty" ;;
            esac
        fi
    done
    if [ "$pass" = 1 ]; then U1=$_u; K1=$_k; sleep 0.2; else U2=$_u; fi
    pass=$(( pass + 1 ))
done
# 两次都出现的未知 CPU 限频组件才列入未预料项
for t in $U1; do
    case " $U2 " in
        *" $t "*) add_unexpected_cooling "$t" ;;
    esac
done
ACTIVE_CPU_COOLING=$(printf '%s' "$K1" | sed 's/^ *//; s/  */ /g; s/ /,/g' 2>/dev/null)
if [ -n "$UNEXPECTED_COOLING" ]; then
    ACTIVE_UNKNOWN_LIMITER=1
    SAFE=0
    if [ "$REASON" = "ok" ]; then
        REASON="active_unknown_thermal_limiter"
        REASON_DETAIL="unexpected_cooling=$UNEXPECTED_COOLING"
    fi
fi

# ---------- 已有系统限频：连采两次（已知小米设备只记警告） ----------
pass=1
L1=""; L2=""; L1D=""; L2D=""
while [ "$pass" -le 2 ]; do
    _l=""; _d=""; i=0
    while [ "$i" -lt "$CL" ]; do
        eval "_n=\$CL_NODE_$i"
        eval "_abs=\$CL_MAX_$i"
        _mx=""; _cur=""
        IFS= read -r _mx < "$_n/scaling_max_freq" 2>/dev/null
        IFS= read -r _cur < "$_n/scaling_cur_freq" 2>/dev/null
        case "$_abs" in ''|*[!0-9]*) _abs=0 ;; esac
        case "$_mx" in ''|*[!0-9]*) _mx=0 ;; esac
        case "$_cur" in ''|*[!0-9]*) _cur=0 ;; esac
        if [ "$_mx" -gt 0 ] && [ "$_abs" -gt 0 ] &&
           [ "$_mx" -lt $(( _abs * 95 / 100 )) ] &&
           [ "$_cur" -ge $(( _mx * 98 / 100 )) ]; then
            _l="$_l $i"
            _d="${_d}cluster=$i cur=$_cur max=$_mx abs=$_abs;"
        fi
        i=$(( i + 1 ))
    done
    if [ "$pass" = 1 ]; then L1=$_l; L1D=$_d; sleep 0.2; else L2=$_l; L2D=$_d; fi
    pass=$(( pass + 1 ))
done
if [ -n "$L1" ] && [ -n "$L2" ]; then
    LIMIT_DETAIL=$L1D
    LIMIT_DETAIL2=$L2D
    if [ "$TW_PROFILE_KNOWN" = 1 ]; then
        add_warning "existing_limit=$L1D (known device, not blocking)"
    else
        SAFE=0
        if [ "$REASON" = "ok" ]; then
            REASON="existing_thermal_or_frequency_limit"
            REASON_DETAIL=$L1D
        fi
    fi
fi

# ---------- 外部温控进程 / 冲突模块 ----------
if command -v ps >/dev/null 2>&1; then
    ps -A -o PID,ARGS 2>/dev/null | grep -E 'thermal-engine|thermal-service|mi_thermald|thermal_hal|mi_thermal|perfservice|perf2-hal|msm_performance|joyose' | grep -Ev 'grep|thermal_ctl\.sh|thermal_preflight\.sh|thermal_daemon\.sh|thermal_watchdog\.sh' > "$DIR/.preflight_ps.tmp" 2>/dev/null
    if [ -s "$DIR/.preflight_ps.tmp" ]; then
        EXTERNAL_THERMAL=1
        EXTERNAL_NAMES=$(awk '{n=$2; sub(".*/", "", n); print n}' "$DIR/.preflight_ps.tmp" 2>/dev/null | sort -u | tr '\n' ' ' | sed 's/ $//')
        psan "$EXTERNAL_NAMES"; EXTERNAL_NAMES=$OUT_S
    fi
    rm -f "$DIR/.preflight_ps.tmp" 2>/dev/null
fi
for m in uperf encore thermal_restore_16; do
    _md="${TW_MODS:-/data/adb/modules}/$m"
    if [ -d "$_md" ] && [ ! -e "$_md/disable" ]; then
        add_unexpected_limiter "module=$m"
        add_warning "third_party_module=$m"
        if [ "$SAFE" = 1 ]; then
            SAFE=0
            REASON="third_party_thermal_module"
            REASON_DETAIL="module=$m"
        fi
    fi
done
if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
    add_unexpected_limiter "kernel_module=thermal_wall"
    add_warning "legacy_kernel_module=thermal_wall"
    if [ "$SAFE" = 1 ]; then
        SAFE=0
        REASON="legacy_kernel_module"
        REASON_DETAIL="thermal_wall.ko still loaded"
    fi
fi

[ -n "$REASON_DETAIL" ] || REASON_DETAIL=""

TS=$(date +%s 2>/dev/null)
case "$TS" in ''|*[!0-9]*) TS=0 ;; esac

printf '{"version":"0.5.0-pre8","ts":%s,"safe":%s,"reason":"%s","reason_detail":"%s","profile":"%s","profile_known":%s,"device":{"brand":"%s","model":"%s","soc":"%s"},"cluster_count":%s,"zone_count":%s,"zone_kind":"%s","active_unknown_limiter":%s,"unknown_zone_count":%s,"unknown_zone_names":"%s","unexpected_zones":"%s","unexpected_cooling":"%s","unexpected_limiters":"%s","warnings":"%s","external_thermal":%s,"external_names":"%s","active_cpu_cooling":"%s","existing_limit_detail":"%s","existing_limit_detail2":"%s","clusters":[%s],"zones":[%s],"cooling":[%s]}\n' \
    "$TS" "$SAFE" "$REASON" "$REASON_DETAIL" "${TW_PROFILE_NAME:-generic}" "${TW_PROFILE_KNOWN:-0}" \
    "${TW_BRAND:-unknown}" "${TW_MODEL:-unknown}" "${TW_SOC:-unknown}" \
    "$CL" "$(printf '%s' "$CPU_ZONES" | wc -w)" "$ZONE_KIND" "${ACTIVE_UNKNOWN_LIMITER:-0}" \
    "$UNKNOWN_ZONE_COUNT" "$UNKNOWN_ZONE_NAMES" "$UNEXPECTED_ZONES" "$UNEXPECTED_COOLING" "$UNEXPECTED_LIMITERS" "$WARNINGS" \
    "${EXTERNAL_THERMAL:-0}" "$EXTERNAL_NAMES" "$ACTIVE_CPU_COOLING" "$LIMIT_DETAIL" "$LIMIT_DETAIL2" \
    "$CLUSTERS_JSON" "$ZONES_JSON" "$COOLING_JSON"
