#!/system/bin/sh
# userspace thermal wall service v0.5.0-pre7 — 开机启动看门狗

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

# 0) 清理旧版本遗留：4.0.0 曾通过 post-fs-data.sh 加载 thermal_wall.ko，
# 它的旧 uninstall 不卸载内核模块，导致卸载后频率仍被 QoS 限制。
rm -rf "$DIR/kernel" "$DIR/post-fs-data.sh" "$DIR/web_server.sh" "$DIR/webui" 2>/dev/null
if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
    log_now "legacy kernel module thermal_wall loaded; unloading"
    command -v rmmod >/dev/null 2>&1 && rmmod thermal_wall 2>/dev/null
    if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
        /system/bin/rmmod thermal_wall 2>/dev/null
    fi
    if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
        log_now "WARN: legacy thermal_wall kernel module still loaded; reboot may be required"
    fi
fi

# 1) 通知旧看门狗退出（其退出清理会顺带停掉旧守护），并精准按 PID 停旧实例
: > "$STOP" 2>/dev/null
kill_pidfile "$WDPID" "thermal_watchdog.sh"
kill_pidfile "$PIDFILE" "thermal_daemon.sh"

# 2) 按完整路径兜底清理旧版本遗留进程（v0.4.0 的 web_server 等）
pkill -f "$DIR/thermal_watchdog.sh" 2>/dev/null
pkill -f "$DIR/thermal_daemon.sh" 2>/dev/null
pkill -f "thermal_watchdog.sh" 2>/dev/null
pkill -f "thermal_daemon.sh" 2>/dev/null
pkill -f "$DIR/web_server.sh" 2>/dev/null
pkill -f "web_server.sh" 2>/dev/null
pkill -f "$DIR/thermal_test.sh" 2>/dev/null
pkill -f "thermal_test.sh" 2>/dev/null
pkill -f "thermal_wall_stress" 2>/dev/null
sleep 1
pkill -9 -f "$DIR/thermal_watchdog.sh" 2>/dev/null
pkill -9 -f "$DIR/thermal_daemon.sh" 2>/dev/null
pkill -9 -f "thermal_watchdog.sh" 2>/dev/null
pkill -9 -f "thermal_daemon.sh" 2>/dev/null
pkill -9 -f "$DIR/web_server.sh" 2>/dev/null
pkill -9 -f "web_server.sh" 2>/dev/null
pkill -9 -f "$DIR/thermal_test.sh" 2>/dev/null
pkill -9 -f "thermal_test.sh" 2>/dev/null
pkill -9 -f "thermal_wall_stress" 2>/dev/null
sleep 1

# 3) 清理旧版本遗留文件/pid/测试快照，避免误判
rm -f "$PIDFILE" "$WDPID" "$STOP" "$DIR/web_server.sh" "$DIR/web_server.pid" "$DIR/status.json" \
      "$DIR/test.json" "$DIR/test.status" "$DIR/test.pid" "$DIR/test_load.pid" "$DIR/test.log" \
      "$DIR/zones.list" "$DIR/zones.kind" "$DIR/wake" "$DIR/test_boost" "$DIR/test_wall" \
      "$DIR/daemon_recent.log" "$DIR/startup_loop" "$DIR/daemon_exit" \
      "$DIR/preflight.json.tmp" "$DIR/preflight-live.json.tmp" "$DIR/.preflight_ps.tmp" \
      "$DIR/.proc_thermal.tmp" "$DIR/.proc_all.tmp" 2>/dev/null

# v0.4.2 的 unlock 是“暂停温控墙”；v0.4.5 改为“高性能模式，墙继续生效”。
# 升级后保留开关状态，但含义按 v0.4.5 执行。
if [ -e "$DIR/unlock" ]; then
    : > "$DIR/boost" 2>/dev/null
    rm -f "$DIR/unlock" 2>/dev/null
fi

# v0.4.5 把默认目标余量从 2℃收紧到 1℃（目标=墙-1），以解决“频率落过低”。
# 只对尚未标记为 v0.4.5 的旧配置且 MARGIN_C 恰为旧默认 2 时迁移一次；
# 用户后续手动改过则不再自动改。只替换 MARGIN_C 这一行，保留其余配置。
if [ ! -f "$DIR/.v045" ]; then
    if [ -f "$DIR/config" ]; then
        _old_m=$(sed -n 's/^MARGIN_C=//p' "$DIR/config" 2>/dev/null | head -n 1)
        if [ "$_old_m" = "2" ]; then
            while IFS='=' read -r _k _v; do
                [ -n "$_k" ] || continue
                [ "$_k" = "MARGIN_C" ] && _v=1
                printf '%s=%s\n' "$_k" "$_v"
            done < "$DIR/config" > "$DIR/config.tmp" 2>/dev/null && \
                mv -f "$DIR/config.tmp" "$DIR/config" 2>/dev/null && \
                log_now "config migrated: MARGIN_C 2 -> 1 (v0.4.5 default)"
        fi
    fi
    : > "$DIR/.v045" 2>/dev/null
fi

# v0.5.0-pre7：三数值间距改为 墙-5 / 目标-5 满频。旧配置缺 KNEE_MARGIN_C 时
# 补上；旧默认 MARGIN_C=1 迁移为 5，其它用户自定义值保留。
if [ ! -f "$DIR/.v0507" ]; then
    if [ -f "$DIR/config" ]; then
        _old_m=$(sed -n 's/^MARGIN_C=//p' "$DIR/config" 2>/dev/null | head -n 1)
        _has_knee=$(grep -c '^KNEE_MARGIN_C=' "$DIR/config" 2>/dev/null)
        case "$_has_knee" in ''|*[!0-9]*) _has_knee=0 ;; esac
        if [ "$_has_knee" -eq 0 ] || [ "$_old_m" = "1" ]; then
            while IFS='=' read -r _k _v; do
                [ -n "$_k" ] || continue
                if [ "$_k" = "MARGIN_C" ] && [ "$_old_m" = "1" ]; then _v=5; fi
                printf '%s=%s\n' "$_k" "$_v"
            done < "$DIR/config" > "$DIR/config.tmp" 2>/dev/null
            if [ "$_has_knee" -eq 0 ]; then
                printf 'KNEE_MARGIN_C=5\n' >> "$DIR/config.tmp" 2>/dev/null
            fi
            mv -f "$DIR/config.tmp" "$DIR/config" 2>/dev/null
            log_now "config migrated for pre7 temperature spacing"
        fi
    fi
    : > "$DIR/.v0507" 2>/dev/null
fi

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
