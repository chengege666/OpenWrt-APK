#!/bin/sh
# plugins/nailink.sh - NaiLink 代理管理插件模块
# 来源: https://github.com/slobys/NaiLink

# 判断包是否已安装（兼容 apk / opkg）
_nailink_pkg_installed() {
    local pkg="$1"
    [ -n "$pkg" ] || return 1

    if command -v apk >/dev/null 2>&1 && apk info -e "$pkg" >/dev/null 2>&1; then
        return 0
    fi
    if command -v opkg >/dev/null 2>&1 && opkg list-installed 2>/dev/null | grep -q "^${pkg} "; then
        return 0
    fi
    return 1
}

# 检测与 Daed / Daede 的包冲突（互斥，不能共存）
_nailink_check_conflict() {
    if _nailink_pkg_installed "daed" || _nailink_pkg_installed "luci-app-daed"; then
        echo "[错误] 检测到已安装 Daed / Daede（daed 或 luci-app-daed）"
        echo "[提示] NaiLink 与 Daed / Daede 互斥，无法共存"
        echo "[提示] 请先在 卸载插件 菜单中卸载 Daed(10) 或 Daede(23)，再安装 NaiLink"
        return 1
    fi
    return 0
}

# 在发布清单中查找唯一匹配记录
# 参数: $1=manifest文件 $2=格式(apk) $3=架构 $4=包名
# 输出: 匹配行（TSV：格式 架构 包名 文件名 SHA256 版本）
_nailink_manifest_record() {
    awk -F '\t' -v fmt="$2" -v arch="$3" -v pkg="$4" '
        !/^#/ && NF==6 && $1==fmt && $2==arch && $3==pkg { line=$0; count++ }
        END { if (count!=1) exit 1; print line }' "$1"
}

# ---------- BTF 补齐（对齐 NaiLink 官方 install.sh）----------

# 读取 /etc/openwrt_release 中单引号包裹的字段
_nailink_release_value() {
    awk -F "'" -v key="$1" '
        $1 == key "=" && NF == 3 && $3 == "" { value=$2; count++ }
        END { if (count != 1) exit 1; print value }
    ' /etc/openwrt_release 2>/dev/null
}

# CPU 架构 -> manifest 中 btf-probe / kernel-btf 使用的标识
_nailink_probe_cpu() {
    case "$1" in
        x86_64)    echo x86_64 ;;
        aarch64)   echo arm64 ;;
        armv7|armv7l) echo armv7 ;;
        mipsel|mipsle) echo mipsle ;;
        mips)      echo mips ;;
        *)         return 1 ;;
    esac
}

# 已安装内核包版本（kernel-xxx 去掉前缀）
_nailink_kernel_package_version() {
    command -v apk >/dev/null 2>&1 || return 1
    apk list --installed kernel 2>/dev/null | awk '
        $1 ~ /^kernel-[0-9]/ { v=substr($1,8); count++ }
        END { if (count != 1) exit 1; print v }
    '
}

# 按固件指纹 + CPU 读取 manifest 中的 "# kernel-btf" 记录
_nailink_manifest_btf_record() {
    awk -F '\t' -v id="$1" -v cpu="$2" '
        $1 == "# kernel-btf" && NF == 6 && $2 == id && $3 == cpu { line=$0; count++ }
        END { if (count != 1) exit 1; print line }
    ' "$3"
}

# 下载并校验一条 support 记录对应的文件，成功时输出落盘路径
# 参数: $1=manifest $2=arch $3=pkg $4=base_url $5=download_dir
_nailink_fetch_support() {
    local row file sum dest actual
    row=$(_nailink_manifest_record "$1" support "$2" "$3") || return 1
    file=$(printf '%s\n' "$row" | cut -f4)
    sum=$(printf '%s\n' "$row" | cut -f5)
    case "$file" in ''|.*|*[!a-zA-Z0-9._-]*) return 1 ;; esac
    [ "${#sum}" = 64 ] || return 1
    printf '%s\n' "$sum" | grep -Eq '^[a-f0-9]+$' || return 1
    dest="$5/$file"
    download_file "$4/$file" "$dest" || return 1
    actual=$(sha256sum "$dest" 2>/dev/null | cut -d' ' -f1)
    [ "$actual" = "$sum" ] || return 1
    printf '%s\n' "$dest"
}

