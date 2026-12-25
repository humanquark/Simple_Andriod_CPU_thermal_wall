# 用户态安卓温控墙（Userspace_Android_Thermal_Wall）

[English README](README_EN.md) | [简体中文](README.md)

开发者：Deepseek V4.1Flash, humanquark
许可证：GPL-3.0（见 `LICENSE`）

通过用户态读取 CPU 结温、写入各集群 `scaling_max_freq` 来控制温度。模块 id 为
`thermal_wall_95`。正常控温不修改内核 trip、冷却设备、governor、
`scaling_min_freq` 或 vendor 文件；只有在全部集群被外部锁为 `powersave` 且
开启自动修复开关时，才会修复 governor，并在 `scaling_min_freq == scaling_max_freq`
（被锁在固定频率）时把它们恢复到 cpuinfo 范围。

## 功能

- 自动发现 1–4 个 `cpufreq` 集群和 CPU 结温区；已适配 OnePlus/OPPO/realme 骁龙
  平台与 Redmi Note 12 Turbo（SM7475）。
- PID + AIMD 控制：默认三数值间距为“硬墙 − 6℃ = 目标温度，目标 − 6℃ = 满频温度”，
  例如墙 95℃、目标 89℃、83℃ 以下请求满频。硬墙仍按 `WALL_C`。可切换 `legacy`
  线性算法。硬墙带 0.5℃ 回差，避免温度在墙边抖动时频率在最低/最高之间反复跳变。
- 顶部状态徽章开关本模块温控墙。关闭后本模块释放自己的 max 请求并停止调节，
  状态显示“已关闭”；系统自身温控继续生效。
- 高性能模式把本模块对各集群的最大频率请求抬到硬件上限，温度墙仍继续工作。
- 看门狗不会用 `timeout` 包裹常驻守护；守护启动后保持运行，避免 5 秒周期误杀。
- 只在距墙 8℃ 内时把采样间隔自动提速到 100ms（若当前间隔更短则保持）；其他情况
  使用可调的查询间隔（50–2000ms，默认 1000ms）。不再因为主频高就长期 100ms
  轮询，降低游戏等高频场景的开销。
- 温度墙卡片默认只显示一个墙滑块；展开“精细调节”后可分别调整目标温度和满频温度，
  并出现“恢复默认间距”。间距被修改后折叠回单滑块，卡片会变色提示。
- PID 的 P/I/D 增益、目标处基准输出、降频强度、降频时间在“高级设置”中调整，
  每一项都有简短说明；选择旧版线性时 PID 高级设置自动关闭。
- 烤机固定满载 15 秒；中途停止也会保留已有采样并生成结果。自动提速检查使用
  三次采样，区分系统限制与模块自身温控；系统限频时可把测试墙临时降到 70℃。
- 烤机曲线图包含温度、主频、模块墙、内核 trip（只读），并显示当前参数预测。
- 记录上一次守护退出原因（`daemon_exit`），用于区分异常终止与安全模式/正常停止。
- 开机预检已纳入红米系已知温区（`cpu-0-*`、`cpu-1-*`、`cpu_therm*` 等）和已知
  cooling（`thermal-cpufreq-*`、`cpu0/cpu4/cpu7`、`cpu-hotplug*` 等）。红米设备
  识别为已知档案，已有系统限频只记警告，不再误阻断开机启用。
- 预检关键状态连采两次；运行期不覆盖开机快照。只有真正未知的温区或 CPU 限频
  组件才会进入安全模式，未预料项显示在 WebUI 红字折叠区。
- 守护/看门狗会识别 `disable` 和 `remove` 标记：管理器停用模块、或卸载后等待
  重启期间，也会立刻停止控制并释放频率，不需要等重启。
- 安装时若发现旧模块仍在运行、存在待移除标记或残留 `test_wall`，会自动
  停止旧进程、清理临时测试墙、卸载旧内核限频模块并把本模块的 max 请求还回去；
  只处理明确证据，不删除其他模块，也不修改系统 trip/cooling。
- 检测所有 CPU 集群的 `scaling_governor`：如果全部为 `powersave`，WebUI 会明确
  提示 CPU 被外部性能模块（常见于 uperf/Scene 的 powersave 模式）或系统省电模式
  锁在最低频，并提供“恢复到正常 governor”按钮。该操作只改被锁为 powersave 的
  集群，正常 governor 不会被覆盖。
- pre9 默认开启“自动修复 powersave governor”：守护检测到全部集群都是
  `powersave` 时，最多尝试 3 次恢复正常 governor；若 min=max 被锁在固定频率，
  同时恢复到 cpuinfo 的 min/max 范围。安装和卸载路径也会做同样修复，避免卸载后
  仍被锁在最低频。该功能可在 WebUI 关闭（写入 `no_auto_gov` 标记）。
