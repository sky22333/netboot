#!/bin/sh
# wininst.sh — Alpine 下一键把 Windows 装进本机硬盘（单文件，零交互）
#
# 用法:
#   sh wininst.sh                        # 自动选盘，自动找直链下 Win11 中文 x64
#   sh wininst.sh --disk /dev/nvme0n1
#   sh wininst.sh --iso /path/win11.iso  # 本地镜像，跳过下载
#   sh wininst.sh --iso /dev/sr0         # 光驱里的安装盘
#   sh wininst.sh --plan                 # 只打印计划，不动磁盘
#
# 参数:
#   --disk DEV      目标磁盘（默认容量最大的非可移动盘）
#   --src GB        安装源分区大小，默认 20
#   --esp MB        ESP 大小（仅 UEFI），默认 1024
#   --edition NAME  win11 | win10，默认 win11
#   --arch NAME     x64 | arm64，默认 x64
#   --lang NAME     zh-cn | en-us，默认 zh-cn
#   --index N       install.wim 映像索引（默认自动挑专业版）
#   --user NAME     管理员用户名，默认 admin
#   --pass PASS     密码，默认 admin
#   --key KEY       安装密钥（默认按映像名取公开通用密钥）
#   --host NAME     计算机名，默认 WIN-PC
#   --tz NAME       时区，默认按语言推断
#   --boot MODE     uefi | bios（默认按固件判断）
#   --iso PATH      本地 ISO 文件或块设备
#   --iso-url URL   直链，跳过自动解析
#   --drivers DIR   驱动目录，递归并入 WinPE 与目标系统
#   --conns N       下载并发数，默认 8
#   --keep-iso      解包后保留 ISO
#   --no-reboot     完成后不重启
#   --plan          只打印计划
#   -h, --help      显示本帮助
#
# 布局: UEFI/GPT  ESP 1G | MSR 16M | Windows 其余 | SRC 20G
#       BIOS/MBR  Windows 其余 | SRC 20G
#
# 注意: SRC 是安装源兼安装期引导分区。UEFI 装完即可删；BIOS 需先等首次登录把引导搬到 C:。

set -eu

# ---------------------------------------------------------------- 常量

PROG=wininst.sh
STEPS=6
MIN_DISK_GIB=6          # 候选磁盘下限
MIN_WIN_GIB=24          # Windows 分区下限
MSR_MIB=16
ALIGN_MIB=1
MAX_TRY=4               # 微软接口重试次数
MS_BASE='https://www.microsoft.com/software-download-connector/api'
# connector profile 与 UA 可整体覆盖，接口改版时不必改脚本
MS_PROFILE="${WININST_MS_PROFILE:-606624d44113}"
# 微软下载防护（Sentinel）的会话白名单，取值与 Rufus/Fido 一致
MS_ORG="${WININST_MS_ORG:-y6jn8c31}"
MS_INST="${WININST_MS_INST:-560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175}"
MS_TAGS='https://vlscppe.microsoft.com/tags'
MS_MDT='https://ov-df.microsoft.com/mdt.js'
MS_OVDF='https://ov-df.microsoft.com/'
UA="${WININST_UA:-Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/137.0.0.0 Safari/537.36}"

DISK=""
SRC_GB=20
ESP_MIB=1024
CONNS=8
EDITION="win11"
ARCH="x64"
LANG_CODE="zh-cn"
IMG_INDEX=0
USER_NAME="admin"
USER_PASS="admin"
HOST_NAME="WIN-PC"
TZ_NAME=""
BOOT_MODE=""
PROD_KEY=""
ISO=""
ISO_URL=""
DRV_DIR=""
iso_sha256=""
KEEP_ISO=0
NO_REBOOT=0
PLAN_ONLY=0

MNT_SRC=/mnt/winsrc
MNT_ESP=/mnt/winesp
MNT_ISO=/mnt/winiso
MNT_MOD=/mnt/winmod
WORK=/tmp/$PROG.$$
LOOP_DEV=""

# ---------------------------------------------------------------- 输出

log()  { printf '\033[36m[*]\033[0m %s\n' "$*"; }
ok()   { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1m[%s/%s] %s\033[0m\n' "$1" "$STEPS" "$2"; }

human() {
    awk -v b="${1:-0}" 'BEGIN{split("B KiB MiB GiB TiB",u," ");i=1;
        while(b>=1024&&i<5){b/=1024;i++} printf "%.2f %s",b,u[i]}'
}

# 帮助直接取文件头注释
usage() {
    if [ -r "$0" ]; then
        awk 'NR>1 { if (/^#/) { sub(/^#[ ]?/, ""); print } else exit }' "$0"
    else
        printf 'Usage: sh %s [--disk DEV] [--iso PATH] [--plan]\n' "${0##*/}"
    fi
    exit "${1:-0}"
}

# ---------------------------------------------------------------- 参数

need_val() { [ $# -ge 2 ] && [ -n "$2" ] || die "option $1 needs a value"; }
need_int() { case "${2:-}" in ''|*[!0-9]*) die "option $1 needs a positive integer, got ${2:-}" ;; esac; }

while [ $# -gt 0 ]; do
    case "$1" in
        --disk)      need_val "$@"; DISK="$2"; shift 2 ;;
        --src)       need_val "$@"; need_int "$1" "$2"; SRC_GB="$2"; shift 2 ;;
        --esp)       need_val "$@"; need_int "$1" "$2"; ESP_MIB="$2"; shift 2 ;;
        --edition)   need_val "$@"; EDITION="$2"; shift 2 ;;
        --arch)      need_val "$@"; ARCH="$2"; shift 2 ;;
        --lang)      need_val "$@"; LANG_CODE="$2"; shift 2 ;;
        --index)     need_val "$@"; need_int "$1" "$2"; IMG_INDEX="$2"; shift 2 ;;
        --user)      need_val "$@"; USER_NAME="$2"; shift 2 ;;
        --pass)      need_val "$@"; USER_PASS="$2"; shift 2 ;;
        --key)       need_val "$@"; PROD_KEY="$2"; shift 2 ;;
        --host)      need_val "$@"; HOST_NAME="$2"; shift 2 ;;
        --tz)        need_val "$@"; TZ_NAME="$2"; shift 2 ;;
        --boot)      need_val "$@"; BOOT_MODE="$2"; shift 2 ;;
        --iso)       need_val "$@"; ISO="$2"; shift 2 ;;
        --iso-url)   need_val "$@"; ISO_URL="$2"; shift 2 ;;
        --drivers)   need_val "$@"; DRV_DIR="$2"; shift 2 ;;
        --conns)     need_val "$@"; need_int "$1" "$2"; CONNS="$2"; shift 2 ;;
        --keep-iso)  KEEP_ISO=1; shift ;;
        --no-reboot) NO_REBOOT=1; shift ;;
        --plan)      PLAN_ONLY=1; shift ;;
        -h|--help)   usage 0 ;;
        --)          shift; break ;;
        -*)          printf '\033[31m[x]\033[0m unknown option: %s\n\n' "$1" >&2; usage 1 ;;
        *)           [ -z "$DISK" ] && { DISK="$1"; shift; } || die "unexpected argument: $1" ;;
    esac
done

case "$EDITION" in win11|win10) ;; *) die "unsupported edition $EDITION (win11 / win10)" ;; esac
case "$ARCH" in x64|arm64) ;; *) die "unsupported arch $ARCH (x64 / arm64)" ;; esac
case "$LANG_CODE" in zh-cn|en-us) ;; *) die "unsupported language $LANG_CODE (zh-cn / en-us)" ;; esac
case "$BOOT_MODE" in ''|uefi|bios) ;; *) die "--boot accepts uefi or bios only" ;; esac
[ "$CONNS" -ge 1 ] && [ "$CONNS" -le 64 ] || die "--conns takes 1..64"
[ "$ARCH" = arm64 ] && [ "$EDITION" = win10 ] && die "Win10 has no arm64 image"
[ -z "$DRV_DIR" ] || [ -d "$DRV_DIR" ] || die "--drivers is not a directory: $DRV_DIR"
printf '%s' "$HOST_NAME" | grep -qE '^[A-Za-z0-9-]{1,15}$' ||
    die "--host allows up to 15 alphanumerics or hyphens"
