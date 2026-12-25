#!/system/bin/sh
# thermal_lib.sh v0.5.1-alpha.3 — daemon / ctl / self-test 共用的硬件发现代码
#
# 目标：不再写死 cpu0/cpu6 与两簇。按内核实际暴露的 cpufreq policy 发现
# 1..4 个 CPU 集群（欧加真常见 2/3/4 簇），按实际 thermal_zone 类型发现
# CPU 结温区。无法发现时仍保留旧机型的 cpu-*/cpu0..N 回退。
#
# 依赖：调用前必须设置 SYS（默认 /sys）。调用方负责 PATH。

TW_MAX_CLUSTERS=4

# 设备族识别结果（tw_detect_profile 设置）：
#   TW_PROFILE        generic / xiaomi
#   TW_PROFILE_KNOWN  1 表示属于已适配的设备族
#   TW_PROFILE_NAME   具体档案名（如 redmi_note12turbo_sm7475）
#   TW_BRAND/TW_MODEL/TW_SOC 读取到的设备信息
TW_PROFILE="generic"
TW_PROFILE_KNOWN=0
TW_PROFILE_NAME="unknown"
TW_BRAND=${TW_BRAND:-}
TW_MODEL=${TW_MODEL:-}
TW_SOC=${TW_SOC:-}

# 读取设备族档案。优先使用函数调用前已设置的环境变量，其次 getprop，
# 最后才回退到 daemon 写下的 device.info（只读）。
tw_detect_profile() {
    local _b="${TW_BRAND:-}" _m="${TW_MODEL:-}" _s="${TW_SOC:-}" _low
    if [ -z "$_b" ] || [ -z "$_m" ] || [ -z "$_s" ]; then
        if command -v getprop >/dev/null 2>&1; then
            [ -n "$_b" ] || _b=$(getprop ro.product.brand 2>/dev/null)
            [ -n "$_m" ] || _m=$(getprop ro.product.model 2>/dev/null)
            [ -n "$_s" ] || _s=$(getprop ro.soc.model 2>/dev/null)
        fi
    fi
    TW_BRAND=$_b
    TW_MODEL=$_m
    TW_SOC=$_s
    _low=$(printf '%s %s' "$_b" "$_m" | tr 'A-Z' 'a-z' 2>/dev/null)
    TW_PROFILE="generic"
    TW_PROFILE_KNOWN=0
    TW_PROFILE_NAME="generic"
    case "$_low" in
        *xiaomi*|*redmi*|*poco*)
            TW_PROFILE="xiaomi"
            TW_PROFILE_KNOWN=1
            TW_PROFILE_NAME="xiaomi"
            case "$_s$_low" in
                *sm7475*|*23049*|*marble*)
                    TW_PROFILE_NAME="redmi_note12turbo_sm7475"
                    ;;
            esac
            ;;
    esac
}

# 分类 CPU 温区名称。输出 OUT_ZCLASS：
#   physical  物理/簇传感器（cpu-0-0、cpu-1-0、cpu0 …）
#   vendor    cpu_therm / cpu-therm 等厂商加权/虚拟温区
#   soc       cpuss/soc/apc/tscpu 等 SoC 级回退传感器
#   unknown   没有见过的名称
tw_classify_zone() {
    case "$1" in
        cpu_therm*|cpu-therm*|cpu_therm_*|cpu-therm-*)
            OUT_ZCLASS="vendor" ;;
        cpu-[0-9]*|cpu[0-9]*|cpu_*|cpu|CPU)
            OUT_ZCLASS="physical" ;;
        cpuss*|soc*|apc*|tscpu*|mtktscpu*)
            OUT_ZCLASS="soc" ;;
        *cpu*|*therm*)
            OUT_ZCLASS="vendor" ;;
        *)
            OUT_ZCLASS="unknown" ;;
    esac
}

# 分类 thermal cooling 设备。输出 OUT_CCLASS：
#   known_cpu   已知的 CPU 频率/热插拔/暂停类限频组件
#   unknown_cpu 看起来会限制 CPU，但名称不在已知列表
#   other       与 CPU 频率无关（充电、GPU 等）
tw_classify_cooling() {
    case "$1" in
        cpufreq-cpu*|cpu-cluster*|thermal-cpufreq*|thermal-cluster*|cpu-hotplug*|*hotplug*|pause-*|thermal-pause*|cpu[0-9]*|cpu|cpuss*)
            OUT_CCLASS="known_cpu" ;;
        *cpu*|*cluster*|*freq*)
            OUT_CCLASS="unknown_cpu" ;;
        *)
            OUT_CCLASS="other" ;;
    esac
}

