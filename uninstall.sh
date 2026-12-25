#!/system/bin/sh
# userspace thermal wall uninstall v0.5.1-alpha.3
# 目标：清理本模块和旧版本留下的一切运行状态，恢复所有 cpufreq policy 的
# scaling_max_freq 到 cpuinfo_max_freq，并把节点权限恢复为系统默认 0444。
#
# 注意：无论 wall_off/wall_manual 等标记是否存在，都必须恢复频率。
# 旧版 uninstall 在 wall_off 存在时跳过恢复，正是“卸载后仍显示被模块限频”
# 的来源之一。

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
PIDFILE="$DIR/daemon.pid"
WDPID="$DIR/watchdog.pid"
STOP="$DIR/stop"

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

alive_as() {
    local p="$1" pat="$2"
    is_uint "$p" || return 1
    kill -0 "$p" 2>/dev/null || return 1
    grep -aq -- "$pat" "/proc/$p/cmdline" 2>/dev/null
}

kill_pidfile() {
    local pf="$1" pat="$2" p=""
    [ -f "$pf" ] || return 0
    IFS= read -r p < "$pf" 2>/dev/null
    if alive_as "$p" "$pat"; then
        kill "$p" 2>/dev/null
    fi
}

wait_gone() {
    local pat="$1" i=0
    while [ "$i" -lt 10 ]; do
        if ! pgrep -f "$pat" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
        i=$(( i + 1 ))
    done
    return 1
}

kill_all_ours() {
    local sig=$1 p
    for p in thermal_watchdog.sh thermal_daemon.sh thermal_test.sh web_server.sh thermal_wall_stress; do
        pkill $sig -f "$p" 2>/dev/null
    done
}

# 1) 停所有本模块进程（包括旧路径、旧版本安装目录中的同名进程）
: > "$STOP" 2>/dev/null
kill_pidfile "$WDPID" "thermal_watchdog.sh"
kill_pidfile "$PIDFILE" "thermal_daemon.sh"
kill_all_ours ""
sleep 1
kill_all_ours "-9"
wait_gone "thermal_daemon.sh" || true
wait_gone "thermal_test.sh" || true
wait_gone "thermal_wall_stress" || true

# 1b) 卸载旧版 4.0.0 可能加载的内核限频模块 thermal_wall.ko。旧 uninstall
# 没有 rmmod，它的 freq_qos 请求会在卸载后继续压住 CPU 上限。
if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
    command -v rmmod >/dev/null 2>&1 && rmmod thermal_wall 2>/dev/null
    if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
        /system/bin/rmmod thermal_wall 2>/dev/null
    fi
fi

# 1c) 如果全部 governor 被外部锁成 powersave，卸载时也顺手恢复，避免模块
# 移除后 CPU 仍固定在最低频。只修复 powersave 集群。
tw_discover_clusters
tw_validate_clusters
if tw_all_powersave; then
    tw_repair_governor
fi

# 2) 无条件恢复所有 policy 的 scaling_max_freq（旧版本遗留、wall_off 遗留都清）
tw_release_all_max
# 3) 恢复系统默认只读权限，避免继续留下可写状态
for _node in "$SYS"/devices/system/cpu/cpufreq/policy* \
             "$SYS"/devices/system/cpu/cpu*/cpufreq; do
    [ -e "$_node/scaling_max_freq" ] || continue
    chmod 444 "$_node/scaling_max_freq" 2>/dev/null
done

# 4) 清理状态（包括自检、boost/墙开关/算法/缓存/旧版本残留）
rm -f "$PIDFILE" "$WDPID" "$STOP" "$DIR/state.json" "$DIR/daemon.log" \
      "$DIR/test.json" "$DIR/test.status" "$DIR/test.pid" "$DIR/test_load.pid" "$DIR/test.log" \
      "$DIR/unlock" "$DIR/boost" "$DIR/wall_off" "$DIR/wall_off_user" "$DIR/wall_off_reason" \
      "$DIR/wall_manual" "$DIR/algo" "$DIR/device.info" "$DIR/config" "$DIR/ceilings" \
      "$DIR/zones.list" "$DIR/zones.kind" "$DIR/wake" "$DIR/test_boost" "$DIR/test_wall" \
      "$DIR/.v045" "$DIR/.v0507" "$DIR/.v0508" "$DIR/preflight.json" "$DIR/preflight-live.json" \
      "$DIR/preflight.json.tmp" "$DIR/preflight-live.json.tmp" "$DIR/preflight.stderr" "$DIR/startup_loop" \
      "$DIR/daemon_recent.log" "$DIR/daemon_exit" "$DIR/web_server.sh" "$DIR/web_server.pid" \
      "$DIR/status.json" "$DIR/state.json.tmp" "$DIR/.preflight_ps.tmp" \
      "$DIR"/.proc_thermal.tmp "$DIR"/.proc_all.tmp 2>/dev/null
# 清理旧版内核模块与 Web 服务文件（若管理器没有删除它们）。
rm -rf "$DIR/kernel" "$DIR/post-fs-data.sh" "$DIR/web_server.sh" "$DIR/webui" 2>/dev/null