# & < > 在文本节点非法，会让 Setup 丢弃应答文件退回图形安装
printf '%s' "$USER_NAME$USER_PASS" | grep -q '[&<>]' &&
    die "--user / --pass must not contain & < >"

case "$LANG_CODE" in
    zh-cn) LOCALE="zh-CN"; INPUT_LOCALE="0804:00000804"; DEF_TZ="China Standard Time" ;;
    en-us) LOCALE="en-US"; INPUT_LOCALE="0409:00000409"; DEF_TZ="UTC" ;;
esac
[ -n "$TZ_NAME" ] || TZ_NAME="$DEF_TZ"

UTF8_ARCH=amd64
[ "$ARCH" = arm64 ] && UTF8_ARCH=arm64

mkdir -p "$WORK"
chmod 700 "$WORK"

# ---------------------------------------------------------------- 收尾

is_mounted() { awk -v m="$1" '$2==m{found=1} END{exit !found}' /proc/mounts 2>/dev/null; }

# 必须真 umount：懒卸载会把 FAT 目录项留在缓存里，重启后固件读引导报 0xc000014c
unmount_all() {
    sync
    for m in "$@"; do
        [ -n "$m" ] || continue
        is_mounted "$m" || continue
        n=0
        while [ "$n" -lt 5 ]; do
            umount "$m" 2>/dev/null && break
            is_mounted "$m" || break
            n=$((n + 1)); sleep 0.3
        done
        is_mounted "$m" && { warn "unmount $m failed, falling back to lazy"; umount -l "$m" 2>/dev/null || true; }
    done
    sync
}

cleanup() {
    unmount_all "$MNT_ISO" "$MNT_ESP" "$MNT_SRC" "$MNT_MOD"
    [ -n "$LOOP_DEV" ] && losetup -d "$LOOP_DEV" 2>/dev/null || true
    sync 2>/dev/null || true
    rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------- 环境

module_load() { for m in "$@"; do modprobe "$m" 2>/dev/null || true; done; }
have_fs()      { grep -qw "$1" /proc/filesystems 2>/dev/null; }

# iPXE netboot 下 init 常没挂上 modloop，/lib/modules 会是空的；
# udf/vfat 都在模块里，缺了后面寸步难行，按 cmdline 的 modloop= 补回来
ensure_kmods() {
    kv=$(uname -r)
    [ -d "/lib/modules/$kv" ] && return 0
    have_fs udf && have_fs vfat && return 0      # 已内建，不必白下 300MB
    ml=$(sed -n 's/.*modloop=\([^ ]*\).*/\1/p' /proc/cmdline 2>/dev/null)
    [ -n "$ml" ] || return 1
    log "kernel modules missing ($kv), fetching ${ml##*/}"
    fetch_iso "$ml" "$WORK/modloop" || return 1
    mkdir -p "$MNT_MOD"
    mount -t squashfs -o loop,ro "$WORK/modloop" "$MNT_MOD" || return 1
    src=$MNT_MOD/modules; [ -d "$src/$kv" ] || src=$MNT_MOD
    mkdir -p /lib/modules
    ln -sfn "$src/$kv" "/lib/modules/$kv"
}
pick_cmd()     { for c in "$@"; do command -v "$c" >/dev/null 2>&1 && { printf '%s' "$c"; return 0; }; done; return 1; }

alpine_branch() {
    if [ -r /etc/alpine-release ]; then
        v=$(cut -d. -f1,2 /etc/alpine-release 2>/dev/null || true)
        case "${v:-}" in [0-9]*.[0-9]*) printf 'v%s' "$v"; return 0 ;; esac
    fi
    printf 'latest-stable'
}

# 沿用系统已配好的源；一个 http(s) 源都没有时才补 CERNET 镜像
ensure_apk_repo() {
    f=/etc/apk/repositories
    [ -f "$f" ] || : > "$f"
    # wimlib/aria2 只在 community，源里配了 main 就补同源的 community（不写死镜像）
    for u in $(grep -oE '^https?://[^[:space:]]+/main$' "$f" 2>/dev/null); do
        c=${u%/main}/community
        grep -qxF "$c" "$f" 2>/dev/null || { printf '%s\n' "$c" >> "$f"; log "adding repo $c"; }
    done
    grep -qE '^https?://' "$f" 2>/dev/null && return 0
    br=$(alpine_branch)
    log "no online apk repo configured, using mirrors.cernet.edu.cn/$br"
    printf 'https://mirrors.cernet.edu.cn/alpine/%s/main\n' "$br" >> "$f"
    printf 'https://mirrors.cernet.edu.cn/alpine/%s/community\n' "$br" >> "$f"
}

# apk-tools v3（3.23+）去掉了 --no-cache，这里不传缓存开关
apk_add() {
    command -v apk >/dev/null 2>&1 || return 1
    apk add "$@" </dev/null >/dev/null 2>&1 && return 0
    apk -U add "$@" </dev/null >/dev/null 2>&1
}

ensure_cmd() { # $1=命令，其余=候选包
    cmd="$1"; shift
    command -v "$cmd" >/dev/null 2>&1 && return 0
    for p in "$@"; do
        log "installing $p"
        if apk_add "$p" && command -v "$cmd" >/dev/null 2>&1; then return 0; fi
    done
    return 1
}

ensure_tools() {
    ensure_apk_repo
    ensure_cmd parted parted || die "cannot install parted"
    ensure_cmd mkntfs ntfs-3g-progs ntfs-3g || die "cannot install mkntfs (ntfs-3g-progs)"
    MKFS_FAT=$(pick_cmd mkfs.vfat mkfs.fat)
    if [ -z "$MKFS_FAT" ]; then
        log "installing dosfstools"
        apk_add dosfstools || die "cannot install dosfstools"
        MKFS_FAT=$(pick_cmd mkfs.vfat mkfs.fat) || die "mkfs.vfat / mkfs.fat not found"
    fi
    ensure_cmd wimlib-imagex wimlib || die "cannot install wimlib (it lives in the community repo)"
    have_fs ntfs3 || ensure_cmd mount.ntfs-3g ntfs-3g || warn "ntfs-3g missing, NTFS may not mount"
    ensure_cmd jq jq || true                # 走微软直链时才必需
    ensure_cmd curl curl || true            # 握手与 cookie 依赖 curl，wget 无法承担
    ensure_cmd aria2c aria2 || true
    command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 ||
        warn "no curl / wget, download unavailable"
}

# ---------------------------------------------------------------- 选盘 / 布局

list_disks() {
    for d in /sys/block/*; do
        n=${d##*/}
        case "$n" in loop*|ram*|zram*|sr*|dm-*|md*|nbd*|fd*) continue ;; esac
        sz=$(cat "$d/size" 2>/dev/null || echo 0)
        [ "${sz:-0}" -gt 0 ] || continue
        bytes=$((sz * 512))
        [ "$bytes" -ge $((MIN_DISK_GIB * 1024 * 1024 * 1024)) ] || continue
        rem=$(cat "$d/removable" 2>/dev/null || echo 0)
        printf '%s %s %s\n' "${rem:-0}" "$bytes" "/dev/$n"
    done | sort -k1,1n -k2,2nr
}