# 把所有 cpufreq policy 的 scaling_max_freq 恢复到 cpuinfo_max_freq，并恢复
# 系统默认的 0444 权限。用于卸载旧版本/关闭模块时清理本模块留下的 max 请求。
# 只写 scaling_max_freq；不写 trip、cooling、governor 或厂商温控配置。
tw_release_all_max() {
    local _node _abs
    for _node in "$SYS"/devices/system/cpu/cpufreq/policy* \
                 "$SYS"/devices/system/cpu/cpu*/cpufreq; do
        [ -e "$_node/scaling_max_freq" ] || continue
        _abs=""
        IFS= read -r _abs < "$_node/cpuinfo_max_freq" 2>/dev/null
        tw_is_uint "$_abs" || _abs=""
        if [ -z "$_abs" ]; then
            IFS= read -r _abs < "$_node/scaling_max_freq" 2>/dev/null
        fi
        tw_is_uint "$_abs" || continue
        [ "$_abs" -gt 0 ] || continue
        chmod 644 "$_node/scaling_max_freq" 2>/dev/null
        ( echo "$_abs" > "$_node/scaling_max_freq" ) 2>/dev/null
    done
}

tw_is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

tw_norm() {
    OUT_NUM=$1
    while :; do
        _nn=${OUT_NUM#0}
        [ "$_nn" = "$OUT_NUM" ] && break
        OUT_NUM=$_nn
    done
    [ -z "$OUT_NUM" ] && OUT_NUM=0
}

# 读取一个 Android property；TW_* 环境变量用于无 root 的仿真验证。
tw_getprop() {
    local _n=$1 _v=""
    case "$_n" in
        ro.product.brand) _v=${TW_BRAND:-} ;;
        ro.product.manufacturer) _v=${TW_MANUFACTURER:-} ;;
        ro.product.name) _v=${TW_PRODUCT:-} ;;
        ro.product.model) _v=${TW_MODEL:-} ;;
        ro.product.device) _v=${TW_DEVICE:-} ;;
        ro.soc.model) _v=${TW_SOC:-} ;;
        ro.soc.manufacturer) _v=${TW_SOC_MANUFACTURER:-} ;;
        ro.board.platform) _v=${TW_BOARD_PLATFORM:-} ;;
        ro.boot.hardware) _v=${TW_HARDWARE:-} ;;
        ro.build.version.release) _v=${TW_ANDROID:-} ;;
        ro.build.fingerprint) _v=${TW_FINGERPRINT:-} ;;
        ro.build.version.incremental) _v=${TW_BUILD_INCREMENTAL:-} ;;
        ro.miui.ui.version.name) _v=${TW_MIUI:-} ;;
        ro.mi.os.version.name) _v=${TW_HYPEROS:-} ;;
        ro.build.version.oplusrom) _v=${TW_OPLUS_ROM:-} ;;
        ro.build.version.opporom) _v=${TW_OPLUS_ROM:-} ;;
        ro.build.version.realme) _v=${TW_REALME_ROM:-} ;;
        sys.boot_completed) _v=${TW_BOOT_COMPLETED:-} ;;
    esac
    if [ -z "$_v" ]; then
        if command -v getprop >/dev/null 2>&1; then
            _v=$(getprop "$_n" 2>/dev/null)
        fi
    fi
    OUT_PROP=$_v
}

tw_lower() {
    OUT_LOWER=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
}

