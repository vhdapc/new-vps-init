# new-vps-init

新 VPS 初始化脚本。

## 功能

- 系统升级
- 安装基础工具
- 启用 chrony
- 自动检查并配置 swap
- 创建 `yaho` 用户
- 配置 sudo 免密
- 在 VPS 上生成 SSH 密钥
- 检测并修复 SSH 密钥登录配置
- 修改 SSH 端口为 `1785`
- 确认 `PubkeyAuthentication yes` 生效
- 确认 `AuthorizedKeysFile .ssh/authorized_keys` 生效
- 禁止 root 登录
- 禁止密码登录
- 安装 Docker
- 安装 DPanel，并绑定到 `127.0.0.1:8807`
- 下载并安装 Caddy 管理脚本 `vc`

## 使用方式

推荐使用固定版本分支：

```bash
apt update && apt install -y curl ca-certificates && bash <(curl -fsSL https://raw.githubusercontent.com/vhdapc/new-vps-init/v1.2/vps-init-all.sh)
```

也可以使用 main：

```bash
apt update && apt install -y curl ca-certificates && bash <(curl -fsSL https://raw.githubusercontent.com/vhdapc/new-vps-init/main/vps-init-all.sh)
```

不建议使用：

```bash
curl -fsSL https://raw.githubusercontent.com/vhdapc/new-vps-init/main/vps-init-all.sh | bash
```

原因是脚本中包含 `read` 交互，`curl | bash` 可能导致交互输入异常。

## Swap 策略

脚本会自动检查系统是否已有活动 swap。

- 如果已有 swap：跳过，不做修改。
- 如果没有 swap：根据内存和硬盘剩余空间自动创建 `/swapfile`。
- 如果硬盘空间不足：跳过，避免占用过多硬盘。
- 如果 VPS 虚拟化环境不允许 `swapon`：跳过，不中断后续流程。

默认策略：

| 内存 | swap |
|---|---|
| ≤ 512MB | 1GB |
| 512MB - 1GB | 2GB |
| 1GB - 2GB | 2GB |
| 2GB - 4GB | 2GB |
| ≥ 4GB | 2GB |

脚本会设置：

```bash
vm.swappiness=10
```

## SSH 密钥登录修复

脚本会检测并修复可能导致密钥登录失败的配置：

- `PubkeyAuthentication no`
- 异常的 `AuthorizedKeysFile`

脚本会把冲突项注释掉，并写入：

```text
/etc/ssh/sshd_config.d/000-vps-init.conf
```

核心配置：

```text
Port 1785
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication no
PermitRootLogin no
AllowUsers yaho
```

写入后会执行：

```bash
/usr/sbin/sshd -t
/usr/sbin/sshd -T
```

如果最终生效配置里没有启用密钥登录，脚本会停止，避免把自己锁死。

## SSH 私钥下载

脚本会在 VPS 上生成 SSH 私钥：

```bash
/home/yaho/.ssh/id_rsa
```

执行过程中会暂停。请在本地另开终端下载私钥：

```bash
scp root@你的VPS_IP:/home/yaho/.ssh/id_rsa ./yaho_vps_id_rsa
chmod 600 ./yaho_vps_id_rsa
```

然后回到 VPS 窗口按 Enter 继续。

完成后测试登录：

```bash
ssh -i ./yaho_vps_id_rsa -p 1785 yaho@你的VPS_IP
```

确认可以登录后，删除 VPS 上残留的私钥：

```bash
sudo rm -f /home/yaho/.ssh/id_rsa
```

## DPanel 反代

DPanel 默认绑定：

```text
127.0.0.1:8807
```

脚本最后会启动 `vc` 菜单。添加 DPanel 反代时选择：

```text
1. 添加 Web 面板代理
```

本地端口填写：

```text
8807
```

## 说明

这个仓库版脚本会从固定 Gist URL 下载你的 `caddy.sh`，并安装为：

```bash
/usr/local/bin/vc
```

这样主初始化脚本和 Caddy 管理脚本可以分开维护。