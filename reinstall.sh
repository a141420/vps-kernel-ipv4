#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Debian 13 / VPS4. Debian preseed and disk layout adapted from InstallNET.sh
# by MoeClub.org, Leitbogioro and contributors, GPL.
# https://github.com/leitbogioro/Tools/blob/2b95e296be3784ad3a4c5150a8ea9878931e4513/Linux_reinstall/InstallNET.sh
# DESTRUCTIVE on confirmation. Run on the old system, not on a new Debian install.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
die() { printf '停止，%s\n' "$*" >&2; exit 1; }

reinstall_vps4() {
  local port="" pass="" cidr addr prefix bits mask gw dns uuid hash reply tmp
  local tool oldport kernel=6.12.123-vps4-kvm
  local base=https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64
  local image=https://github.com/a141420/vps-kernel-ipv4/releases/download/v6.12.123-vps4.1/vps4-amd64.deb
  local imgsha=e98b093c352091c9c7bdc2f6cf8226045ea56799057081df6aed835eb6eaef0d
  while (( $# )); do
    case "$1" in
      -h|--help) echo 'Debian 13 VPS4: bash reinstall.sh [-debian 13] [-port 22] [-pwd PASSWORD] [--network static]'; return 0 ;;
      -debian) [[ $# -gt 1 && $2 == 13 ]] || die '只支持 Debian 13' ;;
      --network) [[ $# -gt 1 && $2 == static ]] || die '只支持 static 静态 IPv4' ;;
      -pwd|-password) [[ $# -gt 1 ]] || die '缺少密码'; pass=$2 ;;
      -port) [[ $# -gt 1 ]] || die '缺少 SSH 端口'; port=$2 ;;
      *) die "无法识别参数 $1" ;;
    esac
    shift 2
  done
  [[ $EUID == 0 ]] || die '请用 root 运行'
  [[ $(uname -m) == x86_64 && ! -d /sys/firmware/efi ]] || die '只适用于 BIOS 启动的 x86_64 VPS'
  [[ -b /dev/vda && $(findmnt -nro SOURCE /) =~ ^/dev/vda[0-9]+$ ]] || die '系统盘必须是 /dev/vda'
  [[ $(lsblk -dn -o TYPE | grep -cx disk) == 1 ]] || die '仅支持单系统盘'
  [[ $(findmnt -nro TARGET -T /boot) == / && $(findmnt -nro FSTYPE /) == ext4 ]] || die '需要 /boot 和根目录同在 EXT4 分区'
  [[ $(readlink -f /sys/class/net/eth0/device/driver) == */virtio_net ]] || die '只适用于 VirtIO 网卡 eth0'
  for tool in grub-reboot grub-probe grub-editenv update-grub curl cpio openssl gzip ip; do
    command -v "$tool" >/dev/null || die "缺少 $tool"
  done
  cidr=$(ip -o -4 addr show dev eth0 scope global | awk 'NR==1{print $4}')
  gw=$(ip -4 route show default dev eth0 | awk '$2=="via"{print $3; exit}')
  [[ $cidr =~ ^[0-9.]+/[0-9]+$ && $gw =~ ^[0-9.]+$ ]] || die '无法读取 eth0 的静态 IPv4 或网关'
  addr=${cidr%/*}
  prefix=${cidr#*/}
  (( prefix > 0 && prefix <= 30 )) || die '该脚本只适用于常规 IPv4 子网'
  bits=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
  printf -v mask '%d.%d.%d.%d' $((bits>>24)) $((bits>>16&255)) $((bits>>8&255)) $((bits&255))
  dns=$(awk '$1=="nameserver" && $2~/^[0-9.]+$/ && $2!~/^127[.]/ {print $2; if(++n==2)exit}' /etc/resolv.conf | paste -sd' ' -)
  dns=${dns:-1.1.1.1 8.8.8.8}
  uuid=$(grub-probe --target=fs_uuid /boot)
  [[ $uuid =~ ^[0-9a-fA-F-]+$ ]] || die '无法确定 GRUB 引导分区'
  if [[ -z $port ]]; then
    oldport=${SSH_CONNECTION:-22}
    oldport=${oldport##* }
    oldport=${oldport:-22}
    read -rp "新 SSH 端口，回车沿用 $oldport > " port </dev/tty
    port=${port:-$oldport}
  fi
  [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port<=65535)) || die 'SSH 端口必须为 1 到 65535'
  if [[ -z $pass ]]; then
    read -rsp '新系统 root 密码，输入时不显示 > ' pass </dev/tty
    echo
  fi
  [[ -n $pass && $pass != '密码' && $pass != *$'\n'* && $pass != *$'\r'* ]] || die '请设置真实的新密码'
  hash=$(printf '%s\n' "$pass" | openssl passwd -6 -stdin)
  unset pass
  [[ $hash == '$6$'* ]] || die '生成密码失败'
  printf '\nDebian 13 amd64  |  %s  |  IPv4  |  BBR + FQ\n' "$kernel"
  printf 'eth0  %s    网关 %s    SSH %s\n' "$cidr" "$gw" "$port"
  echo '将自动重启，清空 /dev/vda 全盘，重装系统，删除旧文件和 x-ui 配置。'
  read -rp '确定重装请输入 REINSTALL，其他输入退出 > ' reply </dev/tty
  [[ $reply == REINSTALL ]] || { echo '已取消'; return 0; }

  tmp=$(mktemp -d /var/tmp/vps4-netboot.XXXXXXXX)
  workdir=$tmp
  trap 'if [[ $workdir == /var/tmp/vps4-netboot.???????? ]]; then rm -rf -- "$workdir"; fi' EXIT
  mkdir -p "$tmp/extra/usr/lib/post-base-installer.d"
  chmod 755 "$tmp/extra/usr/lib/post-base-installer.d"
  echo '下载 Debian 13 安装程序和专用 IPv4 内核…'
  curl -4fSL --retry 3 --connect-timeout 20 -o "$tmp/linux" "$base/linux"
  curl -4fSL --retry 3 --connect-timeout 20 -o "$tmp/initrd.gz" "$base/initrd.gz"
  curl -4fSL --retry 3 --connect-timeout 20 -o "$tmp/extra/vps4.deb" "$image"
  echo "$imgsha  $tmp/extra/vps4.deb" | sha256sum -c --quiet -

  # Keep the native Debian installer and skip its generic target kernel.
  cat > "$tmp/extra/preseed.cfg" <<PRESEED
d-i auto-install/enable boolean true
d-i debconf/priority select critical
d-i debian-installer/locale string en_US.UTF-8
d-i debian-installer/country string US
d-i keyboard-configuration/xkb-keymap select us
d-i lowmem/low note
d-i netcfg/choose_interface select eth0
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/get_ipaddress string $addr
d-i netcfg/get_netmask string $mask
d-i netcfg/get_gateway string $gw
d-i netcfg/get_nameservers string $dns
d-i netcfg/confirm_static boolean true
d-i netcfg/get_hostname string debian
d-i netcfg/get_domain string localdomain
d-i netcfg/hostname string debian
d-i mirror/country string manual
d-i mirror/http/hostname string deb.debian.org
d-i mirror/http/directory string /debian
d-i mirror/http/proxy string
d-i mirror/suite string trixie
d-i passwd/root-login boolean true
d-i passwd/make-user boolean false
d-i passwd/root-password-crypted password $hash
d-i clock-setup/utc boolean true
d-i clock-setup/ntp boolean false
d-i time/zone string Etc/UTC
d-i partman-auto/disk string /dev/vda
d-i partman-auto/method string regular
d-i partman-lvm/device_remove_lvm boolean true
d-i partman-lvm/confirm boolean true
d-i partman-lvm/confirm_nooverwrite boolean true
d-i partman-md/device_remove_md boolean true
d-i partman/default_filesystem string ext4
d-i partman/mount_style select uuid
d-i partman-auto/expert_recipe string vps4 :: 538 538 538 linux-swap method{ swap } format{ } . 1076 2148 -1 ext4 method{ format } format{ } use_filesystem{ } filesystem{ ext4 } mountpoint{ / } .
d-i partman-auto/choose_recipe select vps4
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i base-installer/kernel/image string none
d-i base-installer/kernel/skip-install boolean true
d-i apt-setup/use_mirror boolean true
d-i apt-setup/services-select multiselect security, updates
d-i apt-setup/security_host string security.debian.org
d-i pkgsel/run_tasksel boolean false
d-i pkgsel/include string openssh-server ifupdown iproute2 ca-certificates curl busybox zstd linux-base kmod initramfs-tools
d-i pkgsel/upgrade select none
popularity-contest popularity-contest/participate boolean false
d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean true
d-i grub-installer/bootdev string /dev/vda
d-i debian-installer/add-kernel-opts string net.ifnames=0 biosdevname=0
grub-pc grub-pc/timeout string 3
d-i preseed/late_command string /bin/sh /vps4-finish
d-i finish-install/reboot_in_progress note
d-i debian-installer/exit/reboot boolean true
PRESEED
  unset hash

  # d-i runs this hook after debootstrap + apt setup, before GRUB.
  cat > "$tmp/extra/usr/lib/post-base-installer.d/98vps4" <<'HOOK'
#!/bin/sh
set -e
k=6.12.123-vps4-kvm
if [ ! -s "/target/boot/vmlinuz-$k" ]; then
  apt-install --no-recommends busybox zstd linux-base kmod initramfs-tools
  cp /vps4.deb /target/tmp/vps4.deb
  in-target dpkg -i /tmp/vps4.deb
  rm -f /target/tmp/vps4.deb
fi
if [ ! -s "/target/boot/initrd.img-$k" ]; then
  in-target update-initramfs -c -k "$k"
fi
test -s "/target/boot/vmlinuz-$k"
test -s "/target/boot/initrd.img-$k"
HOOK
  chmod 755 "$tmp/extra/usr/lib/post-base-installer.d/98vps4"

  cat > "$tmp/extra/vps4-finish" <<FINISH
#!/bin/sh
set -e
/bin/sh /usr/lib/post-base-installer.d/98vps4
mkdir -p /target/etc/ssh/sshd_config.d /target/etc/network /target/etc/sysctl.d
cat >/target/etc/ssh/sshd_config.d/00-vps4.conf <<'SSH'
Port $port
AddressFamily inet
PermitRootLogin yes
PasswordAuthentication yes
SSH
cat >/target/etc/network/interfaces <<'NET'
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet static
    address $cidr
    gateway $gw
    dns-nameservers $dns
NET
cat >/target/etc/sysctl.d/99-vps4.conf <<'SYSCTL'
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
SYSCTL
in-target update-grub
grep -Fq 'vmlinuz-$kernel' /target/boot/grub/grub.cfg
FINISH
  # Linux accepts a second gzip-compressed newc archive after the stock initrd.
  (
    cd "$tmp/extra"
    printf '%s\n' preseed.cfg vps4.deb vps4-finish usr/lib/post-base-installer.d usr/lib/post-base-installer.d/98vps4 |
      cpio --quiet -o -H newc | gzip -1 > "$tmp/extra.gz"
  )
  mkdir -p /boot/vps4-netboot
  install -m 600 "$tmp/linux" /boot/vps4-netboot/linux
  cat "$tmp/initrd.gz" "$tmp/extra.gz" > /boot/vps4-netboot/initrd.gz
  chmod 600 /boot/vps4-netboot/initrd.gz
  cat > /etc/grub.d/42_vps4_reinstall <<GRUB
#!/bin/sh
exec tail -n +3 "\$0"
menuentry 'Debian 13 IPv4 reinstall (ERASE /dev/vda)' --id vps4-reinstall {
    insmod part_msdos
    insmod ext2
    search --no-floppy --fs-uuid --set=root $uuid
    linux /boot/vps4-netboot/linux auto=true priority=critical hostname=debian domain=localdomain net.ifnames=0 biosdevname=0 ipv6.disable=1 lowmem=+0
    initrd /boot/vps4-netboot/initrd.gz
}
GRUB
  chmod 755 /etc/grub.d/42_vps4_reinstall
  update-grub
  grep -Fq -- '--id vps4-reinstall' /boot/grub/grub.cfg || die 'GRUB 中没有安装入口'
  grub-reboot vps4-reinstall
  grub-editenv /boot/grub/grubenv list | grep -Fxq 'next_entry=vps4-reinstall' || die '设置下次启动失败'
  sync
  echo "准备完成，正在重启进入无人值守安装。完成后通过 $addr 端口 $port 登录。"
  reboot
}
reinstall_vps4 "$@"