# 设备/厂商分类。结果：
#   OUT_FAMILY=xiaomi|oplus|other
#   OUT_XRING=0|1
#   OUT_COMPAT=target|other|excluded
#   OUT_CONTROL_ALLOWED=0|1
tw_detect_device() {
    local _brand _mfr _prod _model _device _soc _socmfr _board _hw _miui _hyper _oplus _realme _all
    tw_getprop ro.product.brand; _brand=$OUT_PROP
    tw_getprop ro.product.manufacturer; _mfr=$OUT_PROP
    tw_getprop ro.product.name; _prod=$OUT_PROP
    tw_getprop ro.product.model; _model=$OUT_PROP
    tw_getprop ro.product.device; _device=$OUT_PROP
    tw_getprop ro.soc.model; _soc=$OUT_PROP
    tw_getprop ro.soc.manufacturer; _socmfr=$OUT_PROP
    tw_getprop ro.board.platform; _board=$OUT_PROP
    tw_getprop ro.boot.hardware; _hw=$OUT_PROP
    tw_getprop ro.miui.ui.version.name; _miui=$OUT_PROP
    tw_getprop ro.mi.os.version.name; _hyper=$OUT_PROP
    tw_getprop ro.build.version.oplusrom; _oplus=$OUT_PROP
    tw_getprop ro.build.version.realme; _realme=$OUT_PROP

    OUT_BRAND=$_brand; OUT_MANUFACTURER=$_mfr; OUT_PRODUCT=$_prod; OUT_MODEL=$_model
    OUT_DEVICE=$_device; OUT_SOC=$_soc; OUT_SOC_MANUFACTURER=$_socmfr
    OUT_BOARD_PLATFORM=$_board; OUT_HARDWARE=$_hw

    tw_lower "$_brand $_mfr $_prod"
    _all=$OUT_LOWER
    OUT_FAMILY=other
    case "$_all" in
        *xiaomi*|*redmi*|*poco*) OUT_FAMILY=xiaomi ;;
        *oneplus*|*oppo*|*realme*|*oplus*) OUT_FAMILY=oplus ;;
    esac
    if [ "$OUT_FAMILY" = "other" ]; then
        if [ -n "$_miui" ] || [ -n "$_hyper" ]; then OUT_FAMILY=xiaomi; fi
    fi
    if [ "$OUT_FAMILY" = "other" ]; then
        if [ -n "$_oplus" ] || [ -n "$_realme" ]; then OUT_FAMILY=oplus; fi
    fi

    tw_lower "$_soc $_socmfr $_board $_hw $_model"
    case "$OUT_LOWER" in
        *xring*|*玄戒*) OUT_XRING=1 ;;
        *) OUT_XRING=0 ;;
    esac

    if [ "$OUT_XRING" = 1 ]; then
        OUT_COMPAT=excluded
        OUT_CONTROL_ALLOWED=0
    elif [ "$OUT_FAMILY" = "xiaomi" ] || [ "$OUT_FAMILY" = "oplus" ]; then
        OUT_COMPAT=target
        OUT_CONTROL_ALLOWED=1
    else
        OUT_COMPAT=other
        OUT_CONTROL_ALLOWED=1
    fi
    return 0
}

tw_boot_completed() {
    tw_getprop sys.boot_completed
    [ "$OUT_PROP" = 1 ]
}

# 是否发现标准 CPU 温度区（含 MediaTek AP/CPU 名称）。
tw_cpu_zone_match() {
    tw_lower "$1"
    case "$OUT_LOWER" in
        cpuss*|gpu*|*gpu*|*volt*|*pmic*|*battery*|*vbat*|*charg*|*usb*|*wifi*|*modem*|*skin*|*quiet*|*conn*|*pa_therm*|*flash*)
            return 1 ;;
        cpu*|*cpu*|mtktscpu*|mtktsap*|*tscpu*|*tsap*|*ap-thermal*|*ap_thermal*)
            return 0 ;;
    esac
    return 1
}

# 将 sysfs 的 cpulist（如 "0 1 2 3"、"0-3,6"）展开成空格分隔的 CPU 列表。
tw_expand_cpulist() {
    local _input=$1 _oldifs _part _tok _a _b _i _out=""
    _oldifs=$IFS
    IFS=','
    for _part in $_input; do
        IFS=' '
        for _tok in $_part; do
            case "$_tok" in
                *-*)
                    _a=${_tok%-*}
                    _b=${_tok#*-}
                    if tw_is_uint "$_a" && tw_is_uint "$_b" && [ "$_a" -le "$_b" ] && [ $(( _b - _a )) -le 255 ]; then
                        _i=$_a
                        while [ "$_i" -le "$_b" ]; do
                            _out="$_out $_i"
                            _i=$(( _i + 1 ))
                        done
                    fi
                    ;;
                *)
                    if tw_is_uint "$_tok"; then _out="$_out $_tok"; fi
                    ;;
            esac
        done
        IFS=','
    done
    IFS=$_oldifs
    if [ -n "$_out" ]; then OUT_CPUS=${_out# }; else OUT_CPUS=""; fi
}

