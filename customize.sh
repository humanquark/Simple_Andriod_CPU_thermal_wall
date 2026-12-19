#!/system/bin/sh
# KernelSU / SukiSU 安装脚本
ui_print ""
ui_print "  ╔════════════════════════════════════════╗"
ui_print "  ║   CPU 温控墙 95℃  ·  OnePlus Ace 6     ║"
ui_print "  ║   v4.1.1  userspace 温控 + KSU WebUI    ║"
ui_print "  ╚════════════════════════════════════════╝"
ui_print ""
ui_print "  - 机制: 用户态读 cpu-* 结温 + 写 scaling_max_freq"
ui_print "  - 墙值: 95℃ 满限 / 85℃ 全释放，线性渐变"
ui_print "  - 系统 cooling 等独立上限由内核叠加，不会被覆盖"
ui_print "  - 守护由看门狗看护，异常退出自动重启"
ui_print "  - WebUI: 在模块页点 WebUI 打开"
ui_print ""
ui_print "  ! 如装有 thermal_restore_16 请先卸载（会卡第二屏）"
ui_print "  ! 建议先停用其它 CPU 调校/超频类模块或 App 再对比效果"
ui_print ""
if [ -d "$MODPATH" ]; then
  chmod 0755 "$MODPATH/thermal_daemon.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_watchdog.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_ctl.sh" 2>/dev/null
  chmod 0755 "$MODPATH/service.sh" 2>/dev/null
  chmod 0755 "$MODPATH/uninstall.sh" 2>/dev/null
fi
ui_print "  ✓ 安装完成，重启后生效"
ui_print "  ✓ 打开管理器 → 模块 → WebUI"
ui_print ""
