#!/system/bin/sh
# KernelSU / SukiSU 安装脚本
ui_print ""
ui_print "  ╔════════════════════════════════════════╗"
ui_print "  ║    用户态 CPU 温控墙 (Simple_Andriod_CPU_thermal_wall)     ║"
ui_print "  ║   v0.5.0-pre4 PID 温控 + KSU WebUI          ║"
ui_print "  ╚════════════════════════════════════════╝"
ui_print ""
ui_print "  - 机制: 用户态读 CPU 结温 + 写各集群 scaling_max_freq"
ui_print "  - 所有 Android 设备可安全安装；未识别温控逻辑时默认不启用温控墙"
ui_print "  - 已验证/适配 OnePlus/OPPO/realme 骁龙 8 Gen1 及以上平台"
ui_print "  - 自动发现 1-4 个 CPU 集群与 CPU 结温区（含 8 Gen3 的 4 集群）"
ui_print "  - 新 PID·AIMD：减少频率回落、加快回升；近墙/高频 100ms 采样"
ui_print "  - WebUI 可调 PID 高级参数、查询频率和降频强度/时间"
ui_print "  - 顶部状态徽章可关闭本模块温控墙；高性能模式只抬上限、墙继续生效"
ui_print "  - 系统 cooling 等独立上限由内核叠加，不会被覆盖"
ui_print "  - 烤机自动提速/临时降墙，曲线图与 PID 参数联动 / 亮暗主题 / 诊断"
ui_print "  - 未知温控逻辑或 CPU 温区时开机不自动写频率，需在 WebUI 手动确认启用"
ui_print "  - 守护由看门狗看护，异常退出自动重启"
ui_print "  - WebUI: 在模块页点 WebUI 打开"
ui_print ""
ui_print "  ! 如装有 thermal_restore_16 请先卸载（会卡第二屏）"
ui_print "  ! 建议先停用其它 CPU 调校/超频类模块或 App 再对比效果"
ui_print "  ! 安装不会强制启用温控墙；不兼容或未知设备会保留系统默认温控"
ui_print ""
if [ -d "$MODPATH" ]; then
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
