#!/system/bin/sh
# userspace thermal wall uninstall v0.5.0-pre5
# 停止看门狗/守护，把所有已发现集群的 scaling_max_freq 恢复到 cpuinfo_max，
# 并把 sysfs 权限恢复为 0444（与系统默认一致）。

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
        sleep 1
        i=$(( i + 1 ))
    done
    return 1
}

# 1) 停看门狗（stop + TERM），它的退出清理会杀 daemon
: > "$STOP" 2>/dev/null
kill_pidfile "$WDPID" "thermal_watchdog.sh"
kill_pidfile "$PIDFILE" "thermal_daemon.sh"
pkill -f "$DIR/thermal_watchdog.sh" 2>/dev/null
sleep 1
pkill -f "$DIR/thermal_daemon.sh" 2>/dev/null
pkill -f "$DIR/web_server.sh" 2>/dev/null
pkill -f "$DIR/thermal_test.sh" 2>/dev/null
pkill -f "thermal_wall_stress" 2>/dev/null
sleep 1
pkill -9 -f "$DIR/thermal_watchdog.sh" 2>/dev/null
pkill -9 -f "$DIR/thermal_daemon.sh" 2>/dev/null
pkill -9 -f "$DIR/web_server.sh" 2>/dev/null
pkill -9 -f "$DIR/thermal_test.sh" 2>/dev/null
pkill -9 -f "thermal_wall_stress" 2>/dev/null

# 等 daemon 真正退出，避免它在我们恢复频率后又写一次
wait_gone "$DIR/thermal_daemon.sh" || true

# 2) 只在本模块开启时恢复频率；安全模式/墙关闭时不反抬系统已有上限。
if [ ! -e "$DIR/wall_off" ]; then
    tw_discover_clusters
    tw_validate_clusters
    _i=0
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_node=\$CL_NODE_$_i"
        eval "_f=\$CL_MAX_$_i"
        if [ -e "$_node/scaling_max_freq" ] && is_uint "$_f" && [ "$_f" -gt 0 ]; then
            chmod 644 "$_node/scaling_max_freq" 2>/dev/null
            echo "$_f" > "$_node/scaling_max_freq" 2>/dev/null
            chmod 444 "$_node/scaling_max_freq" 2>/dev/null
        fi
        _i=$(( _i + 1 ))
    done
fi

# 3) 清理状态（包括自检、boost/墙开关/算法/缓存）
rm -f "$PIDFILE" "$WDPID" "$STOP" "$DIR/state.json" "$DIR/daemon.log" \
      "$DIR/test.json" "$DIR/test.status" "$DIR/test.pid" "$DIR/test_load.pid" "$DIR/test.log" \
      "$DIR/unlock" "$DIR/boost" "$DIR/wall_off" "$DIR/algo" "$DIR/device.info" \
      "$DIR/zones.list" "$DIR/zones.kind" "$DIR/wake" "$DIR/test_boost" "$DIR/test_wall" "$DIR/.v045" \
      "$DIR/preflight.json" "$DIR/wall_manual" "$DIR/startup_loop" "$DIR/daemon_recent.log" "$DIR/daemon_exit" 2>/dev/null