# 毫摄氏度字符串 -> OUT_MC；负温度按向下取整。坏值/未连接传感器返回 1。
tw_to_mc() {
    local sg nu
    OUT_MC=0
    case "$1" in
        ''|-) return 1 ;;
        -*) sg=-1; nu=${1#-} ;;
        *)  sg=1;  nu=$1 ;;
    esac
    case "$nu" in
        ''|*[!0-9]*) return 1 ;;
    esac
    if [ "$sg" = -1 ]; then OUT_MC=$(( -nu )); else OUT_MC=$nu; fi
    # 未连接的传感器常报 -273，视为无效
    [ "$OUT_MC" -le -100000 ] && return 1
    return 0
}

# 发现 CPU 集群。输出（每个集群 i，0..CL_COUNT-1）：
#   CL_CPU_i   代表 CPU 号
#   CL_CPUS_i  related_cpus 列表（如 "0 1 2 3 4 5"）
#   CL_NODE_i  cpufreq 节点目录
#   CL_MAX_i   cpuinfo_max_freq（失败时用 scaling_max_freq）
#   CL_MIN_i   cpuinfo_min_freq（失败时用 scaling_min_freq）
#   CL_TBL_i   可用频率表（空格分隔）
tw_discover_clusters() {
    local _pd _rel _cpu _cd _v _n _seen _c _first _tok
    CL_COUNT=0
    _seen=" "

    # 首选现代内核统一的 policy 目录
    for _pd in "$SYS"/devices/system/cpu/cpufreq/policy*; do
        [ -d "$_pd" ] || continue
        _rel=""
        IFS= read -r _rel < "$_pd/related_cpus" 2>/dev/null
        if [ -z "$_rel" ]; then
            IFS= read -r _rel < "$_pd/affected_cpus" 2>/dev/null
        fi
        if [ -n "$_rel" ]; then tw_expand_cpulist "$_rel"; _rel=$OUT_CPUS; fi
        _cpu=""
        for _tok in $_rel; do
            if tw_is_uint "$_tok" && [ -e "$SYS/devices/system/cpu/cpu$_tok/cpufreq/scaling_max_freq" ]; then
                _cpu=$_tok
                break
            fi
        done
        if [ -z "$_cpu" ]; then
            _cpu=${_pd##*/policy}
            tw_is_uint "$_cpu" || continue
        fi
        _cd="$SYS/devices/system/cpu/cpu$_cpu/cpufreq"
        [ -e "$_cd/scaling_max_freq" ] || _cd=$_pd
        [ -e "$_cd/scaling_max_freq" ] || continue
        _n=$CL_COUNT
        [ "$_n" -ge "$TW_MAX_CLUSTERS" ] && break

        _v=""
        IFS= read -r _v < "$_cd/cpuinfo_max_freq" 2>/dev/null
        if ! tw_is_uint "$_v"; then
            IFS= read -r _v < "$_cd/scaling_max_freq" 2>/dev/null
        fi
        tw_is_uint "$_v" || _v=""
        _n=$CL_COUNT
        eval "CL_CPU_$_n=\$_cpu"
        eval "CL_CPUS_$_n=\$_rel"
        eval "CL_NODE_$_n=\$_cd"
        eval "CL_MAX_$_n=\$_v"

        _v=""
        IFS= read -r _v < "$_cd/cpuinfo_min_freq" 2>/dev/null
        if ! tw_is_uint "$_v"; then
            IFS= read -r _v < "$_cd/scaling_min_freq" 2>/dev/null
        fi
        tw_is_uint "$_v" || _v=""
        eval "CL_MIN_$_n=\$_v"

        _v=""
        IFS= read -r _v < "$_cd/scaling_available_frequencies" 2>/dev/null
        if [ -z "$_v" ] && [ "$_cd" != "$_pd" ]; then
            IFS= read -r _v < "$_pd/scaling_available_frequencies" 2>/dev/null
        fi
        if [ -z "$_v" ] && [ -r "$_cd/stats/time_in_state" ]; then
            while read -r _c _tok; do
                tw_is_uint "$_c" || continue
                _v="$_v $_c"
            done < "$_cd/stats/time_in_state"
        fi
        eval "CL_TBL_$_n=\$_v"
        CL_COUNT=$(( CL_COUNT + 1 ))
    done

    # 老内核没有 cpufreq/policy* 时，按 cpuN/cpufreq 去重发现
    if [ "$CL_COUNT" -eq 0 ]; then
        for _cd in "$SYS"/devices/system/cpu/cpu*/cpufreq; do
            [ -d "$_cd" ] || continue
            _rel=""
            IFS= read -r _rel < "$_cd/related_cpus" 2>/dev/null
            if [ -z "$_rel" ]; then
                IFS= read -r _rel < "$_cd/affected_cpus" 2>/dev/null
            fi
            if [ -n "$_rel" ]; then tw_expand_cpulist "$_rel"; _rel=$OUT_CPUS; fi
            _first=""
            for _tok in $_rel; do
                if tw_is_uint "$_tok" && [ -e "$SYS/devices/system/cpu/cpu$_tok/cpufreq/scaling_max_freq" ]; then
                    _first=$_tok
                    break
                fi
            done
            if [ -z "$_first" ]; then
                _first=${_cd%/cpufreq}
                _first=${_first##*/cpu}
            fi
            tw_is_uint "$_first" || continue
            case "$_seen" in
                *" $_first "*) continue ;;
            esac
            _seen="$_seen$_first "
            _n=$CL_COUNT
            [ "$_n" -ge "$TW_MAX_CLUSTERS" ] && break

            _v=""
            IFS= read -r _v < "$_cd/cpuinfo_max_freq" 2>/dev/null
            if ! tw_is_uint "$_v"; then
                IFS= read -r _v < "$_cd/scaling_max_freq" 2>/dev/null
            fi
            tw_is_uint "$_v" || _v=""
            eval "CL_CPU_$_n=\$_first"
            eval "CL_CPUS_$_n=\$_rel"
            eval "CL_NODE_$_n=\$_cd"
            eval "CL_MAX_$_n=\$_v"

            _v=""
            IFS= read -r _v < "$_cd/cpuinfo_min_freq" 2>/dev/null
            if ! tw_is_uint "$_v"; then
                IFS= read -r _v < "$_cd/scaling_min_freq" 2>/dev/null
            fi
            tw_is_uint "$_v" || _v=""
            eval "CL_MIN_$_n=\$_v"

            _v=""
            IFS= read -r _v < "$_cd/scaling_available_frequencies" 2>/dev/null
            if [ -z "$_v" ] && [ -r "$_cd/stats/time_in_state" ]; then
                while read -r _c _tok; do
                    tw_is_uint "$_c" || continue
                    _v="$_v $_c"
                done < "$_cd/stats/time_in_state"
            fi
            eval "CL_TBL_$_n=\$_v"
            CL_COUNT=$(( CL_COUNT + 1 ))
        done
    fi
}

# 去掉发现失败（节点不存在/没有有效最大频率）的集群，并压缩索引。
tw_validate_clusters() {
    local _i=0 _n=0 _max _min _node _cpu _cpus _tbl
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_max=\$CL_MAX_$_i"
        eval "_min=\$CL_MIN_$_i"
        eval "_node=\$CL_NODE_$_i"
        eval "_cpu=\$CL_CPU_$_i"
        eval "_cpus=\$CL_CPUS_$_i"
        eval "_tbl=\$CL_TBL_$_i"
        if tw_is_uint "$_max" && [ "$_max" -gt 0 ] && [ -e "$_node/scaling_max_freq" ]; then
            tw_is_uint "$_min" || _min=0
            [ "$_min" -gt "$_max" ] && _min=$_max
            eval "CL_CPU_$_n=\$_cpu"
            eval "CL_CPUS_$_n=\$_cpus"
            eval "CL_NODE_$_n=\$_node"
            eval "CL_MAX_$_n=\$_max"
            eval "CL_MIN_$_n=\$_min"
            eval "CL_TBL_$_n=\$_tbl"
            _n=$(( _n + 1 ))
        fi
        _i=$(( _i + 1 ))
    done
    CL_COUNT=$_n
}

# 读取 ceilings 文件：支持 v0.4.2 的 SILVER_CEIL/PRIME_CEIL 和新的 CLUSTERn_CEIL。
# 输出 CL_CEIL_i（配置值，未升级覆盖；缺失/非法/越界时取集群最大值）。
tw_load_ceilings() {
    local _file=$1 _k _v _c0 _c1 _c2 _c3 _i _max _cfg _x
    _c0=""; _c1=""; _c2=""; _c3=""
    if [ -f "$_file" ]; then
        while IFS='=' read -r _k _v; do
            case "$_k" in
                SILVER_CEIL|CLUSTER0_CEIL) tw_is_uint "$_v" && { tw_norm "$_v"; _c0=$OUT_NUM; } ;;
                PRIME_CEIL|CLUSTER1_CEIL)  tw_is_uint "$_v" && { tw_norm "$_v"; _c1=$OUT_NUM; } ;;
                CLUSTER2_CEIL)             tw_is_uint "$_v" && { tw_norm "$_v"; _c2=$OUT_NUM; } ;;
                CLUSTER3_CEIL)             tw_is_uint "$_v" && { tw_norm "$_v"; _c3=$OUT_NUM; } ;;
            esac
        done < "$_file"
    fi
    _i=0
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_cfg=\$_c$_i"
        eval "_max=\$CL_MAX_$_i"
        tw_is_uint "$_max" || _max=0
        if ! tw_is_uint "$_cfg" || [ "$_cfg" -le 0 ]; then _cfg=$_max; fi
        if [ "$_max" -gt 0 ] && [ "$_cfg" -gt "$_max" ]; then _cfg=$_max; fi
        eval "_x=\$CL_MIN_$_i"
        tw_is_uint "$_x" || _x=0
        if [ "$_cfg" -lt "$_x" ]; then _cfg=$_x; fi
        eval "CL_CEIL_$_i=\$_cfg"
        _i=$(( _i + 1 ))
    done
}

