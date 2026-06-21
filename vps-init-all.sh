#!/bin/bash

# ==========================================================
# vps-init-all.sh
# 目标：新 VPS 初始化
# 流程：
# 1. 系统升级 + 安装基础工具
# 2. chrony 时间同步
# 2.5 自动检查并配置 swap
# 3. 创建 yaho 用户 + sudo 免密
# 4. 按原流程在 VPS 上生成 SSH 密钥
# 5. 修改 SSH：端口 1785 / 禁止密码登录 / 禁止 root 登录 / 仅允许 yaho
# 6. 安装 Docker
# 7. 部署 DPanel：127.0.0.1:8807
# 8. 下载并安装你的 Caddy 管理脚本 vc，并启动交互式菜单
#
# 说明：
# - 本脚本尽量保持你原来的流程，不额外改功能。
# - 我认为可能有风险或可优化的地方，只用注释标记。
# - 建议只在全新 Debian / Ubuntu VPS 上执行。
# ==========================================================

set -e

# --- 检查 root 权限 ---
if [ "$(id -u)" -ne 0 ]; then
    echo "错误：请使用 root 用户执行此脚本。"
    exit 1
fi

# 避免 apt/upgrade 过程中出现交互弹窗导致脚本卡住。
export DEBIAN_FRONTEND=noninteractive

# 你的 Caddy 管理脚本，使用固定 gist 版本，避免 main/latest 被意外修改影响新 VPS 初始化。
CADDY_HELPER_URL="https://gist.githubusercontent.com/vhdapc/59afaa495af10238aebc8b69f72e0e1f/raw/02bfc9a12b491c141409d5006bec80c776d0d56e/caddy.sh"

setup_swap_auto() {
    echo ""
    echo "=== 2.5 自动检查并配置虚拟内存 Swap ==="
    echo ""

    # 已存在活动 swap，则不处理。
    if swapon --show --noheadings | grep -q .; then
        echo "检测到系统已经存在活动 swap，跳过创建。"
        swapon --show
        return 0
    fi

    # 如果 /swapfile 已存在但未启用，保守跳过，避免误覆盖。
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

    # 保守处理：只在常见 VPS 文件系统上创建 swapfile。
    case "$fs_type" in
        ext2|ext3|ext4|xfs)
            ;;
        *)
            echo "当前文件系统 ${fs_type} 未纳入自动 swapfile 创建范围，跳过。"
            return 0
            ;;
    esac

    # 根据内存决定目标 swap 大小。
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

    # 至少保留 2GB 硬盘空间。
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

    cat > /etc/sysctl.d/99-vps-swap.conf <<EOF
vm.swappiness=10
EOF

    sysctl --system >/dev/null || true

    echo "Swap 配置完成："
    swapon --show
    free -h
}

echo ""
echo "=========================================================="
echo "  VPS 初始化脚本开始"
echo "=========================================================="
echo ""

# ==========================================================
# 1. 系统升级 + 安装基础工具
# ==========================================================

echo ""
echo "=== 1. 系统升级 + 安装基础工具 ==="
echo ""

apt update -y && apt upgrade -y

# 按你截图里的基础组件安装。
# 注：net-tools 属于较老工具包，但这里按你的原始习惯保留。
# 注：gnupg 用于后续 Caddy 官方源安装时执行 gpg --dearmor。
apt install -y sudo vim curl wget chrony git htop net-tools lsof unzip tar ca-certificates gnupg

# ==========================================================
# 2. chrony 时间同步
# ==========================================================

echo ""
echo "=== 2. 启用 chrony 时间同步 ==="
echo ""

sudo systemctl enable --now chrony
sudo chronyc -a makestep
chronyc tracking

# ==========================================================
# 2.5 自动配置 swap
# ==========================================================

setup_swap_auto

# ==========================================================
# 3. 创建新用户并加入 sudo 组
# ==========================================================

echo ""
echo "=== 3. 创建 yaho 用户并配置 sudo 免密 ==="
echo ""

# 注：如果 yaho 已存在，跳过创建，方便脚本重复执行。
if id "yaho" >/dev/null 2>&1; then
    echo "用户 yaho 已存在，跳过 useradd。"
