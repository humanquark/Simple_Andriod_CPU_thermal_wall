# Userspace Android Thermal Wall (Userspace_Android_Thermal_Wall)

English | [简体中文](README.md)

Developer: Deepseek V4.1Flash, humanquark<br>
License: GPL-3.0 (see `LICENSE`)<br>
Module ID: `thermal_wall_95`

This module controls CPU temperature from userspace by reading CPU junction temperature and writing each CPU cluster's `scaling_max_freq`. During normal operation it does not modify kernel thermal trips, cooling devices, governors, `scaling_min_freq`, or vendor files. Only when every cluster is externally locked to `powersave` and the automatic repair option is enabled does it repair governors and restore `cpuinfo` min/max range from a fixed `scaling_min_freq == scaling_max_freq` lock.

## Features

- Automatically discovers 1–4 `cpufreq` clusters and CPU junction-temperature zones. Validated for OnePlus/OPPO/realme Snapdragon platforms and Redmi Note 12 Turbo (SM7475).
- PID + AIMD control: the default spacing is `hard wall - 6°C = target` and `target - 6°C = full-frequency threshold`. For example, a 95°C wall has a 89°C target and requests full frequency below 83°C. The hard wall remains `WALL_C`. A `legacy` linear controller is available. A 0.5°C hysteresis at the wall prevents rapid low/high-frequency oscillation around the threshold.
- The top status badge switches this module's thermal wall. When disabled, the module releases its own max requests and stops controlling frequency; the system's own thermal protection remains active.
- High-performance mode raises this module's max-frequency request for each cluster to the hardware maximum while the thermal wall remains active.
- The watchdog does not wrap the long-running daemon in `timeout`; once started, the daemon stays running and is not killed by a five-second watchdog cycle.
- Sampling automatically speeds up to 100ms only within 8°C of the wall (an already shorter interval is kept). Otherwise it uses the configurable query interval (50–2000ms, default 1000ms), reducing overhead during games without polling at 100ms continuously.
- The thermal-wall card shows one wall slider by default. Expanding “Fine tuning” exposes the target and full-frequency temperatures and a “Restore defaults” button. When the spacing is changed, the card changes color as a reminder.
- P/I/D gains, target baseline output, throttling strength, and ramp time are configurable under “Advanced settings,” each with a short explanation. PID advanced settings are disabled when the legacy linear controller is selected.
- The burn-in self-test runs a fixed 15-second full-load window. Stopping it early still preserves samples and generates a result. A three-sample ramp check distinguishes system limits from this module's thermal control; if the system limits frequency, the test wall can temporarily drop to 70°C.
- The burn-in chart shows temperature, frequency, module wall, read-only kernel trip, and the current parameter prediction.
- The last daemon exit reason (`daemon_exit`) is recorded to distinguish abnormal termination from safe mode or normal stop.
- Startup preflight recognizes known Xiaomi/Redmi sensor and cooling names (`cpu-0-*`, `cpu-1-*`, `cpu_therm*`, `thermal-cpufreq-*`, `cpu0/cpu4/cpu7`, and `cpu-hotplug*`). Redmi devices use a known profile; existing system limits are warnings rather than boot-blocking failures.
- Preflight samples critical state twice. Runtime checks do not overwrite the boot snapshot. Only genuinely unknown zones or CPU frequency limiters enter safe mode; unexpected items are shown in a collapsible red diagnostic area in the WebUI.
- The daemon and watchdog recognize `disable` and `remove` markers, so disabling the module or waiting for a reboot after removal immediately stops control and releases frequencies.
- If an old module is still running, a pending-removal marker or stale `test_wall` is found during installation, the installer stops old processes, clears the temporary test wall, unloads the old kernel frequency-limiter module, and releases this module's max requests. It acts only on explicit evidence and does not remove other modules or alter system trips/cooling.
- The module checks every cluster's `scaling_governor`. If all are `powersave`, the WebUI reports that an external performance module (commonly uperf/Scene powersave mode) or system power saving has locked the CPU to minimum frequency and provides a “Restore normal governor” button. The operation changes only clusters locked to `powersave`.
- Auto-repair is enabled by default for pre-release builds: when every cluster is `powersave`, the daemon tries up to three times to restore a usable governor. If `min == max` is locked at a fixed frequency, it also restores the `cpuinfo` min/max range. Installation and uninstallation perform the same repair where possible, avoiding a module locked at minimum frequency after removal. The feature can be disabled in the WebUI (`no_auto_gov`).
- Vendor-weighted/virtual zones such as `cpu_therm` are used only as a fallback and are not mixed with explicit `cpu-*` physical zones; physical CPU zones take priority.
- Includes burn-in self-test, watchdog, light/dark theme, diagnostic data, and component information.

