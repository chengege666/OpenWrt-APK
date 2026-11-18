#!/bin/sh
# plugins/openbox.sh - Open-Box 一体化透明代理插件模块
# 来源: https://github.com/liandu2024/Open-Box
# 安装方式: 自行下载 GitHub Release 完整安装包，校验 SHA256 后落盘到 /opt/open-box
# 说明: 仅支持 x86_64 / aarch64 路由器，要求 musl 1.2.4+（OpenWrt 24 及以上）

_OPENBOX_REPO="liandu2024/Open-Box"
_OPENBOX_ROOT="/opt/open-box"
_OPENBOX_ASSET_BASE="https://github.com/${_OPENBOX_REPO}/releases/latest/download"
_OPENBOX_ASSET=""
_OPENBOX_CORE_SVC="/etc/init.d/openbox"
_OPENBOX_PANEL_SVC="/etc/init.d/openbox-panel"
_OPENBOX_RESERVED_PORTS="9095 7853 7854 7891 53 22 80 443"

# 通用下载：curl -> wget -> uclient-fetch
_openbox_fetch() {
    local url="$1"
    local output="$2"
    local tool

    [ -n "$url" ] && [ -n "$output" ] || return 1

    for tool in curl wget uclient-fetch; do
        command -v "$tool" >/dev/null 2>&1 || continue
        rm -f "$output"
        case "$tool" in
            curl)
                curl -fL --connect-timeout 20 --max-time 1800 \
                    -o "$output" "$url" 2>/dev/null || true
                ;;
            wget)
                wget -q --timeout=60 -O "$output" "$url" 2>/dev/null || true
                ;;
            uclient-fetch)
                uclient-fetch -T 1800 -O "$output" "$url" >/dev/null 2>&1 || true
                ;;
        esac
        if [ -s "$output" ]; then
            return 0
        fi
    done

    rm -f "$output"
    return 1
}

# 优先走 GitHub 镜像加速，失败再直连
_openbox_download() {
    local url="$1"
    local output="$2"

    if [ -n "$GITHUB_MIRROR" ]; then
        echo "[镜像] 使用加速镜像: $GITHUB_MIRROR"
        if _openbox_fetch "${GITHUB_MIRROR%/}/${url}" "$output"; then
            return 0
        fi
        echo "[回退] 镜像下载失败，尝试直连..."
    fi

    _openbox_fetch "$url" "$output"
}

# 系统 musl 版本是否满足 1.2.4+（低于则随包 Node 无法运行）
_openbox_musl_ok() {
    local ld="" ver m1 m2 m3

    for ld in /lib/ld-musl-*.so.1; do
        [ -x "$ld" ] || continue
        ver=$("$ld" 2>&1 | sed -n 's/^Version \([0-9][0-9.]*\).*/\1/p' | head -n 1)
        break
    done

    case "$ver" in
        [0-9]*.[0-9]*) ;;
        *) return 0 ;;
    esac

    m1=$(echo "$ver" | cut -d. -f1)
    m2=$(echo "$ver" | cut -d. -f2)
    m3=$(echo "$ver" | cut -d. -f3)
    m3=${m3:-0}
    case "$m1$m2$m3" in
        *[!0-9]*) return 0 ;;
    esac

    [ "$m1" -gt 1 ] && return 0
    [ "$m1" -lt 1 ] && return 1
    [ "$m2" -gt 2 ] && return 0
    [ "$m2" -lt 2 ] && return 1
    [ "$m3" -ge 4 ]
}

# /opt 所在文件系统的可用空间（KB）
_openbox_free_kb() {
    local dir="/opt"

    while [ ! -d "$dir" ] && [ "$dir" != "/" ]; do
        dir=$(dirname "$dir")
    done
    [ -d "$dir" ] || dir="/"

    df -Pk "$dir" 2>/dev/null | awk 'END { print $4 }'
}