# 运行兼容性检查，结果写入 <dir>/compatibility.json
# 参数: $1=dir $2=probe $3=candidate(可空)
_nailink_check_compat() {
    local dir="$1" probe="$2" candidate="${3:-}"
    if [ -n "$candidate" ]; then
        DAED_BTF_PROBE="$probe" DAED_BTF_CANDIDATE="$candidate" \
            sh "$dir/daed-check" --check > "$dir/compatibility.json" 2>/dev/null
    else
        DAED_BTF_PROBE="$probe" sh "$dir/daed-check" --check \
            > "$dir/compatibility.json" 2>/dev/null
    fi
    [ -s "$dir/compatibility.json" ]
}

# 当前检查是否仍缺 BTF（只看 btf_missing，忽略其他无关 error）
# 注意：jsonfilter 在没有任何 code 字段时会返回非 0（全部 check 为 ok 时即是），
# 此时必须视为“不缺 BTF”。若写成 return 0，会把已补齐误判为仍缺，导致安装中止。
_nailink_btf_missing() {
    local codes
    command -v jsonfilter >/dev/null 2>&1 || return 1
    codes=$(jsonfilter -i "$1/compatibility.json" -e '@.checks[*].code' 2>/dev/null) || return 1
    printf '%s\n' "$codes" | grep -qx btf_missing
}

# 兼容性检查是否完全通过（无 error）；用于确认候选 BTF 真正可用
_nailink_compat_ok() {
    local ok
    command -v jsonfilter >/dev/null 2>&1 || return 1
    ok=$(jsonfilter -i "$1/compatibility.json" -e '@.compatible' 2>/dev/null) || return 1
    [ "$ok" = true ]
}

# 从固件自身软件源补齐 vmlinux-btf（严格匹配当前内核版本）
_nailink_btf_from_feed() {
    local kernel="$1" btf_version btf_revision
    command -v apk >/dev/null 2>&1 || return 1
    echo "[BTF] 检查固件软件源中的 vmlinux-btf..."
    if command -v timeout >/dev/null 2>&1; then
        timeout 90 apk update >/dev/null 2>&1 || return 1
        btf_version=$(timeout 90 apk search -x vmlinux-btf 2>/dev/null)
    else
        apk update >/dev/null 2>&1 || return 1
        btf_version=$(apk search -x vmlinux-btf 2>/dev/null)
    fi
    btf_version=$(printf '%s\n' "$btf_version" | awk '$1 ~ /^vmlinux-btf-/ {sub(/^vmlinux-btf-/,"",$1); print $1}' | sort -u)
    btf_revision=${btf_version#"$kernel"-}
    [ "$btf_revision" != "$btf_version" ] || return 1
    case "$btf_revision" in ''|*[!0-9r]*) return 1 ;; esac
    printf '%s\n' "$btf_revision" | grep -Eq '^r?[0-9]+$' || return 1
    if command -v timeout >/dev/null 2>&1; then
        timeout 90 apk add "vmlinux-btf=$btf_version" >/dev/null 2>&1 || return 1
    else
        apk add "vmlinux-btf=$btf_version" >/dev/null 2>&1 || return 1
    fi
    echo "[BTF] 已从软件源安装 vmlinux-btf=$btf_version"
    return 0
}