# 首次生成 ceilings（尽量保留旧文件格式的前两个键，便于回退 v0.4.2）
tw_write_default_ceilings() {
    local _file=$1 _i _k; local _vals=""
    _i=0
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_k=\$CL_MAX_$_i"
        tw_is_uint "$_k" || _k=0
        if [ "$_i" -eq 0 ]; then _vals="${_vals}SILVER_CEIL=$_k\n"
        elif [ "$_i" -eq 1 ]; then _vals="${_vals}PRIME_CEIL=$_k\n"
        else _vals="${_vals}CLUSTER${_i}_CEIL=$_k\n"
        fi
        _i=$(( _i + 1 ))
    done
    printf "$_vals" > "$_file.tmp" 2>/dev/null && mv -f "$_file.tmp" "$_file" 2>/dev/null
}

# 发现 CPU 温度区。存完整 temp 路径到 CPU_ZONES，并设置 CPU_ZONE_KIND。
tw_scan_cpu_zones() {
    local _z _ty _list="" _phys_list="" _vendor_list=""
    for _z in "$SYS"/class/thermal/thermal_zone*; do
        [ -d "$_z" ] || continue
        _ty=""
        IFS= read -r _ty < "$_z/type" 2>/dev/null
        case "$_ty" in
            # 明确不是 CPU 结温
            cpuss*|gpu*|GPU*|*gpu*|*volt*|*pmic*|*battery*|*vbat*|*charg*|*usb*|*wifi*|*modem*)
                continue
                ;;
            cpu_therm*|cpu-therm*)
                _vendor_list="$_vendor_list $_z/temp"
                ;;
            cpu-*|cpu_*|cpu[0-9]*|cpu|CPU)
                # 带数字的 cpu 温区视作物理/簇温区；cpu_therm、虚拟温区
                # 单独收集，用于没有明确物理温区时的兼容回退/诊断。
                _phys_list="$_phys_list $_z/temp"
                ;;
            mtktscpu*|*cpu*)
                # 小米/红米常见 cpu_therm 是虚拟/厂商加权温区；在没有明确
                # 物理 CPU 温区时才允许作为 vendor 回退。
                case "$_ty" in
                    *cpu_therm*|*cpu-therm*|*cpu_therm_*|*cpu-therm-*)
                        _vendor_list="$_vendor_list $_z/temp"
                        ;;
                    *virtual*|*vts*|*therm*)
                        _vendor_list="$_vendor_list $_z/temp"
                        ;;
                    *)
                        _list="$_list $_z/temp"
                        ;;
                esac
                ;;
        esac
    done
    if [ -n "$_phys_list" ]; then
        _list=$_phys_list
        CPU_ZONE_KIND="cpu"
    elif [ -n "$_vendor_list" ]; then
        _list="$_vendor_list"
        CPU_ZONE_KIND="vendor"
    fi
    if [ -z "$_list" ]; then
        # 部分 MTK/欧加老机型只暴露 SoC 级传感器；没有 CPU 专用区时回退，
        # 并由 UI 显式标出 sensor_kind=fallback，避免把 SoC 温度误认为结温。
        for _z in "$SYS"/class/thermal/thermal_zone*; do
            [ -d "$_z" ] || continue
            _ty=""
            IFS= read -r _ty < "$_z/type" 2>/dev/null
            case "$_ty" in
                cpuss*|soc*|apc*|tscpu*) _list="$_list $_z/temp" ;;
            esac
        done
        if [ -n "$_list" ]; then CPU_ZONE_KIND="fallback"; else CPU_ZONE_KIND="none"; fi
    else
        [ -n "$CPU_ZONE_KIND" ] || CPU_ZONE_KIND="cpu"
    fi
    CPU_ZONES=$_list
}