_openbox_check_env() {
    . /etc/openwrt_release 2>/dev/null

    if [ ! -r /etc/openwrt_release ]; then
        echo "[错误] 未检测到 OpenWrt 系统（缺少 /etc/openwrt_release）"
        return 1
    fi

    local raw_arch
    raw_arch=$(uname -m 2>/dev/null)
    case "$raw_arch" in
        x86_64)
            _OPENBOX_ASSET="open-box-linux-x64.tar.gz"
            ;;
        aarch64)
            _OPENBOX_ASSET="open-box-linux-arm64.tar.gz"
            ;;
        *)
            echo "[错误] 不支持的架构: ${raw_arch:-未知}"
            echo "[提示] Open-Box 仅支持 x86_64 / aarch64 路由器"
            return 1
            ;;
    esac

    echo "[系统] OpenWrt ${DISTRIB_RELEASE:-未知} ($raw_arch)"

    if ! _openbox_musl_ok; then
        echo "[错误] 固件 musl C 库低于 1.2.4，随包 Node 无法运行"
        echo "[提示] 请升级到 OpenWrt / iStoreOS 24 及以上"
        return 1
    fi

    local free_kb
    free_kb=$(_openbox_free_kb)
    case "$free_kb" in
        ''|*[!0-9]*)
            echo "[错误] 无法检测可用存储空间"
            return 1
            ;;
    esac
    if [ "$free_kb" -lt 524288 ]; then
        echo "[错误] 可用存储不足: 约 $((free_kb / 1024))MB，至少需要 512MB"
        return 1
    fi

    local mem_kb
    mem_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null)
    case "$mem_kb" in
        ''|*[!0-9]*)
            echo "[错误] 无法读取 /proc/meminfo"
            return 1
            ;;
    esac
    if [ "$mem_kb" -lt 450000 ]; then
        echo "[错误] 内存不足: 约 $((mem_kb / 1024))MB，至少需要 512MB"
        return 1
    fi

    return 0
}

# 系统依赖：缺失就地安装，失败只警告
_openbox_dep_ok() {
    case "$1" in
        kmod-tun)
            [ -e /dev/net/tun ] || { modprobe tun >/dev/null 2>&1; [ -e /dev/net/tun ]; }
            ;;
        kmod-nft-queue)
            [ -d /sys/module/nft_queue ] || modprobe nft_queue >/dev/null 2>&1
            ;;
        kmod-nft-nat)
            [ -d /sys/module/nft_redir ] || modprobe nft_redir >/dev/null 2>&1
            ;;
        kmod-veth)
            [ -d /sys/module/veth ] || modprobe veth >/dev/null 2>&1
            ;;
        ip-full)
            ip netns list >/dev/null 2>&1
            ;;
        ca-bundle)
            [ -s /etc/ssl/certs/ca-certificates.crt ]
            ;;
        *)
            return 0
            ;;
    esac
}

_openbox_install_deps() {
    local missing=""
    local d pm verb to

    for d in kmod-tun kmod-nft-queue kmod-nft-nat kmod-veth ip-full ca-bundle; do
        _openbox_dep_ok "$d" || missing="$missing $d"
    done

    if [ -z "$missing" ]; then
        echo "[依赖] 系统依赖齐全"
        return 0
    fi

    if command -v apk >/dev/null 2>&1; then
        pm="apk"
        verb="apk add"
    elif command -v opkg >/dev/null 2>&1; then
        pm="opkg"
        verb="opkg install"
    else
        echo "[警告] 缺少:${missing# }，未找到 apk / opkg，请手动安装"
        return 1
    fi

    echo "[依赖] 缺少:${missing# }，尝试安装..."
    to=""
    command -v timeout >/dev/null 2>&1 && to="timeout 180"
    $to $pm update >/dev/null 2>&1 || echo "[警告] $pm update 失败（软件源不通?），仍尝试安装"

    for d in $missing; do
        $to $verb "$d" >/dev/null 2>&1 || true
    done

    for d in $missing; do
        _openbox_dep_ok "$d" || echo "[警告] 仍缺 $d，可能影响对应功能"
    done

    return 0
}