- 0.5.1-pre1：修复 mksh shell 重定向错误无法被 `2>/dev/null` 抑制、进而把
  `can't create scaling_max_freq: Permission denied` 写入 daemon.log 造成刷屏和
  额外 I/O 的问题；写入失败改为 10 秒退避并使用子 shell 重定向抑制错误。
- 0.5.1-pre1：完整预检失败时，对 Xiaomi/Redmi/POCO 与 OPPO/OnePlus/realme 等已知
  目标设备族执行最小只读回退预检，避免直接落入 `preflight_failed` 待手动启用；
  `preflight.stderr` 会保留给诊断。
- 0.5.1-pre1：诊断新增 `/proc/loadavg`、`top`、`dumpsys cpuinfo` 与
  `module process leftovers`，方便排查卸载后持续高占用到底来自哪个进程。
- 0.5.1-alpha.3：诊断区合并为一个折叠面板，一次复制包含设备/预检/状态/温控组件/
  CPU trip/cooling/cpufreq/日志/负载与残留进程；PID 高级参数移入“性能与算法 →
  高级设置”，亮暗主题增加过渡动画，顶栏标题可换行且版本号独立显示，开关开启
  改为主题强调色，烤机自检使用不调用 PID 的独立 wall 模式，图表放大并优化
  坐标/图例，高性能模式每 5 秒重提交一次最高请求，内核 trip 只读取 passive 类型
  并跳过 critical/reset。
- `cpu_therm` 等厂商加权/虚拟温区会优先作为 vendor 回退，不会和明确的
  `cpu-*` 物理温区混用；有物理 CPU 温区时不会被它阻断。
- 内置烤机自检、看门狗、亮/暗主题、诊断数据和组件信息。

## 控制

- 读 CPU 结温区，不读电池、壳温或 GPU。
- PID 基准：满频温度以下请求满频；满频温度到目标从 100% 降到可调的“目标处基准”
  （默认 70%）；目标到硬墙再降到 0%；达到硬墙时立即降到最低，并对正积分做
  7/8 回退。满频温度与目标温度间隔均可调。
- P、D、I 使用 0..1000 千分比例，积分限制在 `[-300, 400]`；低于目标时积分增加
  更快，温度比目标低 0.3℃ 以上时清除旧的负积分。P/I/D 默认值分别为 90/30/40。
- 降频强度按比例缩放温度墙以下的基准回落：35 为默认值，0 更晚/更浅，100 更早/
  更深；硬墙保护不受影响。降频时间默认 250ms，越大 PID 输出变化越平滑、越慢。
  pre8 同时降低默认增益、提高默认基准输出并加宽默认温度间隔，减少“瞬间压到最低、
  500ms 后又弹回最高”的剧烈振荡。
- 每个集群按自己的 `[min, max/ceiling]` 映射，并对齐可用频率表。
- 写 `scaling_max_freq` 失败时（节点被系统/厂商重置为只读）才 `chmod 644` 重试；
  正常写入路径不反复 chmod，避免 pre7 中权限被重置后持续 Permission denied。
- 系统 `cpufreq` cooling、`msm_performance`、`cpu-cluster` 等是独立请求，内核取
  最严格值；本模块不会覆盖它们，系统释放后会回到本模块请求。

## 烤机自检

- 需守护运行、温控墙开启并存在可用集群/温度区。
- 测试开始会临时请求各集群硬件最高上限，并用三次采样检查系统是否允许提速。
- 烤机自检使用独立的测试模式：测试期间守护不调用 PID，只按测试墙做
  “越墙压到 min / 回墙释放”的简单保护，因此 PID 参数不会把测试温度压在墙下。
- 只有三次采样都失败且温度低于满频阈值时，才判定为系统锁频并把测试墙临时降到
  70℃；如果当前温度已进入模块控制区，则标记为模块温控，不误降墙。如果所有
  governor 都是 `powersave`，直接标记为 governor 锁死，**不把测试墙降到 70℃**，
  结果提示用户检查 uperf/Scene 或省电模式。
- 满载固定观察 15 秒，可随时手动停止；**不因温度自动停载**。中途停止也会保留
  已采样数据，生成 `incomplete` 结果。
- 结果区分控制响应、温度回墙、频率释放：
  - `pass`：15 秒内越墙后 500ms 内所有集群有效 max 降到 min、带载 500ms 内回墙、
    回墙后频率释放，且结束时温度低于墙；或峰值未越墙且在墙下 5℃ 内；
  - `warn`：控制生效但回墙慢、结束时仍在墙上，或温度已回墙但频率未释放；
  - `fail`：越墙后 500ms 内没有把全部集群压到最低，或守护退出；
  - `inconclusive`：负载不足；`incomplete`：用户中断；`error`/`cancelled`：前置
    条件不满足或准备阶段被停止。