# 读取所有已发现 CPU 区，输出最高结温（毫摄氏度）OUT_MC 与整数 OUT_C。
tw_read_cpu_temp() {
    local _f _t _best=""
    for _f in $CPU_ZONES; do
        _t=""
        IFS= read -r _t < "$_f" 2>/dev/null
        tw_to_mc "$_t" || continue
        if [ -z "$_best" ] || [ "$OUT_MC" -gt "$_best" ]; then
            _best=$OUT_MC
        fi
    done
    [ -n "$_best" ] || return 1
    OUT_MC=$_best
    OUT_C=$(( _best / 1000 ))
    return 0
}

# 读取 CPU 温区里“真正会由内核参与降频”的最低 passive trip。
# 规则：
# - 只看已发现的物理 CPU 温区（CPU_ZONES）；
# - 读取 trip_point_N_temp 和对应的 trip_point_N_type；
# - 跳过 critical / reset / hot / shutdown 等安全阈值；
# - 只接受 passive 类型，避免把 125C passive 安全点或 critical 误当成降频点；
# - 50~130C 之外的读数视为无效；
# - 无 passive 时返回 1，调用方应显示 unknown 而不是猜测。
# 输出 OUT_TRIP_C（整数℃）、OUT_TRIP_KIND=passive|none、OUT_TRIP_ZONE、OUT_TRIP_INDEX。
tw_read_kernel_trip_c() {
    local _f _z _tf _v _best="" _bestz="" _besti="" _c _tty _lt _idx
    OUT_TRIP_C=0
    OUT_TRIP_KIND=none
    OUT_TRIP_ZONE=""
    OUT_TRIP_INDEX=""
    for _f in $CPU_ZONES; do
        _z=${_f%/temp}
        for _tf in "$_z"/trip_point_*_temp; do
            [ -f "$_tf" ] || continue
            _v=""
            IFS= read -r _v < "$_tf" 2>/dev/null
            tw_to_mc "$_v" || continue
            _c=$(( OUT_MC / 1000 ))
            [ "$_c" -ge 50 ] && [ "$_c" -le 130 ] || continue
            _tty=""
            IFS= read -r _tty < "${_tf%_temp}_type" 2>/dev/null
            tw_lower "$_tty"; _lt=$OUT_LOWER
            case "$_lt" in
                passive|*passive*)
                    ;;
                *)
                    continue ;;
            esac
            _idx=${_tf##*trip_point_}
            _idx=${_idx%_temp}
            if [ -z "$_best" ] || [ "$_c" -lt "$_best" ]; then
                _best=$_c
                _bestz=${_z##*/thermal_zone}
                _besti=$_idx
            fi
        done
    done
    if [ -n "$_best" ]; then
        OUT_TRIP_C=$_best
        OUT_TRIP_KIND=passive
        OUT_TRIP_ZONE=$_bestz
        OUT_TRIP_INDEX=$_besti
        return 0
    fi
    return 1
}

# CPU cooling 是否已激活（包含小米 thermal-cpufreq-* 与 MediaTek 常见名称）。
tw_cpu_cooling_limited() {
    local _c _ty _cs _lt
    for _c in "$SYS"/class/thermal/cooling_device*; do
        [ -d "$_c" ] || continue
        _ty=""
        IFS= read -r _ty < "$_c/type" 2>/dev/null
        tw_lower "$_ty"; _lt=$OUT_LOWER
        case "$_lt" in
            cpufreq-cpu*|cpu-cluster*|thermal-cpufreq-*|mtk-cpufreq-*|mtk-cluster-*|cpu-hotplug*|cpu-isolate*|cpu-pause*) ;;
            *) continue ;;
        esac
        _cs=""
        IFS= read -r _cs < "$_c/cur_state" 2>/dev/null
        case "$_cs" in
            ''|*[!0-9]*) ;;
            *) [ "$_cs" -gt 0 ] && return 0 ;;
        esac
    done
    return 1
}