choose_disk() {
    LIST=$(list_disks)
    [ -n "$LIST" ] || { sleep 1; LIST=$(list_disks); }   # 等一次设备探测
    [ -n "$LIST" ] || die "no block device >= ${MIN_DISK_GIB}GiB (/sys/block: $(ls /sys/block 2>/dev/null | tr '\n' ' '))"
    if [ -n "$DISK" ]; then
        [ -b "$DISK" ] || die "$DISK is not a block device"
        DISK_BYTES=$(printf '%s\n' "$LIST" | awk -v d="$DISK" '$3==d{print $2; exit}')
        [ -n "${DISK_BYTES:-}" ] || warn "$DISK is not in the candidate list, using it anyway"
    else
        DISK=$(printf '%s\n' "$LIST" | awk 'NR==1{print $3}')
        DISK_BYTES=$(printf '%s\n' "$LIST" | awk 'NR==1{print $2}')
    fi
    if [ -z "${DISK_BYTES:-}" ] || [ "${DISK_BYTES:-0}" -eq 0 ]; then
        DISK_BYTES=$(blockdev --getsize64 "$DISK" 2>/dev/null || echo 0)
    fi
    [ "${DISK_BYTES:-0}" -gt 0 ] || die "cannot read the size of $DISK"
    DISK_NAME=${DISK##*/}
    DISK_MODEL=$(cat "/sys/block/$DISK_NAME/device/model" 2>/dev/null || true)
    ok "target disk $DISK  $(human "$DISK_BYTES")  ${DISK_MODEL:-}"
}

# 原版镜像只带 AHCI / NVMe / storvsc，其余控制器的盘 Setup 枚举不到；分区已在前面擦过，必须先判
disk_controller() {
    case "$DISK_NAME" in
        xvd*) printf 'xen'; return ;;
    esac
    dev=$(readlink -f "/sys/block/$DISK_NAME/device" 2>/dev/null || true)
    case "$dev" in *virtio*) printf 'virtio'; return ;; esac
    host=$(printf '%s' "$dev" | sed -n 's#.*/\(host[0-9]\{1,\}\)/.*#\1#p')
    if [ -n "$host" ] && [ -r "/sys/class/scsi_host/$host/proc_name" ]; then
        case "$(cat "/sys/class/scsi_host/$host/proc_name")" in
            virtio_scsi) printf 'virtio'; return ;;
            vmw_pvscsi)  printf 'pvscsi'; return ;;
        esac
    fi
    case "$DISK_NAME" in
        # 只认已绑定的 PCI 设备（内核内置 vmd 时不至于全盘误判）
        nvme*) ls /sys/bus/pci/drivers/vmd 2>/dev/null | grep -qE '^[0-9a-f]{4}:' &&
                   { printf 'vmd'; return; } ;;
    esac
    printf ''
}

# sda1 / nvme0n1p1 / mmcblk0p1：盘名末位是数字时插 p
part_dev() {
    case "${1##*/}" in
        *[0-9]) printf '%sp%s\n' "$1" "$2" ;;
        *)      printf '%s%s\n' "$1" "$2" ;;
    esac
}

plan_layout() {
    SS=$(cat "/sys/block/$DISK_NAME/queue/logical_block_size" 2>/dev/null || echo 512)
    [ "${SS:-0}" -ge 512 ] 2>/dev/null || SS=512
    SPM=$((1048576 / SS))                      # 每 MiB 扇区数
    TOTAL=$((DISK_BYTES / SS))
    ALIGN=$((ALIGN_MIB * SPM))

    [ "$TOTAL" -ge $((MIN_DISK_GIB * 1024 * SPM)) ] || die "disk too small: $(human "$DISK_BYTES")"

    # GPT 尾部备份表 16KiB + 备份头，随扇区大小变化
    GPT_TAIL=$(( (16384 + SS - 1) / SS + 1 ))
    LAST_USABLE=$((TOTAL - GPT_TAIL - 1))

    SRC_SEC=$((SRC_GB * 1024 * SPM))
    SRC_START=$(( (LAST_USABLE - SRC_SEC + 1) / SPM * SPM ))
    SRC_END=$LAST_USABLE
    [ "$SRC_START" -gt $((ALIGN * 2)) ] || die "SRC ${SRC_GB}G is too large for this disk"

    if [ "$UEFI" = 1 ]; then
        P_ESP=1; P_MSR=2; P_WIN=3; P_SRC=4
        ESP_START=$ALIGN
        ESP_END=$((ESP_START + ESP_MIB * SPM - 1))
        MSR_START=$((ESP_END + 1))
        MSR_END=$((MSR_START + MSR_MIB * SPM - 1))
        WIN_START=$((MSR_END + 1))
        ESP_DEV=$(part_dev "$DISK" "$P_ESP")
        WIN_DEV=$(part_dev "$DISK" "$P_WIN")
        SRC_DEV=$(part_dev "$DISK" "$P_SRC")
    else
        [ "$TOTAL" -le 4294967295 ] || die "MBR cannot cover a >2TiB disk, use UEFI"
        P_WIN=1; P_SRC=2
        WIN_START=$ALIGN
        ESP_DEV=""
        WIN_DEV=$(part_dev "$DISK" "$P_WIN")
        SRC_DEV=$(part_dev "$DISK" "$P_SRC")
    fi
    WIN_END=$((SRC_START - 1))
    WIN_PARTID=$P_WIN

    [ "$WIN_END" -gt "$WIN_START" ] ||
        die "not enough space: nothing left for Windows after ESP/MSR (--esp or --src too large)"
    AVAIL_GIB=$(( (SRC_START - WIN_START) / SPM / 1024 ))
    [ "$AVAIL_GIB" -ge "$MIN_WIN_GIB" ] ||
        die "Windows partition would be only ${AVAIL_GIB}G, need at least ${MIN_WIN_GIB}G (lower --src)"

    WIN_DESC=$(human $(( (WIN_END - WIN_START + 1) * SS )))
    SRC_DESC=$(human $(( (SRC_END - SRC_START + 1) * SS )))
    if [ "$UEFI" = 1 ]; then
        ok "GPT | ESP ${ESP_MIB}M(#${P_ESP}) | MSR ${MSR_MIB}M | Windows $WIN_DESC → $WIN_DEV | SRC $SRC_DESC → $SRC_DEV"
    else
        ok "MBR | Windows $WIN_DESC → $WIN_DEV | SRC $SRC_DESC → $SRC_DEV (active)"
    fi
}

# ---------------------------------------------------------------- 分区

# parted mklabel 不保证清掉旧引导代码与旧 GPT 备份头，两头各抹 1MiB
wipe_disk() {
    dd if=/dev/zero of="$DISK" bs=1M count=1 conv=notrunc 2>/dev/null || true
    tail_mib=$(( DISK_BYTES / 1048576 - 1 ))
    [ "$tail_mib" -gt 1 ] &&
        dd if=/dev/zero of="$DISK" bs=1M seek="$tail_mib" count=1 conv=notrunc 2>/dev/null || true
    sync
}

write_table() {
    if [ "$UEFI" = 1 ]; then
        parted -s "$DISK" mklabel gpt || die "writing GPT failed"
        parted -s "$DISK" unit s mkpart EFI fat32 "$ESP_START" "$ESP_END" || die "creating ESP failed"
        parted -s "$DISK" set "$P_ESP" esp on || die "flagging ESP failed"
        parted -s "$DISK" unit s mkpart MSR "$MSR_START" "$MSR_END" || die "creating MSR failed"
        parted -s "$DISK" set "$P_MSR" msftres on || true
        parted -s "$DISK" unit s mkpart Windows ntfs "$WIN_START" "$WIN_END" || die "creating the Windows partition failed"
        parted -s "$DISK" unit s mkpart SRC ntfs "$SRC_START" "$SRC_END" || die "creating the SRC partition failed"
    else
        parted -s "$DISK" mklabel msdos || die "writing MBR failed"
        parted -s "$DISK" unit s mkpart primary ntfs "$WIN_START" "$WIN_END" || die "creating the Windows partition failed"
        parted -s "$DISK" unit s mkpart primary ntfs "$SRC_START" "$SRC_END" || die "creating the SRC partition failed"
        parted -s "$DISK" set "$P_SRC" boot on || die "flagging the active partition failed"
    fi
}