# 端口是否被占用
_openbox_port_in_use() {
    local port="$1"

    if command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | awk '{ print $4 }' | grep -q "[:.]${port}\$"
    elif command -v ss >/dev/null 2>&1; then
        ss -lnt 2>/dev/null | awk '{ print $4 }' | grep -q "[:.]${port}\$"
    else
        return 1
    fi
}

_openbox_port_valid() {
    local port="$1"
    local r

    case "$port" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    for r in $_OPENBOX_RESERVED_PORTS; do
        [ "$port" = "$r" ] && return 1
    done
    ! _openbox_port_in_use "$port"
}

# 选择面板端口：沿用旧配置 > 3036
_openbox_choose_port() {
    local port ans

    port=$(cat "${_OPENBOX_ROOT}/data/panel-port" 2>/dev/null | tr -dc '0-9')
    [ -n "$port" ] || port=3036

    _openbox_port_valid "$port" && { echo "$port"; return 0; }

    while :; do
        printf "面板端口不可用，请输入其它端口（回车使用 %s）: " "$port" > /dev/tty 2>/dev/null || {
            echo "$port"
            return 0
        }
        read -r ans < /dev/tty 2>/dev/null || {
            echo "$port"
            return 0
        }
        ans=$(printf '%s' "$ans" | tr -d '\r\n ')
        [ -n "$ans" ] || ans="$port"
        if _openbox_port_valid "$ans"; then
            echo "$ans"
            return 0
        fi
        echo "[错误] 端口 $ans 不可用（被占用或被系统保留）"
    done
}

# 下载 -> 校验 -> 解压 -> 换入 /opt/open-box（保留 data/）
_openbox_deploy() {
    local tmp_parent="/opt"
    local dl staging old
    local asset_url sha_url tar_file want have

    mkdir -p "$tmp_parent" 2>/dev/null || tmp_parent="/var/tmp"

    dl="${tmp_parent}/.open-box-dl.$$"
    staging="${tmp_parent}/.open-box-new.$$"
    old="${tmp_parent}/.open-box-old.$$"
    asset_url="${_OPENBOX_ASSET_BASE}/${_OPENBOX_ASSET}"
    sha_url="${asset_url}.sha256"
    tar_file="${dl}/${_OPENBOX_ASSET}"

    rm -rf "$dl" "$staging" "$old"
    if ! mkdir -p "$dl"; then
        echo "[错误] 无法创建下载目录: $dl"
        return 1
    fi

    echo "[下载] ${_OPENBOX_ASSET}（约 100MB，请耐心等待）..."
    if ! _openbox_download "$asset_url" "$tar_file"; then
        echo "[错误] 安装包下载失败"
        rm -rf "$dl"
        return 1
    fi

    echo "[下载] SHA256 校验文件..."
    if ! _openbox_download "$sha_url" "${tar_file}.sha256"; then
        echo "[错误] 校验文件下载失败"
        rm -rf "$dl"
        return 1
    fi

    want=$(awk 'NR == 1 { print $1 }' "${tar_file}.sha256" 2>/dev/null)
    if ! command -v sha256sum >/dev/null 2>&1; then
        echo "[错误] 系统缺少 sha256sum，无法校验安装包"
        rm -rf "$dl"
        return 1
    fi
    have=$(sha256sum "$tar_file" 2>/dev/null | awk '{ print $1 }')
    if [ -z "$want" ] || [ "$want" != "$have" ]; then
        echo "[错误] SHA256 校验失败，已放弃安装（未改动现有文件）"
        rm -rf "$dl"
        return 1
    fi
    echo "[校验] SHA256 通过"

    if ! mkdir -p "$staging"; then
        echo "[错误] 无法创建解压目录: $staging"
        rm -rf "$dl"
        return 1
    fi

    echo "[解压] 正在解压..."
    if ! tar -xzf "$tar_file" -C "$staging" 2>/dev/null; then
        if ! busybox tar -xzf "$tar_file" -C "$staging" 2>/dev/null; then
            echo "[错误] 解压失败"
            rm -rf "$dl" "$staging"
            return 1
        fi
    fi

    if [ ! -f "${staging}/meta.json" ]; then
        echo "[错误] 安装包结构异常（缺少 meta.json）"
        rm -rf "$dl" "$staging"
        return 1
    fi

    chown -R 0:0 "$staging" 2>/dev/null
    mkdir -p "${staging}/data"

    if [ -d "$_OPENBOX_ROOT" ]; then
        echo "[停止] 停止现有 Open-Box 服务..."
        if [ -x "$_OPENBOX_PANEL_SVC" ]; then
            "$_OPENBOX_PANEL_SVC" stop >/dev/null 2>&1 || true
        fi
        if [ -x "$_OPENBOX_CORE_SVC" ]; then
            "$_OPENBOX_CORE_SVC" stop >/dev/null 2>&1 || true
        fi

        if [ -d "${_OPENBOX_ROOT}/data" ]; then
            cp -a "${_OPENBOX_ROOT}/data/." "${staging}/data/" 2>/dev/null
        fi

        if ! mv "$_OPENBOX_ROOT" "$old"; then
            echo "[错误] 无法移走现有安装目录: $_OPENBOX_ROOT"
            rm -rf "$dl" "$staging"
            return 1
        fi
    fi

    if ! mv "$staging" "$_OPENBOX_ROOT"; then
        echo "[错误] 无法写入 $_OPENBOX_ROOT"
        if [ -d "$old" ]; then
            mv "$old" "$_OPENBOX_ROOT"
        fi
        rm -rf "$dl"
        return 1
    fi

    rm -rf "$old" "$dl"
    echo "[安装] 文件已就位: $_OPENBOX_ROOT"
    return 0
}

