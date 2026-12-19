#!/system/bin/sh
# KernelSU / SukiSU 安装脚本
ui_print ""
ui_print "  ╔════════════════════════════════════════╗"
ui_print "  ║    用户态 CPU 温控墙 (Simple_Andriod_CPU_thermal_wall)     ║"
ui_print "  ║   v0.5.1-pre2 PID 温控 + KSU WebUI          ║"
ui_print "  ╚════════════════════════════════════════╝"
ui_print ""
ui_print "  - 机制: 用户态读 CPU 结温 + 写各集群 scaling_max_freq"
ui_print "  - 所有 Android 设备可安全安装；未识别温控逻辑时默认不启用温控墙"
ui_print "  - 已验证/适配 OnePlus/OPPO/realme 骁龙 8 Gen1 及以上平台"
ui_print "  - 自动发现 1-4 个 CPU 集群与 CPU 结温区（含 Redmi Note 12 Turbo / SM7475）"
ui_print "  - 新 PID·AIMD：平滑默认参数与硬墙回差；近墙 100ms 采样；自动修复被外部锁死的 powersave governor"
ui_print "  - WebUI 可调 PID 高级参数、查询频率和降频强度/时间"
ui_print "  - 顶部状态徽章可关闭本模块温控墙；高性能模式只抬上限、墙继续生效"
ui_print "  - 系统 cooling 等独立上限由内核叠加，不会被覆盖"
ui_print "  - 烤机固定 15 秒，可中断保留结果；自动提速多重采样，曲线图与 PID 参数联动"
ui_print "  - 红米系已知温区/组件开机可正常通过预检；未知逻辑仍需 WebUI 手动确认"
ui_print "  - 预检失败时对已知目标设备做只读回退；写入失败退避并抑制日志刷屏"
ui_print "  - 卸载/关闭/停用/待移除标记都会立即释放频率；安装时自动修复旧版残留"
ui_print "  - 守护由看门狗看护，异常退出自动重启"
ui_print "  - WebUI: 在模块页点 WebUI 打开"
ui_print ""
ui_print "  ! 如装有 thermal_restore_16 请先卸载（会卡第二屏）"
ui_print "  ! 建议先停用其它 CPU 调校/超频类模块或 App 再对比效果"
ui_print "  ! 安装不会强制启用温控墙；不兼容或未知设备会保留系统默认温控"
ui_print ""
if [ -d "$MODPATH" ]; then
  # 清理旧版本（例如 4.0.0 的 thermal_wall.ko / post-fs-data.sh / web_server.sh）
  # 遗留文件，避免升级后旧内核限频模块继续被加载。
  rm -rf "$MODPATH/kernel" "$MODPATH/post-fs-data.sh" "$MODPATH/web_server.sh" \
         "$MODPATH/webui" 2>/dev/null

  # 自动修复旧版本卸载不干净：旧版在“卸载”时只会被管理器打上 remove 标记，
  # 或者旧守护/烤机进程仍在运行、留下 test_wall=70。只在发现明确证据时修复，
  # 不动其他模块，也不碰系统 trip/cooling。
  MODID=$(sed -n 's/^id=//p' "$MODPATH/module.prop" 2>/dev/null | head -n 1)
  [ -n "$MODID" ] || MODID=thermal_wall_95
  LIVE="/data/adb/modules/$MODID"
  _repair=0
  if [ -e "$LIVE/remove" ] || [ -e "$LIVE/test_wall" ] || [ -e "$LIVE/test_boost" ] || \
     [ -e "$LIVE/kernel" ] || [ -e "$LIVE/post-fs-data.sh" ] || \
     [ -e "$MODPATH/test_wall" ] || [ -e "$MODPATH/test_boost" ]; then
    _repair=1
  fi
  if ps -A -o ARGS 2>/dev/null | grep -E 'thermal_daemon\.sh|thermal_watchdog\.sh|thermal_test\.sh|thermal_wall_stress' | grep -v grep >/dev/null 2>&1; then
    _repair=1
  fi
  if [ "$_repair" = 1 ]; then
    ui_print "  - 发现旧版残留，正在停止旧进程并释放频率..."
    [ -d "$LIVE" ] && : > "$LIVE/stop" 2>/dev/null
    pkill -f 'thermal_watchdog\.sh' 2>/dev/null
    pkill -f 'thermal_daemon\.sh' 2>/dev/null
    pkill -f 'thermal_test\.sh' 2>/dev/null
    pkill -f 'thermal_wall_stress' 2>/dev/null
    sleep 1
    pkill -9 -f 'thermal_watchdog\.sh' 2>/dev/null
    pkill -9 -f 'thermal_daemon\.sh' 2>/dev/null
    pkill -9 -f 'thermal_test\.sh' 2>/dev/null
    pkill -9 -f 'thermal_wall_stress' 2>/dev/null
    if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
      command -v rmmod >/dev/null 2>&1 && rmmod thermal_wall 2>/dev/null
      [ -d /sys/module/thermal_wall ] && /system/bin/rmmod thermal_wall 2>/dev/null
      ui_print "  - 已卸载旧版内核限频模块 thermal_wall.ko"
    fi
    rm -f "$LIVE/test_wall" "$LIVE/test_boost" "$MODPATH/test_wall" "$MODPATH/test_boost" 2>/dev/null
    rm -rf "$LIVE/kernel" "$LIVE/post-fs-data.sh" "$LIVE/web_server.sh" "$LIVE/webui" 2>/dev/null
    SYS=${TW_SYS:-/sys}
    if [ -f "$MODPATH/thermal_lib.sh" ]; then
      . "$MODPATH/thermal_lib.sh"
      tw_discover_clusters
      tw_validate_clusters
      if tw_all_powersave; then
        tw_repair_governor
      fi
      tw_release_all_max
    fi
    ui_print "  - 已释放旧版本留下的 scaling_max 请求"
  fi
  if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
    command -v rmmod >/dev/null 2>&1 && rmmod thermal_wall 2>/dev/null
    [ -d /sys/module/thermal_wall ] && /system/bin/rmmod thermal_wall 2>/dev/null
    ui_print "  - 已尝试卸载旧版内核限频模块 thermal_wall.ko"
  fi
  chmod 0755 "$MODPATH/thermal_daemon.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_watchdog.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_ctl.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_test.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_preflight.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_lib.sh" 2>/dev/null
  chmod 0755 "$MODPATH/service.sh" 2>/dev/null
  chmod 0755 "$MODPATH/uninstall.sh" 2>/dev/null
fi
ui_print "  ✓ 安装完成，重启后生效"
ui_print "  · 开发者: Deepseek V4.1Flash, humanquark"
ui_print "  ✓ 打开管理器 → 模块 → WebUI"
ui_print ""
