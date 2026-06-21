#!/bin/bash

# ==========================================================
# vps-init-all.sh
# 新 VPS 初始化脚本
#
# 流程：
# 1. 系统升级 + 安装基础工具
# 2. chrony 时间同步
# 2.5 自动检查并配置 swap
# 3. 创建 yaho 用户 + sudo 免密
# 4. 按原流程在 VPS 上生成 SSH 密钥
# 5. 检测并修复 SSH 密钥登录配置，然后修改 SSH
# 6. 安装 Docker
# 7. 部署 DPanel：127.0.0.1:8807
# 8. 下载并安装 Caddy 管理脚本 vc，并启动交互式菜单
#
# 建议只在全新 Debian / Ubuntu VPS 上执行。
# ==========================================================

set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请使用 root 用户执行此脚本。"
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive

CADDY_HELPER_URL="https://gist.githubusercontent.com/vhdapc/59afaa495af10238aebc8b69f72e0e1f/raw/02bfc9a12b491c141409d5006bec80c776d0d56e/caddy.sh"

setup_swap_auto() {
    echo ""
    echo "=== 2.5 自动检查并配置虚拟内存 Swap ==="
    echo ""

    if swapon --show --noheadings | grep -q .; then
        echo "检测到系统已经存在活动 swap，跳过创建。"
        swapon --show
        return 0
    fi

    if [ -f /swapfile ]; then
        echo "检测到 /swapfile 已存在，但当前未启用。为避免覆盖旧配置，跳过自动创建。"
        echo "你可以手动检查：ls -lh /swapfile && swapon --show"
        return 0
    fi

    local mem_mb
    local avail_mb
    local swap_mb
    local min_free_after_mb
    local fs_type

    mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
    avail_mb=$(df -Pm / | awk 'NR==2 {print $4}')
    fs_type=$(findmnt -no FSTYPE /)

    echo "当前内存：${mem_mb} MB"
    echo "根分区可用空间：${avail_mb} MB"
    echo "根分区文件系统：${fs_type}"

    case "$fs_type" in
        ext2|ext3|ext4|xfs)
            ;;
        *)
            echo "当前文件系统 ${fs_type} 未纳入自动 swapfile 创建范围，跳过。"
            return 0
            ;;
    esac

    if [ "$mem_mb" -le 512 ]; then
        swap_mb=1024
    elif [ "$mem_mb" -le 1024 ]; then
        swap_mb=2048
    elif [ "$mem_mb" -le 2048 ]; then
        swap_mb=2048
    elif [ "$mem_mb" -le 4096 ]; then
        swap_mb=2048
    else
        swap_mb=2048
    fi

    min_free_after_mb=2048

    if [ "$avail_mb" -lt 3072 ]; then
        echo "根分区可用空间小于 3GB，跳过 swap 创建，避免占用过多硬盘。"
        return 0
    fi

    if [ "$avail_mb" -lt $((swap_mb + min_free_after_mb)) ]; then
        local adjusted_mb
        adjusted_mb=$((avail_mb - min_free_after_mb))
        adjusted_mb=$((adjusted_mb / 512 * 512))

        if [ "$adjusted_mb" -lt 512 ]; then
            echo "剩余空间不足以安全创建 swap，跳过。"
            return 0
        fi

        echo "硬盘空间不足以创建目标 swap，自动调整为 ${adjusted_mb} MB。"
        swap_mb="$adjusted_mb"
    fi

    echo "准备创建 swapfile：${swap_mb} MB"

    if ! fallocate -l "${swap_mb}M" /swapfile 2>/dev/null; then
        echo "fallocate 不可用，改用 dd 创建 swapfile..."
        if ! dd if=/dev/zero of=/swapfile bs=1M count="$swap_mb" status=progress; then
            echo "swapfile 创建失败，跳过 swap 配置。"
            rm -f /swapfile
            return 0
        fi
    fi

    chmod 600 /swapfile

    if ! mkswap /swapfile; then
        echo "mkswap 失败，删除 /swapfile 并跳过。"
        rm -f /swapfile
        return 0
    fi

    if ! swapon /swapfile; then
        echo "swapon 失败，可能是 VPS 虚拟化环境不允许 swap，删除 /swapfile 并跳过。"
        rm -f /swapfile
        return 0
    fi

    if ! grep -qE '^\s*/swapfile\s+' /etc/fstab; then
        echo '/swapfile none swap sw 0 0' >> /etc/fstab
    fi

    cat > /etc/sysctl.d/99-vps-swap.conf <<EOF_SYSCTL