### Recent pre-release changes

- **0.5.1-pre1:** Fixes repeated `mksh` shell redirection errors that could bypass `2>/dev/null` and flood `daemon.log` with `can't create scaling_max_freq: Permission denied`. Failed writes use a 10-second backoff and are suppressed correctly.
- **0.5.1-pre1:** When full preflight fails, known Xiaomi/Redmi/POCO and OPPO/OnePlus/realme device families use a minimal read-only fallback instead of immediately entering `preflight_failed`; `preflight.stderr` is preserved for diagnostics.
- **0.5.1-pre1:** Diagnostics include `/proc/loadavg`, `top`, `dumpsys cpuinfo`, and module process leftovers to help identify high usage after uninstall.
- **0.5.1-alpha.3:** Diagnostics are merged into one collapsible copyable report containing device, preflight, status, thermal components, CPU trips/cooling/cpufreq, logs, load, and leftover processes. PID advanced settings move under “Performance & algorithm → Advanced settings.” Theme switching has transitions; the header wraps and shows an independent version tag; enabled toggles use the primary theme color; burn-in uses a PID-independent wall mode; the chart axes/legend are enlarged; high-performance mode reasserts the hardware maximum every five seconds; kernel trip diagnostics read only passive trips and skip critical/reset.

## Control

- Reads CPU junction zones only, not battery, shell, or GPU temperatures.
- PID baseline: full frequency below the full-frequency threshold; 100% to the configurable target baseline (default 70%) between full-frequency and target; target to hard wall drops to 0%; at the hard wall, immediately request minimum and apply a 7/8 rollback to positive integral. Both spacing values are configurable.
- P/D/I use a 0–1000 millipercent scale; integral is limited to `[-300, 400]`. Below target, integral grows faster; existing negative integral is cleared when temperature is more than 0.3°C below target. Defaults are 90/30/40.
- Throttling strength scales the baseline drop below the wall: default 35; 0 is later/shallower and 100 is earlier/deeper. Hard-wall protection is unaffected. Ramp time defaults to 250ms; larger values make PID output smoother and slower. The defaults reduce the extreme oscillation between minimum and maximum frequency.
- Each cluster maps its own `[min, max/ceiling]` range and aligns to the available frequency table.
- A failed `scaling_max_freq` write retries once after temporary `chmod 644` when a node is made read-only by the system/vendor. Normal writes do not repeatedly chmod the node.
- System `cpufreq` cooling, `msm_performance`, `cpu-cluster`, and similar requests are independent. The kernel takes the strictest effective limit and this module does not overwrite them; after the system releases its request, the module's request applies again.

## Burn-in self-test

- Requires the daemon to be running, the thermal wall enabled, and usable clusters/zones.
- The test temporarily requests each cluster's hardware maximum and uses three samples to check whether the system allows frequency scaling.
- Burn-in uses an independent test mode: the daemon does not run PID or use PID parameters during the test. It applies only a simple test-wall guard (“over wall → minimum; returned below wall → release”), so PID settings cannot pull test temperature below the wall.
- Only when all three checks fail and temperature is below the full-frequency threshold is it treated as a system frequency lock; the test wall temporarily drops to 70°C. If temperature is already in the module's control range, it is reported as module thermal control instead. If every governor is `powersave`, it is reported as a governor lock and the test wall is **not** dropped to 70°C; users are asked to check uperf/Scene or power saving.
- The full-load window is fixed at 15 seconds and can be stopped manually. Load is **not stopped automatically for temperature**. Stopping early preserves samples and produces an `incomplete` result.
- Results distinguish control response, temperature recovery, and frequency release:
  - `pass`: within 15 seconds, after crossing the wall all clusters' effective max drops to min within 500ms, temperature returns below the wall within 500ms under load, frequencies are released, and ending temperature is below the wall; alternatively the peak never crossed the wall and is within 5°C below it.
  - `warn`: control works but recovery is slow, ending temperature is still at the wall, or temperature recovered but frequency was not released.
  - `fail`: not all clusters dropped to min within 500ms after crossing the wall, or the daemon exited.
  - `inconclusive`: insufficient load; `incomplete`: user interrupted; `error`/`cancelled`: prerequisites not met or preparation stopped.
