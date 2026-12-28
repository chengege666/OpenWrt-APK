#!/bin/sh
# plugins/luci-theme-istoreos.sh - iStoreOS 风格化（组合主题）插件模块
#
# iStoreOS 并不发布独立的主题包，其界面风格由「Argon 主题 + iStore 商店 +
# Argon 紫色配色配置」组合而成。本模块一键装齐这三件套并应用 iStoreOS 配色，
# 使后台观感贴近 iStoreOS。

# 应用 iStoreOS 风格配色（写入 argon-config 的 UCI 配置）
_apply_istoreos_argon_theme() {
    echo "[配置] 应用 iStoreOS 风格配色..."

    # argon-config 使用 UCI 配置包 argon（global 段）。不同版本字段略有差异，
    # 这里幂等写入，缺省值取自 iStoreOS 风格（紫色主色 + 深色侧栏）。
    # 若 argon-config 未安装，写入的配置不会生效，但不报错。
    uci -q set argon.global=config 2>/dev/null

    # 主色：iStoreOS 品牌紫
    uci -q set argon.global.primary='#6d5cae' 2>/dev/null
    # 浅色/深色模式
    uci -q set argon.global.dark_mode='1' 2>/dev/null
    # 侧栏配色（深色侧栏，iStoreOS 观感）
    uci -q set argon.global.nav_color='dark' 2>/dev/null
    # 顶部栏透明/模糊效果
    uci -q set argon.global.blur='1' 2>/dev/null
    uci -q set argon.global.transparency='1' 2>/dev/null

    uci -q commit argon 2>/dev/null || true
    echo "[配置] 配色已写入 (argon)"
}

install_luci_theme_istoreos() {
    echo ""
    echo "================================"
    echo " 安装 iStoreOS 风格（组合主题）"
    echo "================================"
    echo ""
    echo "本方案由三部分组成："
    echo "  1. Argon 主题（iStoreOS 界面主体）"
    echo "  2. iStore 商店（应用中心）"
    echo "  3. iStoreOS 紫色配色预设"
    echo ""

    # 1. 安装 Argon 主题（复用现有插件）
    if command -v install_luci_theme_argon >/dev/null 2>&1; then
        echo "[步骤 1/3] 安装 Argon 主题..."
        install_luci_theme_argon || {
            echo "[错误] Argon 主题安装失败，终止"
            return 1
        }
    else
        echo "[错误] 缺少 install_luci_theme_argon 函数"
        return 1
    fi

    # 2. 安装 iStore 商店（复用现有插件，缺失则跳过）
    echo "[步骤 2/3] 安装 iStore 商店..."
    if command -v install_istore >/dev/null 2>&1; then
        install_istore || echo "[警告] iStore 商店安装失败，已跳过（主题仍可用）"
    else
        echo "[警告] 缺少 install_istore 函数，跳过 iStore 商店"
    fi

    # 3. 应用 iStoreOS 配色
    echo "[步骤 3/3] 应用 iStoreOS 配色..."
    _apply_istoreos_argon_theme

    echo ""
    echo "[清理] 清除 LuCI 缓存..."
    rm -rf /tmp/luci-* /tmp/.luci* 2>/dev/null

    echo "[重启] 重启 LuCI..."
    restart_luci

    show_success
}

uninstall_luci_theme_istoreos() {
    echo ""
    echo "================================"
    echo " 卸载 iStoreOS 风格（组合主题）"
    echo "================================"
    echo ""

    # 还原 argon 配色配置
    echo "[配置] 还原 Argon 配色..."
    uci -q delete argon.global.primary 2>/dev/null
    uci -q delete argon.global.nav_color 2>/dev/null
    uci -q delete argon.global.blur 2>/dev/null
    uci -q delete argon.global.transparency 2>/dev/null
    uci -q commit argon 2>/dev/null || true

    # 卸载 Argon 主题与 iStore 商店
    if command -v uninstall_luci_theme_argon >/dev/null 2>&1; then
        uninstall_luci_theme_argon
    else
        uninstall_plugin "luci-theme-argon"
        uninstall_plugin "argon-config"
    fi

    if command -v uninstall_istore >/dev/null 2>&1; then
        uninstall_istore
    else
        uninstall_plugin "luci-app-store"
        uninstall_plugin "istore"
    fi

    restart_luci
    show_success
}

update_luci_theme_istoreos() {
    echo ""
    echo "================================"
    echo " 更新 iStoreOS 风格（组合主题）"
    echo "================================"
    echo ""

    cleanup_old_cache
    install_luci_theme_istoreos
}