reread_table() {
    blockdev --rereadpt "$DISK" 2>/dev/null || true
    partprobe "$DISK" 2>/dev/null || true
    partx -u "$DISK" 2>/dev/null || true
    i=0
    while [ "$i" -lt 60 ]; do
        all=1
        for d in "$WIN_DEV" "$SRC_DEV" ${ESP_DEV:+"$ESP_DEV"}; do
            [ -b "$d" ] || all=0
        done
        [ "$all" = 1 ] && return 0
        mdev -s 2>/dev/null || true
        i=$((i + 1)); sleep 0.3
    done
    die "partition nodes did not appear: $WIN_DEV $SRC_DEV ${ESP_DEV:-}"
}

# ---------------------------------------------------------------- 格式化

verify_fs() { # $1=dev $2=期望类型；busybox 与 util-linux 的 blkid 参数不同，统一匹配整行
    command -v blkid >/dev/null 2>&1 || return 0
    out=$(blkid "$1" 2>/dev/null || true)
    [ -n "${out:-}" ] || return 0
    case "$out" in
        *TYPE=\"$2\"*) return 0 ;;
        *TYPE=*)       die "$1 is not a $2 filesystem ($out)" ;;
        *)             return 0 ;;
    esac
}

format_parts() {
    log "formatting $WIN_DEV (NTFS)"
    mkntfs -Q -f -F -L Windows "$WIN_DEV" >/dev/null 2>&1 || die "formatting $WIN_DEV failed"
    verify_fs "$WIN_DEV" ntfs

    log "formatting $SRC_DEV (NTFS)"
    mkntfs -Q -f -F -L SRC "$SRC_DEV" >/dev/null 2>&1 || die "formatting $SRC_DEV failed"
    verify_fs "$SRC_DEV" ntfs

    if [ "$UEFI" = 1 ]; then
        log "formatting $ESP_DEV (FAT32)"
        "$MKFS_FAT" -F 32 -n SYSTEM "$ESP_DEV" >/dev/null 2>&1 || die "formatting the ESP failed"
        verify_fs "$ESP_DEV" vfat
    fi
}

mount_ntfs() { # $1=dev $2=mnt
    mkdir -p "$2"
    mount -t ntfs3   -o noatime "$1" "$2" 2>/dev/null && return 0
    mount -t ntfs-3g -o noatime "$1" "$2" 2>/dev/null && return 0
    mount            "$1" "$2" 2>/dev/null && return 0
    return 1
}

mount_fat() { # $1=dev $2=mnt
    mkdir -p "$2"
    mount -t vfat -o noatime "$1" "$2" 2>/dev/null && return 0
    mount         "$1" "$2" 2>/dev/null && return 0
    return 1
}

mount_iso() { # $1=iso $2=mnt；官方 Windows ISO 是 UDF bridge，ISO9660 层几乎是空的
    mkdir -p "$2"
    mount -t udf -o loop,ro "$1" "$2" 2>/dev/null && return 0
    mount -t udf -o ro "$1" "$2" 2>/dev/null && return 0
    mount -o loop,ro "$1" "$2" 2>/dev/null && return 0
    if command -v losetup >/dev/null 2>&1; then
        LOOP_DEV=$(losetup -f --show -r "$1" 2>/dev/null || true)
        if [ -n "${LOOP_DEV:-}" ]; then
            mount -t udf -o ro "$LOOP_DEV" "$2" 2>/dev/null && return 0
        fi
    fi
    return 1
}

# ---------------------------------------------------------------- 直链解析

gen_uuid() {
    h=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
    printf '%s-%s-%s-%s-%s\n' \
        "$(printf %s "$h" | cut -c1-8)"  "$(printf %s "$h" | cut -c9-12)" \
        "$(printf %s "$h" | cut -c13-16)" "$(printf %s "$h" | cut -c17-20)" \
        "$(printf %s "$h" | cut -c21-32)"
}

http_get() { # $1=url $2=referer
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 45 -A "$UA" -c "${CJ:-/dev/null}" -b "${CJ:-/dev/null}" \
            -H 'Accept: application/json, text/plain, */*' \
            -H "Accept-Language: $LOCALE,${LOCALE%%-*};q=0.9" \
            -H "Referer: $2" "$1"
    else
        wget -q -T 45 -O - --header="User-Agent: $UA" --header="Referer: $2" "$1"
    fi
}

# ntriver 是第三方镜像站：页面列出各语言/版本的 ISO 文件名，API 把文件名换成
# 临时直链，同时返回官方 sha256 与字节数。它没有微软那套 Sentinel 握手和 IP
# 限流，实测 16 连接 10MiB/s，所以作为首选源；微软官方接口只在它没命中时兜底。
NTR_BASE="https://ntriver.org"

resolve_ntriver() {
    ver=11
    [ "$EDITION" = win10 ] && ver=10
    html=$(http_get "$NTR_BASE/download-windows-$ver" "$NTR_BASE/" || true)
    [ -n "$html" ] || return 1
    # 文件名：zh-cn_windows_11_business_editions_version_26h2_updated_nov_2026_x64_dvd_946c126d.iso
    # business editions 含 Pro/Enterprise/Education，且比 consumer 版小。
    # 页面是「新→旧」排列，所以要靠排序取最大版本；busybox 的 sort 没有 -V，
    # 而版本号都是两位数年份，字典序即可（同版本的月份可能选到偏旧的一个，无碍）。
    name=$(printf '%s' "$html" |
        grep -oE "${LANG_CODE}_windows_${ver}_business_editions_[a-z0-9_]+_${ARCH}_dvd_[0-9a-f]{8}\.iso" |
        sort -u | tail -1)
    [ -n "$name" ] || return 1
    j=$(http_get "$NTR_BASE/api/drive/generate-link?filename=$name" "$NTR_BASE/" || true)
    # 非 JSON 时 jq 会失败，必须兜住，否则 set -e 会直接终止而不是回退微软
    link=$(printf '%s' "$j" | jq -r '.url // empty' 2>/dev/null || true)
    [ -n "$link" ] || return 1
    iso_sha256=$(printf '%s' "$j" | jq -r '.sha256 // empty' 2>/dev/null || true)
    ok "$name"
}

# 微软的 Sentinel 会把没做过白名单握手的 sessionID 判为爬虫，
# 表现为第一个接口正常、第二个接口必定 SentinelReject。
# 握手顺序与 Rufus/Fido 一致：tags 登记 session → mdt.js 领 w/rticks → 回填。
ms_handshake() { # $1=sessionID
    command -v curl >/dev/null 2>&1 || return 0
    curl -sS --max-time 20 -o /dev/null -c "$CJ" -b "$CJ" \
        "$MS_TAGS?org_id=$MS_ORG&session_id=$1" 2>/dev/null || true
    m=$(curl -sS --max-time 20 -c "$CJ" -b "$CJ" \
        "$MS_MDT?instanceId=$MS_INST&PageId=si&session_id=$1" 2>/dev/null) || return 0
    w=$(printf '%s' "$m" | tr -d '+' | sed -n 's/.*[?&]w=\([0-9A-Fa-f]\{8,\}\).*/\1/p' | head -1)
    r=$(printf '%s' "$m" | tr -d '+' | sed -n 's/.*rticks="\([0-9]\{10,\}\).*/\1/p' | head -1)
    [ -n "$w" ] && [ -n "$r" ] || return 0
    curl -sS --max-time 20 -o /dev/null -c "$CJ" -b "$CJ" \
        "$MS_OVDF?session_id=$1&CustomerId=$MS_INST&PageId=si&w=$w&mdt=$(($(date +%s) * 1000))&rticks=$r" 2>/dev/null || true
}

