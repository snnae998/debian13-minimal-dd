#!/bin/bash
# Debian 13 极简 DD 镜像 v2 一键写入脚本
# v2 变化：BIOS + UEFI 双启动；网络改 systemd-networkd 自动匹配网卡（不写死网卡名）；
# 分区：p1 BIOS 启动（1MB）、p2 root btrfs（926MB，可扩）、p3 ESP FAT32（75MB）。
# 用法（救援模式或现有 Linux，root 运行）：
#   curl -fsSL https://raw.githubusercontent.com/snnae998/debian13-minimal-dd/main/dd-install.sh -o dd-install.sh
#   bash dd-install.sh /dev/vda
#   不知道盘名时直接运行 bash dd-install.sh，不给盘名，脚本会列出本机磁盘让你选。
# 用法（一键模式，运行系统中直接跑，root 运行，需 kexec + DHCP）：
#   bash dd-install.sh --oneclick /dev/sda
#   不知道盘名时直接运行 bash dd-install.sh --oneclick，脚本会列出本机磁盘让你选。
#   跳过确认：bash dd-install.sh --oneclick /dev/sda --yes
# 救援模式同样认 --yes / --static-* / --ssh-key / --ssh-port：
#   bash dd-install.sh /dev/sda --yes --ssh-key "ssh-ed25519 AAAA..." --ssh-port 52222 \
#     --static-ip 1.2.3.4/32 --static-gw 100.100.0.0 --static-dns "1.1.1.1,8.8.8.8"
#   给了 --static-ip 就直接写静态（/32 自动带 onlink 路由），不再交互询问；
#   给了 --yes 就跳过 YES 与主机名/静态交互（无人值守救援可用）。
#   内存阶段静态网络（DHCP 失败时备用）：--static-ip 1.2.3.4/24 --static-gw 1.2.3.4 --static-dns "8.8.8.8,1.1.1.1"
# SSH 钥匙注入 + 主机钥匙保留（P0，2026-12-16）：
#   --ssh-key "ssh-ed25519 AAAA..."   把公钥注入新系统 root authorized_keys，
#                                     并锁 root 密码登录（消默认密码依赖）
#   --ssh-key-file /path/id.pub       同上，从文件读公钥（可多行）
#   不给 --ssh-key 时：一键模式自动带入当前 /root/.ssh/authorized_keys（若有）；
#                     救援模式不自动带入（救援环境的钥匙不是你的）。
#   --keep-hostkeys（默认开）          保留原系统 SSH 主机钥匙，装完指纹不变；
#                                     一键模式取当前 /etc/ssh，救援模式 DD 前扫描
#                                     目标盘旧系统分区（只读挂载，找不到就跳过）。
#   --no-keep-hostkeys                不保留；新系统首次启动自动生成新主机钥匙
#                                     （镜像自带的是全网共用钥匙，一律清除重生成）。
#   --ssh-port 52222                  内存救援 sshd 与新系统 sshd 端口
#                                     （默认：一键模式沿用当前 sshd 端口，否则 22）。
#   一键模式内存系统带 sshd（钥匙登录、密码关）：写盘失败可 SSH 进去看日志。
# 一键模式前提：内核支持 kexec；缺 kexec-tools/xz/zstd/cpio 时脚本自动 apt 安装（装失败 kexec 前中止，不毁盘）；未给 --static-* 时自动从当前系统检测 IP/网关/DNS，DD 后该静态会写进新系统（DHCP 不通的商家也能直接 SSH，无需再 VNC 一次）。
# kexec 触发后旧系统即消失，失败时需面板/VNC/救援恢复；先在测试机上试。
# 注意：会清空目标盘全部数据；--force 在 v2 已无作用（UEFI 已支持），保留仅为兼容旧命令。
set -euo pipefail

PARTS_URL="https://github.com/snnae998/debian13-minimal-dd/releases/download/v2.0"
IMAGE_SHA256="d3cf1d67bfa3bc8404baa03e6f60ba8630b866fad6db3831d84319c3d3e101eb"
IMAGE_SIZE_MIN=1073741824  # 1 GiB
# v2 分卷 SHA（逗号分隔，供一键模式内存阶段逐卷校验）
PART_SHAS="86181856a00ef962d8b39b9c4bf1c3287814868fcf6b6d22ee9e6d96d6c6f681,42105b256c53d39b4f2c8a69fd00256fe39e0477ea16c4e4ecbb873c4a79a1c6,7f83fd564bdb376c536f91faf0a13499ffa706308c6d04f7ad1300918e0ec9f4,adfa05b60acbb726a0d7663f392f285421403f7a5793bb698b21b97bc0477aaa,4ad39461bd4607ff62b0148fcb0e9d3df127c779578ba086e81015ca24af92b7"
# 一键模式内存系统（initramfs）地址与 SHA
INITRAMFS_URL_DEFAULT="https://raw.githubusercontent.com/snnae998/debian13-minimal-dd/main/initramfs-dd-v2.cpio.gz"
INITRAMFS_SHA256="87f9e01f02862c02a21e5eeafbdfef1f6a5b22df63aab82b65bff4853ae1b643"

# v2 固定布局（1 GiB 镜像内，单位：512 字节扇区）
ESP_START=1900544
ESP_SECTORS=153600  # 75MB
ROOT_PART=2
ESP_PART=3
IMG_SECTORS=2097152  # 1 GiB / 512

show_disks() {
    echo "本机磁盘如下（选和你机器配置相符的那块整盘，不要选带数字的分区）："
    lsblk -d -o NAME,SIZE,MODEL -e 1,7,11 2>/dev/null || lsblk -d -o NAME,SIZE,MODEL 2>/dev/null || true
    echo "常见盘名：KVM virtio 是 vda，SATA/SCSI 是 sda，NVMe 是 nvme0n1；"
    echo "不要选带数字的分区，如 sda1、vda1、nvme0n1p1。"
}

# ---- SSH 钥匙注入 + 主机钥匙保留（P0）----
# 全局：SSH_KEY_CONTENT（公钥文本，可多行）、SSH_PORT（空=自动）、
# KEEP_HOSTKEYS（1 保留 / 0 不保留）、HOSTKEY_DIR（捕获到的主机钥匙目录，空=无）
SSH_KEY_CONTENT=""
SSH_PORT=""
KEEP_HOSTKEYS=1
HOSTKEY_DIR=""

# 校验公钥文本：每行非空行须以已知钥匙类型开头。只做格式拦截，防把私钥/
# 密码误贴进来；真伪由 sshd 自己验。
validate_ssh_keys() {
    local line ok=0
    while IFS= read -r line; do
        case "$line" in
            ""|"#"*) continue ;;
            ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-*\ *|sk-ssh-ed25519@openssh.com\ *|sk-ecdsa-sha2-nistp256@openssh.com\ *)
                ok=1 ;;
            *)
                echo "错误：--ssh-key 内容不像 SSH 公钥（应以 ssh-ed25519/ssh-rsa/ecdsa- 开头）：${line%% *}..." >&2
                return 1 ;;
        esac
    done <<EOF
$1
EOF
    [ "$ok" -eq 1 ] || { echo "错误：--ssh-key 为空。" >&2; return 1; }
    # 有 ssh-keygen 时真解析每一行，防 "ssh-ed25519 AAAA垃圾" 混过去装完登不上
    if command -v ssh-keygen >/dev/null 2>&1; then
        local _kf; _kf="$(mktemp /tmp/dd-keycheck.XXXXXX)" || return 0
        while IFS= read -r line; do
            case "$line" in ""|"#"*) continue ;; esac
            printf '%s\n' "$line" > "$_kf"
            if ! ssh-keygen -l -f "$_kf" >/dev/null 2>&1; then
                rm -f "$_kf"
                echo "错误：--ssh-key 有一行公钥解析失败（ssh-keygen 不认），请核对完整公钥。" >&2
                return 1
            fi
        done <<EOF
$1
EOF
        rm -f "$_kf"
    fi
}

# 一键模式：解析要注入的公钥与主机钥匙、SSH 端口（kexec 前，旧系统未动）。
# 公钥优先级：--ssh-key/--ssh-key-file > 当前 /root/.ssh/authorized_keys。
resolve_ssh_material_oneclick() {
    if [ -z "$SSH_KEY_CONTENT" ] && [ -s /root/.ssh/authorized_keys ]; then
        SSH_KEY_CONTENT="$(cat /root/.ssh/authorized_keys)"
        echo "SSH 公钥：未手动给，自动带入当前 /root/.ssh/authorized_keys（$(printf '%s\n' "$SSH_KEY_CONTENT" | grep -c . ) 行）。"
    fi
    if [ -n "$SSH_KEY_CONTENT" ]; then
        validate_ssh_keys "$SSH_KEY_CONTENT" || exit 1
        echo "SSH 公钥：将注入新系统 root authorized_keys，并锁 root 密码登录。"
    else
        echo "SSH 公钥：无（新系统仍用镜像默认 root 密码，首次登录后立即改）。"
        echo "  建议下次带 --ssh-key \"ssh-ed25519 AAAA...\" 注入钥匙、关密码登录。"
    fi
    if [ "$KEEP_HOSTKEYS" -eq 1 ]; then
        if ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
            HOSTKEY_DIR="$(mktemp -d /tmp/dd-hostkeys.XXXXXX)"
            cp /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub "$HOSTKEY_DIR/" 2>/dev/null || true
            chmod 600 "$HOSTKEY_DIR"/ssh_host_*_key 2>/dev/null || true
            echo "SSH 主机钥匙：将保留当前系统主机钥匙（装完指纹不变）。"
        else
            echo "SSH 主机钥匙：当前系统没有 /etc/ssh/ssh_host_*_key，新系统首次启动自动生成。"
        fi
    else
        echo "SSH 主机钥匙：按 --no-keep-hostkeys 不保留，新系统首次启动自动生成。"
    fi
    if [ -z "$SSH_PORT" ]; then
        SSH_PORT="$(awk '/^[[:space:]]*Port[[:space:]]+/ {print $2; exit}' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null || true)"
        case "$SSH_PORT" in ''|*[!0-9]*) SSH_PORT=22 ;; esac
    fi
    echo "SSH 端口：$SSH_PORT（内存救援 sshd 与新系统 sshd 同端口）。"
}

