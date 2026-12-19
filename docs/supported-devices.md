# 支持的平台与机型

本项目按 **SoC + 内核接口** 适配，不按具体机型写白名单。OnePlus、OPPO、realme
使用同一套 ColorOS/Realme UI 内核和 `cpufreq` / `thermal_zone` 接口，因此同一
SoC 的不同地区版本、联名版通常不需要单独适配。

覆盖骁龙 8 Gen1 及以上平台，包括 8s 与 8 Elite 系列：

| SoC | 平台名 | CPU 集群 | 常见机型 |
|---|---|---|---|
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
- 0.5.0-pre6 模拟验证：SM7475（Redmi Note 12 Turbo）的 3 集群、14 个
  `cpu-*`/`cpu_therm` 温区组合；`cpu_therm` 在存在物理温区时作为 vendor 候选排除。
- 0.5.0-pre6：看门狗不再用 5 秒 timeout 包围常驻守护，记录 `daemon_exit`；
  模拟 Redmi Note 12 Turbo / SM7475 的 3 集群、13 个物理温区加 `cpu_therm`。
- 0.5.0-pre6 诊断扩展：增加小米/红米兼容性段，记录外部温控进程、内核模块、
  模块参数、CPU 频率竞争、thermal dump 与只读 SU 查询候选命令。
- 0.5.0-pre6 起增加只读开机预检：未知 CPU 温区命名、活跃 CPU cooling、外部
  `mi_thermald`/`thermal-engine` 进程或已有低频率上限时，不会自动启用温度墙，
  由用户在 WebUI 确认并手动启用。
- 机型表中的平台来自 OnePlusOSS 对应内核源码；具体地区型号以实际内核接口为准。

如果设备使用的是这些 SoC 但工作异常，请先查看 WebUI 的“温控组件与参数”和
“诊断数据”，并在 GitHub Issue 中附上设备型号、SoC 和诊断结果。
