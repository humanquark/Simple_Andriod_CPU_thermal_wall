#!/system/bin/sh
# userspace thermal wall watchdog v0.5.0-pre2
# 看护 thermal_daemon.sh：守护退出/被杀后自动重启。

PATH=/system/bin:/system/xbin:/vendor/bin:/odm/bin:$PATH
export PATH

case "$0" in
  /*) MODDIR=${0%/*} ;;
  */*) MODDIR=$(cd "${0%/*}" 2>/dev/null && pwd) || MODDIR=$(pwd) ;;
  *) MODDIR=$(pwd) ;;
esac
DIR="$MODDIR"
PIDFILE="$DIR/daemon.pid"
WDPID="$DIR/watchdog.pid"
STOP="$DIR/stop"
LOG="$DIR/daemon.log"

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

daemon_alive() {
    local p="$1"
    is_uint "$p" || return 1
    kill -0 "$p" 2>/dev/null || return 1
    grep -aq -- "thermal_daemon.sh" "/proc/$p/cmdline" 2>/dev/null
}

log_now() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null
}

cleanup() {
    local p=""
    rm -f "$WDPID" 2>/dev/null
    if [ -f "$PIDFILE" ]; then
        IFS= read -r p < "$PIDFILE" 2>/dev/null
        if daemon_alive "$p"; then
            kill "$p" 2>/dev/null
            sleep 1
            daemon_alive "$p" && kill -9 "$p" 2>/dev/null
        fi
    fi
    rm -f "$PIDFILE" 2>/dev/null
}

mkdir -p "$DIR" 2>/dev/null

# 避免重复 watchdog
if [ -f "$WDPID" ]; then
    _old=""
    IFS= read -r _old < "$WDPID" 2>/dev/null
    if is_uint "$_old" && [ "$_old" != "$$" ] && kill -0 "$_old" 2>/dev/null && \
       grep -aq -- "thermal_watchdog.sh" "/proc/$_old/cmdline" 2>/dev/null; then
        log_now "another watchdog is running (pid $_old), exit"
        exit 0
    fi
fi

trap 'cleanup' EXIT
trap 'exit 0' TERM INT HUP

echo $$ > "$WDPID" 2>/dev/null
log_now "watchdog started (v0.5.0-pre2) pid=$$"

_first=1
while [ ! -f "$STOP" ]; do
    _alive=0
    if [ -f "$PIDFILE" ]; then
        _p=""
        IFS= read -r _p < "$PIDFILE" 2>/dev/null
        if daemon_alive "$_p"; then
            _alive=1
        fi
    fi

    if [ "$_alive" = 0 ]; then
        if [ "$_first" = 0 ]; then
            log_now "daemon not running, restarting"
        else
            log_now "starting daemon"
            _first=0
        fi
        sh "$DIR/thermal_daemon.sh" >> "$LOG" 2>&1 &
        sleep 2
    fi

    sleep 5
done

log_now "watchdog stopping (stop file)"
exit 0
