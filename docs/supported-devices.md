# 支持的平台与机型

本项目按 **SoC + 内核接口** 适配，不按具体机型写白名单。OnePlus、OPPO、realme
使用同一套 ColorOS/Realme UI 内核和 `cpufreq` / `thermal_zone` 接口，因此同一
SoC 的不同地区版本、联名版通常不需要单独适配。

覆盖骁龙 8 Gen1 及以上平台，包括 8s 与 8 Elite 系列：

| SoC | 平台名 | CPU 集群 | 常见机型 |
|---|---|---|---|
| SM7475 | 骁龙 7+ Gen2 | 3 | Redmi Note 12 Turbo、POCO F5 |
| SM8450 | 骁龙 8 Gen1 | 3 | OnePlus 10 Pro、OPPO Find X5 Pro（骁龙版）、realme GT2 Pro |
| SM8475 | 骁龙 8+ Gen1 | 3 | OnePlus 10T / Ace Pro / Ace 2 / 11R、OPPO Find N2、OPPO Reno9 Pro+ / Reno10 Pro+、realme GT2 大师探索版 / GT Neo5 / GT3 |
| SM8550 | 骁龙 8 Gen2 | 3 | OnePlus 11 / Ace 2 Pro / Ace 3 / 12R / Open、OPPO Find X6 Pro、OPPO Find N3、realme GT5 |
| SM8635 | 骁龙 8s Gen3 | 3 | OnePlus Nord 5、realme GT6（海外）、realme GT Neo6 |
| SM8650 | 骁龙 8 Gen3 | 4 | OnePlus 12 / Ace 3 Pro / Ace 5 / 13R、OPPO Find X7 Ultra、realme GT5 Pro、realme GT6（国行） |
| SM8735 | 骁龙 8s Gen4 | 4 | OnePlus Turbo 6 / Nord 6、OPPO K13 Turbo Pro |
| SM8750 | 骁龙 8 Elite | 2 | OnePlus 13 / Ace 5 Pro / Ace 6、OPPO Find X8 Ultra、OPPO Find N5、realme GT7 Pro / GT8 |
| SM8845 | 骁龙 8 Gen5 | 2 | OnePlus Ace 6T / 15R、realme Neo8 |
| SM8850 | 骁龙 8 Elite Gen5 | 2 | OnePlus 15、OPPO Find X9 Ultra、realme GT8 Pro |

使用同款 SoC 的运营商版、地区版和联名版也在同一适配范围内；表中未逐一列出。
不同平台的 CPU 温区数量不同，模块会按实际暴露的 CPU 温区工作。

## 接口核对

CPU 频率通过标准 `cpufreq` 接口控制，CPU 结温从 `/sys/class/thermal` 的
`cpu-*` 温区读取。当前规则覆盖了这些平台内核源码中使用的命名形式：

- 2/3 级命名：`cpu-0-0`、`cpu-1-8` 等（SM8450、SM8475、SM8550 等）；
- 3/4 级命名：`cpu-0-0-0`、`cpu-2-2-1` 等（SM8635 之后的多个平台）；
- 同时支持 `cpu_*`、`cpuN*`、`mtktscpu*` 以及没有专用 CPU 温区时的
  `cpuss/soc` 回退。

集群通过 `cpufreq/policy*` 自动发现，支持 `related_cpus` / `affected_cpus` 的
空格、逗号和范围格式，1–4 个集群都可工作。当前覆盖的平台最多使用 4 个集群。

## 验证范围

- 真机验证：OnePlus Ace 6（SM8750）的运行状态、关闭温控墙、高性能模式、查询间隔、
  降频强度和烤机自检。
- 其他平台：使用模拟 sysfs 覆盖 2/3 集群、4 集群、`cpu-0-0` 与
  `cpu-0-0-0` 温区命名、CPU 列表范围格式和 4 集群默认上限文件。
- 0.5.0-pre.7 真机适配：Redmi Note 12 Turbo（SM7475 / 23049RAD8C）的 3 集群、
  `cpu-0-*` 与 `cpu-1-*` 物理温区、`thermal-cpufreq-*` / `cpu0` / `cpu4` / `cpu7` /
  `cpu-hotplug*` 等已知 cooling 组件全部纳入已知范围。
- 0.5.0-pre.7 开机预检：红米系设备识别为已知档案；已知温区和冷却组件不阻断，
  已有的小米系统限频只记警告。关键状态连采两次，避免瞬时读数造成误报；
  运行期不再覆盖开机快照，未预料项会列在 WebUI 红字折叠区。
