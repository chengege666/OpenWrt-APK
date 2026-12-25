#!/bin/sh
# core/shortcut.sh - 快捷命令管理模块（启动快捷键 / 自定义呼出命令）

SHORTCUT_DIR="/usr/bin"
SHORTCUT_MARKER="# apk-store-shortcut"
SHORTCUT_MAX_LEN=32

# 判断目标文件是否为本工具生成的快捷命令（包装脚本或符号链接）
shortcut_is_ours() {
    local f="$1"
    [ -e "$f" ] || [ -L "$f" ] || return 1

    if [ -L "$f" ]; then
        [ "$(readlink "$f")" = "${SCRIPT_DIR}/store.sh" ] 2>/dev/null
        return $?
    fi

    [ -f "$f" ] || return 1

    # 新版：带标记
    if head -3 "$f" 2>/dev/null | grep -qF "$SHORTCUT_MARKER"; then
        return 0
    fi

    # 兼容旧版第 4 项生成的单字母脚本
    if head -3 "$f" 2>/dev/null | grep -qF "${SCRIPT_DIR}/store.sh"; then
        return 0
    fi

    return 1
}

# 校验自定义命令名
shortcut_validate_name() {
    local name="$1"

    if [ -z "$name" ]; then
        echo "[取消] 已取消"
        return 1
    fi

    if [ ${#name} -gt "$SHORTCUT_MAX_LEN" ]; then
        echo "[错误] 命令名过长（最多 ${SHORTCUT_MAX_LEN} 个字符）"
        return 1
    fi

    case "$name" in
        -*|.*)
            echo "[错误] 命令名不能以 - 或 . 开头"
            return 1
            ;;
    esac

    if ! echo "$name" | grep -qE '^[A-Za-z0-9._-]+$'; then
        echo "[错误] 命令名只能包含字母、数字、-、_、."
        return 1
    fi

    case "$name" in
        *[!0-9]*)
            ;;
        *)
            echo "[错误] 不能使用纯数字作为命令名（避免与菜单序号冲突）"
            return 1
            ;;
    esac

    return 0
}

# 创建或删除快捷命令（重复输入同一名称即删除）
shortcut_install() {
    local name="$1"
    local target="${SHORTCUT_DIR}/${name}"
    local store_script="${SCRIPT_DIR}/store.sh"

    if [ -e "$target" ] || [ -L "$target" ]; then
        if shortcut_is_ours "$target"; then
            rm -f "$target"
            echo "[删除] 快捷命令 ${name} 已删除"
            return 0
        fi
        echo "[错误] 命令 ${name} 已被其他命令占用，不能覆盖"
        return 1
    fi

    # 其他路径存在同名命令（如 busybox applet 位于 /bin）
    if command -v "$name" >/dev/null 2>&1; then
        echo "[错误] 命令 ${name} 已被系统占用，不能覆盖"
        return 1
    fi

    cat > "$target" <<EOF
#!/bin/sh
${SHORTCUT_MARKER}
exec sh "${store_script}" "\$@"
EOF
    chmod +x "$target"

    echo "[成功] 快捷命令 ${name} 已设置"
    echo "在终端输入 ${name} 即可启动 APK Store"
    return 0
}

# 删除本工具生成的全部快捷命令
shortcut_remove_all() {
    local f
    for f in "${SHORTCUT_DIR}"/*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        if shortcut_is_ours "$f"; then
            rm -f "$f"
        fi
    done
}