# 救援模式：DD 前只读扫描目标盘旧分区，找旧系统主机钥匙（best-effort）。
# 只挂载只读、找到即拷走并卸载；任何失败都跳过，绝不阻塞装机。
scan_old_hostkeys() {
    [ "$KEEP_HOSTKEYS" -eq 1 ] || { echo "SSH 主机钥匙：按 --no-keep-hostkeys 不保留。"; return 0; }
    local part mp
    mp="$(mktemp -d /tmp/dd-oldroot.XXXXXX)"
    for part in $(lsblk -ln -o NAME,TYPE "$DISK" 2>/dev/null | awk '$2=="part" {print "/dev/"$1}'); do
        if mount -o ro "$part" "$mp" 2>/dev/null; then
            if ls "$mp"/etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
                HOSTKEY_DIR="$(mktemp -d /tmp/dd-hostkeys.XXXXXX)"
                cp "$mp"/etc/ssh/ssh_host_*_key "$mp"/etc/ssh/ssh_host_*_key.pub "$HOSTKEY_DIR/" 2>/dev/null || true
                chmod 600 "$HOSTKEY_DIR"/ssh_host_*_key 2>/dev/null || true
                umount "$mp" 2>/dev/null || true
                rmdir "$mp" 2>/dev/null || true
                echo "SSH 主机钥匙：已从旧系统 $part 捕获，装完指纹不变。"
                return 0
            fi
            umount "$mp" 2>/dev/null || true
        fi
    done
    rmdir "$mp" 2>/dev/null || true
    echo "SSH 主机钥匙：旧系统分区里没找到（或挂载不了），新系统首次启动自动生成新钥匙。"
}

# BEGIN dd-ssh-inject
# 把公钥/主机钥匙写进已挂载的新系统根目录。$1=根目录 $2=authorized_keys
# 文件（可空）$3=主机钥匙目录（可空）。给了公钥就锁 root 密码 + 关密码登录；
# 没给主机钥匙就清掉镜像自带共用钥匙、装首次启动生成单元。
dd_ssh_inject() {
    _root="$1"; _ak="$2"; _hk="$3"
    if [ -n "$_ak" ] && [ -s "$_ak" ]; then
        mkdir -p "$_root/root/.ssh" && chmod 700 "$_root/root/.ssh"
        cp "$_ak" "$_root/root/.ssh/authorized_keys" && chmod 600 "$_root/root/.ssh/authorized_keys"
        mkdir -p "$_root/etc/ssh/sshd_config.d"
        {
            echo "# Set by dd-install.sh: key-only root login."
            echo "PermitRootLogin prohibit-password"
            echo "PasswordAuthentication no"
        } > "$_root/etc/ssh/sshd_config.d/10-dd-keyonly.conf"
        if [ -f "$_root/etc/shadow" ]; then
            sed -i 's|^root:[^:]*:|root:!*:|' "$_root/etc/shadow" 2>/dev/null || true
        fi
        echo "SSH 公钥已注入新系统，root 密码登录已锁（只许钥匙）。"
    fi
    if [ -n "$_hk" ] && ls "$_hk"/ssh_host_*_key >/dev/null 2>&1; then
        mkdir -p "$_root/etc/ssh"
        rm -f "$_root"/etc/ssh/ssh_host_*_key "$_root"/etc/ssh/ssh_host_*_key.pub
        cp "$_hk"/ssh_host_*_key "$_root/etc/ssh/" 2>/dev/null || true
        cp "$_hk"/ssh_host_*_key.pub "$_root/etc/ssh/" 2>/dev/null || true
        chmod 600 "$_root"/etc/ssh/ssh_host_*_key 2>/dev/null || true
        chmod 644 "$_root"/etc/ssh/ssh_host_*_key.pub 2>/dev/null || true
        echo "SSH 主机钥匙已保留（指纹不变）。"
    else
        rm -f "$_root"/etc/ssh/ssh_host_*_key "$_root"/etc/ssh/ssh_host_*_key.pub
        mkdir -p "$_root/etc/systemd/system/multi-user.target.wants"
        {
            echo "[Unit]"
            echo "Description=Generate SSH host keys on first boot (dd-install)"
            echo "ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key"
            echo "Before=ssh.service sshd.service"
            echo ""
            echo "[Service]"
            echo "Type=oneshot"
            echo "ExecStart=/usr/bin/ssh-keygen -A"
            echo ""
            echo "[Install]"
            echo "WantedBy=multi-user.target"
        } > "$_root/etc/systemd/system/dd-hostkey-gen.service"
        ln -sf ../dd-hostkey-gen.service "$_root/etc/systemd/system/multi-user.target.wants/dd-hostkey-gen.service"
        echo "SSH 主机钥匙：已清除镜像自带共用钥匙，新系统首次启动自动生成。"
    fi
    if [ -n "${SSH_PORT:-}" ] && [ "$SSH_PORT" != "22" ]; then
        mkdir -p "$_root/etc/ssh/sshd_config.d"
        echo "Port $SSH_PORT" > "$_root/etc/ssh/sshd_config.d/10-dd-port.conf"
        echo "SSH 端口已设为 $SSH_PORT。"
    fi
}
# END dd-ssh-inject

# --zram：给新系统装 zram swap 单元（小内存机防 OOM，大小=物理内存，上限2G）
dd_zram_inject() {
    [ "${DD_ZRAM:-0}" = "1" ] || return 0
    _root="$1"
    # 大小在注入时按本机内存算好写死进单元：systemd 会吞 ExecStart 里的 $2，
    # 运行时 awk 取字段必挂（FXT 实测），不要在单元里用 $ 字段。
    _mem_kb="$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null)"
    case "$_mem_kb" in ''|*[!0-9]*) _mem_kb=524288 ;; esac
    _zsize=$((_mem_kb * 1024))
    [ "$_zsize" -gt 2147483648 ] && _zsize=2147483648
    mkdir -p "$_root/etc/systemd/system/multi-user.target.wants"
    {
        echo "[Unit]"
        echo "Description=zram swap (dd-install)"
        echo "After=local-fs.target"
        echo ""
        echo "[Service]"
        echo "Type=oneshot"
        echo "RemainAfterExit=yes"
        echo "ExecStart=/bin/sh -c 'modprobe zram num_devices=1; echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null; echo $_zsize > /sys/block/zram0/disksize; mkswap /dev/zram0; swapon -p 100 /dev/zram0'"
        echo "ExecStop=/bin/sh -c 'swapoff /dev/zram0; echo 1 > /sys/block/zram0/reset'"
        echo ""
        echo "[Install]"
        echo "WantedBy=multi-user.target"
    } > "$_root/etc/systemd/system/dd-zram.service"
    ln -sf ../dd-zram.service "$_root/etc/systemd/system/multi-user.target.wants/dd-zram.service"
    echo "zram swap 单元已写入新系统（lz4，大小=内存上限2G）。"
}

# 一键模式：从当前运行系统自动检测静态网络（免手动输 --static-*）。
# 检测：有默认路由的接口的 IPv4、默认网关、/etc/resolv.conf 前 1-2 个
# 非回环 nameserver（过滤 127.*，因内存系统无 resolved，127.0.0.53 不可用；
# 若无可用 DNS 则默认 8.8.8.8）。手动给的 --static-* 优先，检测只补缺失项。
# 成功（IP+网关都有）返回 0 并设置 DETECT_IP/DETECT_GW/DETECT_DNS；
# 缺 IP 或缺网关返回 1（调用方在 kexec 前报错，不进内存系统）。
detect_static() {
    DETECT_IP=""; DETECT_GW=""; DETECT_DNS=""; DETECT_IP6=""; DETECT_GW6=""; DETECT_DHCP=0
    # DHCP-leased address is not static: flag it so the new system keeps
    # DHCP instead of freezing today's lease as a static config.
    if ip route show default 2>/dev/null | grep -q 'proto dhcp'; then
        DETECT_DHCP=1
    fi
    local nic="" gw="" ip=""
    nic="$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}' || true)"
    if [ -n "$nic" ]; then
        ip="$(ip -4 addr show dev "$nic" 2>/dev/null | awk '/inet / {print $2; exit}' || true)"
        gw="$(ip route show default 2>/dev/null | awk '/default/ {print $3; exit}' || true)"
    fi
    nic6="$(ip -6 route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}' || true)"
    if [ -n "$nic6" ]; then
        DETECT_IP6="$(ip -6 addr show dev "$nic6" scope global 2>/dev/null | awk '/inet6 / {print $2; exit}' || true)"
        DETECT_GW6="$(ip -6 route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="via") print $(i+1); exit}' || true)"
        [ -n "$DETECT_IP6" ] || DETECT_GW6=""
    fi
    if [ -n "$ip" ] && [ -n "$gw" ]; then
        DETECT_IP="$ip"; DETECT_GW="$gw"
        if [ -f /etc/resolv.conf ]; then
            DETECT_DNS="$(awk '/^nameserver[[:space:]]+/ {print $2}' /etc/resolv.conf 2>/dev/null | grep -v '^127\.' | head -n 2 | paste -sd, - 2>/dev/null || true)"
        fi
        if [ -z "$DETECT_DNS" ]; then
            DETECT_DNS="8.8.8.8"
        fi
        return 0
    fi
    return 1
}