# 接口返回 JSON，用 sed 手搓不可靠，直接要求 jq
json_sku() {
    printf '%s' "$1" | jq -r --arg m "$LANG_CODE" '
        ((.Skus // [])[]
         | (((.Language // "") + " " + (.LocalizedLanguage // "")) | ascii_downcase) as $t
         | select(if $m=="zh-cn"
                  then (($t|contains("chinese")) and ($t|contains("simplified")))
                  else (($t|contains("english")) and (($t|contains("international"))|not))
                  end)
         | .Id)' 2>/dev/null | head -1
}

json_link() {
    printf '%s' "$1" | jq -r --argjson want "$2" '
        ((.ProductDownloadOptions // [])
         | map(select(.Uri != null and .Uri != "")))
        | (map(select(.DownloadType == $want)) | .[0].Uri)
          // (.[0].Uri) // empty' 2>/dev/null
}

json_error() {
    printf '%s' "$1" | jq -r '((.Errors // [])[0] // empty) | (.Value // .Message // .Key // empty)' 2>/dev/null
}

edition_id() {
    case "$EDITION:$ARCH" in
        win11:arm64) printf '3324' ;;
        win11:*)     printf '3321' ;;
        win10:*)     printf '2618' ;;
    esac
}

resolve_link() {
    command -v jq >/dev/null 2>&1 ||
        die "resolving a direct link needs jq, or use --iso"
    command -v curl >/dev/null 2>&1 ||
        die "resolving a direct link needs curl, or use --iso"

    resolve_ntriver && return 0
    log "ntriver has no match for $EDITION/$ARCH/$LANG_CODE, falling back to the Microsoft API"

    eid=$(edition_id)
    [ -n "$eid" ] || die "unsupported combination: $EDITION / $ARCH"
    CJ=$WORK/ms.cookies
    : > "$CJ"
    dlt=1
    [ "$ARCH" = arm64 ] && dlt=2
    page=windows11
    [ "$EDITION" = win10 ] && page=windows10ISO
    ref="https://www.microsoft.com/$LANG_CODE/software-download/$page"

    attempt=1
    while [ "$attempt" -le "$MAX_TRY" ]; do
        sid=$(gen_uuid)
        ms_handshake "$sid"
        body=$(http_get "$MS_BASE/getskuinformationbyproductedition?profile=$MS_PROFILE&productEditionId=$eid&SKU=undefined&friendlyFileName=undefined&Locale=$LOCALE&sessionID=$sid" "$ref" || true)
        err=$(json_error "${body:-}")
        case "$err" in
            *[Ss]entinel*|*rejected*)
                warn "Microsoft throttling ($attempt/$MAX_TRY), retrying with a new session in $((20 * attempt))s"
                sleep $((20 * attempt)); attempt=$((attempt + 1)); continue ;;
            "") ;;
            *) die "Microsoft API error: $err" ;;
        esac

        sku=$(json_sku "${body:-}")
        if [ -z "$sku" ]; then
            warn "$LOCALE image not found ($attempt/$MAX_TRY)"
        else
            body2=$(http_get "$MS_BASE/GetProductDownloadLinksBySku?profile=$MS_PROFILE&productEditionId=undefined&SKU=$sku&friendlyFileName=undefined&Locale=$LOCALE&sessionID=$sid" "$ref" || true)
            err2=$(json_error "${body2:-}")
            case "$err2" in
                *[Ss]entinel*|*rejected*)
                    warn "throttled ($attempt/$MAX_TRY)"
                    sleep $((20 * attempt)); attempt=$((attempt + 1)); continue ;;
                "") ;;
                *) die "Microsoft API error: $err2" ;;
            esac
            link=$(json_link "${body2:-}" "$dlt")
            [ -n "$link" ] && return 0
            warn "no download URL returned ($attempt/$MAX_TRY)"
        fi
        sleep $((20 * attempt))
        attempt=$((attempt + 1))
    done
    die "cannot resolve a direct link (retry later, or use --iso)"
}

fetch_iso() { # $1=url $2=dest
    # 服务端不支持 Range 时 aria2 的多连接会整体失败，逐级退回单连接
    if command -v aria2c >/dev/null 2>&1; then
        aria2c -x "$CONNS" -s "$CONNS" -k 1M --file-allocation=none --allow-overwrite=true \
            --console-log-level=warn --summary-interval=15 \
            -d "$(dirname "$2")" -o "$(basename "$2")" "$1" && return 0
        rm -f "$2.aria2"
        warn "multi-connection download failed, retrying single connection"
    fi
    if command -v curl >/dev/null 2>&1; then
        curl -L --fail --retry 3 -C - -o "$2" "$1" && return 0
    fi
    # initramfs 里的 busybox wget 多半没有 CA，https 会校验失败
    wget -c --no-check-certificate -O "$2" "$1" 2>/dev/null || wget -c -O "$2" "$1" || return 1
}

# ---------------------------------------------------------------- 应答文件

write_template() {
    cat > "$WORK/unattend.tpl" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="@ARCH@" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>@INPUTLOCALE@</InputLocale>
      <SetupUILanguage>
        <UILanguage>@LOCALE@</UILanguage>
      </SetupUILanguage>
      <SystemLocale>@LOCALE@</SystemLocale>
      <UILanguage>@LOCALE@</UILanguage>
      <UserLocale>@LOCALE@</UserLocale>
    </component>
    <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="@ARCH@" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <DriverPaths>
        <PathAndCredentials wcm:action="add" wcm:keyValue="1">
          <Path>X:\drivers</Path>
        </PathAndCredentials>
      </DriverPaths>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="@ARCH@" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DiskConfiguration>
        <Disk wcm:action="add">
          <DiskID>0</DiskID>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add">
              <Format>NTFS</Format>
              <Label>Windows</Label>
              <Letter>C</Letter>
              <Order>1</Order>
              <PartitionID>@PARTID@</PartitionID>
            </ModifyPartition>
          </ModifyPartitions>
          <WillWipeDisk>false</WillWipeDisk>
        </Disk>
        <WillShowUI>OnError</WillShowUI>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallFrom>
            <MetaData wcm:action="add">
              <Key>/IMAGE/INDEX</Key>
              <Value>@INDEX@</Value>
            </MetaData>
          </InstallFrom>
          <InstallTo>
            <DiskID>0</DiskID>
            <PartitionID>@PARTID@</PartitionID>
          </InstallTo>
          <WillShowUI>OnError</WillShowUI>
        </OSImage>
      </ImageInstall>
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add">
          <Order>1</Order>
          <Path>reg add HKLM\SYSTEM\Setup\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1 /f</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>2</Order>
          <Path>reg add HKLM\SYSTEM\Setup\LabConfig /v BypassSecureBootCheck /t REG_DWORD /d 1 /f</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>3</Order>
          <Path>reg add HKLM\SYSTEM\Setup\LabConfig /v BypassRAMCheck /t REG_DWORD /d 1 /f</Path>
        </RunSynchronousCommand>
      </RunSynchronous>
      <UserData>
        <AcceptEula>true</AcceptEula>
        <FullName>Windows</FullName>
        <Organization>Windows</Organization>
        <ProductKey>
          <Key>@KEY@</Key>
          <WillShowUI>OnError</WillShowUI>
        </ProductKey>
      </UserData>
    </component>
  </settings>

  <settings pass="offlineServicing">
    <component name="Microsoft-Windows-PnpCustomizationsNonWinPE" processorArchitecture="@ARCH@" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <DriverPaths>
        <PathAndCredentials wcm:action="add" wcm:keyValue="1">
          <Path>X:\drivers</Path>
        </PathAndCredentials>
      </DriverPaths>
    </component>
  </settings>

  <settings pass="specialize">
    <component name="Microsoft-Windows-Deployment" processorArchitecture="@ARCH@" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add">
          <Order>1</Order>
          <Path>reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>2</Order>
          <Path>reg add "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>3</Order>
          <Path>bcdedit /displayorder {current}</Path>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>4</Order>
          <Path>reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\ReserveManager /v ShippedWithReserves /t REG_DWORD /d 0 /f</Path>
        </RunSynchronousCommand>
      </RunSynchronous>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="@ARCH@" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>@HOST@</ComputerName>
      <TimeZone>@TZ@</TimeZone>
    </component>
  </settings>

  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="@ARCH@" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>@INPUTLOCALE@</InputLocale>
      <SystemLocale>@LOCALE@</SystemLocale>
      <UILanguage>@LOCALE@</UILanguage>
      <UserLocale>@LOCALE@</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="@ARCH@" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <AutoLogon>
        <Enabled>true</Enabled>
        <LogonCount>2</LogonCount>
        <Password>
          <PlainText>true</PlainText>
          <Value>@PASS@</Value>
        </Password>
        <Username>@USER@</Username>
      </AutoLogon>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add">
          <CommandLine>cmd /c powercfg /h off || exit /b 0</CommandLine>
          <Description>关闭休眠</Description>
          <Order>1</Order>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <CommandLine>cmd /c reagentc /enable || exit /b 0</CommandLine>
          <Description>启用恢复环境</Description>
          <Order>2</Order>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <CommandLine>cmd /c net accounts /maxpwage:unlimited || exit /b 0</CommandLine>
          <Description>密码永不过期</Description>
          <Order>3</Order>
        </SynchronousCommand>
      @BIOSMIGRATE@
      </FirstLogonCommands>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideLocalAccountScreen>true</HideLocalAccountScreen>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>3</ProtectYourPC>
        <SkipMachineOOBE>true</SkipMachineOOBE>
        <SkipUserOOBE>true</SkipUserOOBE>
      </OOBE>
      <UserAccounts>
        <LocalAccounts>
          <LocalAccount wcm:action="add">
            <DisplayName>@USER@</DisplayName>
            <Group>Administrators</Group>
            <Name>@USER@</Name>
            <Password>
              <PlainText>true</PlainText>
              <Value>@PASS@</Value>
            </Password>
          </LocalAccount>
        </LocalAccounts>
      </UserAccounts>
    </component>
  </settings>
</unattend>
XML
}