vm.swappiness=10
EOF_SYSCTL

    sysctl --system >/dev/null || true

    echo "Swap 配置完成："
    swapon --show
    free -h
}

ensure_ssh_pubkey_login() {
    echo ""
    echo "=== 5. 检测并修复 SSH 密钥登录配置 ==="
    echo ""

    mkdir -p /etc/ssh/sshd_config.d

    # 只处理可能影响密钥登录的两类配置：
    # PubkeyAuthentication
    # AuthorizedKeysFile
    #
    # 这里会备份被修改的原文件为 .bak。
    for conf in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$conf" ] || continue

        # 跳过我们自己的配置文件。
        if [ "$conf" = "/etc/ssh/sshd_config.d/000-vps-init.conf" ]; then
            continue
        fi

        sed -i.bak -E \
            -e 's/^[[:space:]]*PubkeyAuthentication[[:space:]]+.*/# vps-init disabled: &/' \
            -e 's/^[[:space:]]*AuthorizedKeysFile[[:space:]]+.*/# vps-init disabled: &/' \
            "$conf"
    done

    # 使用 000 前缀，让它在 sshd_config.d 中尽量优先生效。
    cat > /etc/ssh/sshd_config.d/000-vps-init.conf <<EOF_SSH
Port 1785
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication no
PermitRootLogin no
AllowUsers yaho
EOF_SSH

    # 删除旧版脚本留下的配置，避免混淆。
    rm -f /etc/ssh/sshd_config.d/99-custom-ssh.conf

    /usr/sbin/sshd -t

    echo "当前 SSH 最终生效配置："
    /usr/sbin/sshd -T | grep -E '^(port|pubkeyauthentication|authorizedkeysfile|passwordauthentication|permitrootlogin|allowusers)' || true

    local pubkey_status
    pubkey_status=$(/usr/sbin/sshd -T | awk '$1=="pubkeyauthentication" {print $2; exit}')

    if [ "$pubkey_status" != "yes" ]; then
        echo "错误：PubkeyAuthentication 最终生效值不是 yes。为防止锁死，停止脚本。"
        exit 1
    fi

    if ! /usr/sbin/sshd -T | grep -qE '^authorizedkeysfile .*\.ssh/authorized_keys'; then
        echo "错误：AuthorizedKeysFile 没有包含 .ssh/authorized_keys。为防止锁死，停止脚本。"
        exit 1
    fi

    systemctl restart sshd 2>/dev/null || systemctl restart ssh

    echo "SSH 密钥登录配置已确认开启。"
}

echo ""
echo "=========================================================="
echo "  VPS 初始化脚本开始"
echo "=========================================================="
echo ""

echo ""
echo "=== 1. 系统升级 + 安装基础工具 ==="
echo ""

apt update -y && apt upgrade -y

# 按你截图里的基础组件安装。
# gnupg 用于后续 Caddy 官方源安装时执行 gpg --dearmor。
apt install -y sudo vim curl wget chrony git htop net-tools lsof unzip tar ca-certificates gnupg

echo ""
echo "=== 2. 启用 chrony 时间同步 ==="
echo ""

sudo systemctl enable --now chrony
sudo chronyc -a makestep
chronyc tracking

setup_swap_auto

echo ""
echo "=== 3. 创建 yaho 用户并配置 sudo 免密 ==="
echo ""

if id "yaho" >/dev/null 2>&1; then
    echo "用户 yaho 已存在，跳过 useradd。"
else
    useradd -m -s /bin/bash yaho
fi

usermod -aG sudo yaho

# NOPASSWD:ALL 方便个人 VPS 管理，但 yaho 被拿下就等同 root。
echo "yaho ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/yaho
chmod 0440 /etc/sudoers.d/yaho

echo ""
echo "=== 4. 按原流程在 VPS 上生成 SSH 密钥 ==="
echo ""

mkdir -p /home/yaho/.ssh