- 0.5.0-pre.7 烤机：固定 15 秒满载窗口，采样更完整；中途停止保留已有数据和结果；
  自动提速三次采样判定，区分系统限制与模块自身温控；分别记录温度回墙和频率释放。
- 0.5.0-pre.7 卸载：无条件恢复所有 policy 的 `scaling_max_freq` 到 `cpuinfo_max_freq`
  并恢复 0444；清理旧版本残留状态、标记和进程；卸载旧版 4.0.0 遗留的
  `thermal_wall.ko`（freq_qos 限频模块）并删除旧 `kernel/`、`post-fs-data.sh`。
- 0.5.0-pre.8 控制默认值：墙/目标/满频间隔改为 6/6（95 / 89 / 83），P/I/D
  90/30/40，目标处基准 700，降频强度 35，降频时间 250ms；硬墙增加 0.5℃ 回差，
  减少最低频与最高频之间的快速来回跳变。
- 0.5.0-pre.8 卸载修复：守护/看门狗识别 `disable` 与 `remove` 标记，管理器卸载
  等待重启期间也立即释放频率；安装时发现旧进程、旧 `test_wall` 或 `remove`
  标记会自动清理并恢复被遗留的 max 请求，只处理本模块证据，不修改系统 trip。
- 0.5.0-pre.8 governor 诊断：全部集群为 `powersave` 时标记并提示（常见于
  uperf/Scene 的 powersave 模式），提供只修复 powersave 集群的 governor 恢复
  按钮；烤机遇到该状态不再把测试墙降到 70℃。
- 0.5.0-pre.8 写入容错：scaling_max 写入失败时只在该次写入 chmod 后重试，
  避免系统重置节点权限后整轮控制全部 Permission denied；开机预检去掉 ps 扫描，
  看门狗超时提高到 15 秒并在空输出时重试一次，避免早期启动误判 preflight_failed。
- 0.5.0-pre.9 governor 自愈：守护检测到全部集群 `powersave` 时最多尝试 3 次恢复
  可用 governor；若 `scaling_min_freq == scaling_max_freq` 被锁在固定频率，
  同时恢复到 cpuinfo 的 min/max 范围。安装和卸载路径也会做同样修复。
  WebUI 提供自动修复开关（默认开启，写入 `no_auto_gov` 可关闭）。
- 机型表中的平台来自 OnePlusOSS 对应内核源码；具体地区型号以实际内核接口为准。

如果设备使用的是这些 SoC 但工作异常，请先查看 WebUI 的“温控组件与参数”和
“诊断数据”，并在 GitHub Issue 中附上设备型号、SoC 和诊断结果。

## 0.5.1-pre.1

- 修复 mksh 重定向错误刷屏：写入 `scaling_max_freq` 失败不再每轮刷
  `Permission denied` 到 `daemon.log`；失败后 10 秒退避，后续用子 shell 抑制错误。
- 完整预检失败时，对已知目标设备族做只读最小回退，减少 Redmi/OPPO 设备误入
  `preflight_failed` 手动模式；同时保留 `preflight.stderr` 供诊断。
- 诊断新增 loadavg / top / dumpsys cpuinfo / 模块残留进程，用于定位卸载后仍然
  高占用的外部进程。
- 使用更准确的 CPU trip 读取（优先 passive，跳过 critical/reset）与 CPU cooling
  识别（含 Xiaomi `thermal-cpufreq-*`、MediaTek `mtk-cpufreq-*`）。

## 0.5.1-alpha.3

- 合并 WebUI 诊断区：仅保留“诊断数据（复制给开发者）”，一次生成包含
  设备、预检、状态、温控组件、CPU trips、cooling、cpufreq、日志与负载摘要。
- PID 高级参数移入“性能与算法”卡片内的“高级设置”折叠项；线性算法时自动禁用。
- 亮暗主题切换加入颜色过渡动画；顶栏标题可换行，版本号独立显示且去掉前缀分隔点。
- 开关开启色改为主题主色，不再统一使用错误红色；危险操作仍保留红色。
- 烤机自检独立模式：不调用 PID、不使用 PID 参数，按测试墙做简单保护；新增
  `test_mode=independent` 与 `pid_active_during_test=0` 字段。
- 高性能模式每 5 秒重提交一次各集群最高频率请求；系统 cooling 等更低上限仍由
  内核取更严格值。
- 烤机曲线图放大为 400x270，优化坐标轴、刻度、墙线、trip 线和图例。
- 内核 trip 仅读取物理 CPU 温区的 passive trip，跳过 critical/reset/hot/shutdown，
  并新增 `kernel_trip_kind/zone/index` 诊断字段。
