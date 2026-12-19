# OnePlus Ace 6 CPU 温控墙 — v4.2.0

> 开发者：**quark**（模块作者标注：DSH, quark）
>
> ⚠️ 旧路线 `thermal_restore_16` 已废弃：覆盖 ColorOS 16 vendor 文件会导致开机卡第二屏。
> 若仍装有请先卸载并重启；本模块不包含任何 vendor / 内核文件覆盖。

## 4.2.0 新增

1. **控制引擎升级为 PID + AIMD（可切回旧版线性）**
   - 目标温度 = `墙值 - MARGIN_C`（默认 2℃），硬墙仍在 `墙值`；
   - P 沿用 4.1.1 的线性斜坡作为基准，I 学习“可持续频率偏差”，D 使用过滤后的
     温度斜率提前降频；越墙立即压到最低，并把正的积分偏置乘性回退 1/8（AIMD）；
   - 思路参考 TCP 拥塞控制 / BBR 的“估计可持续速率 + 加性探测 + 乘性回退”，
     目标是把温度稳在墙下方、减少稳态误差和过冲；
   - WebUI 可切换 **PID / 旧版线性**（`algo` 文件），出问题时只切算法即可回退，
     不必整包回退。
2. **近墙 0.2s 快轮询**
   - 温度进入 `墙值 - 10℃` 后，守护从 `INTERVAL`（默认 1s）切到 0.2s；
     远离墙时仍用 1s，降低常驻开销；
   - 热循环不再每轮 `date`：改用 `/proc/uptime` 内置 read；频率表 60s 才刷新；
     修复了 `/proc/uptime` 小数为 `08` 时被当八进制导致守护退出的 bug。
3. **内置烤机自检**
   - 一键短时满载，自动检查是否越墙、越墙后控制是否在 500ms 内把有效 max
     压到最低、温度多久回到墙以下（带载/停载后）；
   - 输出 `pass / warn / fail / inconclusive / error / cancelled` 和可复制的报告；
   - 不生效时按情况给出诊断（解锁模式/守护退出/负载不足/散热物理限制/热控未生效），
     并提示把报告和 WebUI 诊断发给开发者。
4. **解锁最大频率开关**
   - 开启：暂停本模块的温控墙，把本模块 max 请求抬到 ceiling；
   - 关闭：自动恢复温控墙；
   - 只能解除**本模块自己的** max 请求；内核 cooling、`msm_performance` 等独立上限
     仍由系统生效，不能也不应关闭（系统 105℃ 安全墙同理）。
5. **WebUI 亮/暗主题**
   - 右上角太阳/月亮按钮切换，跟随系统初始偏好并记在 `localStorage`；
   - 采用 Material 3 暗色变量，所有卡片/温区/代码/按钮/警告都适配。
6. **修复“温区组件与参数”/日志为空**
   - 根因不是脚本：同步 `ksu.exec(cmd)` 底层是 libsu 的 `fastCmd`，它只返回
     **单行**输出；`components` 是多行且最后一行是空行，所以显示为空；`log` 只
     剩最后一行 state JSON。
   - 现在改用带 callback 的异步 `ksu.exec(cmd, cb)`，Kotlin 侧把 stdout 各行用
     `\n` 拼好回调；同时也避免阻塞 WebView 的 JS 线程。
7. **其他修复/优化**
   - 状态/组件/日志/测试全部改异步命令；复制改成通用临时文本框，覆盖诊断和测试报告；
   - 温区详情只在展开时渲染；测试进行中禁用解锁/算法切换，避免互相打架；
   - 启动/卸载脚本清理自检进程、满载进程和测试文件；自检中停载/退出也会清负载；
   - `service.sh` 仍会清理旧 4.0.0 的 `web_server.sh` 及残留状态文件；
   - 烤机自检要求四个 max/min 读取全部成功才判断“已在最低频”，避免把读失败误报成控制 0ms；
   - **Android mksh 是 32 位算术**：PID 归一化改用千分比并拆分频率乘法，避免
     `3e6×1e6` 溢出把目标算成最低频；`/proc/uptime` 毫秒先按 2,000,000 秒取模，
     并在回绕时重置计时/控制器状态，避免长 uptime 溢出；烤机计时同样做回绕安全。
   - `state.json` 仍是事件快照（状态/目标/有效上限变化，最多 10s 一次），日志超
     128KB 截断，避免闪存和日志无限增长。

从 4.1.1 继承的关键修复：频率表取整造成的假“写失败”、QoS 聚合语义（系统独立上限
不被覆盖、系统释放后自动恢复）、传感器读不到时不乱写、配置安全解析/前导 0、看门狗与
PID 存活校验、卸载等待守护退出并恢复 0444、WebUI 转义/剪贴板/轮询等。

## 温度控制（原理）

