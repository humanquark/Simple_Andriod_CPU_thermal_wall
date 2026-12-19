#!/system/bin/sh
# thermal_preflight.sh v0.5.0-pre6 — 保守硬件预检与诊断快照
# 只读 sysfs；不写任何 scaling/policy/cooling/thermal 节点。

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
WARN=""
clusters=""
cl=0
zones=""
zl=0
cool=""
unknown=""
unknown_zone_count=0
unknown_zone_names=""
unknown_cooling_names=""

tw_discover_clusters
tw_validate_clusters
cl=$CL_COUNT
i=0
while [ "$i" -lt "$cl" ]; do
    eval "_n=\$CL_NODE_$i"
    eval "_mx=\$CL_MAX_$i"
    eval "_mn=\$CL_MIN_$i"
    eval "_rel=\$CL_CPUS_$i"
    _cpus=$(printf '%s' "$_rel" | tr ' ' ',')
    clusters="${clusters}${clusters:+,}{\"idx\":$i,\"path\":\"$_n\",\"max\":${_mx:-0},\"min\":${_mn:-0},\"cpus\":\"$_cpus\"}"
    i=$(( i + 1 ))
done

tw_scan_cpu_zones
zones=""
first=1
for zf in $CPU_ZONES; do
    zd=${zf%/temp}
    ty=""
    IFS= read -r ty < "$zd/type" 2>/dev/null
    case "$ty" in
        *[!A-Za-z0-9_.-]*) ty="unknown" ;;
        '') ty="unknown" ;;
    esac
    gov="unknown"
    if [ -r "$zd/governor" ]; then
        IFS= read -r gov < "$zd/governor" 2>/dev/null || gov="unknown"
    fi
    case "$gov" in
        *[!A-Za-z0-9_.-]*) gov="unknown" ;;
        '') gov="unknown" ;;
    esac
    [ "$first" = 1 ] || zones="$zones,"
    first=0
    zones="$zones{\"path\":\"$zd\",\"type\":\"$ty\",\"governor\":\"$gov\"}"
done

first=1
for c in "$SYS"/class/thermal/cooling_device*; do
    [ -d "$c" ] || continue
    ty=""
    cur=""
    mx=""
    IFS= read -r ty < "$c/type" 2>/dev/null
    IFS= read -r cur < "$c/cur_state" 2>/dev/null
    IFS= read -r mx < "$c/max_state" 2>/dev/null
    case "$cur" in *[!0-9]*|'') cur=0 ;; esac
    case "$mx" in *[!0-9]*|'') mx=0 ;; esac
    [ "$first" = 1 ] || cool="$cool,"
    first=0
    case "$ty" in
        *[!A-Za-z0-9_.-]*) ty="unknown" ;;
    esac
    cool="$cool{\"type\":\"$ty\",\"cur\":$cur,\"max\":$mx}"
    case "$ty" in
        cpufreq-cpu*|cpu-cluster*|thermal-pause*|*hotplug*)
            if [ "$cur" -gt 0 ]; then
                unknown=1
                unknown_cooling_names="${unknown_cooling_names}${unknown_cooling_names:+,}$ty"
            fi
            ;;
    esac
done

[ "$cl" -lt 1 ] && { SAFE=0; REASON="no_cluster"; }
[ "$cl" -gt 4 ] && { SAFE=0; REASON="too_many_clusters"; REASON_DETAIL="clusters=$cl"; }
[ "$cl" -gt 0 ] && [ "$cl" -le 4 ] && {
    maxv=0; minv=999999999
    i=0
    while [ "$i" -lt "$cl" ]; do
        eval "_mx=\$CL_MAX_$i"
        eval "_mn=\$CL_MIN_$i"
        [ -n "$_mx" ] && [ "$_mx" -gt 0 ] || { SAFE=0; REASON="invalid_cluster_max"; }
        [ -n "$_mn" ] && [ "$_mn" -ge 0 ] || { SAFE=0; REASON="invalid_cluster_min"; }
        [ "$_mx" -gt 0 ] && [ "$_mx" -gt "$minv" ] && minv=$_mx
        i=$(( i + 1 ))
    done
    [ "$maxv" -eq 0 ] && [ "$minv" -ne 999999999 ] && maxv=0
}
if [ -z "$CPU_ZONES" ]; then
    SAFE=0
    REASON="no_cpu_zone"