# 缺工具自动装（kexec 前，旧系统未动）：apt-get update 失败容忍（用现有索引装），
# 装失败返回 1 由调用方明确报错中止。--cn 时保持系统 apt 源（不擅改用户源配置）。
APT_UPDATED=0
ensure_tool() { # ensure_tool <命令> <包名> <用途>
    command -v "$1" >/dev/null 2>&1 && return 0
    echo "未找到 $1，正在自动安装 $2（$3）..."
    if ! command -v apt-get >/dev/null 2>&1; then
        echo "本机没有 apt-get，无法自动安装 $2。" >&2
        return 1
    fi
    if [ "$APT_UPDATED" -eq 0 ]; then
        APT_UPDATED=1
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || \
            echo "提示：apt-get update 失败，尝试用现有索引直接安装。"
    fi
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$2" || true
    if command -v "$1" >/dev/null 2>&1; then
        echo "$2 安装成功。"
        return 0
    fi
    echo "自动安装 $2 失败。" >&2
    return 1
}

# 一键模式：预检 -> 下载内存系统 -> 确认 -> kexec 进内存写盘。
# 任何一步失败都在 kexec 之前中止，旧系统纹丝不动；kexec 触发后旧系统即消失。
run_oneclick() {
    echo "========== 一键 DD（kexec 模式） =========="
    echo "原理：先在运行系统里预检并下载内存系统，再 kexec 重启进内存，"
    echo "在内存里写盘（旧系统已不在，不会变僵尸），写完自动重启进新系统。"
    KERNEL=""
    # Prefer the kernel matching the running version, so that the storage
    # modules bundled below (from /lib/modules/$(uname -r)) match the
    # kexec'd kernel. The generic /boot/vmlinuz may point to a newer
    # kernel after an update without reboot, whose modules would mismatch.
    if [ -f "/boot/vmlinuz-$(uname -r)" ]; then
        KERNEL="/boot/vmlinuz-$(uname -r)"
    elif [ -f /boot/vmlinuz ]; then
        KERNEL="$(readlink -f /boot/vmlinuz)"
    else
        for k in /boot/vmlinuz-*; do
            [ -f "$k" ] && KERNEL="$k"
        done
    fi
    if [ -z "$KERNEL" ] || [ ! -f "$KERNEL" ]; then
        echo "中止：找不到本机内核文件（/boot/vmlinuz），无法 kexec，请改走救援模式。" >&2
        exit 1
    fi
    echo "本机内核：$KERNEL"
    if ! ensure_tool kexec kexec-tools "kexec 一键重装需要"; then
        echo "中止：kexec 不可用且自动安装 kexec-tools 失败，无法一键，旧系统未动。请检查网络/apt 源后重试，或改走救援模式。" >&2
        exit 1
    fi
    if [ -z "$DISK" ] || [ ! -b "$DISK" ]; then
        if [ -n "$DISK" ]; then
            echo "没有找到磁盘：$DISK" >&2
        fi
        echo "先看本机磁盘，选一块整盘："
        show_disks
        echo
        read -rp "输入目标盘名（例如 /dev/sda，直接回车退出）: " DISK_INPUT
        if [ -z "$DISK_INPUT" ]; then
            echo "已取消"
            exit 1
        fi
        DISK="$DISK_INPUT"
        if [ ! -b "$DISK" ]; then
            echo "错误：$DISK 不是块设备，请重新运行并输入上面列表里的盘名。" >&2
            exit 1
        fi
    fi
    DISK_TYPE="$(lsblk -n -o TYPE "$DISK" 2>/dev/null || echo "")"
    if [ "$DISK_TYPE" = "part" ]; then
        echo "错误：$DISK 是分区不是整盘，DD 必须写整盘（如 /dev/sda），请重新运行。" >&2
        show_disks
        exit 1
    fi
    DISK_SIZE="$(lsblk -b -d -n -o SIZE "$DISK" 2>/dev/null || blockdev --getsize64 "$DISK" 2>/dev/null || echo "")"
    if [ -n "$DISK_SIZE" ] && [ "$DISK_SIZE" -lt "$IMAGE_SIZE_MIN" ]; then
        echo "中止：目标盘小于 1 GiB，镜像写不下。" >&2
        exit 1
    fi
    if [ -n "$DISK_SIZE" ]; then
        echo "目标盘容量：$((DISK_SIZE / 1024 / 1024)) MiB"
    fi
    # 静态参数：手动优先，缺失项自动检测补齐；都检测不到则 kexec 前报错。
    # （手动给的 --static-* 不会被覆盖；自动检测只填没给的项。）
    DHCP_MODE=0
    _manual_static=0
    [ -n "$STATIC_IP" ] && _manual_static=1
    if [ -z "$STATIC_IP" ] || [ -z "$STATIC_GW" ] || [ -z "$STATIC_DNS" ] || [ -z "$STATIC_IP6" ]; then
        if detect_static; then
            if [ "${DETECT_DHCP:-0}" = "1" ] && [ "$_manual_static" = "0" ]; then
                DHCP_MODE=1
                echo "检测到 DHCP（proto dhcp）：新系统保持 DHCP 自动拿 IP，当前租约仅作内存系统静态兜底。"
            fi
            [ -z "$STATIC_IP" ] && STATIC_IP="$DETECT_IP"
            [ -z "$STATIC_GW" ] && STATIC_GW="$DETECT_GW"
            [ -z "$STATIC_DNS" ] && STATIC_DNS="$DETECT_DNS"
            [ -z "$STATIC_IP6" ] && STATIC_IP6="$DETECT_IP6"
            [ -z "$STATIC_GW6" ] && STATIC_GW6="$DETECT_GW6"
            echo "静态网络（手动+自动）：IP=$STATIC_IP 网关=$STATIC_GW DNS=$STATIC_DNS IPv6=${STATIC_IP6:-无} v6网关=${STATIC_GW6:-无}"
        else
            # 检测失败：若已手动给了 IP+网关，则不算失败（DNS 可默认），继续；
            # 否则（缺 IP 或缺网关）kexec 前报错，不进内存系统。
            if [ -z "$STATIC_IP" ] || [ -z "$STATIC_GW" ]; then
                echo "中止：未手动给 --static-ip/--static-gw，且自动检测不到当前系统的 IP/网关（可能本机无网络或无默认路由）。" >&2
                echo "请先给本机配好网络，或手动给静态参数再跑，例如：" >&2
                echo "  bash dd-install.sh --oneclick $DISK --static-ip 1.2.3.4/24 --static-gw 1.2.3.4 --static-dns 8.8.8.8" >&2
                echo "（若你商家 DHCP 能通、想纯 DHCP，也请先确保本机当前有 IP，否则连内存系统都下不下来。）" >&2
                exit 1
            fi
            # 手动 IP+网关已给，仅 DNS 缺失：默认 8.8.8.8（不依赖检测）。
            [ -z "$STATIC_DNS" ] && STATIC_DNS="8.8.8.8"
        fi
    fi
    resolve_ssh_material_oneclick
    INITRAMFS_URL="${INITRAMFS_URL_OVERRIDE:-$INITRAMFS_URL_DEFAULT}"
    echo "正在下载内存系统（initramfs，约 6MB）..."
    cd /tmp
    if ! curl -L --retry 3 -o dd-initramfs.cpio.gz "$INITRAMFS_URL"; then
        echo "中止：内存系统下载失败，旧系统未动。" >&2
        exit 1
    fi
    echo "$INITRAMFS_SHA256  dd-initramfs.cpio.gz" | sha256sum -c - || {
        echo "中止：内存系统 SHA 校验失败，旧系统未动。" >&2
        exit 1
    }
    if [ -n "$SSH_KEY_CONTENT" ]; then
        if ! gzip -dc dd-initramfs.cpio.gz 2>/dev/null | grep -ac 'usr/sbin/sshd' >/dev/null; then
            echo "中止：下载的内存系统不带 sshd（旧版 initramfs），无法做钥匙注入/救援 SSH，旧系统未动。" >&2
            echo "请等带 sshd 的新版 initramfs 发布，或用 --initramfs-url 指定新版地址后重试。" >&2
            exit 1
        fi
    fi
    if [ "${RESCUE_KEXEC:-0}" -ne 1 ]; then
    echo "正在预检镜像地址..."
    if ! curl -L -I --retry 2 -o /dev/null -w "%{http_code}" "$PARTS_URL/debian13-minimal-dd.img.gz.part00" 2>/dev/null | grep -c '^2' >/dev/null; then
        echo "中止：镜像地址预检未通过（可能网络问题），旧系统未动。" >&2
        exit 1
    fi
    fi
    # 把本机硬盘与网卡驱动打包进内存系统（修复 kexec 后内存系统认不出盘、
    # 认不出网卡的问题：内存系统自带无内核模块，而目标的 SATA/virtio/NVMe
    # 与网卡驱动通常是模块，平时从运行系统的 /lib/modules 加载，kexec 后
    # 该目录已不在）。
    # 若未找到可打包模块（驱动可能是内置的），则直接用原内存系统。
    # 打包失败会在 kexec 前中止（旧系统未动）。
    echo "正在把本机硬盘与网卡驱动打包进内存系统..."
    INITRD_PATH="/tmp/dd-initramfs.cpio.gz"
    MODDIR="/lib/modules/$(uname -r)"
    SSH_MATERIAL=0
    if [ -n "$SSH_KEY_CONTENT" ] || [ -n "$HOSTKEY_DIR" ]; then SSH_MATERIAL=1; fi
    if [ -d "$MODDIR" ] || [ "$SSH_MATERIAL" -eq 1 ]; then
        DISK_BASE="$(basename "$DISK")"
        MOD_LIST_TMP="$(mktemp /tmp/dd-mods.XXXXXX)" || { echo "中止：无法创建临时文件，旧系统未动。" >&2; exit 1; }
        if command -v lsmod >/dev/null 2>&1; then
            for mod in $(lsmod 2>/dev/null | awk 'NR>1 {print $1}' || true); do
                KO_PATH=""
                if command -v modinfo >/dev/null 2>&1; then
                    KO_PATH="$(modinfo -F filename "$mod" 2>/dev/null || echo "")"
                fi
                case "$KO_PATH" in
                    */drivers/ata/*|*/drivers/scsi/*|*/drivers/virtio/*|*/drivers/block/*|*/drivers/nvme/*|*/drivers/message/*|*/drivers/net/*)
                        echo "$mod" >> "$MOD_LIST_TMP" ;;
                esac
                case "$mod" in
                    sd_mod|scsi_mod|libata|ata_piix|ahci|libahci|virtio_blk|virtio_scsi|virtio|virtio_ring|nvme_core|nvme|dm_mod|virtio_net|e1000|e1000e|r8169|igb|ixgbe|vmxnet3|hv_netvsc)
                        echo "$mod" >> "$MOD_LIST_TMP" ;;
                esac
            done
        fi
        if [ -e "/sys/block/$DISK_BASE/device/driver" ]; then
            DRV_NAME="$(basename "$(readlink "/sys/block/$DISK_BASE/device/driver")" 2>/dev/null || echo "")"
            [ -n "$DRV_NAME" ] && echo "$DRV_NAME" >> "$MOD_LIST_TMP"
        fi
        for m in sd_mod scsi_mod libata virtio_blk virtio_scsi virtio virtio_ring nvme_core nvme ata_piix ahci virtio_net e1000 e1000e r8169; do
            echo "$m" >> "$MOD_LIST_TMP"
        done
        sort -u "$MOD_LIST_TMP" -o "$MOD_LIST_TMP" 2>/dev/null || true
        KO_LIST_TMP="$(mktemp /tmp/dd-kos.XXXXXX)" || { echo "中止：无法创建临时文件，旧系统未动。" >&2; rm -f "$MOD_LIST_TMP" || true; exit 1; }
        for mod in $(cat "$MOD_LIST_TMP" 2>/dev/null || true); do
            if command -v modprobe >/dev/null 2>&1; then
                modprobe --show-depends "$mod" 2>/dev/null | awk '{print $2}' >> "$KO_LIST_TMP" 2>/dev/null || true
            fi
            if ! grep -q "/$mod\.ko" "$KO_LIST_TMP" 2>/dev/null; then
                find "$MODDIR" -name "$mod.ko*" 2>/dev/null >> "$KO_LIST_TMP" || true
            fi
        done
        # 追加 btrfs 模块及依赖（供内存系统 DD 后挂载新 root、写静态网络用）。
        # best-effort：找不到/内置时不中止，/init 挂载失败时会警告并退回 DHCP。
        if command -v modprobe >/dev/null 2>&1; then
            modprobe --show-depends btrfs 2>/dev/null | awk '{print $2}' >> "$KO_LIST_TMP" 2>/dev/null || true
        fi
        if ! grep -q "/btrfs\.ko" "$KO_LIST_TMP" 2>/dev/null; then
            find "$MODDIR" -name "btrfs.ko*" 2>/dev/null >> "$KO_LIST_TMP" || true
            # 常见依赖（若 modprobe 未覆盖）：libcrc32c 是 btrfs 必需，raid6_pq/xor 用于 raid。
            for dep in libcrc32c raid6_pq xor; do
                if ! grep -q "/$dep\.ko" "$KO_LIST_TMP" 2>/dev/null; then
                    find "$MODDIR" -name "$dep.ko*" 2>/dev/null >> "$KO_LIST_TMP" || true
                fi
            done
        fi
        awk '!seen[$0]++' "$KO_LIST_TMP" > "$KO_LIST_TMP.uniq" 2>/dev/null || cp "$KO_LIST_TMP" "$KO_LIST_TMP.uniq" 2>/dev/null || true
        rm -f "$MOD_LIST_TMP" "$KO_LIST_TMP" || true
        if [ -s "$KO_LIST_TMP.uniq" ] || [ "$SSH_MATERIAL" -eq 1 ]; then
            # DD 前在好系统里先给全：缺解压工具就先装，装不上就 kexec 前中止，不进内存系统才发现。
            if grep -q '\.ko\.xz$' "$KO_LIST_TMP.uniq" 2>/dev/null; then
                if ! ensure_tool xz xz-utils "解压 .ko.xz 驱动需要"; then
                    echo "中止：需要 xz 来解压 .ko.xz 驱动，但自动安装失败，旧系统未动。" >&2
                    rm -f "$KO_LIST_TMP.uniq" || true
                    exit 1
                fi
            fi
            if grep -q '\.ko\.zst$' "$KO_LIST_TMP.uniq" 2>/dev/null; then
                if ! ensure_tool zstd zstd "解压 .ko.zst 驱动需要"; then
                    echo "中止：需要 zstd 来解压 .ko.zst 驱动，但自动安装失败，旧系统未动。" >&2
                    rm -f "$KO_LIST_TMP.uniq" || true
                    exit 1
                fi
            fi
            if ! ensure_tool cpio cpio "打包驱动需要"; then
                echo "中止：需要 cpio 来打包驱动，但自动安装失败，旧系统未动。" >&2
                rm -f "$KO_LIST_TMP.uniq" || true
                exit 1
            fi
            BUNDLE_DIR="$(mktemp -d /tmp/dd-bundle.XXXXXX)" || { echo "中止：无法创建打包目录，旧系统未动。" >&2; rm -f "$KO_LIST_TMP.uniq" || true; exit 1; }
            if ! (cd "$BUNDLE_DIR" && gzip -dc /tmp/dd-initramfs.cpio.gz | cpio -id --quiet 2>/dev/null); then
                echo "中止：内存系统解包失败，旧系统未动。" >&2
                rm -rf "$BUNDLE_DIR" || true; rm -f "$KO_LIST_TMP.uniq" || true
                exit 1
            fi
            mkdir -p "$BUNDLE_DIR/lib/modules" || { echo "中止：无法创建模块目录，旧系统未动。" >&2; rm -rf "$BUNDLE_DIR" || true; rm -f "$KO_LIST_TMP.uniq" || true; exit 1; }
            : > "$BUNDLE_DIR/lib/modules/load_order.txt" || { echo "中止：无法写模块清单，旧系统未动。" >&2; rm -rf "$BUNDLE_DIR" || true; rm -f "$KO_LIST_TMP.uniq" || true; exit 1; }
            BUNDLED_N=0
            while IFS= read -r KO; do
                [ -n "$KO" ] || continue
                [ -f "$KO" ] || continue
                BASE="$(basename "$KO")"
                OUT_BASE="$BASE"
                case "$BASE" in
                    *.ko.zst) OUT_BASE="${BASE%.ko.zst}.ko"; zstd -dc "$KO" > "$BUNDLE_DIR/lib/modules/$OUT_BASE" 2>/dev/null || continue ;;
                    *.ko.xz) OUT_BASE="${BASE%.ko.xz}.ko"; xz -dc "$KO" > "$BUNDLE_DIR/lib/modules/$OUT_BASE" 2>/dev/null || continue ;;
                    *.ko.gz) OUT_BASE="${BASE%.ko.gz}.ko"; gzip -dc "$KO" > "$BUNDLE_DIR/lib/modules/$OUT_BASE" 2>/dev/null || continue ;;
                    *) cp "$KO" "$BUNDLE_DIR/lib/modules/$OUT_BASE" 2>/dev/null || continue ;;
                esac
                echo "$OUT_BASE" >> "$BUNDLE_DIR/lib/modules/load_order.txt"
                BUNDLED_N=$((BUNDLED_N + 1))
            done < "$KO_LIST_TMP.uniq"
            rm -f "$KO_LIST_TMP.uniq" || true
            awk '!seen[$0]++' "$BUNDLE_DIR/lib/modules/load_order.txt" > "$BUNDLE_DIR/load_order.uniq" 2>/dev/null && mv "$BUNDLE_DIR/load_order.uniq" "$BUNDLE_DIR/lib/modules/load_order.txt" 2>/dev/null || true
            # 注入 SSH 材料进内存系统：authorized_keys + 主机钥匙，
            # /init 据此起救援 sshd 并在 DD 后写进新系统。
            if [ "$SSH_MATERIAL" -eq 1 ]; then
                mkdir -p "$BUNDLE_DIR/etc/dd-ssh/hostkeys"
                if [ -n "$SSH_KEY_CONTENT" ]; then
                    printf '%s\n' "$SSH_KEY_CONTENT" > "$BUNDLE_DIR/etc/dd-ssh/authorized_keys"
                    chmod 600 "$BUNDLE_DIR/etc/dd-ssh/authorized_keys"
                fi
                if [ -n "$HOSTKEY_DIR" ]; then
                    cp "$HOSTKEY_DIR"/ssh_host_*_key "$BUNDLE_DIR/etc/dd-ssh/hostkeys/" 2>/dev/null || true
                    cp "$HOSTKEY_DIR"/ssh_host_*_key.pub "$BUNDLE_DIR/etc/dd-ssh/hostkeys/" 2>/dev/null || true
                    chmod 600 "$BUNDLE_DIR"/etc/dd-ssh/hostkeys/ssh_host_*_key 2>/dev/null || true
                fi
                echo "SSH 材料已打包进内存系统（公钥注入 + 主机钥匙保留 + 救援 sshd）。"
            fi
            if { [ "$BUNDLED_N" -gt 0 ] && [ -s "$BUNDLE_DIR/lib/modules/load_order.txt" ]; } || [ "$SSH_MATERIAL" -eq 1 ]; then
                if (cd "$BUNDLE_DIR" && find . -print0 | cpio --null -o -H newc 2>/dev/null | gzip -9 > /tmp/dd-initramfs-bundled.cpio.gz); then
                    if gzip -dc /tmp/dd-initramfs-bundled.cpio.gz | cpio -t 2>/dev/null | grep -cE 'lib/modules/load_order.txt|etc/dd-ssh/authorized_keys|etc/dd-ssh/hostkeys/' >/dev/null; then
                        INITRD_PATH="/tmp/dd-initramfs-bundled.cpio.gz"
                        echo "已打包 $BUNDLED_N 个模块进内存系统（含硬盘/网卡驱动与 btrfs，供 DD 后挂载新 root 写静态用）。"
                    else
                        echo "中止：打包后的内存系统校验失败，旧系统未动。" >&2
                        rm -rf "$BUNDLE_DIR" || true
                        exit 1
                    fi
                else
                    echo "中止：内存系统重打包失败，旧系统未动。" >&2
                    rm -rf "$BUNDLE_DIR" || true
                    exit 1
                fi
            else
                echo "中止：要打包的驱动一个都没打包到（可能是解压工具缺失），未进内存系统，旧系统未动；请先 apt install xz-utils zstd 后重试。" >&2
                rm -rf "$BUNDLE_DIR" || true
                exit 1
            fi
            rm -rf "$BUNDLE_DIR" || true
        else
            rm -f "$KO_LIST_TMP.uniq" || true
            echo "未找到可打包的硬盘驱动模块（可能是内置驱动），直接使用原内存系统。"
        fi
    else
        echo "警告：找不到本机模块目录 $MODDIR，无法打包驱动；若硬盘驱动是模块，内存系统可能认不出盘。"
    fi
    echo
    echo "目标盘：$DISK"
    lsblk "$DISK" || true
    echo
    if [ "${RESCUE_KEXEC:-0}" -eq 1 ]; then
        echo "警告：kexec 进内存救援系统（不自动写盘，目标盘未挂载）；SSH 进去手动跑救援 DD。无人接管 900 秒自动重启回原系统。"
    else
        echo "警告：一键 DD 将清空 $DISK 全部数据，且 kexec 触发后当前系统即消失！"
    fi
    if [ "${DHCP_MODE:-0}" = "1" ]; then
        echo "网络：DHCP 自动拿 IP（当前租约 IP=$STATIC_IP 网关=$STATIC_GW 仅作内存系统兜底，不写进新系统）。"
    else
        echo "静态网络：IP=$STATIC_IP 网关=$STATIC_GW DNS=$STATIC_DNS IPv6=${STATIC_IP6:-无} v6网关=${STATIC_GW6:-无}（手动优先，未给则自动检测）；DD 完成后该静态会写进新系统，新系统启动即有 IP（DHCP 不通也不用再 VNC 一次）。"
    fi
    if [ -n "$SSH_KEY_CONTENT" ]; then
        echo "SSH：公钥注入新系统并锁 root 密码登录；内存阶段 sshd 在端口 $SSH_PORT（钥匙登录），失败可 SSH 进去看日志。"
    fi
    echo "若内存阶段联网或下载失败，机器会停在内存系统里，需面板/VNC/救援恢复（有钥匙时也可 SSH 进内存系统）。"
    echo "请确认你有面板/VNC/救援入口，且目标盘无重要数据。"
    if [ "$YES" -ne 1 ]; then
        read -rp "确认请完整输入 YES： " CONF
        if [ "$CONF" != "YES" ]; then
            echo "已取消"
            exit 1
        fi
    fi
    if [ "${RESCUE_KEXEC:-0}" -eq 1 ]; then
        CMDLINE="console=tty0 dd.rescue=1 dd.target=$DISK"
    else
        CMDLINE="console=tty0 dd.target=$DISK dd.parts_url=$PARTS_URL dd.nparts=5 dd.part_shas=$PART_SHAS dd.esp_start=$ESP_START dd.esp_sectors=$ESP_SECTORS dd.img_sectors=$IMG_SECTORS"
    fi
    if [ -n "$STATIC_IP" ]; then
        CMDLINE="$CMDLINE dd.static_ip=$STATIC_IP"
    fi
    if [ -n "$STATIC_GW" ]; then
        CMDLINE="$CMDLINE dd.static_gw=$STATIC_GW"
    fi
    if [ -n "$STATIC_DNS" ]; then
        CMDLINE="$CMDLINE dd.static_dns=$STATIC_DNS"
    fi
    [ -n "$STATIC_IP6" ] && CMDLINE="$CMDLINE dd.static_ip6=$STATIC_IP6"
    [ -n "$STATIC_GW6" ] && CMDLINE="$CMDLINE dd.static_gw6=$STATIC_GW6"
    CMDLINE="$CMDLINE dd.ssh_port=$SSH_PORT dd.parallel=$PARALLEL dd.zram=$ZRAM dd.dhcp=${DHCP_MODE:-0}"
    [ -n "${NEW_HOSTNAME:-}" ] && CMDLINE="$CMDLINE dd.hostname=$NEW_HOSTNAME"
    echo "正在载入 kexec（内核 + 内存系统）..."
    if ! kexec -l "$KERNEL" --initrd="$INITRD_PATH" --append="$CMDLINE"; then
        echo "中止：kexec 载入失败，旧系统未动。" >&2
        exit 1
    fi
    sync
    echo "kexec 已触发，正在重启进内存系统写盘（SSH 会断开，属正常）..."
    echo "写盘完成后机器会自动重启进新系统；若长时间无响应，请进面板/VNC 查看内存系统输出。"
    sleep 2
    kexec -e
    echo "kexec 执行失败，旧系统未动。" >&2
    exit 1
}

ONECLICK=0
RESCUE_KEXEC=0
PARALLEL=3
CN_MIRROR=0
ZRAM=0
YES=0
FORCE=0
DISK=""
STATIC_IP=""
STATIC_GW=""
STATIC_DNS=""
STATIC_IP6=""
STATIC_GW6=""
INITRAMFS_URL_OVERRIDE=""
NEW_HOSTNAME=""
while [ $# -gt 0 ]; do
    case "$1" in
        --oneclick) ONECLICK=1; shift ;;
        --rescue-kexec) ONECLICK=1; RESCUE_KEXEC=1; shift ;;
        --parallel) PARALLEL="$2"; shift 2 ;;
        --parallel=*) PARALLEL="${1#--parallel=}"; shift ;;
        --cn) CN_MIRROR=1; shift ;;
        --zram) ZRAM=1; shift ;;
        --yes) YES=1; shift ;;
        --force) FORCE=1; shift ;;
        --static-ip) STATIC_IP="$2"; shift 2 ;;
        --static-ip=*) STATIC_IP="${1#--static-ip=}"; shift ;;
        --static-gw) STATIC_GW="$2"; shift 2 ;;
        --static-gw=*) STATIC_GW="${1#--static-gw=}"; shift ;;
        --static-dns) STATIC_DNS="$2"; shift 2 ;;
        --static-dns=*) STATIC_DNS="${1#--static-dns=}"; shift ;;
        --static-ip6) STATIC_IP6="$2"; shift 2 ;;
        --static-ip6=*) STATIC_IP6="${1#--static-ip6=}"; shift ;;
        --static-gw6) STATIC_GW6="$2"; shift 2 ;;
        --static-gw6=*) STATIC_GW6="${1#--static-gw6=}"; shift ;;
        --initramfs-url) INITRAMFS_URL_OVERRIDE="$2"; shift 2 ;;
        --initramfs-url=*) INITRAMFS_URL_OVERRIDE="${1#--initramfs-url=}"; shift ;;
        --ssh-key) SSH_KEY_CONTENT="$2"; shift 2 ;;
        --ssh-key=*) SSH_KEY_CONTENT="${1#--ssh-key=}"; shift ;;
        --ssh-key-file)
            [ -s "$2" ] || { echo "错误：--ssh-key-file 文件不存在或为空：$2" >&2; exit 1; }
            SSH_KEY_CONTENT="$(cat "$2")"; shift 2 ;;
        --ssh-key-file=*)
            _kf="${1#--ssh-key-file=}"
            [ -s "$_kf" ] || { echo "错误：--ssh-key-file 文件不存在或为空：$_kf" >&2; exit 1; }
            SSH_KEY_CONTENT="$(cat "$_kf")"; shift ;;
        --keep-hostkeys) KEEP_HOSTKEYS=1; shift ;;
        --no-keep-hostkeys) KEEP_HOSTKEYS=0; shift ;;
        --ssh-port) SSH_PORT="$2"; shift 2 ;;
        --hostname) NEW_HOSTNAME="$2"; shift 2 ;;
        --hostname=*) NEW_HOSTNAME="${1#--hostname=}"; shift ;;
        --ssh-port=*) SSH_PORT="${1#--ssh-port=}"; shift ;;
        --) shift; break ;;
        -*) echo "未知参数：$1" >&2; exit 1 ;;
        *) if [ -z "$DISK" ]; then DISK="$1"; else echo "多余参数：$1" >&2; exit 1; fi; shift ;;
    esac
done

case "$SSH_PORT" in
    "") ;;
    *[!0-9]*) echo "错误：--ssh-port 必须是数字：$SSH_PORT" >&2; exit 1 ;;
    *) if [ "$SSH_PORT" -lt 1 ] || [ "$SSH_PORT" -gt 65535 ]; then
           echo "错误：--ssh-port 超出 1-65535：$SSH_PORT" >&2; exit 1
       fi ;;
esac
if [ -n "$SSH_KEY_CONTENT" ]; then
    validate_ssh_keys "$SSH_KEY_CONTENT" || exit 1
fi

# 主机名：--hostname 优先；没给时先看救援 cmdline 的 dd.hostname，
# 一键模式再默认带入当前系统 hostname（重装后名字不变）；救援直跑不猜救援机名。
if [ -z "$NEW_HOSTNAME" ]; then
    for _tok in $(cat /proc/cmdline 2>/dev/null); do
        case "$_tok" in dd.hostname=*) NEW_HOSTNAME="${_tok#dd.hostname=}" ;; esac
    done
fi
if [ -z "$NEW_HOSTNAME" ] && [ "$ONECLICK" -eq 1 ]; then
    NEW_HOSTNAME="$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || true)"
fi
case "$NEW_HOSTNAME" in
    "") ;;
    *[!A-Za-z0-9.-]*|-*|.*|*-|*.) echo "错误：--hostname 不合法：$NEW_HOSTNAME" >&2; exit 1 ;;
esac
case "$PARALLEL" in ''|*[!0-9]*) echo "错误：--parallel 必须是数字" >&2; exit 1 ;; esac
if [ "$PARALLEL" -lt 1 ] || [ "$PARALLEL" -gt 5 ]; then echo "错误：--parallel 须在 1-5（共 5 卷）" >&2; exit 1; fi
if [ "$CN_MIRROR" -eq 1 ]; then
    PARTS_URL="https://gh-proxy.com/https://github.com/snnae998/debian13-minimal-dd/releases/download/v2.0"
    INITRAMFS_URL_DEFAULT="https://gh-proxy.com/https://raw.githubusercontent.com/snnae998/debian13-minimal-dd/main/initramfs-dd-v2.cpio.gz"
    echo "国内源（--cn）：经 gh-proxy.com 拉取，SHA 校验不变。"
fi
export DD_ZRAM="$ZRAM"
if [ "$(id -u)" -ne 0 ]; then
    echo "请用 root 运行本脚本" >&2
    exit 1
fi

if [ "$ONECLICK" -eq 1 ]; then
    run_oneclick
    exit 0
fi

# 磁盘参数：没给或给错时，列出磁盘并引导用户输入
if [ -z "$DISK" ] || [ ! -b "$DISK" ]; then
    if [ -n "$DISK" ]; then
        echo "没有找到磁盘：$DISK" >&2
        if [ "$YES" -eq 1 ]; then
            echo "--yes 模式不交互选盘，中止。" >&2
            exit 1
        fi
    fi
    echo "先看本机磁盘，选一块整盘："
    show_disks
    echo
    read -rp "输入目标盘名（例如 /dev/sda，直接回车退出）: " DISK_INPUT
    if [ -z "$DISK_INPUT" ]; then
        echo "已取消"
        exit 1
    fi
    DISK="$DISK_INPUT"
    if [ ! -b "$DISK" ]; then
        echo "错误：$DISK 不是块设备，请重新运行并输入上面列表里的盘名。" >&2
        exit 1
    fi
fi

# 分区保护：DD 必须写整盘，写分区会破坏镜像自身的分区表
DISK_TYPE="$(lsblk -n -o TYPE "$DISK" 2>/dev/null || echo "")"
if [ "$DISK_TYPE" = "part" ]; then
    echo "错误：$DISK 是分区不是整盘，DD 必须写整盘（如 /dev/sda），请重新运行。" >&2
    show_disks
    exit 1
fi

if lsblk -ln -o MOUNTPOINT "$DISK" 2>/dev/null | grep -c '[^[:space:]]' >/dev/null; then
    {
        echo "目标盘 $DISK 上有已挂载的分区，运行系统不能直接 DD（会写坏正在运行的系统）。"
        echo "请走救援模式，不要用后台 nohup 在运行系统里直接 DD："
        echo "  1. 在商家面板切到救援模式（Rescue）并重启进救援系统；"
        echo "  2. 在救援系统里用 root 跑同一条命令：bash dd-install.sh $DISK；"
        echo "  3. 写完后在面板切回硬盘启动，再重启进新系统。"
    } >&2
    exit 1
fi

echo "========== 第一步：预检 =========="
# 1. 启动方式（v2 双启动，BIOS 与 UEFI 均可；仅作提示，不再中止）
BOOT_MODE="BIOS"
if [ -d /sys/firmware/efi ]; then
    BOOT_MODE="UEFI"
elif [ ! -d /sys/firmware ]; then
    BOOT_MODE="未知"
fi
echo "启动方式：$BOOT_MODE（v2 为 BIOS + UEFI 双启动，均可）"
if [ "$BOOT_MODE" = "未知" ]; then
    echo "警告：无法判断启动方式；如 DD 后无法启动请进 VNC 核对开机画面。"
fi

# 2. 磁盘容量
DISK_SIZE="$(lsblk -b -d -n -o SIZE "$DISK" 2>/dev/null || blockdev --getsize64 "$DISK" 2>/dev/null || echo "")"
NEED_EXPAND=0
DISK_SECTORS=0
if [ -n "$DISK_SIZE" ]; then
    echo "目标盘容量：$((DISK_SIZE / 1024 / 1024)) MiB"
    if [ "$DISK_SIZE" -lt "$IMAGE_SIZE_MIN" ]; then
        echo "中止：目标盘小于 1 GiB，镜像写不下。" >&2
        exit 1
    fi
    if [ "$DISK_SIZE" -gt "$IMAGE_SIZE_MIN" ]; then
        NEED_EXPAND=1
    fi
    DISK_SECTORS=$((DISK_SIZE / 512))
else
    echo "警告：无法读取目标盘容量，跳过容量检查。"
fi
if [ "$NEED_EXPAND" -eq 1 ]; then
    echo "大盘：DD 后将先把 ESP 挪到盘尾，再把 root 扩到整盘。"
fi

# 3. 网卡（仅作提示；v2 用 systemd-networkd 按类型自动匹配，不再写死网卡名）
NIC="$(ip route show default 2>/dev/null | awk '/default/ {print $5; exit}')"
if [ -z "$NIC" ]; then
    NIC="$(ls /sys/class/net/ 2>/dev/null | grep -v '^lo$' | head -n 1)"
fi
if [ -n "$NIC" ]; then
    echo "本机主网卡：$NIC（v2 由 systemd-networkd 自动匹配，无需手动改配置）"
else
    echo "警告：未能识别主网卡；v2 由 networkd 自动匹配，DD 后如无网络请进 VNC 检查。"
fi

# 4. 收尾工具
HAVE_BTRFS=0
HAVE_GROWPART=0
HAVE_SGDISK=0
HAVE_SFDISK=0
if command -v btrfs >/dev/null 2>&1; then
    HAVE_BTRFS=1
fi
if command -v growpart >/dev/null 2>&1; then
    HAVE_GROWPART=1
fi
if command -v sgdisk >/dev/null 2>&1; then
    HAVE_SGDISK=1
fi
if command -v sfdisk >/dev/null 2>&1; then
    HAVE_SFDISK=1
fi
if [ "$NEED_EXPAND" -eq 1 ] && { [ "$HAVE_GROWPART" -ne 1 ] || [ "$HAVE_BTRFS" -ne 1 ]; }; then
    echo "警告：本环境缺少 growpart 或 btrfs 工具，DD 后无法自动扩容，需手动执行：growpart $DISK $ROOT_PART && btrfs filesystem resize max /"
fi
if [ "$NEED_EXPAND" -eq 1 ] && [ "$HAVE_SGDISK" -ne 1 ] && [ "$HAVE_SFDISK" -ne 1 ]; then
    echo "警告：本环境没有 sgdisk 或 sfdisk，大盘无法挪 ESP，root 将无法扩满（系统仍可启动，root 保持约 926MB）。"
fi

scan_old_hostkeys
if [ -n "$SSH_KEY_CONTENT" ]; then
    echo "SSH 公钥：将注入新系统 root authorized_keys，并锁 root 密码登录。"
else
    echo "SSH 公钥：未给（新系统仍用镜像默认 root 密码，首次登录后立即改；建议带 --ssh-key 注入）。"
fi
echo
echo "目标盘：$DISK"
lsblk "$DISK"
echo
echo "警告：写入后目标盘全部数据将被清空！"
if [ "$YES" -eq 1 ]; then
    echo "已带 --yes，跳过 YES 确认。"
else
    read -rp "确认请完整输入 YES： " CONF
    if [ "$CONF" != "YES" ]; then
        echo "已取消"
        exit 1
    fi
fi

echo "========== 第二步：DD =========="
cd /tmp
# 流式写盘：逐卷下载 -> 逐卷 SHA 校验 -> 喂给 gzip -> 删卷。
# 救援环境 /tmp 多半是内存盘，旧做法 5 卷 + 合并文件要占两倍镜像体积，
# 小内存机器（715MB）会爆；流式同时只占一卷。
echo "正在下载镜像分卷并流式写入 $DISK（共 5 卷，逐卷校验）..."
rm -f /tmp/dd-part-failed
_dl_part() {
    _i="$1"; _sha="$2"
    for _try in 1 2 3; do
        if curl -fsSL --retry 3 -o "/tmp/dd.img.gz.part$_i" "$PARTS_URL/debian13-minimal-dd.img.gz.part$_i" 2>>/tmp/dd-curl.log \
           && echo "$_sha  /tmp/dd.img.gz.part$_i" | sha256sum -c - >/dev/null 2>&1; then
            echo "part$_i OK" >&2; return 0
        fi
        rm -f "/tmp/dd.img.gz.part$_i"; sleep 2
    done
    echo "$_i" > /tmp/dd-part-failed; return 1
}
_t0=$(date +%s)
if [ "$PARALLEL" -gt 1 ]; then
    echo "并行下载 5 卷（并发 $PARALLEL）..."
    _old_ifs="$IFS"; IFS=','; set -- $PART_SHAS; IFS="$_old_ifs"
    _pids=""
    for i in 00 01 02 03 04; do
        _sha="$1"; shift
        _dl_part "$i" "$_sha" &
        _pids="$_pids $!"
        # 并发上限：等到运行数 < PARALLEL
        while [ "$(jobs -rp | wc -l)" -ge "$PARALLEL" ]; do sleep 1; done
    done
    for _pid in $_pids; do wait "$_pid" || true; done
else
    echo "串行下载 5 卷..."
    _old_ifs="$IFS"; IFS=','; set -- $PART_SHAS; IFS="$_old_ifs"
    for i in 00 01 02 03 04; do _sha="$1"; shift; _dl_part "$i" "$_sha" || true; done
fi
echo "下载耗时 $(( $(date +%s) - _t0 ))s（并发 $PARALLEL）"
if [ -f /tmp/dd-part-failed ]; then
    echo "错误：part$(cat /tmp/dd-part-failed) 下载/校验 3 次失败，未写盘。" >&2
    rm -f /tmp/dd.img.gz.part*
    exit 1
fi
# busybox dd（内存救援系统）不支持 status=progress / conv=fsync，先探测再选参数
_dd_opts=""
if echo x | dd of=/dev/null status=progress 2>/dev/null; then _dd_opts="status=progress"; fi
if echo x | dd of=/tmp/dd-conv-probe conv=fsync 2>/dev/null; then _dd_opts="$_dd_opts conv=fsync"; rm -f /tmp/dd-conv-probe; fi
( for i in 00 01 02 03 04; do cat "/tmp/dd.img.gz.part$i" || exit 1; rm -f "/tmp/dd.img.gz.part$i"; done ) \
  | gzip -dc | dd of="$DISK" bs=4M $_dd_opts && _dd_rc=(0 0 0) || _dd_rc=("${PIPESTATUS[@]}")
sync
if [ -f /tmp/dd-part-failed ]; then
    echo "错误：part$(cat /tmp/dd-part-failed) 下载/校验 3 次失败，写盘中止（目标盘已部分写入，需重跑或救援恢复）。" >&2
    exit 1
fi
if [ "${_dd_rc[1]}" -ne 0 ] || [ "${_dd_rc[2]}" -ne 0 ]; then
    echo "错误：gzip/dd 失败（gzip=${_dd_rc[1]} dd=${_dd_rc[2]}），目标盘已部分写入，需重跑或救援恢复。" >&2
    exit 1
fi
echo "DD 写入完成（5 卷 SHA 全部校验通过）。"

echo "========== 第三步：收尾（DD 后、重启前） =========="
PART="$DISK"
case "$DISK" in
    *[0-9]) PART="${DISK}p${ROOT_PART}" ;;
    *)      PART="${DISK}${ROOT_PART}" ;;
esac
partprobe "$DISK" 2>/dev/null || partx -u "$DISK" 2>/dev/null || blockdev --rereadpt "$DISK" 2>/dev/null || true

# 3a. 大盘：先把 ESP 挪到盘尾，再扩 root（ESP 在 root 后面会挡住扩容）
ESP_MOVED=0
if [ "$NEED_EXPAND" -eq 1 ] && [ "$DISK_SECTORS" -gt 0 ]; then
    ESP_END=$((ESP_START + ESP_SECTORS - 1))
    # sgdisk 路径：先把备份 GPT 移到盘尾，再读真实 LastUsable 定 ESP 位置
    # （-e 后 LastUsable 可能比 盘大小-34 少 2048，不能直接用盘大小算）。
    # sfdisk 路径不受此影响（它按盘大小重写整表），仍用盘大小算。
    NEW_ESP_START=0
    NEW_ESP_END=0
    if [ "$HAVE_SGDISK" -eq 1 ]; then
        # DD 后 GPT 头仍记录 1 GiB 盘，需先把备份 GPT 移到盘尾。
        sgdisk -e "$DISK" >/dev/null 2>&1 || true
        LAST_USABLE=$(sgdisk -p "$DISK" 2>/dev/null | grep 'last usable sector' | awk '{print $NF}')
        case "$LAST_USABLE" in ''|*[!0-9]*) LAST_USABLE="" ;; esac
        if [ -n "$LAST_USABLE" ]; then
            NEW_ESP_START=$(( (LAST_USABLE - ESP_SECTORS + 1) / 2048 * 2048 ))
            NEW_ESP_END=$((NEW_ESP_START + ESP_SECTORS - 1))
        fi
    else
        NEW_ESP_START=$(( (DISK_SECTORS - ESP_SECTORS - 2048) / 2048 * 2048 ))
        NEW_ESP_END=$((NEW_ESP_START + ESP_SECTORS - 1))
    fi
    if [ "$NEW_ESP_START" -ge $((ESP_END + 2048)) ]; then
        echo "正在把 ESP 从 $ESP_START 挪到盘尾 $NEW_ESP_START ..."
        if dd if="$DISK" of="$DISK" bs=512 skip="$ESP_START" seek="$NEW_ESP_START" count="$ESP_SECTORS" conv=fsync,notrunc 2>/dev/null; then
            sync
            GPT_OK=0
            if [ "$HAVE_SGDISK" -eq 1 ]; then
                if sgdisk -d "$ESP_PART" -n "$ESP_PART:${NEW_ESP_START}:${NEW_ESP_END}" -t "$ESP_PART:EF00" -c "$ESP_PART:EFI System" "$DISK" >/dev/null 2>&1; then
                    GPT_OK=1
                fi
            elif [ "$HAVE_SFDISK" -eq 1 ]; then
                if sfdisk -d "$DISK" 2>/dev/null | awk -v s="$NEW_ESP_START" '/^\/.*3 :/{sub(/start=[0-9]+/, "start="s)} {print}' > /tmp/dd-gpt.txt && sfdisk --force "$DISK" < /tmp/dd-gpt.txt >/dev/null 2>&1; then
                    GPT_OK=1
                fi
                rm -f /tmp/dd-gpt.txt
            fi
            if [ "$GPT_OK" -eq 1 ]; then
                partprobe "$DISK" 2>/dev/null || partx -u "$DISK" 2>/dev/null || blockdev --rereadpt "$DISK" 2>/dev/null || true
                echo "ESP 已挪到盘尾。"
                ESP_MOVED=1
            else
                echo "警告：GPT 改写失败，ESP 未挪动；为保启动，放弃扩容（root 保持约 926MB，系统仍可启动）。"
                echo "手动处理：装好 sgdisk 后跑 sgdisk -d $ESP_PART -n $ESP_PART:${NEW_ESP_START}:${NEW_ESP_END} -t $ESP_PART:EF00 $DISK，再 growpart $DISK $ROOT_PART && btrfs filesystem resize max /"
                NEED_EXPAND=0
            fi
        else
            echo "警告：ESP 复制失败，放弃扩容（root 保持约 926MB，系统仍可启动）。"
            NEED_EXPAND=0
        fi
    else
        echo "磁盘仅比镜像大一点，或 LastUsable 读不到，ESP 挪动会重叠，放弃扩容（root 保持约 926MB，系统仍可启动）。"
        NEED_EXPAND=0
    fi
fi

# 3b. 挂载 root：扩容 + 主机名 + 静态网络（networkd）
if [ "$HAVE_BTRFS" -eq 1 ]; then
    if [ "$NEED_EXPAND" -eq 1 ] && [ "$HAVE_GROWPART" -eq 1 ]; then
        if growpart "$DISK" "$ROOT_PART" 2>/dev/null; then
            echo "root 分区已扩到整盘（ESP 已在盘尾）。"
        else
            echo "growpart 失败，扩容需手动做：growpart $DISK $ROOT_PART && btrfs filesystem resize max /"
            NEED_EXPAND=0
        fi
    elif [ "$NEED_EXPAND" -eq 1 ] && [ "$ESP_MOVED" -eq 1 ] && [ "$HAVE_SGDISK" -eq 1 ]; then
        # 无 growpart（内存救援系统）时用 sgdisk 直接扩 root 分区到 ESP 前
        if sgdisk -d "$ROOT_PART" -n "$ROOT_PART:4096:$((NEW_ESP_START - 1))" -t "$ROOT_PART:8300" -c "$ROOT_PART:Linux" "$DISK" >/dev/null 2>&1; then
            partprobe "$DISK" 2>/dev/null || partx -u "$DISK" 2>/dev/null || blockdev --rereadpt "$DISK" 2>/dev/null || true
            echo "root 分区已扩到整盘（sgdisk，无 growpart 环境）。"
        else
            echo "sgdisk 扩 root 失败，扩容需手动做。"
            NEED_EXPAND=0
        fi
    fi
    mkdir -p /tmp/ddfix
    if mount -t btrfs "$PART" /tmp/ddfix 2>/dev/null; then
        if [ "$NEED_EXPAND" -eq 1 ]; then
            if btrfs filesystem resize max /tmp/ddfix 2>/dev/null; then
                echo "文件系统已扩到整盘。"
            else
                echo "btrfs 扩容失败，首次启动后手动执行：btrfs filesystem resize max /"
            fi
        fi
        # 主机名：--hostname/救援 cmdline 给了就写；交互模式才问（--yes 不问）
        if [ -z "${NEW_HOSTNAME:-}" ] && [ "$YES" -ne 1 ]; then
            read -rp "主机名（留空保持镜像默认 debian13，直接回车跳过）: " NEW_HOST || true
            NEW_HOSTNAME="${NEW_HOST:-}"
        fi
        if [ -n "${NEW_HOSTNAME:-}" ]; then
            echo "$NEW_HOSTNAME" > /tmp/ddfix/etc/hostname
            if [ -f /tmp/ddfix/etc/hosts ]; then
                sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$NEW_HOSTNAME/" /tmp/ddfix/etc/hosts 2>/dev/null || true
                grep -q "^127\.0\.1\.1" /tmp/ddfix/etc/hosts 2>/dev/null || echo "127.0.1.1	$NEW_HOSTNAME" >> /tmp/ddfix/etc/hosts
            fi
            echo "主机名已设为 $NEW_HOSTNAME。"
        fi
        # 静态网络：给了 --static-ip 直接写（/32 自动 onlink），不再交互；
        # 没给且非 --yes 才交互询问；--yes 且没给静态 = 保持 DHCP。
        if [ -n "$STATIC_IP" ]; then
            case "$STATIC_IP" in
                */*) _addr="$STATIC_IP" ;;
                *) _addr="$STATIC_IP/24" ;;
            esac
            _dns_list="$(echo "${STATIC_DNS:-8.8.8.8,1.1.1.1}" | tr ',' ' ')"
            mkdir -p /tmp/ddfix/etc/systemd/network
            {
                echo "[Match]"
                echo "Type=ether"
                echo ""
                echo "[Network]"
                echo "Address=$_addr"
                case "$_addr" in
                    */32) ;;
                    *) [ -n "$STATIC_GW" ] && echo "Gateway=$STATIC_GW" ;;
                esac
                if [ -n "$STATIC_IP6" ]; then
                    case "$STATIC_IP6" in */*) echo "Address=$STATIC_IP6" ;; *) echo "Address=$STATIC_IP6/64" ;; esac
                    case "$STATIC_IP6" in */128) ;; *) [ -n "$STATIC_GW6" ] && echo "Gateway=$STATIC_GW6" ;; esac
                fi
                for _d in $_dns_list; do echo "DNS=$_d"; done
            } > /tmp/ddfix/etc/systemd/network/10-static.network
            case "$_addr" in
                */32)
                    if [ -n "$STATIC_GW" ]; then
                        { echo ""; echo "[Route]"; echo "Destination=0.0.0.0/0"; echo "Gateway=$STATIC_GW"; echo "GatewayOnLink=yes"; } >> /tmp/ddfix/etc/systemd/network/10-static.network
                    fi ;;
            esac
            case "$STATIC_IP6" in
                */128) [ -n "$STATIC_GW6" ] && { echo ""; echo "[Route]"; echo "Destination=::/0"; echo "Gateway=$STATIC_GW6"; echo "GatewayOnLink=yes"; } >> /tmp/ddfix/etc/systemd/network/10-static.network ;;
            esac
            rm -f /tmp/ddfix/etc/systemd/network/10-dhcp.network
            {
                echo "# Static DNS (set by dd-install.sh)."
                for _d in $_dns_list; do echo "nameserver $_d"; done
            } > /tmp/ddfix/etc/resolv.conf
            echo "静态网络已写入（--static-*）：$_addr 网关 ${STATIC_GW:-无} DNS $_dns_list"
            cat /tmp/ddfix/etc/systemd/network/10-static.network
        elif [ "$YES" -eq 1 ]; then
            echo "未给 --static-ip 且带 --yes：保持 DHCP，不交互询问静态。"
        else
            echo "默认走 DHCP（networkd 自动匹配网卡）；如需静态配置请选 y（直接回车保持 DHCP）。"
            read -rp "是否写入静态网络配置？(y/N): " SET_STATIC || true
            if [ "${SET_STATIC:-}" = "y" ] || [ "${SET_STATIC:-}" = "Y" ]; then
                read -rp "IP 地址（如 1.2.3.4）: " _sip || true
                if [ -n "${_sip:-}" ]; then
                    _gw_def="$(echo "$_sip" | awk -F. '{print $1"."$2"."$3".1"}')"
                    read -rp "前缀长度（默认 24）: " _prefix || true
                    read -rp "网关（默认 $_gw_def）: " _gw || true
                    read -rp "DNS（默认 8.8.8.8 1.1.1.1）: " _dns || true
                    STATIC_IP="${_sip}/${_prefix:-24}"
                    STATIC_GW="${_gw:-$_gw_def}"
                    STATIC_DNS="${_dns:-8.8.8.8 1.1.1.1}"
                    _dns_list="$(echo "$STATIC_DNS" | tr ',' ' ')"
                    mkdir -p /tmp/ddfix/etc/systemd/network
                    {
                        echo "[Match]"
                        echo "Type=ether"
                        echo ""
                        echo "[Network]"
                        echo "Address=$STATIC_IP"
                        case "$STATIC_IP" in
                            */32) ;;
                            *) echo "Gateway=$STATIC_GW" ;;
                        esac
                        for _d in $_dns_list; do echo "DNS=$_d"; done
                    } > /tmp/ddfix/etc/systemd/network/10-static.network
                    case "$STATIC_IP" in
                        */32)
                            { echo ""; echo "[Route]"; echo "Destination=0.0.0.0/0"; echo "Gateway=$STATIC_GW"; echo "GatewayOnLink=yes"; } >> /tmp/ddfix/etc/systemd/network/10-static.network ;;
                    esac
                    rm -f /tmp/ddfix/etc/systemd/network/10-dhcp.network
                    {
                        echo "# Static DNS (set by dd-install.sh)."
                        for _d in $_dns_list; do echo "nameserver $_d"; done
                    } > /tmp/ddfix/etc/resolv.conf
                    echo "静态网络已写入，内容如下："
                    cat /tmp/ddfix/etc/systemd/network/10-static.network
                    cat /tmp/ddfix/etc/resolv.conf
                else
                    echo "未输入 IP，跳过静态配置，保持 DHCP。"
                fi
            fi
        fi
        # SSH 钥匙注入 + 主机钥匙保留（P0）
        _ak_file=""
        if [ -n "$SSH_KEY_CONTENT" ]; then
            _ak_file="$(mktemp /tmp/dd-authkeys.XXXXXX)"
            printf '%s\n' "$SSH_KEY_CONTENT" > "$_ak_file"
            chmod 600 "$_ak_file"
        fi
        dd_ssh_inject /tmp/ddfix "$_ak_file" "$HOSTKEY_DIR"
        dd_zram_inject /tmp/ddfix
        [ -n "$_ak_file" ] && rm -f "$_ak_file"
        umount /tmp/ddfix 2>/dev/null || true
        rmdir /tmp/ddfix 2>/dev/null || true
    else
        echo "无法挂载新系统分区（本环境可能不支持 btrfs），以下步骤请首次启动后手动做："
        if [ "$NEED_EXPAND" -eq 1 ]; then
            echo "  扩容：growpart $DISK $ROOT_PART && btrfs filesystem resize max /"
        fi
        echo "  主机名：hostnamectl set-hostname <名字>"
        echo "  静态：写 /etc/systemd/network/10-static.network（Match Type=ether，Address/Gateway/DNS），并删 10-dhcp.network"
    fi