# 从 NaiLink 发布包补齐备用 BTF
# 参数: $1=dir $2=manifest $3=base_url $4=selected_arch $5=probe $6=kernel $7=probe_cpu
_nailink_btf_from_release() {
    local dir="$1" manifest="$2" base_url="$3" selected_arch="$4" probe="$5" kernel="$6" probe_cpu="$7"
    local firmware release revision target arch kpkg identity row asset sum dest actual
    local btf_dest tmp
    firmware=$(_nailink_release_value DISTRIB_ID) || return 1
    release=$(_nailink_release_value DISTRIB_RELEASE) || return 1
    revision=$(_nailink_release_value DISTRIB_REVISION) || return 1
    target=$(_nailink_release_value DISTRIB_TARGET) || return 1
    arch=$(_nailink_release_value DISTRIB_ARCH) || return 1
    [ "$arch" = "$selected_arch" ] || return 1
    kpkg=$(_nailink_kernel_package_version) || return 1
    identity=$(printf '%s\n' "$firmware" "$release" "$revision" "$target" "$arch" \
        apk "$kernel" "$kpkg" | sha256sum)
    identity=${identity%% *}
    row=$(_nailink_manifest_btf_record "$identity" "$probe_cpu" "$manifest") || return 1
    asset=$(printf '%s\n' "$row" | cut -f4)
    case "$asset" in nailink-btf-*.btf) ;; *) return 1 ;; esac
    sum=$(printf '%s\n' "$row" | cut -f5)
    [ "${#sum}" = 64 ] || return 1
    printf '%s\n' "$sum" | grep -Eq '^[a-f0-9]+$' || return 1
    dest="$dir/$asset"
    echo "[BTF] 找到匹配的备用 BTF: $asset"
    download_file "$base_url/$asset" "$dest" || return 1
    actual=$(sha256sum "$dest" 2>/dev/null | cut -d' ' -f1)
    [ "$actual" = "$sum" ] || { echo "[错误] 备用 BTF SHA-256 不匹配"; return 1; }
    if ! _nailink_check_compat "$dir" "$probe" "$dest"; then
        echo "[错误] 备用 BTF 兼容性检查执行失败"
        return 1
    fi
    if _nailink_btf_missing "$dir"; then
        echo "[错误] 备用 BTF 未被识别：与当前内核 $kernel 不匹配"
        echo "[诊断] $(cat "$dir/compatibility.json" 2>/dev/null)"
        return 1
    fi
    btf_dest="/usr/lib/debug/boot/vmlinux-$kernel"
    [ -e "$btf_dest" ] && return 1
    mkdir -p "${btf_dest%/*}" 2>/dev/null || return 1
    tmp=$(mktemp "${btf_dest%/*}/.nailink-btf.XXXXXX" 2>/dev/null) || return 1
    if cp "$dest" "$tmp" 2>/dev/null && chmod 644 "$tmp" 2>/dev/null; then
        # ln -T 在部分 BusyBox 版本不可用，失败时回退到普通 ln（目标已确认不存在）
        if ln -T "$tmp" "$btf_dest" 2>/dev/null || ln "$tmp" "$btf_dest" 2>/dev/null; then
            rm -f "$tmp" 2>/dev/null
            echo "[BTF] 备用 BTF 已安装: $btf_dest"
            return 0
        fi
    fi
    rm -f "$tmp" 2>/dev/null
    echo "[错误] 备用 BTF 写入 $btf_dest 失败"
    return 1
}

# 四级补齐入口；成功返回 0，失败返回 1（调用方应中止安装）
# 参数: $1=dir $2=manifest $3=base_url $4=selected_arch $5=probe_cpu
_nailink_ensure_btf() {
    local dir="$1" manifest="$2" base_url="$3" selected_arch="$4" probe_cpu="$5"
    local kernel check_dest probe_dest probe

    if ! command -v jsonfilter >/dev/null 2>&1 || [ ! -r /usr/share/libubox/jshn.sh ]; then
        echo "[错误] 缺少 jsonfilter / jshn，无法运行 BTF 兼容性检查"
        echo "[提示] 请先安装 LuCI 基础组件（luci-base）后重试"
        return 1
    fi

    kernel=$(uname -r)
    echo "[BTF] 下载兼容性检查器与 BTF 解析器..."
    check_dest=$(_nailink_fetch_support "$manifest" all check "$base_url" "$dir") || {
        echo "[错误] daed-check 下载/校验失败"; return 1; }
    probe_dest=$(_nailink_fetch_support "$manifest" "$probe_cpu" btf-probe "$base_url" "$dir") || {
        echo "[错误] btf-probe 下载/校验失败"; return 1; }
    chmod 700 "$probe_dest" 2>/dev/null
    probe="$probe_dest"

    _nailink_check_compat "$dir" "$probe" || return 1
    if ! _nailink_btf_missing "$dir"; then
        echo "[BTF] 当前内核 BTF 可用，无需补齐"
        return 0
    fi

    echo "[BTF] 当前内核缺少 BTF，尝试补齐..."
    if _nailink_btf_from_feed "$kernel" && \
       _nailink_check_compat "$dir" "$probe" && ! _nailink_btf_missing "$dir"; then
        echo "[BTF] 补齐成功（固件软件源）"
        return 0
    fi
    if _nailink_btf_from_release "$dir" "$manifest" "$base_url" "$selected_arch" \
        "$probe" "$kernel" "$probe_cpu"; then
        _nailink_check_compat "$dir" "$probe" || return 1
        if ! _nailink_btf_missing "$dir"; then
            echo "[BTF] 补齐成功（NaiLink 备用 BTF）"
            return 0
        fi
    fi
    echo "[错误] 内核 $kernel 缺少可用 BTF，软件源和 NaiLink 发布包均未取得匹配文件"
    echo "[提示] 请使用提供 BTF 的同目标固件，或手动安装与固件构建匹配的 vmlinux-btf"
    return 1
}