else
    useradd -m -s /bin/bash yaho
fi

usermod -aG sudo yaho

# 注：NOPASSWD:ALL 方便个人 VPS 管理，但 yaho 被拿下就等同 root。
# 这里按你的原始流程保留。
echo "yaho ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/yaho
chmod 0440 /etc/sudoers.d/yaho

# ==========================================================
# 4. 生成 SSH 密钥
# ==========================================================

echo ""
echo "=== 4. 按原流程在 VPS 上生成 SSH 密钥 ==="
echo ""

mkdir -p /home/yaho/.ssh

# 注：这里按你的原始流程在 VPS 上生成 RSA 2048 密钥。
# 你后续会自己下载私钥并删除 VPS 上的 id_rsa。
# 如果重复执行脚本且密钥已存在，这里跳过，避免覆盖旧密钥。
if [ ! -f /home/yaho/.ssh/id_rsa ]; then
    ssh-keygen -t rsa -b 2048 -C "vhdapc@outlook.com" -f /home/yaho/.ssh/id_rsa -N ""
else
    echo "检测到 /home/yaho/.ssh/id_rsa 已存在，跳过重新生成。"
fi

cat /home/yaho/.ssh/id_rsa.pub >> /home/yaho/.ssh/authorized_keys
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

# ==========================================================
# 5. 配置 SSH
# ==========================================================

echo ""
echo "=== 5. 配置 SSH：端口 1785 / 禁止密码 / 禁止 root / 仅允许 yaho ==="
echo ""

mkdir -p /etc/ssh/sshd_config.d

cat <<EOF > /etc/ssh/sshd_config.d/99-custom-ssh.conf
Port 1785
PasswordAuthentication no
PermitRootLogin no
AllowUsers yaho
EOF

# 注：你截图里是 restart sshd。
# 这里不改变 SSH 配置内容，只增加语法校验，并兼容 Debian/Ubuntu 常见的 ssh/sshd 服务名差异。
sudo /usr/sbin/sshd -t
sudo systemctl restart sshd 2>/dev/null || sudo systemctl restart ssh

echo ""
echo "SSH 配置已写入：/etc/ssh/sshd_config.d/99-custom-ssh.conf"
echo "请不要关闭当前 SSH 窗口。后面完成后建议另开终端测试："
echo "ssh -i ./yaho_vps_id_rsa -p 1785 yaho@你的VPS_IP"

# ==========================================================
# 6. 安装 Docker
# ==========================================================

echo ""
echo "=== 6. 安装 Docker ==="
echo ""

# 注：这是你原来的 Docker 安装方式。
# 风险点：远程脚本直接执行；个人 VPS 可接受，但不适合严格生产环境。
bash <(curl -sL 'https://get.docker.com')

docker compose version

# ==========================================================
# 7. 安装 DPanel 面板
# ==========================================================

echo ""
echo "=== 7. 部署 DPanel 面板：127.0.0.1:8807 ==="
echo ""

mkdir -p /root/dpanel
cd /root/dpanel

cat > docker-compose.yaml <<EOF
services:
  dpanel:
    image: dpanel/dpanel:lite
    container_name: dpanel
    restart: always
    ports:
      # 【注意】暂时只允许本机访问，后续通过 Caddy 反代访问。
      # 如果你确实需要公网直连，可改成 "8807:8080"，但不建议。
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
EOF

docker compose up -d

# ==========================================================
# 8. 安装你的 Caddy 管理脚本 vc
# ==========================================================

echo ""
echo "=== 8. 安装 Caddy 管理脚本 vc ==="
echo ""

# 这里按照你原始习惯，将 caddy.sh 下载为 /usr/local/bin/vc。
# 注：vc 脚本会自动检查依赖、安装 Caddy、配置 UFW，并进入交互式菜单。
# 注：它会要求输入 Cloudflare 中已经设置好的 IPv4/IPv6 基础域名和 Let's Encrypt 邮箱。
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

# ==========================================================
# 9. 结束提示
# ==========================================================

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