- Results are written to `test.json`; live state is in `test.status`. Both include samples `[t_ms, temperature°C, frequency kHz, wall°C, kernel trip°C, load 0/1]` and fields such as `original_wall`, `test_wall`, `sample_count`, `complete`, `interrupted`, and `freq_release_ms`.

## WebUI

- Top status pill: toggles this module's thermal wall. Manual disabling and “preflight safe-mode disabled” are recorded separately so the UI does not falsely show “unexpected thermal logic.” Once disabled, it does not show an expected-logic error.
- Boot preflight notice: shows the `preflight.json` blocking reason; after review, tap the top status pill to manually enable the wall.
- Red preflight details: lists each unexpected zone, thermal component, frequency limiter, and warning.
- Cluster cards: current frequency, effective max, and requested max; warns when effective max is lower than requested.
- High-performance mode, PID/linear controller selection (centered and widened), and 70–105°C thermal-wall slider.
- Query rate: slider and millisecond input (50–2000ms); smaller values query more frequently.
- Fine tuning: expand to change target and full-frequency temperatures separately; a restore-default button appears after spacing changes, and the card changes color when collapsed. PID advanced settings sit next to controller selection and disable automatically when linear mode is selected.
- Advanced settings can adjust P/I/D gains, target baseline, throttling strength (0–100), and ramp time (0–2000ms), each with a brief description and restore-default support.
- Burn-in self-test: start/stop, live temperature, 15-second progress, result, and copyable report.
- Burn-in chart: time axis with temperature/frequency, module wall, read-only kernel trip, and predicted curve for current parameters. Changing wall, target, gains, strength, or timing updates the chart.
- “CPU zones,” “Thermal components and parameters,” and “Diagnostic data” are expandable on demand.
- One diagnostic report includes preflight, status, thermal components, all CPU zone trips, cooling, device/system properties, key frequency-competition observations, boot-loop protection, and recent daemon logs.
- Diagnostic headings use generic names. Xiaomi/Redmi/POCO labels and extra `mi_thermal_interface`/`msm_performance`/`mi_schedule` parameters appear only when those devices are detected.
- Light/dark theme switch in the top right; decorative background uses the existing palette and radial glow with slow motion.

## System limits and conflicts

- This module maintains only its own max requests. System `cpufreq-cpu*`, `cpu-cluster*` cooling, `msm_performance`, and `perfservice` requests can make effective max lower than this module's request; this is a system QoS/min limit, not a write failure. High-performance mode cannot bypass these limits.
- When `perfservice` raises `scaling_min_freq`, the kernel clamps max to min; this module does not write the clamped value back.
- The module does not touch the system 105°C safety wall.
- Third-party tuning apps that write the same `scaling_max_freq` node will compete with this module; keep only one thermal/tuning module active.
- Avoid other performance modules that overwrite the same frequency nodes.

## Installation

1. Install the module in KernelSU/SukiSU and reboot.
2. Open the module WebUI from KernelSU/SukiSU.
3. If the WebUI says manual enabling is required, expand diagnostics and send the single copyable report to the developer. After confirming it, tap the top status pill to enable the wall, then adjust settings or run the burn-in self-test.

## Files

| File | Description |
|---|---|
| `config` | `WALL_C` (default 95, 70–105), `RELEASE_C` (default 85), `INTERVAL_MS` (default 1000, 50–2000), `MARGIN_C` (default 6, 1–10), `KNEE_MARGIN_C` (default 6, 1–20), `STRENGTH` (default 35, 0–100), `TIME_MS` (default 250, 0–2000), `KP`/`KI`/`KD` (default 90/30/40), `FLOOR` (default 700, 0–1000) |
| `algo` | `pid` or `legacy` |
| `boost` | Present means high-performance mode |
| `unlock` | Compatibility marker migrated to `boost` on boot |
| `wall_off` | Marker indicating the module thermal wall is off; `wall_off_user` records a user decision, `wall_off_reason` records user/safety |
| `ceilings` | `SILVER_CEIL`/`PRIME_CEIL`; additional clusters use `CLUSTER2_CEIL`… |
| `device.info` | SoC and model information |
| `zones.list`, `zones.kind` | CPU zone cache |
| `state.json` | Latest state snapshot |
| `daemon.log`, `test.log` | Daemon/watchdog and burn-in logs |
| `test.json`, `test.status` | Last/current burn-in result, including chart samples |
| `test_boost`, `test_wall` | Temporary boost/wall markers during burn-in; cleared after the test or an abnormal exit |
| `preflight.json` | Read-only boot preflight snapshot; `preflight-live.json` is for runtime viewing only and never overwrites the boot snapshot |
| `wall_manual` | Records that the user manually confirmed enabling; later boots do not downgrade again |
| `daemon_recent.log` | Daemon start records from the last 30 minutes for boot-loop protection |
| `startup_loop` | Protection marker left by the watchdog after repeated startup failures |