install_nailink() {
    echo ""
    echo "================================"
    echo " 安装 NaiLink"
    echo "================================"
    echo ""

    _nailink_check_conflict || return 1

    command -v sha256sum >/dev/null 2>&1 || { echo "[错误] 缺少 sha256sum"; return 1; }

    local owner="slobys"
    local repo="NaiLink"
    local plugin_name="nailink"

    local release_json
    release_json=$(get_latest_release "$owner" "$repo") || return 1

    local tag
    tag=$(get_release_tag "$release_json")
    if [ -z "$tag" ]; then
        echo "[错误] 无法获取版本信息"
        return 1
    fi
    echo "[版本] $tag"

    local base_url="https://github.com/${owner}/${repo}/releases/download/${tag}"
    local download_dir="${CACHE_DIR}/${plugin_name}"
    rm -rf "$download_dir"
    mkdir -p "$download_dir"

    # 下载发布清单
    if ! download_file "${base_url}/manifest.tsv" "${download_dir}/manifest.tsv"; then
        echo "[错误] 发布清单下载失败"
        return 1
    fi
    if [ "$(head -n 1 "${download_dir}/manifest.tsv")" != "# daed-openwrt-manifest-v1" ]; then
        echo "[错误] 发布清单格式无法识别"
        return 1
    fi

    # CPU 类型（发布页提供 x86_64 / ARM64 / ARMv7 / MIPS32 / MIPSel32 包）
    local machine
    machine=$(uname -m)
    case "$machine" in
        x86_64|aarch64|armv7|armv7l|mips|mipsel|mipsle) ;;
        *)
            echo "[错误] 不支持的 CPU 架构: $machine"
            return 1
            ;;
    esac
    echo "[架构] $machine"

    # 读取 apk 接受的架构列表（/etc/apk/arch 优先，回退 apk --print-arch）
    local architectures=""
    if [ -r /etc/apk/arch ]; then
        architectures=$(awk 'NF {$1=$1; if (NF!=1 || $1 !~ /^[a-zA-Z0-9_+-]+$/) exit 1; print $1}' /etc/apk/arch) || {
            echo "[错误] /etc/apk/arch 内容无效"
            return 1
        }
    fi
    if [ -z "$architectures" ]; then
        architectures=$(apk --print-arch 2>/dev/null)
    fi
    if [ -z "$architectures" ]; then
        echo "[错误] 无法读取 apk 架构"
        return 1
    fi

    # 按官方映射逐个架构匹配 daed-router 运行时包（以固件原生架构为准）
    local runtime="" selected_arch=""
    local architecture
    for architecture in $architectures; do
        case "$machine:$architecture" in
            x86_64:x86_64) ;;
            aarch64:aarch64|aarch64:aarch64_*) ;;
            armv7:arm_cortex-a*|armv7l:arm_cortex-a*) ;;
            mips:mipsel_*|mipsel:mipsel_*|mipsle:mipsel_*) ;;
            mips:mips_*) ;;
            *) continue ;;
        esac
        runtime=$(_nailink_manifest_record "${download_dir}/manifest.tsv" apk "$architecture" daed-router)
        if [ -n "$runtime" ]; then
            selected_arch="$architecture"
            break
        fi
    done

    if [ -z "$selected_arch" ]; then
        echo "[错误] 发布页没有匹配本机架构的 daed-router 包（CPU: $machine，架构列表: $architectures）"
        return 1
    fi
    echo "[匹配] daed-router 架构: $selected_arch"

    # LuCI 界面包为 all 通用架构
    local plugin
    plugin=$(_nailink_manifest_record "${download_dir}/manifest.tsv" apk all luci-app-daed-router)
    if [ -z "$plugin" ]; then
        echo "[错误] 发布清单中未找到 luci-app-daed-router"
        return 1
    fi

    # 校验两个包版本一致
    local version
    version=$(printf '%s\n' "$runtime" | cut -f6)
    if [ "$version" != "$(printf '%s\n' "$plugin" | cut -f6)" ]; then
        echo "[错误] 运行时与 LuCI 包版本不一致"
        return 1
    fi

    # CPU 类型 -> BTF 解析器标识（与 manifest 的 support 记录一致）
    local probe_cpu
    probe_cpu=$(_nailink_probe_cpu "$machine") || {
        echo "[错误] 无法确定 BTF 解析器架构: $machine"
        return 1
    }

    # BTF 补齐：dae 内核依赖匹配当前内核的 BTF，缺 BTF 则安装后无法启动
    _nailink_ensure_btf "$download_dir" "${download_dir}/manifest.tsv" \
        "$base_url" "$selected_arch" "$probe_cpu" || {
        echo "[错误] BTF 检查未通过，已停止安装（避免装后 daed 无法启动）"
        return 1
    }

    local runtime_file plugin_file runtime_sum plugin_sum
    runtime_file=$(printf '%s\n' "$runtime" | cut -f4)
    runtime_sum=$(printf '%s\n' "$runtime" | cut -f5)
    plugin_file=$(printf '%s\n' "$plugin" | cut -f4)
    plugin_sum=$(printf '%s\n' "$plugin" | cut -f5)

    if ! download_file "${base_url}/${runtime_file}" "${download_dir}/${runtime_file}"; then
        echo "[错误] daed-router 下载失败"
        return 1
    fi
    if ! download_file "${base_url}/${plugin_file}" "${download_dir}/${plugin_file}"; then
        echo "[错误] luci-app-daed-router 下载失败"
        return 1
    fi

    # SHA-256 校验
    echo "[校验] 正在校验 SHA-256..."
    local actual
    actual=$(sha256sum "${download_dir}/${runtime_file}" 2>/dev/null | cut -d' ' -f1)
    if [ "$actual" != "$runtime_sum" ]; then
        echo "[错误] daed-router SHA-256 不匹配，已停止安装"
        return 1
    fi
    actual=$(sha256sum "${download_dir}/${plugin_file}" 2>/dev/null | cut -d' ' -f1)
    if [ "$actual" != "$plugin_sum" ]; then
        echo "[错误] luci-app-daed-router SHA-256 不匹配，已停止安装"
        return 1
    fi

    echo "[安装] 正在安装..."
    cd "$download_dir" || return 1
    if apk add --allow-untrusted --force-overwrite "$runtime_file" "$plugin_file" 2>/dev/null; then
        echo "[成功] APK 安装完成"
    else
        echo "[错误] APK 安装失败"
        return 1
    fi

    echo "[修复] 修复依赖..."
    fix_dependencies

    echo "[清理] 清除 LuCI 缓存..."
    rm -rf /tmp/luci-* 2>/dev/null

    echo "[重启] 重启 LuCI..."
    restart_luci

    echo ""
    echo "[提示] 安装后请打开 LuCI：服务 → NaiLink"
    echo "[提示] 页面未更新请按 Ctrl+F5 刷新"
    show_success
    return 0
}