# 所有已发现集群的 governor 都是 powersave 时返回 0。
tw_all_powersave() {
    local _i=0 _node _gov
    [ "${CL_COUNT:-0}" -gt 0 ] || return 1
    while [ "$_i" -lt "$CL_COUNT" ]; do
        eval "_node=\$CL_NODE_$_i"
        _gov=""
        IFS= read -r _gov < "$_node/scaling_governor" 2>/dev/null
        [ "$_gov" = "powersave" ] || return 1
        _i=$(( _i + 1 ))
    done
    return 0
}

# 修复被外部锁为 powersave 的 governor。只处理 gov=powersave 的集群；
# 如果该集群 scaling_min_freq == scaling_max_freq（被锁在固定频率），
# 同时把 min/max 恢复到 cpuinfo 范围，避免只换 governor 而频率仍不动。
# 输出：OUT_GOV_CHANGED、OUT_GOV_MIN、OUT_GOV_MAX、OUT_GOV_NAME。
tw_repair_governor() {
    local _i=0 _node _gov _avail _pick _min _max _imin _imax _g
    OUT_GOV_CHANGED=0; OUT_GOV_MIN=0; OUT_GOV_MAX=0; OUT_GOV_NAME=""
    while [ "$_i" -lt "${CL_COUNT:-0}" ]; do
        eval "_node=\$CL_NODE_$_i"
        eval "_imin=\$CL_MIN_$_i"
        eval "_imax=\$CL_MAX_$_i"
        _gov=""; _avail=""; _pick=""; _min=""; _max=""
        IFS= read -r _gov < "$_node/scaling_governor" 2>/dev/null
        if [ "$_gov" = "powersave" ]; then
            IFS= read -r _avail < "$_node/scaling_available_governors" 2>/dev/null
            if [ -n "$_avail" ]; then
                for _g in walt schedutil ondemand interactive conservative performance; do
                    case " $_avail " in
                        *" $_g "*) _pick=$_g; break ;;
                    esac
                done
            else
                _pick="walt"
            fi
            if [ -n "$_pick" ]; then
                IFS= read -r _min < "$_node/scaling_min_freq" 2>/dev/null
                IFS= read -r _max < "$_node/scaling_max_freq" 2>/dev/null
                if tw_is_uint "$_min" && tw_is_uint "$_max" && [ "$_min" = "$_max" ] &&
                   tw_is_uint "$_imin" && tw_is_uint "$_imax" && [ "$_imin" -gt 0 ] && [ "$_imax" -gt 0 ]; then
                    if [ "$_min" -gt "$_imin" ]; then
                        chmod 644 "$_node/scaling_min_freq" 2>/dev/null
                        ( echo "$_imin" > "$_node/scaling_min_freq" ) 2>/dev/null
                        OUT_GOV_MIN=$(( OUT_GOV_MIN + 1 ))
                    fi
                    if [ "$_max" -lt "$_imax" ]; then
                        chmod 644 "$_node/scaling_max_freq" 2>/dev/null
                        ( echo "$_imax" > "$_node/scaling_max_freq" ) 2>/dev/null
                        OUT_GOV_MAX=$(( OUT_GOV_MAX + 1 ))
                    fi
                fi
                chmod 644 "$_node/scaling_governor" 2>/dev/null
                ( echo "$_pick" > "$_node/scaling_governor" ) 2>/dev/null
                IFS= read -r _gov < "$_node/scaling_governor" 2>/dev/null
                if [ "$_gov" = "$_pick" ]; then
                    OUT_GOV_CHANGED=$(( OUT_GOV_CHANGED + 1 ))
                    OUT_GOV_NAME=$_pick
                fi
            fi
        fi
        _i=$(( _i + 1 ))
    done
    [ "$OUT_GOV_CHANGED" -gt 0 ] || return 1
    return 0
}