# sed 替换串转义：\ & |
sed_esc() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }

render_unattend() { # $1=输出路径
    # BIOS 引导在 SRC 上，装完由首次登录搬到 C:；&& 串联保证失败时仍从 SRC 开机
    if [ "$UEFI" = 1 ]; then
        mig=""
    else
        mig='<SynchronousCommand wcm:action="add"><CommandLine>cmd /c "powershell -NoProfile -Command Set-Partition -DriveLetter C -IsActive $true &amp;&amp; bcdboot C:\Windows /s C: /f BIOS &amp;&amp; bootsect /nt60 C: /mbr"</CommandLine><Description>把引导搬到 C:，之后 SRC 可删</Description><Order>4</Order></SynchronousCommand>'
    fi
    write_template
    sed -e "s|@ARCH@|$(sed_esc "$UTF8_ARCH")|g" \
        -e "s|@LOCALE@|$(sed_esc "$LOCALE")|g" \
        -e "s|@INPUTLOCALE@|$(sed_esc "$INPUT_LOCALE")|g" \
        -e "s|@PARTID@|$WIN_PARTID|g" \
        -e "s|@INDEX@|$IMG_INDEX|g" \
        -e "s|@HOST@|$(sed_esc "$HOST_NAME")|g" \
        -e "s|@USER@|$(sed_esc "$USER_NAME")|g" \
        -e "s|@PASS@|$(sed_esc "$USER_PASS")|g" \
        -e "s|@TZ@|$(sed_esc "$TZ_NAME")|g" \
        -e "s|@KEY@|$(sed_esc "$PROD_KEY")|g" \
        -e 's|@BIOSMIGRATE@|'"$(sed_esc "$mig")"'|g' \
        "$WORK/unattend.tpl" > "$1"
    [ -s "$1" ] || die "generating the answer file failed"
}

# 注入 boot.wim 根（WinPE 读 X:\autounattend.xml）和 \drivers，只写 Boot Index 映像
inject_wim() { # $1=boot.wim $2=autounattend.xml
    chmod u+w "$1" 2>/dev/null || true
    n=$(wimlib-imagex info "$1" 2>/dev/null |
        awk -F': ' '/^Image Count:/{gsub(/ /,"",$2); print $2; exit}')
    case "${n:-}" in ''|*[!0-9]*) n=1 ;; esac
    bi=$(wimlib-imagex info "$1" 2>/dev/null |
        awk -F': ' '/^Boot Index:/{gsub(/ /,"",$2); print $2; exit}')
    case "${bi:-}" in ''|*[!0-9]*) bi=$n ;; esac

    # 目录必须存在，应答文件引用 X:\drivers
    drv="$MNT_SRC/.drv"
    rm -rf "$drv"; mkdir -p "$drv"
    printf 'wininst: place drivers here.\n' > "$drv/README.txt"
    if [ -n "$DRV_DIR" ]; then
        cp -a "$DRV_DIR/." "$drv/" || die "copying drivers from $DRV_DIR failed"
        log "drivers: $(find "$drv" -name '*.inf' | wc -l) INF from $DRV_DIR"
    fi

    log "injecting into boot.wim image $bi of $n"
    wimlib-imagex update "$1" "$bi" --command="add $2 /autounattend.xml" >/dev/null 2>&1 ||
        die "injecting the answer file into boot.wim failed"
    wimlib-imagex update "$1" "$bi" --command="add $drv /drivers" >/dev/null 2>&1 ||
        die "injecting drivers into boot.wim failed"
    rm -rf "$drv"

    wimlib-imagex dir "$1" "$bi" 2>/dev/null | grep -qi 'drivers' ||
        die "X:\\drivers is missing from boot.wim image $bi"
    wimlib-imagex dir "$1" "$bi" 2>/dev/null | grep -qi 'autounattend\.xml' ||
        die "autounattend.xml not found in boot.wim image $bi"
}

# ---------------------------------------------------------------- 引导

copy_verify() { # $1=src $2=dst
    cp -f "$1" "$2" || return 1
    if command -v cmp >/dev/null 2>&1; then
        cmp -s "$1" "$2" && return 0
        warn "content mismatch after copy: $2"
        return 1
    fi
    a=$(stat -c %s "$1" 2>/dev/null || echo -1)
    b=$(stat -c %s "$2" 2>/dev/null || echo -2)
    [ "$a" = "$b" ] || { warn "size mismatch after copy: $2"; return 1; }
}