elif [ "$CPU_ZONE_KIND" = "fallback" ]; then
    SAFE=0
    REASON="fallback_zone"
elif [ "$CPU_ZONE_KIND" != "cpu" ]; then
    SAFE=0
    REASON="unknown_zone_kind"
fi
for zf in $CPU_ZONES; do
    zd=${zf%/temp}
    ty=""
    IFS= read -r ty < "$zd/type" 2>/dev/null
    case "$ty" in
        # 已知的物理 CPU 温区命名。
        cpu-[0-9]*-[0-9]*|cpu-[0-9]*-[0-9]*-[0-9]*|cpu[0-9]*|cpu) ;;
        *)
            unknown_zone_count=$(( unknown_zone_count + 1 ))
            unknown_zone_names="${unknown_zone_names}${unknown_zone_names:+,}$ty"
            ;;
    esac
done
if [ "$unknown_zone_count" -gt 0 ]; then
    SAFE=0
    REASON="unexpected_zone_naming"
fi
if [ "$SAFE" = 1 ] && [ "$unknown" = 1 ]; then
    SAFE=0
    REASON="active_unknown_thermal_limiter"
    REASON_DETAIL="active_cpu_cooling=$unknown_cooling_names"
fi
if [ "$SAFE" = 1 ]; then
    # 已经有活跃的 CPU 限频时不在开机自动启用，交给用户手动判断。
    i=0
    while [ "$i" -lt "$cl" ]; do
        eval "_n=\$CL_NODE_$i"
        _cur=""
        _mx=""
        IFS= read -r _cur < "$_n/scaling_cur_freq" 2>/dev/null
        IFS= read -r _mx < "$_n/scaling_max_freq" 2>/dev/null
        case "$_cur" in ''|*[!0-9]*) _cur=0 ;; esac
        case "$_mx" in ''|*[!0-9]*) _mx=0 ;; esac
        # 当前频率接近 max 只表示 governor 正在用满上限，不能单独证明
        # 存在外部限频；只在 max 明显低于硬件上限且当前已顶到这个低上限时阻断。
        eval "_abs=\$CL_MAX_$i"
        case "$_abs" in ''|*[!0-9]*) _abs=$_mx ;; esac
        if [ "$_mx" -gt 0 ] && [ "$_abs" -gt 0 ] &&
           [ "$_mx" -lt $(( _abs * 95 / 100 )) ] &&
           [ "$_cur" -ge $(( _mx * 98 / 100 )) ]; then
            SAFE=0
            REASON="existing_thermal_or_frequency_limit"
            REASON_DETAIL="cluster=$i cur=$_cur max=$_mx abs_max=$_abs"
        fi
        i=$(( i + 1 ))
    done
fi
[ "$SAFE" = 1 ] || [ -n "$WARN" ] || WARN="manual_enable_required"

printf '{"version":"0.5.0-pre6","ts":%s,"safe":%s,"reason":"%s","reason_detail":"%s","cluster_count":%s,"zone_count":%s,"zone_kind":"%s","active_unknown_limiter":%s,"unknown_zone_count":%s,"unknown_zone_names":"%s","active_cpu_cooling":"%s","clusters":[%s],"zones":[%s],"cooling":[%s]}\n' \
    "$(date +%s 2>/dev/null || echo 0)" "$SAFE" "$REASON" "$REASON_DETAIL" "$cl" "$(printf '%s' "$CPU_ZONES" | wc -w)" "${CPU_ZONE_KIND:-none}" "${unknown:-0}" "$unknown_zone_count" "$unknown_zone_names" "${unknown_cooling_names:-}" "$clusters" "$zones" "$cool"