## Compatibility

Supports OnePlus, OPPO, and realme Snapdragon 8 Gen1 and newer platforms, plus Redmi Note 12 Turbo (SM7475) and other Redmi-family devices. Clusters and zones are discovered by SoC rather than hard-coded by model. Current coverage includes Snapdragon 7+ Gen2, 8 Gen1, 8+ Gen1, 8 Gen2, 8s Gen3, 8 Gen3, 8s Gen4, 8 Elite, 8 Gen5, and 8 Elite Gen5; see [docs/supported-devices.md](docs/supported-devices.md) for the platform-to-device table.

Xiaomi, Redmi, and POCO HyperOS/MIUI devices are recognized as a known device family from pre7: physical zones such as `cpu-0-*` and `cpu-1-*`, and cooling components such as `thermal-cpufreq-*`, `cpu0/cpu4/cpu7`, and `cpu-hotplug*`, are included. Existing system limits are warnings and boot preflight can pass. `mi_thermald`, Joyose, and `msm_performance` limits are diagnostic information and are not overridden. Truly unknown zone names or CPU frequency components still enter safe mode pending user confirmation.

`thermal_lib.sh` discovers clusters from `cpufreq/policy*` and CPU zones from names such as `cpu-*`, `cpu_*`, `cpuN*`, and `mtktscpu*`. Without a dedicated CPU zone it attempts `cpuss/soc/apc` fallback and marks `sensor_kind=fallback` in diagnostics. Known device families allow known vendor/SoC fallbacks with a warning; unknown virtual/vendor names keep the wall off and prompt for diagnostics. WebUI, burn-in, and uninstall all operate on discovered clusters.

Real-device validation is primarily on OnePlus Ace 6 (SM8750); other platforms use OPPO source-interface checks and simulated sysfs validation, and actual devices may still behave differently due to system scheduling or thermal policy.

## GitHub

https://github.com/humanquark/Userspace_Android_Thermal_Wall

## Uninstall

Run `uninstall.sh` or uninstall the module from the manager. It stops the watchdog, daemon, self-test, and stress process (including same-name processes from older module paths); **regardless of `wall_off` or safety-mode markers**, it restores every `cpufreq` policy's `scaling_max_freq` to `cpuinfo_max_freq` and restores 0444, then clears state, logs, tests, boost, wall_off, algorithm, configuration, preflight, and boot-loop records. It also unloads an old 4.0.0 `thermal_wall.ko` if still running (which uses freq_qos and was not removed by the old uninstall script), and removes legacy `post-fs-data.sh`, `kernel/`, `web_server.sh`, and similar files. System cooling and other lower limits remain enforced by the kernel. If every cluster governor is `powersave`, `uninstall.sh` restores a usable governor first and restores min/max when min=max is locked, preventing the device from staying at minimum frequency after removal.

Manager uninstall usually writes a `remove` marker and deletes the directory only after reboot. The daemon and watchdog since pre8/pre9 check `disable`/`remove`, stop their own control immediately, release max requests, and clear temporary test walls, so the wall does not remain at 70°C after a removal request. `uninstall.sh` completes cleanup if it was not executed immediately.

## Known limitations

- Real-device validation is mainly Ace 6 / SM8750; other devices may have different sensor names, cooling behavior, or vendor intervention.
- The chart “prediction” is a simplified thermal model and PID formula estimate fitted to the current burn-in samples, not a vendor thermal model; use it to compare parameter direction, not for exact temperature.
- Temperature is CPU junction temperature, not battery or shell temperature.
- High-performance mode cannot override system cooling/msm_performance or bypass the system safety wall.
- The control target is one step below the wall; at steady high temperature, PID reduces frequency to just maintain the target.