- 结果写入 `test.json`，实时状态写入 `test.status`。两者都包含采样序列
  `[t_ms, 温度℃, 主频kHz, 墙值℃, 内核trip℃, 负载0/1]`，以及 `original_wall`、
  `test_wall`、`sample_count`、`complete`、`interrupted`、`freq_release_ms` 等字段。

## WebUI

- 顶部状态徽章：开关本模块温控墙；已改为明显的胶囊按键样式。用户主动关闭与
  “预检安全模式关闭”分开记录，关闭后不会误显示“未预料的温控逻辑”。
- 开机预检提示：显示 `preflight.json` 的阻断原因；确认后点击顶部状态徽章手动启用。
- 预检红字折叠区：逐项列出未预料的温区、温控组件、限频逻辑和警告。
- 集群卡片：显示各集群当前频率、有效上限和请求上限；有效上限低于请求时给出提示。
- 高性能模式、PID/线性算法切换（居中加宽）、70–105℃ 温度墙滑块。
- 温度查询频率：滑块 + 毫秒输入框（50–2000ms），数值越小查询越频繁。
- 温度墙卡片默认折叠为一个滑块；展开“精细调节”后分别调整目标温度和满频温度，
  修改间距后出现恢复默认按钮，折叠时卡片变色。PID 高级设置紧挨算法切换，
  选择线性时自动关闭。
- “高级设置”可调整 P/I/D 增益、目标处基准、降频强度（0–100）和降频时间
  （0–2000ms），每项带一句说明，支持恢复默认。
- 烤机自检：开始/停止、实时温度、15 秒进度、结果和复制报告。
- 烤机曲线图：时间轴温度/主频、模块温度墙、内核 trip（只读）、当前参数预测曲线。
  调整墙、目标、增益、强度或时间会联动曲线。
- “CPU 温区”“温控组件与参数”“诊断数据”按需展开。
- 单条“诊断数据”包含预检、状态、温控组件、全部 CPU 温区 trip、cooling、
  设备/系统属性、关键频率竞争观测、启动循环保护和最近守护日志。
- 诊断标题使用通用名称；只有检测到小米/红米/POCO 时才出现厂商标签，并额外包含
  `mi_thermal_interface`/`msm_performance`/`mi_schedule` 等模块参数。
- 右上角切换亮/暗主题；背景装饰保持原有配色和径向光晕，改为缓慢动态漂移。

## 系统限制与冲突

- 本模块只维护自己的 max 请求。系统 `cpufreq-cpu*`、`cpu-cluster*` cooling、
  `msm_performance`、`perfservice` 的请求会让有效上限低于本模块请求；这是系统
  QoS/min，不是写入失败。高性能模式也不能绕过这些限制。
- `perfservice` 抬高 `scaling_min_freq` 时，max 会被内核夹到 min；本模块不会把
  夹取后的值写回。
- 模块不触碰系统 105℃ 安全墙。
- 第三方调校程序如果直接写同一个 `scaling_max_freq` 节点，会与本模块争用；建议只保留
  一个温控/调校类模块。
- 不建议同时使用会覆盖同一频率节点的其他性能模块。

## 安装

1. 在 KernelSU/SukiSU 管理器中安装模块，然后重启。
2. 打开 KernelSU/SukiSU 管理器中的 WebUI。
3. 若 WebUI 显示“需要手动启用”，先展开诊断并把单条报告发给开发者；确认后点顶部
   状态徽章打开温控墙，再调整设置或运行烤机自检。

## 文件

| 文件 | 说明 |
|---|---|
| `config` | `WALL_C`（默认 95，70–105）、`RELEASE_C`（默认 85）、`INTERVAL_MS`（默认 1000，50–2000）、`MARGIN_C`（默认 6，1–10）、`KNEE_MARGIN_C`（默认 6，1–20）、`STRENGTH`（默认 35，0–100）、`TIME_MS`（默认 250，0–2000）、`KP`/`KI`/`KD`（默认 90/30/40）、`FLOOR`（默认 700，0–1000） |
| `algo` | `pid` 或 `legacy` |
| `boost` | 存在即高性能模式 |
| `unlock` | 兼容旧版，启动时迁移为 `boost` |
| `wall_off` | 存在即本模块温控墙关闭；`wall_off_user` 表示用户主动关闭，`wall_off_reason` 记录 user/safety |
| `ceilings` | `SILVER_CEIL`/`PRIME_CEIL`，更多集群用 `CLUSTER2_CEIL`… |
| `device.info` | SoC 和机型信息 |
| `zones.list`、`zones.kind` | CPU 温区缓存 |
| `state.json` | 最近一次状态快照 |
| `daemon.log`、`test.log` | 守护/看门狗日志、烤机日志 |
| `test.json`、`test.status` | 上次/当前烤机结果（含曲线采样） |
| `test_boost`、`test_wall` | 烤机期间的临时提速/降墙标记；测试结束或异常退出后自动清理 |
| `preflight.json` | 开机只读预检快照；`preflight-live.json` 仅用于运行期查看，不会覆盖开机快照 |
| `wall_manual` | 用户已手动确认启用，后续开机不再重复降级 |
| `daemon_recent.log` | 30 分钟内守护启动记录，用于启动循环保护 |
| `startup_loop` | 看门狗检测到反复启动失败后留下的保护标记 |