- 内核 DT 的 CPU trip 是 135/105/118/120/125℃（ColorOS 16/17 相同）；「95℃ 墙」在用户态。
- 守护每轮只读缓存的 `cpu-*` 结温区；不使用 `cpuss-*`、电池/壳温。
- `scaling_max_freq` 是 cpufreq policy 的一个 **max QoS 请求**。系统
  `cpufreq-cpu0/6`、`cpu-cluster0/1`、`msm_performance` 各自有独立请求，内核取最严格值。
  模块只维护自己的请求；写低/写高都不会撤销系统请求，系统请求释放后有效 max 会自动
  回到模块目标。每 30s 重写一次自己的请求，只用于防止同一 `scaling_max_freq` 节点的
  直接写入者改掉它。
- 目标频率先对齐 `scaling_available_frequencies`，比如大核 `384000 ... 3532800`、
  超大核 `1017600 ... 4320000`。
- 不写 `scaling_min_freq`、WALT、governor、trip、冷却设备；系统/游戏的 min 频提升仍由
  `perfservice` 等控制。目标低于当前 min 时内核把 max 夹到 min，本模块不把它当外部上限。
- 默认 PID 的输入：`temp`（毫摄氏度，取最高 `cpu-*` 区）；
  `MARGIN_C`（默认 2℃）；`RELEASE_C` 是线性基准斜坡的带宽（默认 85℃）；
  `ALGO` 文件可切 `pid/legacy`；`MARGIN_C` 在 `config` 中，改它可让目标更贴近/远离墙。
- 硬墙：`temp >= WALL_C` 时有效 max 请求立即为最低（受 min 约束）；越墙后积分偏置乘性
  回退，避免反复冲墙。
- 本地合成热模型（时间常数约 5s）对比：PID 稳态约 91.8–92.6℃（目标 93℃），旧版线性
  约 86.8℃；快速负载模型里 PID 约 100–110ms 把 max 压到最低、约 210–220ms 回墙。
  模型不是真机，但可说明控制方向和 0.2s 快轮询的必要性。

## 烤机自检（WebUI：烤机自检）

- 启动：确认守护运行、未解锁、传感器有效、当前温度离墙至少 1℃；启动 `nproc` 个满载
  循环（本地测试可用 `TW_TEST_CORES` 限制核数），加热阶段最多 15s、整体最长 30s，
  温度墙+6℃或 103℃ 安全上限会自动停载。
- 判定：
  - `pass`：带载峰值未越墙（且离墙不超过 5℃），或越墙后 **500ms 内**把有效 max 压到
    最低且带载 **500ms 内**回墙；
  - `warn`：控制响应 500ms 内生效，但温度带载/停载后回墙较慢（散热/负载物理限制），
    或控制生效但测试结束时仍未回墙；
  - `fail`：越墙后 500ms 内未把有效 max 压到最低、温度超过安全上限、守护退出；
  - `inconclusive`：负载不足，没把温度推到墙附近；
  - `error`：解锁模式/守护未运行/传感器/预条件不满足；
  - `cancelled`：用户停止。
- 关键区分：**控制响应**（有效 max 降到 min）是模块的职责；**温度回墙**还受散热、环境
  温度、负载和热惯性影响。500ms 温度回墙不达标但控制响应正常时，结果为 `warn`，不是
  模块失效；报告里会分别列出 `control_ms`、`recover_ms`、`recover_after_stop_ms`。
- 结果文件 `test.json`，运行状态 `test.status`，日志 `test.log`；WebUI 的“诊断数据”
  会一起带出，方便发给开发者。

## WebUI

- 右上角：暗色/亮色切换（默认跟随系统，保存选择）。
- 顶部：CPU 最高结温、两簇 max、状态徽章、系统 cooling 提示。
- 温度墙滑块（70~105℃）；`set` 保留 `INTERVAL` 和 `MARGIN_C`。
- 控制模式：解锁最大频率开关 + PID/旧版线性算法切换（测试中禁用）。
- 烤机自检：开始/停止/实时温度/峰值/越墙/控制响应/回墙/结果/复制报告。
- 温区温度（展开时刷新）、温控组件与参数（完整多行输出）、诊断数据（status + components
  + daemon.log/state.json + test.json + test.log）。

## 系统组件冲突（实测/代码层面）

- `thermal-engine-v2`、`android.hardware.thermal-service.qti`、`perfservice`、
  `vendor.qti.hardware.perf2-hal-service`、`vendor-oplus-hardware-performance-V1-service`
  以及 `msm_performance`：可能通过 cooling 设备或独立 max QoS 请求限频。内核取最严格值，
  本模块不会覆盖；系统释放后自动恢复。
- 系统 `cpufreq-cpu0/6`、`cpu-cluster0/1` cooling 激活时 WebUI 会提示；这是内核的独立
  限制，本模块不去抬高。
- `perfservice`/`msm_performance` 抬高 `scaling_min_freq` 时，max 会被夹到 min；4.2.0 的
  PID 不把这种夹取写回成自己的请求。
