#!/usr/bin/env bash
# Debian 13 amd64 | static IPv4 | GRUB | VirtIO networking
# Repartitions the current system disk and reboots without prompting.
# Usage: bash InstallNET.sh -debian 13 -pwd 'your password' -port 22 --network static
# Based on leitbogioro/Tools Linux_reinstall/InstallNET.sh (GPL).
set -eo pipefail
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
die() { printf '%s\n' "$*" >&2; exit 1; }

version= network= password= port=22
while (( $# )); do
    (( $# >= 2 )) || die 'Missing option value.'
    case "$1" in
        -debian) version=$2 ;;
        -pwd) password=$2 ;;
        -port) port=$2 ;;
        --network) network=$2 ;;
        *) die 'Use -debian 13 -pwd PASSWORD -port 22 --network static' ;;
    esac
    shift 2
done
[[ $version == 13 && $network == static && -n $password ]] ||
    die 'Use -debian 13 -pwd PASSWORD -port 22 --network static'
[[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] || die 'Invalid SSH port.'
[[ $EUID == 0 && $(uname -m) == x86_64 ]] || die 'Run as root on amd64.'

for tool in cpio curl openssl ip arp; do
    if ! command -v "$tool" >/dev/null; then
        apt-get -o Acquire::ForceIPv4=true update
        apt-get -o Acquire::ForceIPv4=true install -y --no-install-recommends \
            cpio curl openssl iproute2 net-tools ca-certificates
        break
    fi
done
hash=$(openssl passwd -6 -stdin <<<"$password")
unset password
tmp=$(mktemp -d /var/tmp/installnet.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
fetch() {
    printf 'Downloading %s\n' "$1"
    curl -4fsSL --retry 6 --connect-timeout 15 -o "$2" "$1" ||
        die "Download failed: $1"
}

# Import only the upstream detection and partitioning functions.
commit=2b95e296be3784ad3a4c5150a8ea9878931e4513
fetch "https://raw.githubusercontent.com/leitbogioro/Tools/$commit/Linux_reinstall/InstallNET.sh" upstream
echo '423779ae6bbc3410fe5c3b32ae1aeaf079531e9bd00572b391095d442899c1ce  upstream' | sha256sum -c -
sed -nE '/^function (getDisk|setNormalRecipe|checkGrub|checkConsole|getInterface|getArrItemIdx|getIPv4Address|collectAllIpv4Addresses|netmask|ipv4Calc|ipv4SubnetCertificate|transferIPv4AddressFormat|checkIfIpv4AndIpv6IsLocalOrPublic)\(\)/,/^}/p' upstream > functions.sh
source ./functions.sh

# Supply the parent of / to upstream so another disk's LVM cannot select "all".
root=$(findmnt -nro SOURCE /)
uuid=$(findmnt -nro UUID /)
disk=$(lsblk -snrpo NAME,TYPE "$root" | awk '$2=="disk" {print $1}')
[[ $disk =~ ^/dev/(vd|sd)[a-z]+$ && -b $disk ]] || die 'Cannot identify a supported system disk.'
[[ -n $uuid && $(lsblk -dnro TYPE "$root") =~ ^(part|disk)$ ]] || die 'A regular root filesystem with a UUID is required.'
EfiSupport=disabled
[[ -d /sys/firmware/efi ]] && EfiSupport=enabled
linux_relese=debian IPStackType=IPv4Stack tmpDHCP=static setInterfaceName=0
# Upstream probes use the status of optional tests as their return value.
set +eo pipefail
getDisk "$disk" debian
getInterface Debian
getIPv4Address
checkGrub /boot/grub/ /boot/grub2/ /etc/ grub.cfg grub.conf /boot/efi/EFI/ 2>/dev/null
checkConsole amd64
set -eo pipefail
[[ $IncDisk == "$disk" && -f $GRUBDIR/$GRUBFILE && -n $GRUBTYPE ]] || die 'Cannot identify the system disk or GRUB.'
[[ -n $ipAddr && -n $ipGate && -n $actualIp4Subnet && -n $interface4 ]] || die 'No static IPv4 route found.'
[[ $(basename "$(readlink -f "/sys/class/net/$interface4/device/driver")") == virtio_net ]] ||
    die 'This kernel requires a VirtIO network adapter.'
[[ $BurnIrregularIpv4Status != 1 ]] || die 'This installer requires an on-subnet IPv4 gateway.'
dns=$(awk '$1=="nameserver" && $2 ~ /^[0-9.]+$/ && $2 !~ /^127\./ {print $2}' /etc/resolv.conf | xargs)
dns=${dns:-8.8.8.8 1.1.1.1}
host=$(hostname -s)
opts=$serialConsolePropertiesForGrub
[[ $setInterfaceName == 1 ]] && opts="net.ifnames=0 biosdevname=0 $opts"
mem=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
[[ $mem -le 672 ]] && lowMemMode=1
setNormalRecipe debian "$disksNum" 0 "$disk" mbr ext4 "$EfiSupport" "$diskCapacity" "$IncDisk" "$AllDisks"
printf 'Debian 13 amd64 | System disk %s | %s %s/%s via %s | SSH %s\n' "$IncDisk" "$interface4" "$ipAddr" "$actualIp4Prefix" "$ipGate" "$port"

# Pack an extra initramfs archive. No unpacking of the Debian installer is needed.
mirror=https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64
fetch "$mirror/linux" linux
fetch "$mirror/initrd.gz" initrd.gz
mkdir -p extra/usr/lib/post-base-installer.d
cd extra
fetch https://github.com/a141420/vps-kernel-ipv4/releases/download/v6.12.123-vps4.1/vps4-amd64.deb kernel.deb
echo 'e98b093c352091c9c7bdc2f6cf8226045ea56799057081df6aed835eb6eaef0d  kernel.deb' | sha256sum -c -
echo 6.12.123-vps4-kvm > kernel-release

cat > preseed.cfg <<EOF
d-i debconf/priority select critical
d-i debian-installer/locale string en_US.UTF-8
d-i keyboard-configuration/xkb-keymap string us
d-i lowmem/low note
d-i netcfg/choose_interface select $interface4
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/dhcp_options select Configure network manually
d-i netcfg/get_ipaddress string $ipAddr
d-i netcfg/get_netmask string $actualIp4Subnet
d-i netcfg/get_gateway string $ipGate
d-i netcfg/get_nameservers string $dns
d-i netcfg/confirm_static boolean true
d-i netcfg/get_hostname string $host
d-i netcfg/get_domain string
d-i mirror/country string manual
d-i mirror/http/hostname string deb.debian.org
d-i mirror/http/directory string /debian
d-i mirror/http/proxy string
d-i mirror/suite string trixie
d-i passwd/root-login boolean true
d-i passwd/root-password-crypted password $hash
d-i passwd/make-user boolean false
d-i clock-setup/utc boolean true
d-i time/zone string Etc/UTC
d-i clock-setup/ntp boolean false
$defaultFileSystem
$FormatDisk
d-i partman/early_command string /select-target $uuid
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i partman/mount_style select uuid
d-i base-installer/kernel/image string none
d-i pkgsel/run_tasksel boolean false
d-i pkgsel/include string openssh-server ifupdown ca-certificates curl
d-i pkgsel/upgrade select none
popularity-contest popularity-contest/participate boolean false
d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean true
d-i grub-installer/bootdev string $IncDisk
d-i grub-installer/force-efi-extra-removable boolean true
d-i debian-installer/add-kernel-opts string $opts
d-i preseed/late_command string /finish-ipv4
d-i finish-install/reboot_in_progress note
d-i debian-installer/exit/reboot boolean true
EOF

# Re-resolve the old root by UUID in case disk names changed at reboot.
cat > select-target <<'HOOK'
#!/bin/sh
set -e
dev=$(readlink -f "/dev/disk/by-uuid/$1")
test -b "$dev"
sys=$(readlink -f "/sys/class/block/${dev##*/}")
if [ -f "$sys/partition" ]; then sys=${sys%/*}; fi
disk=/dev/${sys##*/}
list-devices disk | grep -Fxq "$disk"
debconf-set partman-auto/disk "$disk"
debconf-set grub-installer/bootdev "$disk"
HOOK

# Install the bundled kernel before grub-installer scans /boot.
cat > usr/lib/post-base-installer.d/99ipv4 <<'HOOK'
#!/bin/sh
set -e
k=$(cat /kernel-release)
apt-install --no-recommends busybox zstd linux-base kmod initramfs-tools
cp /kernel.deb /target/tmp/kernel.deb
in-target dpkg -i /tmp/kernel.deb
[ -s "/target/boot/initrd.img-$k" ] || in-target update-initramfs -c -k "$k"
rm -f /target/tmp/kernel.deb
touch /kernel-installed
HOOK

cat > ssh.conf <<EOF
AddressFamily inet
Port $port
PermitRootLogin yes
PasswordAuthentication yes
EOF

# A failed post-base-installer hook only logs a warning. Retry before reboot.
cat > finish-ipv4 <<'HOOK'
#!/bin/sh
set -e
k=$(cat /kernel-release)
[ -f /kernel-installed ] || /usr/lib/post-base-installer.d/99ipv4
cp /ssh.conf /target/etc/ssh/sshd_config.d/00-ipv4.conf
# Debian's 50-default.conf otherwise selects fq_codel at boot.
mkdir -p /target/etc/sysctl.d
cat > /target/etc/sysctl.d/99-vps4.conf <<'SYSCTL'
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
SYSCTL
in-target systemctl enable ssh
in-target update-grub
set -- /target/boot/vmlinuz-*
test "$#" -eq 1
test -s "/target/boot/vmlinuz-$k"
test -s "/target/boot/initrd.img-$k"
grep -Fq "vmlinuz-$k" /target/boot/grub/grub.cfg
grep -Fq "initrd.img-$k" /target/boot/grub/grub.cfg
HOOK
chmod 755 select-target usr/lib/post-base-installer.d/99ipv4 finish-ipv4
find . -print0 | cpio --null -o -H newc | gzip -1 >> ../initrd.gz
cd ..

# Add a one-time GRUB entry without replacing the running system's kernel.
install -d -m 700 /boot/installnet
install -m 600 linux initrd.gz /boot/installnet/
bootuuid=$(grub-probe --target=fs_uuid /boot/installnet)
bootpath=$(grub-mkrelpath /boot/installnet)
cat > /etc/grub.d/42_installnet <<EOF
#!/bin/sh
exec tail -n +3 "\$0"
menuentry 'Install Debian 13 amd64' --id installnet13 {
    search --no-floppy --fs-uuid --set=root $bootuuid
    linux $bootpath/linux auto=true priority=critical lowmem=+0 ipv6.disable=1 $opts
    initrd $bootpath/initrd.gz
}
EOF
chmod 755 /etc/grub.d/42_installnet
update-grub
grep -q 'menuentry .*--id installnet13' "$GRUBDIR/$GRUBFILE"
grub-reboot installnet13
sync
printf 'Rebooting into the Debian installer. All partitions on %s will be replaced.\n' "$IncDisk"
reboot
