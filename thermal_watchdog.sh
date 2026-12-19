#!/system/bin/sh
# userspace thermal wall watchdog v0.5.0-pre9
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
PREFLIGHT="$DIR/thermal_preflight.sh"
PREFLIGHT_FILE="$DIR/preflight.json"
MANUAL_FILE="$DIR/wall_manual"
WALL_OFF="$DIR/wall_off"
WALL_OFF_USER="$DIR/wall_off_user"
WALL_OFF_REASON="$DIR/wall_off_reason"
RECENT_FILE="$DIR/daemon_recent.log"
LOOP_FILE="$DIR/startup_loop"
NEED_MANUAL=0
RECENT_RESTARTS=0
SAFETY_LOGGED=0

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

need_manual() {
    # 当前会话已由用户手动确认时不再重复降级；wall_off 保持原语义。
    if [ -e "$MANUAL_FILE" ]; then
        NEED_MANUAL=0
        return 0
    fi
    return 1
}

run_preflight() {
    local tmp="$PREFLIGHT_FILE.tmp" out="" safe=0 _try=1
    if [ ! -f "$PREFLIGHT" ]; then
        [ -f "$PREFLIGHT_FILE" ] || : > "$PREFLIGHT_FILE" 2>/dev/null
        return 1
    fi
    # 早期启动/省电模式下 ps、热区扫描可能超过 8 秒；给足时间并在空输出时
    # 重试一次，避免把一次瞬时失败记成“预检失败”并让红米设备一直待手动启用。
    while [ "$_try" -le 2 ]; do
        if command -v timeout >/dev/null 2>&1; then
            out=$(timeout 15 sh "$PREFLIGHT" 2>/dev/null)
        else
            out=$(sh "$PREFLIGHT" 2>/dev/null)
        fi
        case "$out" in
            '{'*) break ;;
        esac
        out=""
        [ "$_try" -lt 2 ] && sleep 1
        _try=$(( _try + 1 ))
    done
    case "$out" in
        *'"safe":1'*) safe=1 ;;
        *) safe=0 ;;
    esac
    if [ -z "$out" ]; then
        out='{"version":"0.5.0-pre9","safe":0,"reason":"preflight_failed"}'
        safe=0
    fi
    if [ -n "$out" ]; then
        printf '%s\n' "$out" > "$tmp" 2>/dev/null && mv -f "$tmp" "$PREFLIGHT_FILE" 2>/dev/null
    fi
    [ "$safe" = 1 ]
}