# 这里按你的原始流程在 VPS 上生成 RSA 2048 密钥。
# 你后续会自己下载私钥并删除 VPS 上的 id_rsa。
if [ ! -f /home/yaho/.ssh/id_rsa ]; then
    ssh-keygen -t rsa -b 2048 -C "vhdapc@outlook.com" -f /home/yaho/.ssh/id_rsa -N ""
else
    echo "检测到 /home/yaho/.ssh/id_rsa 已存在，跳过重新生成。"
fi

cat /home/yaho/.ssh/id_rsa.pub >> /home/yaho/.ssh/authorized_keys
chmod 755 /home/yaho
chmod 700 /home/yaho/.ssh
chmod 600 /home/yaho/.ssh/authorized_keys
chown -R yaho:yaho /home/yaho/.ssh

echo ""
echo "=========================================================="
echo "  重要：SSH 私钥已经生成在 VPS："
echo "  /home/yaho/.ssh/id_rsa"
echo ""
echo "  因为下一步会禁用 root 登录和密码登录，"
echo "  建议你现在另开一个本地终端，把私钥下载到本地。"
echo ""
echo "  示例："
echo "  scp root@你的VPS_IP:/home/yaho/.ssh/id_rsa ./yaho_vps_id_rsa"
echo ""
echo "  下载后本地执行："
echo "  chmod 600 ./yaho_vps_id_rsa"
echo ""
echo "  确认你已经保存私钥后，再回到这里按 Enter 继续。"
echo "=========================================================="
echo ""

read -r -p "确认已经保存 SSH 私钥后，按 Enter 继续配置 SSH..."

ensure_ssh_pubkey_login

echo ""
echo "SSH 配置已写入：/etc/ssh/sshd_config.d/000-vps-init.conf"
echo "请不要关闭当前 SSH 窗口。后面完成后建议另开终端测试："
echo "ssh -i ./yaho_vps_id_rsa -p 1785 yaho@你的VPS_IP"

echo ""
echo "=== 6. 安装 Docker ==="
echo ""

# 这是你原来的 Docker 安装方式。
bash <(curl -sL 'https://get.docker.com')

docker compose version

echo ""
echo "=== 7. 部署 DPanel 面板：127.0.0.1:8807 ==="
echo ""

mkdir -p /root/dpanel
cd /root/dpanel

cat > docker-compose.yaml <<EOF_COMPOSE
services:
  dpanel:
    image: dpanel/dpanel:lite
    container_name: dpanel
    restart: always
    ports:
      # 【注意】只允许本机访问，后续通过 Caddy 反代访问。
      - "127.0.0.1:8807:8080"
    environment:
      - APP_NAME=dpanel
      - TZ=Asia/Shanghai
    volumes:
      # 必须：控制 Docker 的核心通道
      - /var/run/docker.sock:/var/run/docker.sock
      # 必须：面板数据存储
      - /data:/dpanel
    logging:
      driver: "json-file"
      options:
        max-size: "5m"
        max-file: "10"
EOF_COMPOSE

docker compose up -d

echo ""
echo "=== 8. 安装 Caddy 管理脚本 vc ==="
echo ""

curl -fsSL "${CADDY_HELPER_URL}" -o /usr/local/bin/vc
chmod +x /usr/local/bin/vc

echo ""
echo "Caddy 管理脚本已安装：/usr/local/bin/vc"
echo ""
echo "下一步会启动 vc 菜单。"
echo "首次运行时，它会要求你输入："
echo "1. IPv4 基础域名，例如 g.example.com"
echo "2. IPv6 基础域名，例如 g6.example.com"
echo "3. Let's Encrypt 邮箱"
echo ""
echo "DPanel 反代时，在 vc 菜单中选择："
echo "1. 添加 Web 面板代理"
echo "本地端口填写：8807"
echo ""

read -r -p "按 Enter 启动 vc 菜单..."

vc

echo ""
echo "=========================================================="
echo "  VPS 初始化流程结束"
echo "=========================================================="
echo ""
echo "后续建议："
echo "1. 新开终端测试 SSH："
echo "   ssh -i ./yaho_vps_id_rsa -p 1785 yaho@你的VPS_IP"
echo ""
echo "2. 确认新 SSH 登录成功后，删除 VPS 上残留的私钥："
echo "   sudo rm -f /home/yaho/.ssh/id_rsa"
echo ""
echo "3. 如果 DPanel 已通过 Caddy 反代，浏览器直接访问你的面板域名。"
echo ""
