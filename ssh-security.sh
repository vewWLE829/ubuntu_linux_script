
#!/bin/bash

SSHD_CONFIG="/etc/ssh/sshd_config"
SSHD_DIR="/etc/ssh/sshd_config.d"
CUSTOM_CONFIG="${SSHD_DIR}/00-custom.conf"
SSHD_BIN="/usr/sbin/sshd"

# 0. 检查运行权限及 SSH 服务
if [ "$EUID" -ne 0 ]; then
    echo "❌ 请使用 sudo 运行此脚本"
    exit 1
fi

if [ ! -f "$SSHD_CONFIG" ] || [ ! -x "$SSHD_BIN" ]; then
    echo "❌ 未找到 SSH 服务配置或程序"
    echo "请先安装 openssh-server"
    exit 1
fi

# 1. 检查目标用户
TARGET_USER="${SUDO_USER:-root}"

if ! id "$TARGET_USER" >/dev/null 2>&1; then
    echo "❌ 无法识别目标用户: $TARGET_USER"
    exit 1
fi

USER_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
USER_GROUP=$(id -gn "$TARGET_USER")

if [ -z "$USER_HOME" ]; then
    echo "❌ 无法获取用户主目录"
    exit 1
fi

# 2. 创建普通用户和 Root 的 SSH 公钥文件
create_ssh_keys() {
    local username="$1"
    local user_home="$2"

    local ssh_dir="${user_home}/.ssh"
    local auth_keys="${ssh_dir}/authorized_keys"

    echo "==> 检查用户 ${username} 的 SSH 公钥文件"

    # SSH 目录不存在时才创建
    if [ ! -d "$ssh_dir" ]; then
        mkdir -p "$ssh_dir" || return 1
        chown "$username:$(id -gn "$username")" "$ssh_dir" || return 1
        chmod 700 "$ssh_dir" || return 1
        echo "✅ 已创建 SSH 目录: $ssh_dir"
    else
        echo "ℹ️ SSH 目录已存在，不做修改: $ssh_dir"
    fi

    # 公钥文件不存在时才创建
    if [ ! -f "$auth_keys" ]; then
        touch "$auth_keys" || return 1
        chown "$username:$(id -gn "$username")" "$auth_keys" || return 1
        chmod 600 "$auth_keys" || return 1
        echo "✅ 已创建 SSH 公钥文件: $auth_keys"
    else
        echo "ℹ️ SSH 公钥文件已存在，不做修改: $auth_keys"
    fi

    return 0
}

# 创建普通用户的 SSH 公钥文件
if ! create_ssh_keys "$TARGET_USER" "$USER_HOME" "$USER_GROUP"; then
    echo "❌ 普通用户 SSH 公钥文件创建或设置失败"
    exit 1
fi

# 创建 Root 的 SSH 公钥文件
ROOT_HOME=$(getent passwd root | cut -d: -f6)
ROOT_GROUP=$(id -gn root)

if [ -z "$ROOT_HOME" ]; then
    echo "❌ 无法获取 Root 用户主目录"
    exit 1
fi

if ! create_ssh_keys "root" "$ROOT_HOME" "$ROOT_GROUP"; then
    echo "❌ Root SSH 公钥文件创建或设置失败"
    exit 1
fi

# 3. 检查 SSH 配置片段机制
if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config.d/\*\.conf' "$SSHD_CONFIG"; then
    echo "❌ 未找到 SSH 配置片段 Include"
    exit 1
fi

mkdir -p "$SSHD_DIR"

# 4. 备份配置
BACKUP_FILE="${CUSTOM_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"

if [ -f "$CUSTOM_CONFIG" ]; then
    cp -p "$CUSTOM_CONFIG" "$BACKUP_FILE"
    HAD_BACKUP=1
else
    HAD_BACKUP=0
fi

echo "==> SSH 配置修改"

# 5. 修改 SSH 端口
CURRENT_PORT=$("$SSHD_BIN" -T | awk '$1 == "port" {print $2; exit}')

if [ -z "$CURRENT_PORT" ]; then
    CURRENT_PORT="22"
fi

printf "请输入 SSH 端口 [当前: %s]: " "$CURRENT_PORT"
read -r SSH_PORT

if [ -z "$SSH_PORT" ]; then
    SSH_PORT="$CURRENT_PORT"
fi

case "$SSH_PORT" in
    *[!0-9]*|"")
        echo "❌ SSH 端口必须是数字"
        exit 1
        ;;
esac

if [ "$SSH_PORT" -lt 1 ] || [ "$SSH_PORT" -gt 65535 ]; then
    echo "❌ SSH 端口范围必须是 1-65535"
    exit 1
fi

# 6. 是否禁用密码登录
printf "是否禁用 SSH 密码登录? (y/N): "
read -r DISABLE_PASSWORD

case "$DISABLE_PASSWORD" in
    y|Y)
        PASSWORD_AUTH="no"
        echo "密码登录已禁用"
        ;;
    *)
        PASSWORD_AUTH="yes"
        echo "密码登录保持启用"
        ;;
esac

# 7. 是否开启密钥登录
printf "是否开启 SSH 密钥登录? (Y/n): "
read -r ENABLE_PUBKEY

case "$ENABLE_PUBKEY" in
    n|N)
        PUBKEY_AUTH="no"
        echo "密钥登录已禁用"
        ;;
    *)
        PUBKEY_AUTH="yes"
        echo "密钥登录已开启"
        ;;
esac

# 8. 是否允许 Root 登录
printf "是否允许 Root 登录? (Y/n): "
read -r ENABLE_ROOT

case "$ENABLE_ROOT" in
    n|N)
        ROOT_LOGIN="no"
        echo "Root 登录已禁止"
        ;;
    *)
        ROOT_LOGIN="prohibit-password"
        echo "Root 允许使用密钥登录"
        ;;
esac

# 9. 写入 SSH 配置
cat > "$CUSTOM_CONFIG" <<EOF
# Custom SSH Configuration
Port ${SSH_PORT}
PasswordAuthentication ${PASSWORD_AUTH}
PubkeyAuthentication ${PUBKEY_AUTH}
PermitRootLogin ${ROOT_LOGIN}
EOF

chmod 644 "$CUSTOM_CONFIG"

# 10. 检查 SSH 配置语法
echo "==> 检查 sshd 配置"

if "$SSHD_BIN" -t; then
    echo "✅ sshd 配置检查通过"
else
    echo "❌ sshd 配置语法错误，恢复备份"

    if [ "$HAD_BACKUP" -eq 1 ]; then
        cp -p "$BACKUP_FILE" "$CUSTOM_CONFIG"
    else
        rm -f "$CUSTOM_CONFIG"
    fi

    exit 1
fi

# 11. 重启 SSH 服务
echo "==> 重启 SSH 服务"

if ! systemctl restart ssh; then
    echo "❌ SSH 服务重启失败，恢复备份"

    if [ "$HAD_BACKUP" -eq 1 ]; then
        cp -p "$BACKUP_FILE" "$CUSTOM_CONFIG"
    else
        rm -f "$CUSTOM_CONFIG"
    fi

    systemctl restart ssh
    exit 1
fi

echo "✅ SSH 配置修改完成"
echo "SSH 端口: ${SSH_PORT}"
echo "密码登录: ${PASSWORD_AUTH}"
echo "密钥登录: ${PUBKEY_AUTH}"
echo "Root 登录: ${ROOT_LOGIN}"
echo "备份文件: ${BACKUP_FILE}"