cleanup() {
    local p=""
    rm -f "$WDPID" 2>/dev/null
    rm -f "$DIR/test_boost" "$DIR/test_wall" 2>/dev/null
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
log_now "watchdog started (v0.5.0-pre9) pid=$$"

# 预检只读 sysfs。未知温区/未知 cooling/已有外部限频时，先放一个墙关闭
# 标记，让守护仍可启动做诊断，但不会在开机阶段写频率；用户可在 WebUI
# 手动确认后移除该标记。
if need_manual; then
    NEED_MANUAL=0
    _pf_safe=1
else
    if run_preflight; then
        NEED_MANUAL=0
        _pf_safe=1
    else
        NEED_MANUAL=1
        _pf_safe=0
    fi
fi

# 旧版本留下的 wall_off 没有原因标记：无法可靠区分“用户主动关闭”和
# “安全模式自动关闭”。采用保守策略：保留关闭状态，按用户关闭处理；
# 如果旧标记确实来自预检安全模式，用户也可以通过顶部徽章手动重新打开。
if [ -e "$WALL_OFF" ] && [ ! -e "$WALL_OFF_REASON" ] && [ ! -e "$WALL_OFF_USER" ]; then
    if [ "$_pf_safe" = 1 ]; then
        : > "$WALL_OFF_USER" 2>/dev/null
        printf 'user\n' > "$WALL_OFF_REASON" 2>/dev/null
        log_now "legacy wall_off preserved as user-disabled"
    else
        printf 'safety\n' > "$WALL_OFF_REASON" 2>/dev/null
    fi
fi

if [ "$_pf_safe" = 1 ]; then
    # 新预检已经安全，且不是用户主动关闭/手动确认过的场景时，自动解除
    # 之前的安全模式关闭标记，避免升级后 Redmi 等设备永远停在安全模式。
    if [ -e "$WALL_OFF" ] && [ ! -e "$WALL_OFF_USER" ] && [ ! -e "$MANUAL_FILE" ]; then
        rm -f "$WALL_OFF" "$WALL_OFF_REASON" 2>/dev/null
        log_now "preflight safe: safety wall_off cleared"
    fi
else
    : > "$WALL_OFF" 2>/dev/null
    if [ ! -e "$WALL_OFF_USER" ]; then
        printf 'safety\n' > "$WALL_OFF_REASON" 2>/dev/null
    fi
    log_now "preflight not safe: manual wall enable required; wall_off set"
fi

_first=1
while [ ! -f "$STOP" ]; do
    if [ ! -d "$DIR" ]; then
        exit 0
    fi
    if [ -e "$DIR/disable" ] || [ -e "$DIR/remove" ]; then
        log_now "module disable/remove marker detected; watchdog exiting"
        exit 0
    fi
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
        # 30 分钟内反复拉起失败时停止自动重启，避免开机循环；保留手动
        # 启动和诊断入口，不修改系统温控。
        _now=$(date +%s 2>/dev/null)
        case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
        _cut=$(( _now - 1800 ))
        : > "$RECENT_FILE.tmp" 2>/dev/null
        if [ -f "$RECENT_FILE" ]; then
            while IFS= read -r _rt; do
                case "$_rt" in ''|*[!0-9]*) continue ;; esac
                [ "$_rt" -ge "$_cut" ] && printf '%s\n' "$_rt" >> "$RECENT_FILE.tmp" 2>/dev/null
            done < "$RECENT_FILE"
            mv -f "$RECENT_FILE.tmp" "$RECENT_FILE" 2>/dev/null
        fi
        RECENT_RESTARTS=$(grep -c '' "$RECENT_FILE" 2>/dev/null)
        case "$RECENT_RESTARTS" in ''|*[!0-9]*) RECENT_RESTARTS=0 ;; esac
        if [ "$RECENT_RESTARTS" -ge 8 ]; then
            log_now "watchdog startup-loop guard: daemon restart disabled (recent=$RECENT_RESTARTS)"
            : > "$LOOP_FILE" 2>/dev/null
            break
        fi
        printf '%s\n' "$_now" >> "$RECENT_FILE" 2>/dev/null
        if [ "$NEED_MANUAL" = 1 ]; then
            : > "$WALL_OFF" 2>/dev/null
        fi
        # 守护进程是常驻服务，不能套 timeout：旧实现会在 5 秒后发送
        # TERM，表现为 daemon 反复被杀、有效上限被“正常结束”误判。
        if command -v nohup >/dev/null 2>&1; then
            nohup sh "$DIR/thermal_daemon.sh" >> "$LOG" 2>&1 &
        else
            sh "$DIR/thermal_daemon.sh" >> "$LOG" 2>&1 &
        fi
        sleep 2
    fi

    # 守护启动后又出现未知预检/外部限制时，继续保持安全模式，避免一次
    # 开机窗口内反复进入控制循环；用户手动启用后才取消 wall_off。
    if [ -e "$WALL_OFF" ] && [ ! -e "$WALL_OFF_USER" ] && [ ! -e "$MANUAL_FILE" ]; then
        NEED_MANUAL=1
        if [ "$SAFETY_LOGGED" = 0 ]; then
            SAFETY_LOGGED=1
            log_now "safety mode active: wall remains disabled until manual enable"
        fi
    fi

    sleep 5
done

log_now "watchdog stopping (stop file)"
exit 0