# 服务、命令行、LuCI 页面
_openbox_install_files() {
    local root="$_OPENBOX_ROOT"
    local view_dst="/www/luci-static/resources/view/openbox"

    echo "[安装] 注册系统服务..."
    if [ ! -f "${root}/openwrt/initd/openbox" ] || [ ! -f "${root}/openwrt/initd/openbox-panel" ]; then
        echo "[错误] 安装包内缺少 init 脚本"
        return 1
    fi
    cp -f "${root}/openwrt/initd/openbox" "$_OPENBOX_CORE_SVC" || {
        echo "[错误] 无法安装 $_OPENBOX_CORE_SVC"
        return 1
    }
    cp -f "${root}/openwrt/initd/openbox-panel" "$_OPENBOX_PANEL_SVC" || {
        echo "[错误] 无法安装 $_OPENBOX_PANEL_SVC"
        return 1
    }
    chmod +x "$_OPENBOX_CORE_SVC" "$_OPENBOX_PANEL_SVC" 2>/dev/null

    if [ -f "${root}/openwrt/bin/open-box" ] && { [ ! -e /usr/bin/open-box ] || [ -L /usr/bin/open-box ]; }; then
        chmod +x "${root}/openwrt/bin/open-box" 2>/dev/null
        ln -sf "${root}/openwrt/bin/open-box" /usr/bin/open-box || \
            echo "[警告] 无法创建 /usr/bin/open-box（不影响面板）"
    fi

    echo "[安装] 安装 LuCI 页面..."
    mkdir -p "$view_dst" 2>/dev/null
    if [ -d "${root}/openwrt/luci/htdocs/luci-static/resources/view/openbox" ]; then
        cp -f "${root}/openwrt/luci/htdocs/luci-static/resources/view/openbox/"*.js "$view_dst/" 2>/dev/null || \
            echo "[警告] LuCI 视图文件安装失败"
        chmod 644 "$view_dst/"*.js 2>/dev/null
    else
        echo "[警告] 安装包内缺少 LuCI 视图文件"
    fi

    mkdir -p /usr/share/luci/menu.d 2>/dev/null
    cp -f "${root}/openwrt/luci/root/usr/share/luci/menu.d/luci-app-openbox.json" \
        /usr/share/luci/menu.d/luci-app-openbox.json 2>/dev/null || \
        echo "[警告] LuCI 菜单文件安装失败"

    mkdir -p /usr/share/rpcd/acl.d 2>/dev/null
    cp -f "${root}/openwrt/luci/root/usr/share/rpcd/acl.d/luci-app-openbox.json" \
        /usr/share/rpcd/acl.d/luci-app-openbox.json 2>/dev/null || \
        echo "[警告] LuCI ACL 文件安装失败"

    if [ -f "${root}/openwrt/bin/luci-compat.sh" ]; then
        . "${root}/openwrt/bin/luci-compat.sh"
        openbox_install_luci_compat "$root" 2>/dev/null || \
            echo "[警告] Lua LuCI 兼容入口安装失败"
    fi

    return 0
}