setup_uefi() {
    case "$ARCH" in
        arm64) BOOT_FILE="efi/boot/bootaa64.efi" ;;
        *)     BOOT_FILE="efi/boot/bootx64.efi" ;;
    esac
    BOOT_NAME=$(basename "$BOOT_FILE" | tr 'a-z' 'A-Z')
    [ -f "$MNT_SRC/$BOOT_FILE" ] || die "extracted content lacks $BOOT_FILE"

    mkdir -p "$MNT_ESP/EFI/BOOT"
    copy_verify "$MNT_SRC/$BOOT_FILE" "$MNT_ESP/EFI/BOOT/$BOOT_NAME" || die "writing $BOOT_NAME failed"

    # BCD 固定引用 \boot\boot.sdi 与 \sources\boot.wim，而官方 ISO 只有 boot\boot.sdi
    sdi=""
    for c in sources/boot.sdi boot/boot.sdi; do
        [ -f "$MNT_SRC/$c" ] && { sdi="$MNT_SRC/$c"; break; }
    done
    [ -n "$sdi" ] || die "boot.sdi missing"
    mkdir -p "$MNT_ESP/boot" "$MNT_ESP/sources"
    copy_verify "$sdi" "$MNT_ESP/boot/boot.sdi" || die "writing boot/boot.sdi failed"
    copy_verify "$sdi" "$MNT_ESP/sources/boot.sdi" || die "writing sources/boot.sdi failed"

    # ESP 放得下就带 boot.wim，否则交给 winload 按 locate 语义去 SRC 找
    bw="$MNT_SRC/sources/boot.wim"
    [ -f "$bw" ] || die "extracted content lacks sources/boot.wim"
    bw_mib=$(( ($(stat -c %s "$bw") + 1048575) / 1048576 ))
    free_mib=$(df -Pm "$MNT_ESP" 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "${free_mib:-}" ] && [ "$free_mib" -gt $((bw_mib + 96)) ]; then
        copy_verify "$bw" "$MNT_ESP/sources/boot.wim" ||
            warn "boot.wim copy failed, winload will locate it on SRC"
    else
        warn "ESP has ${free_mib:-?}MiB free, boot.wim (${bw_mib}MiB) does not fit, winload will locate it on SRC"
    fi

    [ -d "$MNT_SRC/efi/microsoft/boot" ] || die "extracted content lacks efi/microsoft/boot"
    mkdir -p "$MNT_ESP/EFI/Microsoft"
    # ESP 是 FAT，没有 Unix 属主，用 cp -r 免得刷 can't preserve ownership
    cp -r "$MNT_SRC/efi/microsoft/boot" "$MNT_ESP/EFI/Microsoft/Boot" ||
        die "copying EFI/Microsoft/Boot failed"

    # 别往 \EFI\Boot 放 BCD：bootmgfw 优先读同目录，那是安装介质的 BCD，装完会重进 Setup

    sync
    if command -v efibootmgr >/dev/null 2>&1 && [ -d /sys/firmware/efi ]; then
        mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
        efibootmgr -c -p "$P_ESP" -L "Windows Setup" -l "\\EFI\\BOOT\\$BOOT_NAME" >/dev/null 2>&1 ||
            warn "writing the UEFI boot entry failed (the fallback path still boots)"
    fi
}

setup_bios() {
    for f in bootmgr boot/bcd boot/boot.sdi; do
        [ -f "$MNT_SRC/$f" ] || die "extracted content lacks $f"
    done
    # mkntfs 写的 VBR 不是 BOOTMGR 引导代码，必须用 GRUB 当跳板
    if ! command -v grub-install >/dev/null 2>&1 || [ ! -d /usr/lib/grub/i386-pc ]; then
        log "installing grub grub-bios"
        apk_add grub grub-bios || apk_add grub || die "cannot install grub"
    fi
    grub-install --target=i386-pc \
        --boot-directory="$MNT_SRC/boot" \
        --recheck \
        --modules="ntfs part_msdos search_label ntldr" \
        "$DISK" >/dev/null 2>&1 || die "grub-install failed"
    mkdir -p "$MNT_SRC/boot/grub"
    cat > "$MNT_SRC/boot/grub/grub.cfg" <<'EOF'
set timeout=3
set default=0
insmod part_msdos
insmod ntfs
insmod search_label
insmod ntldr

menuentry "Windows Setup" {
    search --no-floppy --label SRC --set=root
    ntldr /bootmgr
}

menuentry "Reboot" {
    reboot
}
EOF
}

# ---------------------------------------------------------------- 版本挑选

list_images() { # $1=install.wim|esd → "index|name"
    wimlib-imagex info "$1" 2>/dev/null | awk '
        /^Index: /{i=$2}
        /^Name: /{n=$0; sub(/^Name:[ ]+/,"",n); sub(/[ ]+$/,"",n);
                  if(i!=""){print i"|"n; i=""}}'
}

# 取 wimlib info 的行首字段，英文且大小写不敏感
img_field() { # $1=wim $2=index $3=字段名
    wimlib-imagex info "$1" "$2" 2>/dev/null |
        awk -v k="$3" '{ l=tolower($0); if (index(l, tolower(k) ":")==1) { sub(/^[^:]*:[ ]*/,""); print; exit } }'
}

# 1 vCPU 过不了 Client 核数检查，LabConfig 又没有对应键（rufus#1990），只能改元数据标成 Server
relax_cpu_check() { # $1=install.wim|esd
    cores=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo)
    [ "${cores:-1}" -le 1 ] || return 0
    build=$(img_field "$1" "$IMG_INDEX" 'Build')
    [ "${build:-0}" -ge 22000 ] 2>/dev/null || return 0
    itype=$(img_field "$1" "$IMG_INDEX" 'Installation type')
    [ "$(printf '%s' "${itype:-}" | tr 'A-Z' 'a-z')" = client ] || return 0
    wimlib-imagex update "$1" "$IMG_INDEX" --image-property WINDOWS/INSTALLATIONTYPE=Server ||
        die "cannot relax the CPU check on $1"
    warn "1 vCPU: image metadata switched to Server so Setup skips the 2-core check"
    warn "        Win11 then runs unsupported, and later feature upgrades may judge it non-Client"
}

generic_key() { # 公开的 KMS 客户端安装密钥，只为跳过输入页
    l=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
    case "$l" in
        *"pro n"*|*"professional n"*)    printf '2B87N-8KFHP-DKV6R-Y2C8J-PKCKT' ;;
        *"pro for workstations"*)        printf 'NRG8B-VKK3Q-CXVCJ-9G2XF-6Q84J' ;;
        *"pro education"*|*专业教育版*)  printf '6TP4R-GNPTD-KYYHQ-7B7DP-J447Y' ;;
        *enterprise*|*企业版*)           printf 'NPPR9-FWDCX-D2C8J-H872K-2YT43' ;;
        *education*|*教育版*)            printf 'NW6C2-QMPVW-D7KKK-3GKT6-VCFB2' ;;
        *home*|*家庭*)                   printf 'TX9XD-98N7V-6WMQ6-BX7FG-H8Q99' ;;
        *pro*|*专业版*)                  printf 'W269N-WFGWX-YVC9B-4J6C9-T83GX' ;;
        *)                              printf '' ;;
    esac
}

