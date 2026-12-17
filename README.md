# Debian 13 极简 DD 镜像

基于上游 [ninjayo/debian13-minimal-for1gdisk](https://github.com/ninjayo/debian13-minimal-for1gdisk) v1.0 的 qcow2 转制的 raw DD 镜像（`.img.gz`），可直接 `dd` 到 VPS 硬盘。

当前版本 **v2.0**：BIOS + UEFI 双启动；网络改 systemd-networkd 自动匹配网卡（不再写死网卡名）。重装脚本 `dd-install.sh` 支持一键 kexec、产品救援、救援 DD 三种路径，带 SSH 钥匙注入、主机指纹保留、静态 IPv4/IPv6（含 /32 on-link 网关）自动检测注入、分卷并行下载、国内源与 zram；也可经 [VPS 工具箱](https://github.com/snnae998/vps-toolbox) 菜单 13 交互重装（见下「工具箱菜单 13」）。

## 规格

- 系统：Debian 13 trixie，内核 6.12.73 cloud
- 文件系统：btrfs（zstd:3 压缩；v2 出厂数据与元数据已是 single）
- 引导：GPT 双启动——p1 BIOS 启动区（1MB，GRUB i386-pc）、p2 root（926MB）、p3 ESP（75MB FAT32，含 BOOTX64.EFI）；BIOS 与 UEFI 机器均可启动
- 虚拟盘：1 GiB
- 网络：systemd-networkd，按网卡类型自动匹配所有以太网卡（ens3、ens18、enp*、eth0 均可），内置 DHCP 客户端（镜像内无 dhclient、无 resolved、无 ifupdown）；resolv.conf 静态为 8.8.8.8 / 1.1.1.1（DHCP 时也用它；选静态时脚本同时写 networkd 文件与 resolv.conf）
- SSH：默认 root 密码登录开启，默认 root 密码为 `nodeseekdebian13js`（首次登录后立即用 `passwd` 改掉）；带 `--ssh-key` 注入公钥时锁 root 密码、只许钥匙登录（见下「SSH 钥匙注入与主机钥匙保留」）
- 其他：无 swap、无 cloud-init
- 首启：自动 btrfs resize max（大盘扩容）+ balance（v2 出厂已是 single，balance 很快完成；期间以 `btrfs filesystem usage /` 为准）

## 一键 DD（运行系统中，kexec 版）

在运行中的系统里直接 DD，不用进救援模式。脚本先 kexec 进内存里的最小系统（initramfs，约 20MB，含 curl、sshd 与救援工具），再由内存系统写盘——正在运行的系统在 kexec 那一刻就被放弃，不是后台写盘，不会把自己写死。

```bash
curl -fsSL https://raw.githubusercontent.com/snnae998/debian13-minimal-dd/main/dd-install.sh -o dd-install.sh
bash dd-install.sh --oneclick /dev/sda
# 注入自己的 SSH 公钥（推荐）：新系统只许钥匙登录，root 密码锁定
bash dd-install.sh --oneclick /dev/sda --ssh-key "ssh-ed25519 AAAA..."
# 国内机器经 gh-proxy 拉取 + 分卷并行 + zram（参数可组合，见下「下载与小内存选项」）
bash dd-install.sh --oneclick /dev/sda --cn --parallel 3 --zram
```

## SSH 钥匙注入与主机钥匙保留（P0）

两种模式都支持：`--ssh-key "ssh-ed25519 AAAA..."` 或 `--ssh-key-file id.pub` 把公钥注入新系统 root `authorized_keys`（700/600），同时锁 root 密码并写 sshd drop-in 关密码登录；不给时一键模式自动带入当前 `/root/.ssh/authorized_keys`（若有），救援模式不自动带入。主机钥匙默认保留（`--keep-hostkeys`，`--no-keep-hostkeys` 关）：一键模式取当前 `/etc/ssh/ssh_host_*`，救援模式 DD 前只读扫描目标盘旧系统分区，装完指纹不变；没保留到时清除镜像自带共用主机钥匙，新系统首次启动自动生成。`--ssh-port` 设 sshd 端口（默认一键模式沿用当前 sshd 端口）。一键模式内存系统带 sshd（钥匙登录、密码关，端口同上）：写盘中途失败可 SSH 进内存系统看 `/tmp/*.log`，不只靠 VNC。

前置条件：目标机内核支持 kexec；缺 kexec-tools/xz/zstd/cpio 时脚本自动 apt 安装（`apt-get update` 只跑一次且失败容忍，用现有索引继续装；`--cn` 时保持系统 apt 源，不擅改源配置），装失败才在 kexec 前明确报错中止，旧系统不受影响；不带静态参数时脚本自动检测当前系统的 IP/网关/DNS（手动给的优先）；内存系统 DD 完成后会把这套静态写进新系统（networkd，Type=ether 通用匹配），新系统启动即有 IP、SSH 直接能进，不用再 VNC 改一次；纯 DHCP 时保持原行为；确认时需输入 `YES`（或加 `--yes` 跳过）。kexec 是不可逆点：执行后当前系统消失，写盘在内存系统里完成（分卷逐个下载、SHA 校验、流式解压写盘；大盘同样先把 ESP 挪到盘尾再扩 root，文件系统扩容仍由新系统首启完成）。中途失败时机器停在内存系统并给出 console shell，用面板/VNC 进去看日志，不要直接重启（半写盘重启会进不了系统）；救援模式仍可用（重启进救援再跑下面的救援版）。镜像包与 v2.0 相同（5 个分卷，SHA 不变），initramfs 由脚本下载并校验 SHA256。另外，脚本会在 kexec 前自动把本机硬盘与网卡驱动及 btrfs 模块（含依赖）打包进内存系统，内存系统启动时先加载这些模块再认盘；内存系统下载分卷用 curl（OpenSSL），不用 busybox wget（其 TLS 在部分机器上会 bad MAC 断连）。缺工具自动装见上；要打包的驱动一个都没打包到时也在 kexec 前中止，不盲进内存系统。2026-10-26 实测：DAN-C778L 上不带静态参数一键 DD 成功，新系统启动即有 IP、SSH 直接能进，df 根分区约 20G。kexec 内核优先选与当前运行版本一致的 /boot/vmlinuz-$(uname -r)，以保证打包的模块版本匹配。

## 网络自动检测与注入（静态 / on-link / IPv6）

不带静态参数时，脚本自动检测当前系统的 IPv4 地址/前缀、网关、DNS，以及全局 IPv6 地址与 v6 网关，内存系统与新系统都按检测结果配置，装完即通、不用 VNC 改网。手动参数优先于检测：`--static-ip <地址/前缀>`、`--static-gw <网关>`、`--static-dns <DNS>`、`--static-ip6 <地址/前缀>`、`--static-gw6 <v6网关>`；`--hostname <名字>` 设新系统主机名；一键模式没给时默认带入当前系统 hostname，重装后名字不变；镜像默认 hostname 为 `debian13`。

- **/32 + 子网外网关（on-link）**：商家 routed 配置常见形态（地址 /32、网关不在子网内）。脚本自动识别并写 `[Route] GatewayOnLink=yes`，内存系统路由也带 `onlink`；IPv6 /128 同理自动 onlink。普通静态（网关在子网内）走常规写法。纯 DHCP 时保持 DHCP 行为，不写静态文件。
- **IPv6 双栈**：检测到全局 v6 时自动注入，新系统 `10-static.network` 含 v6 Address/Gateway 两行，v4/v6 默认路由均为 static。

## 下载与小内存选项

- `--parallel N`：5 个镜像分卷并行下载，默认并发 3，限 1–5；逐卷 SHA256 校验，流式写盘，小内存不爆。实测（250MB 五卷）：串行约 4 秒、并行 3 约 2 秒。
- `--cn`：国内源，经 gh-proxy.com 拉取分卷与 initramfs，SHA 校验不变；apt 源保持系统配置不动。
- `--zram`：给新系统装 zram swap 单元（lz4，大小 = 物理内存、上限 2G），小内存机防 OOM。

## 产品救援（--rescue-kexec）

运行系统中 kexec 进内存救援系统（不自动写盘、目标盘未挂载），SSH 钥匙登录（密码关，端口沿用当前 sshd），进去手动跑救援 DD：

```bash
bash dd-install.sh --rescue-kexec /dev/sda
# SSH 进救援后（脚本本体已打包在救援环境里）：
bash dd-install.sh /dev/sda --yes
```

救援环境带 bash/lsblk/btrfs/sfdisk 等工具与 `dd-install.sh` 本体。无人接管 **900 秒看门狗自动重启**回原系统，避免卡死等人工；SSH 登录接管后可取消看门狗。救援 DD 同样支持钥匙/端口/静态（含 onlink 与 IPv6）参数与主机钥匙只读扫描捕获，汇总文案与实际一致。断网等下载失败发生在写盘前，目标盘完好。

## 工具箱菜单 13

[VPS 一键工具箱](https://github.com/snnae998/vps-toolbox)（v1.0.6）主菜单 **13「重装 Debian 13」**：子菜单先展示当前系统、IP、磁盘列表（容量/型号）与将要发生什么，再选模式——1 kexec 一键（推荐，缺 kexec-tools 自动装）、2 救援模式 DD（已在救援系统时用，传钥匙+检测端口+静态参数）、3 手动贴 SSH 公钥后 kexec；随后显式选盘、汇总复述（模式/盘/钥匙/指纹保留）确认，`dd-install.sh` 内仍需输入 `YES`；任意一步可取消、不留半状态。钥匙默认自动带入当前 `authorized_keys`，主机指纹保留。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/snnae998/vps-toolbox/main/vps-toolbox.sh)
# 选 13
```

## 一键 DD（救援模式）

```bash
curl -fsSL https://raw.githubusercontent.com/snnae998/debian13-minimal-dd/main/dd-install.sh -o dd-install.sh
bash dd-install.sh /dev/vda
```

脚本流程：先确认目标盘（不知道盘名时直接运行 `bash dd-install.sh`，不给盘名，脚本会列出本机磁盘让你选；不要选带数字的分区，DD 必须写整盘），再预检（启动方式、磁盘容量、主网卡名、收尾工具），汇总报告并经你确认后才写入；写入后、重启前自动收尾（大盘先把 ESP 挪到盘尾再扩 root，并可按提示设置主机名与静态网络）；全程校验 SHA256。UEFI 与 BIOS 均可（v2 双启动，不再因 UEFI 中止）。目标盘有已挂载分区时脚本会拒绝并打印救援模式步骤；运行系统里想 DD 请用上面的 kexec 版，不要后台 DD。

## 手动 DD

```bash
cd /tmp
for i in 00 01 02 03 04; do
  wget https://github.com/snnae998/debian13-minimal-dd/releases/download/v2.0/debian13-minimal-dd.img.gz.part$i
done
cat debian13-minimal-dd.img.gz.part* > debian13-minimal-dd.img.gz
gzip -dc debian13-minimal-dd.img.gz | dd of=/dev/vda bs=4M status=progress conv=fsync
sync
```

手动收尾（DD 后、重启前，救援环境里做；root 是第 2 分区、ESP 是第 3 分区）：

```bash
# 大盘（>1GiB）：先把 ESP 挪到盘尾再扩 root（NEW_START/NEW_END 按实际盘算；嫌麻烦直接用一键脚本，它会自动算）
# sgdisk -d 3 -n 3:${NEW_START}:${NEW_END} -t 3:EF00 /dev/vda
growpart /dev/vda 2 && btrfs filesystem resize max /
# 主机名：echo <名字> > /etc/hostname（需挂载 p2 后写）
# 静态（networkd）：写 /etc/systemd/network/10-static.network（Match Type=ether，Address/Gateway/DNS），删 10-dhcp.network，并同步写 /etc/resolv.conf
```

## 启动后必做

1. 首次登录后立即修改 root 密码（默认 root 密码为 `nodeseekdebian13js`，登录后立即用 `passwd` 改掉）；
2. 确认网络：`ip a` 看到正确的 IP，`networkctl status` 看 networkd 状态；只有 169.254 开头时说明 DHCP 失败，按排查章节改静态配置（networkd 文件 + resolv.conf，不再改 interfaces）；
3. 确认扩容：以 `btrfs filesystem usage /` 为准（Device size 应为整盘；`df -h` 在 btrfs 上显示偏小属正常，不要以 df 为准）；
4. 确认 balance：`btrfs filesystem df /` 里应全是 single、没有 DUP（v2 出厂即 single）；仍有 DUP 时可手动跑 `btrfs balance start --force -dconvert=single -mconvert=single -sconvert=single /`（mixed 块组必须三项同转，system 须加 `--force`）；
5. 大盘扩容：脚本已在 DD 后、重启前自动做完（ESP 挪盘尾 + growpart + resize）；仅当救援环境缺少 sgdisk/sfdisk 时无法挪 ESP，root 保持约 926MB 但系统仍可启动，之后装好 gdisk 再手动挪 ESP 并扩容（脚本会打印命令）；
6. 主机钥匙保留成功则指纹不变；未保留时新系统生成新钥匙，SSH 报主机密钥变更先清理旧密钥再连：`ssh-keygen -R <IP>`。

## 适用与不适用

- 适合：1G 盘 + 512M 内存小鸡，跑轻量服务；BIOS 与 UEFI 机器均可；任何网卡名（networkd 自动匹配）；
- 256M 内存：能跑，但建议加一个 256–512MB 的 swapfile，别上 Docker、数据库；
- 不适合：小于 1 GiB 的盘（十进制 1GB 不够，镜像是 1 GiB）；大盘扩容需要救援环境有 sgdisk 或 sfdisk，否则 root 保持约 926MB（仍可启动）。
- 注意：镜像内无 dhclient、无 resolved；DHCP 由 networkd 内置客户端做，DNS 静态为 8.8.8.8 / 1.1.1.1；如你网络屏蔽 8.8.8.8，DD 收尾时选静态并填可用 DNS，或进系统改 `/etc/resolv.conf`。

## 排查（实测踩过的坑）

- **不要在运行系统里后台 DD**：写盘会覆盖正在运行的系统，sshd 先死、文件系统变只读、SSH 断线；之后面板的优雅重启/关机/重装可能全部无效。运行系统里想 DD 请用 kexec 版（`bash dd-install.sh --oneclick /dev/sda`，先 kexec 进内存系统再写盘），或进救援模式（脚本拒绝挂载盘时会打印步骤）。
- **探针还在线 ≠ 没重启**：探针进程在内存里继续上报，SSH 断了、VNC 里旧系统日志还在刷，都不代表重启失败；以面板电源状态和新系统是否起来为准。
- **面板操作没反应**：先等几分钟（面板操作有延迟）；优雅操作对已死的系统无效，改用强制断电；仍无效就找商家工单，写明主机名、IP、请求宿主机强制断电。
- **VNC 粘贴命令变了形**：面板 VNC 的发送框会把多行粘贴合成一行、长命令截断（约 200 字）；一次只贴一条短命令，命令被合成一行时按 Ctrl+C 取消重贴，不要直接回车。
- **掉进 UEFI Shell**：v2 已带 ESP，正常不应再掉 Shell；若仍掉，说明 DD 不完整（ESP 没写进去或损坏）或固件启动顺序不对，先核对分区（救援里 `sgdisk -p` 应看到 EF00 的 p3）与 ESP 内容（挂载 p3 看 EFI/BOOT/BOOTX64.EFI），不行就重 DD 一次。
- **网络起不来**：先 `networkctl status` 与 `ip a`（v2 不再写死网卡名，不用改 ens3）；只有 169.254 说明 DHCP 失败，改静态最稳（写 `/etc/systemd/network/10-static.network`：Match Type=ether，Address/Gateway/DNS，并删 10-dhcp.network，同时把 DNS 写进 `/etc/resolv.conf`；DD 收尾时选静态可直接写好）。resolv.conf 没有 nameserver 时先写 `nameserver 8.8.8.8` 应急。
- **df 显示比实际小**：btrfs 的 statvfs 保守估计，以 `btrfs filesystem usage /` 的 Device size 为准；转全 single 后 df 才会显示正常（v2 出厂即 single，见“启动后必做”第 4 条）。
- **growpart 显示 NOCHANGE**：正常，说明分区已经扩过了，继续做 `btrfs filesystem resize max /` 即可。
- **大盘扩容没扩满**：救援环境没有 sgdisk/sfdisk 时脚本无法挪 ESP，root 保持约 926MB，系统仍可启动；装好 gdisk 后按脚本打印的命令手动挪 ESP 再扩容。
- **文件校验失败（如 hwdb.bin）**：v2 已重建干净的 hwdb.bin；若今后再遇，删文件后重建（`rm /usr/lib/udev/hwdb.bin && systemd-hwdb update`），但删完要重启占着已删文件的服务（如 `systemctl restart systemd-udevd`），再 `sync`、等一会儿复扫，不要立即下结论（坏块释放有延迟）；复扫干净后 balance 才能跑通。
- **SSH 密钥变更警告**：DD 后主机密钥变了，属正常，先 `ssh-keygen -R <IP>` 清理旧密钥再连。

## 真机验收记录（2026-12-17）

两台真机多轮重装验收，业务备份后重装、装完恢复：

- **FXT（715MB/5G，/32 + 网关 100.100.0.0 onlink）**：工具箱菜单 13 kexec 一键（onlink 注入、救援 SSH、指纹不变）、产品救援 `--rescue-kexec` + 救援 DD（全程约 132 秒）、一键 `--cn` + `--zram`（约 3 分钟）、断网模拟未写盘、选盘保护（分区/坏盘/已挂载/坏参数全拦截）、钥匙矩阵（正确钥匙通、密码拒、错钥匙拒、root 锁定）、卸掉 kexec-tools 后脚本自动装回并完整重装。
- **RN（1.5G/35G，静态 /26 + 全局 IPv6）**：一键重装 IPv6 双栈注入（v6 出网正常）、指纹不变、扩盘满 35G、业务恢复脚本终验。
- 测速：250MB 五卷串行约 4 秒、并行 3 约 2 秒、`--cn` 并行约 4 秒。
- **AliCloud-04（431MB/1G，DHCP）**：菜单 13 一键带 zram 真机验 DHCP 自动拿 IP、EIP 出口不变、指纹不变、业务恢复。
- **UEFI**：虚拟机已验双启动镜像，真机待补，未做真机宣称。

## 校验

- 文件：`debian13-minimal-dd.img.gz.part00`～`part04`（5 个分卷，共约 239MB，见 Releases v2.0；合并后即为 `debian13-minimal-dd.img.gz`）
- 合并后 SHA256：`d3cf1d67bfa3bc8404baa03e6f60ba8630b866fad6db3831d84319c3d3e101eb`

## 来源

上游：https://github.com/ninjayo/debian13-minimal-for1gdisk（v1.0）

v2 相对 v1 的变化：BIOS + UEFI 双启动（新增 75MB ESP）；网络改 systemd-networkd（自动匹配网卡、内置 DHCP，resolv.conf 静态）；hwdb.bin 重建干净；根文件系统出厂即 single；一键脚本支持大盘 ESP 挪盘尾再扩容。v1.0（纯 BIOS）Release 仍保留，可回退。