# 写入面板端口与下载通道标记
_openbox_write_data() {
    local port="$1"

    mkdir -p "${_OPENBOX_ROOT}/data" || {
        echo "[错误] 无法创建 ${_OPENBOX_ROOT}/data"
        return 1
    }

    if [ -n "$GITHUB_MIRROR" ]; then
        printf 'mirror\n%s\n' "$GITHUB_MIRROR" > "${_OPENBOX_ROOT}/data/channel" 2>/dev/null
    else
        printf 'direct\n' > "${_OPENBOX_ROOT}/data/channel" 2>/dev/null
    fi

    if ! printf '%s\n' "$port" > "${_OPENBOX_ROOT}/data/panel-port"; then
        echo "[错误] 无法写入面板端口文件"
        return 1
    fi

    return 0
}

_openbox_start_panel() {
    if [ ! -x "$_OPENBOX_PANEL_SVC" ]; then
        echo "[警告] 未找到 $_OPENBOX_PANEL_SVC，请稍后手动启动面板"
        return 1
    fi

    "$_OPENBOX_PANEL_SVC" enable >/dev/null 2>&1 || \
        echo "[警告] 设置面板开机自启失败"
    "$_OPENBOX_PANEL_SVC" start >/dev/null 2>&1 || \
        echo "[警告] 面板启动返回非零，请稍后访问面板确认；如不可用可在 LuCI → 服务 → Open-Box 中重试"

    return 0
}

_openbox_print_info() {
    local port="$1"
    local lan_ip="" version=""

    version=$(sed -n 's/.*"version" *: *"\([^"]*\)".*/\1/p' "${_OPENBOX_ROOT}/meta.json" 2>/dev/null | head -n 1)
    [ -n "$version" ] || version="未知版本"

    if command -v uci >/dev/null 2>&1; then
        lan_ip=$(uci -q get network.lan.ipaddr 2>/dev/null | tr ' ' '\n' | head -n 1 | cut -d/ -f1)
    fi
    if [ -z "$lan_ip" ] && command -v ip >/dev/null 2>&1; then
        lan_ip=$(ip -4 -o addr show br-lan 2>/dev/null | awk '{ print $4 }' | cut -d/ -f1 | head -n 1)
    fi

    echo ""
    echo "版本: $version"
    if [ -n "$lan_ip" ]; then
        echo "面板地址: http://${lan_ip}:${port}"
    else
        echo "面板地址: http://<路由器局域网 IP>:${port}"
    fi
    echo "首次打开面板需要设置管理密码"
    echo "命令行管理: open-box（查看密码 / 重启 / 检查升级 / 卸载）"
}

