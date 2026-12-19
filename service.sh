#!/system/bin/sh
# thermal_wall service v4.2.0 — 开机启动看门狗（WebUI 由管理器打开，无 HTTP 服务）

PATH=/system/bin:/system/xbin:/vendor/bin:/odm/bin:$PATH
export PATH

case "$0" in
  /*) MODDIR=${0%/*} ;;
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || MODDIR=$(pwd) ;;
  *) MODDIR=$(pwd) ;;
esac
DIR="$MODDIR"
LOG="$DIR/daemon.log"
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

log_now() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null
}

mkdir -p "$DIR" 2>/dev/null

log_now "service.sh starting"

# 1) 通知旧看门狗退出（其退出清理会顺带停掉旧守护），并精准按 PID 停旧实例
: > "$STOP" 2>/dev/null
kill_pidfile "$WDPID" "thermal_watchdog.sh"
kill_pidfile "$PIDFILE" "thermal_daemon.sh"

# 2) 按完整路径兜底清理旧版本遗留进程（4.0.0 的 web_server 等）
pkill -f "$DIR/thermal_watchdog.sh" 2>/dev/null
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
sleep 1

# 3) 清理旧版本遗留文件/pid/测试快照，避免误判
rm -f "$PIDFILE" "$WDPID" "$STOP" "$DIR/web_server.sh" "$DIR/web_server.pid" "$DIR/status.json" \
      "$DIR/test.json" "$DIR/test.status" "$DIR/test.pid" "$DIR/test_load.pid" "$DIR/test.log" 2>/dev/null

# 4) 启动看门狗，由它拉起并看护 daemon
if command -v nohup >/dev/null 2>&1; then
    nohup sh "$DIR/thermal_watchdog.sh" >> "$LOG" 2>&1 &
else
    sh "$DIR/thermal_watchdog.sh" >> "$LOG" 2>&1 &
fi
sleep 2

_w=""
[ -f "$WDPID" ] && IFS= read -r _w < "$WDPID" 2>/dev/null
if alive_as "$_w" "thermal_watchdog.sh"; then
    _d=""
    [ -f "$PIDFILE" ] && IFS= read -r _d < "$PIDFILE" 2>/dev/null
    if alive_as "$_d" "thermal_daemon.sh"; then
        log_now "service.sh ok: watchdog=$_w daemon=$_d"
    else
        log_now "service.sh warning: watchdog=$_w started, daemon not up yet"
    fi
else
    log_now "service.sh ERROR: watchdog failed to start"
fi