uninstall_nailink() {
    echo ""
    echo "================================"
    echo " 卸载 NaiLink"
    echo "================================"
    echo ""

    if ! _nailink_pkg_installed "daed-router" && ! _nailink_pkg_installed "luci-app-daed-router"; then
        echo "[提示] 未检测到 NaiLink 安装包，可能已卸载"
    fi

    # 先停止并禁用 daed 服务
    if [ -f /etc/init.d/daed ]; then
        echo "[停止] 正在停止 daed 服务..."
        /etc/init.d/daed stop 2>/dev/null || true
        /etc/init.d/daed disable 2>/dev/null || true
    fi

    echo "[卸载] 正在移除 NaiLink 包..."
    uninstall_plugin "daed-router"

    echo "[清理] 清理残留文件..."
    rm -rf /etc/daed 2>/dev/null
    rm -f /etc/config/daed /etc/config/daed.apk-new /etc/config/daed.opkg-dist 2>/dev/null
    rm -f /etc/init.d/daed /usr/bin/daed /usr/sbin/daed-router-setup /usr/sbin/nailink 2>/dev/null
    rm -rf /usr/libexec/daed /usr/share/daed-router 2>/dev/null
    rm -f /www/cgi-bin/daed-router 2>/dev/null
    rm -rf /tmp/luci-indexcache /tmp/luci-modulecache 2>/dev/null

    echo "[提示] 官方脚本的历史备份（如有）保留在 /root/daed-backups"

    echo "[重启] 重启 LuCI..."
    restart_luci

    echo "[成功] NaiLink 卸载完成"
    show_success
}

update_nailink() {
    echo ""
    echo "================================"
    echo " 更新 NaiLink"
    echo "================================"
    echo ""

    cleanup_old_cache
    install_nailink
}
