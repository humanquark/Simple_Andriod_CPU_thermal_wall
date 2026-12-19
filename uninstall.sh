#!/system/bin/sh
# thermal_wall uninstall v4.2.0
# 停止看门狗/守护，恢复 scaling_max_freq 到 ceiling（默认 cpuinfo_max），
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
CEIL_FILE="$DIR/ceilings"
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

# 2) 恢复频率上限
SILVER_CEIL=""
PRIME_CEIL=""
if [ -f "$CEIL_FILE" ]; then
    while IFS='=' read -r k v; do
        case "$k" in
            SILVER_CEIL) if is_uint "$v"; then SILVER_CEIL=$v; fi ;;
            PRIME_CEIL) if is_uint "$v"; then PRIME_CEIL=$v; fi ;;
        esac
    done < "$CEIL_FILE"
fi
if [ -z "$SILVER_CEIL" ]; then
    IFS= read -r SILVER_CEIL < "$SYS/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq" 2>/dev/null
fi
if [ -z "$PRIME_CEIL" ]; then
    IFS= read -r PRIME_CEIL < "$SYS/devices/system/cpu/cpu6/cpufreq/cpuinfo_max_freq" 2>/dev/null
fi
is_uint "$SILVER_CEIL" || SILVER_CEIL=3532800
is_uint "$PRIME_CEIL" || PRIME_CEIL=4320000

for c in 0 6; do
    if [ "$c" = 0 ]; then _f=$SILVER_CEIL; else _f=$PRIME_CEIL; fi
    _node="$SYS/devices/system/cpu/cpu$c/cpufreq/scaling_max_freq"
    [ -e "$_node" ] || continue
    chmod 644 "$_node" 2>/dev/null
    echo "$_f" > "$_node" 2>/dev/null
    chmod 444 "$_node" 2>/dev/null
done

# 3) 清理状态（包括自检、解锁/算法设置）
rm -f "$PIDFILE" "$WDPID" "$STOP" "$DIR/state.json" "$DIR/daemon.log" \
      "$DIR/test.json" "$DIR/test.status" "$DIR/test.pid" "$DIR/test_load.pid" "$DIR/test.log" \
      "$DIR/unlock" "$DIR/algo" 2>/dev/null