## 兼容性

支持 OnePlus、OPPO、realme 的骁龙 8 Gen1 及以上平台，以及 Redmi Note 12 Turbo
（SM7475）等红米系设备，按 SoC 自动发现集群和温区，不按机型写死。当前覆盖
骁龙 7+ Gen2、8 Gen1、8+ Gen1、8 Gen2、8s Gen3、8 Gen3、8s Gen4、8 Elite、
8 Gen5、8 Elite Gen5；平台与常见机型对照见
[docs/supported-devices.md](docs/supported-devices.md)。

小米、红米、POCO 的 HyperOS/MIUI 设备从 pre7 起识别为已知设备族：`cpu-0-*`、
`cpu-1-*` 等物理温区和 `thermal-cpufreq-*`、`cpu0/cpu4/cpu7`、`cpu-hotplug*`
等 cooling 都纳入已知范围，已有系统限频只记警告，开机预检可以正常通过。
`mi_thermald`、Joyose、msm_performance 等外部限制只作为诊断信息，不被本模块
覆盖。真正未知的温区命名或 CPU 限频组件仍会进入安全模式，等待用户确认。

`thermal_lib.sh` 会按 `cpufreq/policy*` 发现集群，按 `cpu-*`、`cpu_*`、`cpuN*`、
`mtktscpu*` 等发现 CPU 温区；没有 CPU 专区时会尝试 `cpuss/soc/apc` 回退，并在
诊断中标记 `sensor_kind=fallback`。已确认的设备族允许已知的 vendor/SoC 回退
并给出警告；未知虚拟/厂商命名会先保持墙关闭并提示查看诊断。WebUI、烤机、
卸载都按发现的集群工作。

真机运行验证以 OnePlus Ace 6（SM8750）为主；其他平台使用 OPPO 源码接口核对和
模拟 sysfs 验证，实际机型仍可能受系统调度或温控策略影响。

## GitHub

https://github.com/humanquark/Userspace_Android_Thermal_Wall

## 卸载

运行 `uninstall.sh`，或由管理器卸载模块。会停止看门狗、守护、自检和满载进程
（包括旧版本路径下的同名进程）；**无论 `wall_off` / 安全模式标记是否存在**，
都会把所有 `cpufreq` policy 的 `scaling_max_freq` 恢复到 `cpuinfo_max_freq`
并恢复 0444，随后清理状态、日志、测试、boost、wall_off、算法、配置、预检和
启动循环记录。还会卸载旧版 4.0.0 可能仍在运行的 `thermal_wall.ko`（它使用
freq_qos，旧卸载脚本没有 rmmod），并删除旧 `post-fs-data.sh`、`kernel/`、
`web_server.sh` 等遗留文件。系统自身 cooling 等更低上限仍由内核保留，不会被抬高。
如果卸载时全部集群 governor 都是 `powersave`，`uninstall.sh` 也会先恢复到可用
governor，并在 min=max 被锁定时恢复 min/max，避免模块移除后仍停在最低频。

管理器“卸载”通常先写 `remove` 标记、下次重启才真正删除目录。pre8/pre9 的守护和
看门狗会检查 `disable` / `remove`，看到标记就立即停止自身控制、释放 max 并清理
临时测试墙，因此不会出现“点了卸载但温度墙还停在 70℃”的情况。`uninstall.sh`
即使没有被立即执行，也会在模块真正移除时补齐清理。

## 已知限制

- 真机验证以 Ace 6 / SM8750 为主；其他机型可能存在不同的传感器命名、cooling
  行为或 vendor 干预。
- 曲线图的“预测”是基于当前烤机采样拟合的简化热模型与 PID 公式估算，不是厂商
  热模型；用于比较参数方向，不代表精确温度。
- 温度读数是 CPU 结温，不是电池/壳温。
- 高性能模式不能覆盖系统 cooling/msm_performance，也不能绕过系统安全墙。
- 控制目标是墙下一档，高温稳定时 PID 会把频率压到刚好维持目标的水平。