install_openbox() {
    echo ""
    echo "================================"
    echo " 安装 Open-Box"
    echo "================================"
    echo ""

    _openbox_check_env || return 1

    if [ -d "$_OPENBOX_ROOT" ] && [ -x "$_OPENBOX_PANEL_SVC" ]; then
        echo "[提示] 检测到 Open-Box 已安装，请使用「更新插件 → 28」升级"
        return 1
    fi

    _openbox_install_deps

    local port
    port=$(_openbox_choose_port)
    [ -n "$port" ] || port=3036
    echo "[端口] 面板端口: $port"

    _openbox_deploy || return 1
    _openbox_install_files || return 1
    _openbox_write_data "$port" || return 1
    _openbox_start_panel

    _openbox_print_info "$port"

    echo "[重启] 重启 LuCI..."
    restart_luci

    show_success
    return 0
}

uninstall_openbox() {
    echo ""
    echo "================================"
    echo " 卸载 Open-Box"
    echo "================================"
    echo ""

    if [ -x "$_OPENBOX_PANEL_SVC" ]; then
        echo "[停止] 停止面板服务..."
        "$_OPENBOX_PANEL_SVC" stop >/dev/null 2>&1 || true
        "$_OPENBOX_PANEL_SVC" disable >/dev/null 2>&1 || true
    fi

    if [ -x "$_OPENBOX_CORE_SVC" ]; then
        echo "[停止] 停止内核服务..."
        "$_OPENBOX_CORE_SVC" stop >/dev/null 2>&1 || true
        "$_OPENBOX_CORE_SVC" disable >/dev/null 2>&1 || true
    fi

    echo "[卸载] 移除服务、命令与 LuCI 页面..."
    rm -f "$_OPENBOX_PANEL_SVC" "$_OPENBOX_CORE_SVC" /usr/bin/open-box 2>/dev/null
    rm -rf /www/luci-static/resources/view/openbox 2>/dev/null
    rm -f /usr/share/luci/menu.d/luci-app-openbox.json 2>/dev/null
    rm -f /usr/share/rpcd/acl.d/luci-app-openbox.json 2>/dev/null
    rm -f /usr/lib/lua/luci/controller/openbox_compat.lua 2>/dev/null

    local entry
    if [ -d "${_OPENBOX_ROOT}/data" ]; then
        for entry in "${_OPENBOX_ROOT}"/* "${_OPENBOX_ROOT}"/.[!.]*; do
            [ -e "$entry" ] || continue
            [ "$(basename "$entry")" = "data" ] && continue
            rm -rf "$entry"
        done
        echo "[提示] 已保留 ${_OPENBOX_ROOT}/data（订阅 / 规则 / 面板密码）"
        echo "[提示] 如需彻底清理，请手动删除 ${_OPENBOX_ROOT}"
    else
        rm -rf "$_OPENBOX_ROOT"
    fi

    echo "[重启] 重启 LuCI..."
    restart_luci

    echo "[成功] Open-Box 卸载完成"
}

update_openbox() {
    echo ""
    echo "================================"
    echo " 更新 Open-Box"
    echo "================================"
    echo ""

    _openbox_check_env || return 1

    if [ ! -d "$_OPENBOX_ROOT" ] || [ ! -x "$_OPENBOX_PANEL_SVC" ]; then
        echo "[错误] 未检测到已安装的 Open-Box，请先安装"
        return 1
    fi

    _openbox_install_deps

    local port
    port=$(cat "${_OPENBOX_ROOT}/data/panel-port" 2>/dev/null | tr -dc '0-9')
    [ -n "$port" ] || port=3036

    _openbox_deploy || return 1
    _openbox_install_files || return 1
    _openbox_write_data "$port" || return 1
    _openbox_start_panel

    _openbox_print_info "$port"

    echo "[重启] 重启 LuCI..."
    restart_luci

    echo ""
    echo "[成功] Open-Box 更新完成"
    return 0
}