elif [ "$NEED_EXPAND" -eq 1 ]; then
    echo "缺少 btrfs 工具，收尾步骤请首次启动后手动做："
    echo "  扩容：growpart $DISK $ROOT_PART && btrfs filesystem resize max /"
else
    echo "无需收尾：磁盘与镜像一致，网络由 networkd 自动匹配。"
fi
sync

echo
echo "写入完成！接下来："
echo "  1. 重启进入新系统（BIOS 与 UEFI 均可；若是救援模式，先在面板切回硬盘启动）"
echo "  2. 首次启动 btrfs balance 约 1-3 分钟（会把元数据转 single，期间 df 显示偏小属正常）"
if [ -n "$SSH_KEY_CONTENT" ]; then
    echo "  3. SSH 只许钥匙登录（root 密码已锁），用注入的私钥连：ssh -p ${SSH_PORT:-22} root@<IP>"
else
    echo "  3. 首次登录后立即修改 root 密码（或下次带 --ssh-key 注入钥匙）"
fi
echo "  4. 核对：ip a（确认 IP，networkd 自动匹配网卡）、btrfs filesystem usage /（确认容量；df 在 btrfs 上显示偏小，以 usage 为准）"
echo "  5. 主机钥匙：保留成功则指纹不变；未保留则新系统生成新钥匙，SSH 报变更时先清理：ssh-keygen -R <IP>"
echo "  6. 网络起不来时不要反复重装，先按 README 排查章节走（networkd 状态、静态配置、DNS）"