- 直接写同一个 `scaling_max_freq` 节点的第三方调校程序会和本模块互相覆盖；检查时看到
  `io.washy.sm8750.tuner` 正在运行，并发现 16 个 `cpu-*` 温区里有 10 个的 trip0 被
  改成 92℃/hyst55（ColorOS 16 DT 原始是 135/105/118/120/125，不是本模块写的）。
  建议先停用该调校 App 再对比效果；重启后如果 92℃ 还在，就是它在持续写入。
  4.2.0 的“温控组件与参数”现在能完整显示这些 trip 和 [!] 告警。
- 当前 `uperf`、`encore` 模块处于禁用（`disable`）状态；若启用，它们可能和本模块争
  同一个 `scaling_max_freq`，建议只留一个温控类模块。
- 旧 4.0.0 的 `web_server.sh` 残留进程由 `service.sh` 开机时停掉并清理。
- **解锁模式不能绕过系统 cooling/msm_performance 的限制**，这是安全设计；解锁只暂停本
  模块自己的温控墙。系统 105℃ 安全墙仍在。

## 安装 / 升级

1. 管理器里直接升级安装 4.2.0（从 4.0.0/4.1.0/4.1.1 均可）。如果装过
   `thermal_restore_16` 先卸载它；Download 里旧的 `thermal_restore_16.zip` 也不要再装。
2. 重启。
3. 管理器 → 模块 → CPU 温控墙 95℃ → **WebUI**。
4. 建议先跑一次“烤机自检”，再根据报告判断；解锁/算法切换在“控制模式”。

## 配置与文件

| 文件 | 说明 |
|---|---|
| `config` | `WALL_C`（默认 95，70~105）、`RELEASE_C`（默认 85，< 墙）、`INTERVAL`（默认 1，1~10）、`MARGIN_C`（PID 目标余量，默认 2，1~10） |
| `algo` | `pid`（默认）或 `legacy`；WebUI 算法按钮会写它 |
| `unlock` | 文件存在即“解锁本模块 max”；WebUI 开关会创建/删除 |
| `ceilings` | `SILVER_CEIL` / `PRIME_CEIL`（默认取 `cpuinfo_max_freq`） |
| `state.json` | 事件快照（temp/wall/state/target/max/algo/bias 等；非实时，实时看 WebUI） |
| `daemon.log` / `test.log` | 守护/看门狗日志、烤机日志 |
| `test.json` / `test.status` | 上次/当前烤机结果与状态 |
| `thermal_test.sh` | 烤机自检脚本（由 WebUI 调用，不参与日常温控） |

## Git 版本管理与回退

工作区仓库：`/root/workspace/thermal-wall`。

- `v4.1.1`：改造前基线标签（当前实现的完整快照）。
- `v4.2.0`：最终标签。
- 功能按提交拆分，可单独 `git revert <commit>` 或 `git checkout v4.1.1 -- <file>`：
  - `e851fb6` fix(webui)：异步 exec，修复 components/log 多行截断
  - `880aa79` feat(webui)：亮/暗主题
  - `e4a2a29` perf(daemon)：近墙 0.2s 快轮询 + 去热路径 fork
  - `0db9f8f` feat(control)：PID/AIMD + 旧版可切换
  - `5946494` feat(control)：解锁最大频率 + 算法 UI
  - `741a2df` feat(test)：内置烤机自检
  - `92a2582` 版本/文档/quark 署名
  - `39866a2` fix(test)：自检 max/min 读取健壮性
  - 最终发布提交（`v4.2.0` 标签）：mksh 32 位算术与长 uptime 溢出修复
- 查看：`git log --oneline --decorate`、`git diff v4.1.1..v4.2.0`。
- 多个功能改同一文件（如 daemon/ctl/WebUI）时，`git revert` 可能需要解决冲突；
  也可以按文件回到某个标签，或让开发者只回退指定提交。

## 卸载 / 还原

管理器卸载，或运行 `uninstall.sh`：停看门狗/守护/自检和满载进程 → 恢复 max 到
ceiling → 把 `scaling_max_freq` 权限恢复 0444 → 清理 state/log/test/unlock/algo。
若卸载时系统正在主动限频，建议再重启一次让系统重新接管。

## 已知限制

- 设备专用：写 `cpu0`/`cpu6` 的 policy，依赖 Ace 6 的 6+2 簇、`cpu-*` 结温和
  `scaling_available_frequencies`；换机不要直接套用。
- 墙值是 `cpu-*` 结温，不是电池/壳温；和 Scene 等看到的数字口径可能不同。
- 解锁/系统的冷却限制关系见上；不能解除系统安全墙。
- PID 参数固定为保守默认（`MARGIN_C` 可调）；如遇特殊负载振荡可切旧版线性。
- 烤机自检是短时验证，结果受环境/散热影响；`warn` 不等于模块没生效，请结合
  `control_ms` / `recover_ms` 和报告判断。
- 旧的 `thermal_restore_16.zip` 仍在 Download 时不要误装。