choose_image() { # $1=install.wim|esd
    list=$(list_images "$1")
    if [ -z "$list" ]; then
        [ "$IMG_INDEX" -gt 0 ] || die "cannot read the image list, use --index"
        IMG_NAME=$(printf 'index-%s' "$IMG_INDEX")
        return 0
    fi

    if [ "$IMG_INDEX" -gt 0 ]; then
        IMG_NAME=$(printf '%s\n' "$list" | awk -F'|' -v n="$IMG_INDEX" '$1==n{print $2; exit}')
        [ -n "$IMG_NAME" ] || { printf '%s\n' "$list" >&2; die "--index $IMG_INDEX is not in the list above"; }
        return 0
    fi

    picked=$(printf '%s\n' "$list" | awk -F'|' '
        {
            l = tolower($2); s = 0;
            if (l ~ /pro[ ]?n$/ || l ~ /professional n$/) s = 1;
            else if (l ~ /pro education/ || l ~ /pro for workstations/) s = 2;
            else if (l ~ /pro$/ || l ~ /professional$/ || $2 ~ /专业版/) s = 3;
            if (s > best) { best = s; bi = $1; bn = $2 }
        }
        END { if (bi != "") print bi "|" bn }')
    [ -n "$picked" ] || { printf '%s\n' "$list" >&2; die "no Pro image found, use --index"; }
    IMG_INDEX=${picked%%|*}
    IMG_NAME=${picked#*|}
}

# ================================================================ 主流程

printf '\033[1m %s - Alpine one-shot Windows unattended install media\033[0m\n' "$PROG"

step 1 "environment"
[ "$(uname -s)" = Linux ] || die "runs on Linux / Alpine only"
[ "$(id -u)" = 0 ] || die "root required (partitioning and mounting)"
ensure_kmods || warn "could not restore kernel modules, check modloop= in iPXE if udf/vfat is missing below"
# 存储栈：hv_storvsc 只提供 Hyper-V 的 SCSI 传输层，盘要绑成块设备还得靠 sd_mod，
# 缺 sd_mod 时 dmesg 只到 "scsi 0:0:0:0"，没有 "[sda] Attached SCSI disk"
module_load sd_mod sr_mod ahci nvme hv_storvsc virtio_blk virtio_scsi
module_load udf loop ntfs3 fuse vfat

have_fs udf  || die "kernel has no udf module ($(uname -r)), cannot mount the Windows ISO"
have_fs vfat || die "kernel has no vfat module, cannot write the ESP"

if [ -n "$BOOT_MODE" ]; then
    [ "$BOOT_MODE" = uefi ] && UEFI=1 || UEFI=0
elif [ -d /sys/firmware/efi ]; then
    UEFI=1
else
    UEFI=0
fi
log "firmware $([ "$UEFI" = 1 ] && echo UEFI || echo BIOS)"

choose_disk
plan_layout

if [ "$PLAN_ONLY" = 1 ]; then
    ok "plan only, disk untouched"
    exit 0
fi

ctrl=$(disk_controller)
if [ -n "$ctrl" ]; then
    if [ -z "$DRV_DIR" ]; then
        die "target disk is behind $ctrl, which the Windows image has no driver for; rerun with --drivers DIR (disk untouched)"
    fi
    log "storage controller: $ctrl (drivers supplied)"
fi

ensure_tools

# ---- 镜像来源：可能失败的都放在擦盘之前
iso_dest="$MNT_SRC/${EDITION}_${ARCH}_${LANG_CODE}.iso"
link=""
if [ -n "$ISO" ]; then
    [ -e "$ISO" ] || die "local ISO not found: $ISO (disk untouched)"
    iso_path="$ISO"; iso_kind=local
    ok "using local image $ISO"
elif [ -n "$ISO_URL" ]; then
    iso_kind=url; link="$ISO_URL"
    ok "using direct link $link"
else
    iso_kind=ms
    log "resolving a direct link ($EDITION / $ARCH / $LANG_CODE)"
    # 不能用 link=$(resolve_link)：命令替换会让函数跑在子 shell 里，
    # 它设置的 $link 传不回来，且函数内的 die 也拦不住主流程。
    resolve_link
    [ -n "$link" ] || die "cannot resolve a direct link (retry later, or use --iso)"
    ok "link $(printf %s "$link" | cut -c1-100)..."
fi

step 2 "partition table"
unmount_all "$MNT_ISO" "$MNT_ESP" "$MNT_SRC"
wipe_disk
write_table
reread_table
sync
ok "partitions created"

step 3 "format"
format_parts
mount_ntfs "$SRC_DEV" "$MNT_SRC" || die "mounting SRC failed"
if [ "$UEFI" = 1 ]; then
    mount_fat "$ESP_DEV" "$MNT_ESP" || die "mounting the ESP failed"
fi
ok "mount points ready"

step 4 "install image"
if [ "$iso_kind" = local ]; then
    iso_path="$ISO"
else
    iso_path="$iso_dest"
    log "downloading to $iso_path"
    fetch_iso "$link" "$iso_path" || die "download failed"
    if [ -n "${iso_sha256:-}" ]; then
        log "verifying sha256"
        printf '%s  %s\n' "$iso_sha256" "$iso_path" | sha256sum -c - >/dev/null 2>&1 ||
            die "sha256 mismatch: $iso_path is truncated or not the expected image"
        ok "sha256 verified"
    fi
fi

iso_bytes=$(stat -c %s "$iso_path" 2>/dev/null || echo 0)
[ "${iso_bytes:-0}" -gt 0 ] || iso_bytes=$(blockdev --getsize64 "$iso_path" 2>/dev/null || echo 0)
[ "${iso_bytes:-0}" -gt 0 ] || die "cannot read the ISO size: $iso_path"
ok "ISO $(human "$iso_bytes")"

free_src=$(df -Pm "$MNT_SRC" | awk 'NR==2{print $4}')
need_mib=$((iso_bytes / 1048576 / 2 + 4096))
if [ -n "${free_src:-}" ] && [ "$free_src" -lt "$need_mib" ]; then
    die "only ${free_src}MiB left on SRC, may be too small for $(human "$iso_bytes") (raise --src)"
fi

step 5 "extract"
mount_iso "$iso_path" "$MNT_ISO" || die "mounting the ISO failed (udf / loop missing?)"
for f in setup.exe sources/boot.wim; do
    [ -f "$MNT_ISO/$f" ] || die "ISO lacks $f, not Windows install media"
done
[ -f "$MNT_ISO/sources/install.wim" ] || [ -f "$MNT_ISO/sources/install.esd" ] ||
    die "ISO lacks sources/install.wim(esd)"

# 下载的 ISO 就落在 SRC 里，复制时得跳过它自己
ISO_EXCLUDE=""
case "$iso_path" in "$MNT_SRC"/*) ISO_EXCLUDE=$(basename "$iso_path") ;; esac

t0=$(date +%s)
log "copying $(du -sm "$MNT_ISO" 2>/dev/null | awk '{print $1}')MiB..."
(
    set -o pipefail 2>/dev/null || true   # busybox 没编 pipefail 时只看后一段
    if [ -n "$ISO_EXCLUDE" ]; then
        tar -C "$MNT_ISO" -cf - --exclude="$ISO_EXCLUDE" .
    else
        tar -C "$MNT_ISO" -cf - .
    fi | tar -C "$MNT_SRC" -xf -
) || die "extraction failed"
ok "extracted in $(( $(date +%s) - t0 ))s"

unmount_all "$MNT_ISO"
if [ "$KEEP_ISO" = 0 ]; then
    case "$iso_path" in "$MNT_SRC"/*) rm -f "$iso_path" ;; esac
fi
sync

step 6 "boot files"
install_img=""
for n in install.wim install.esd; do
    if [ -f "$MNT_SRC/sources/$n" ]; then install_img="$MNT_SRC/sources/$n"; break; fi
done
[ -n "$install_img" ] || die "install.wim / install.esd not found"

choose_image "$install_img"
relax_cpu_check "$install_img"
[ -n "${PROD_KEY:-}" ] || PROD_KEY=$(generic_key "$IMG_NAME")
[ -n "${PROD_KEY:-}" ] || die "cannot infer a product key for $IMG_NAME, use --key"
ok "edition [$IMG_INDEX] $IMG_NAME"

render_unattend "$WORK/autounattend.xml"
cp -f "$WORK/autounattend.xml" "$MNT_SRC/autounattend.xml"    # 盘上留一份兜底
inject_wim "$MNT_SRC/sources/boot.wim" "$WORK/autounattend.xml"

if [ "$UEFI" = 1 ]; then
    setup_uefi
    ok "UEFI boot ready (ESP -> $BOOT_NAME)"
else
    setup_bios
    ok "BIOS boot ready (GRUB -> bootmgr)"
fi

unmount_all "$MNT_ESP" "$MNT_SRC"
sync

printf '\n\033[1;32m install media ready\033[0m\n'
printf '  Disk    : %s\n' "$DISK"
printf '  Boot    : %s\n' "$([ "$UEFI" = 1 ] && echo "UEFI (ESP → $BOOT_NAME)" || echo "BIOS (GRUB → bootmgr)")"
printf '  System  : %s\n' "$WIN_DEV"
printf '  Source  : %s (%sG, removable after setup)\n' "$SRC_DEV" "$SRC_GB"
printf '  Edition : [%s] %s\n' "$IMG_INDEX" "$IMG_NAME"
printf '  Account : %s / %s @ %s\n' "$USER_NAME" "$USER_PASS" "$HOST_NAME"
if [ -n "$DRV_DIR" ]; then
    printf '  Drivers : %s → X:\\drivers\n' "$DRV_DIR"
fi
printf '\n'

if [ "$NO_REBOOT" = 1 ]; then
    ok "not rebooting (--no-reboot)"
    exit 0
fi
log "rebooting in 5 seconds..."
sleep 5
trap - EXIT INT TERM
sync
reboot || reboot -f
