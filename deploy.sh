#!/usr/bin/env bash
set -Eeuo pipefail

#############################################
#  Hammerspace Autodeployment Script        #
#  for KVM-based cluster deployment         #
#                                           #
#  Original concept: Heiko Wüst             #
#  AI-assisted automation: ChatGPT (OpenAI) #
#  and Claude (Anthropic)                   #
#############################################

SCRIPT_VERSION="2026-12-18.7"

#############################################
#                 CONFIG
#############################################

# Defaults, relative to the script directory. Override with --config / --image.
INSTALLERSOURCE=""        # --config FILE (required), e.g. examples/installer-standalone.yaml
HSIMAGE="hammerspace-5.3.1-1242.qcow2"
CONFIG_DRIVE_IMAGE="config-drive.img"
MOUNT_POINT="/mnt/configdrive"

# Platform: libvirt (virt-install/virsh) or proxmox (qm/pvesm). Default: proxmox if qm exists.
PLATFORM=""               # --platform libvirt|proxmox

KVMBRIDGE="bridge"
LINUXBRIDGE="br0"

# Proxmox VE: the base image is imported once into a template VM, every node is a linked
# clone of it (ZFS/LVM-thin/qcow2 snapshot). Config drive and installer.yaml stay in the
# node directory next to the script; root and data disk live on PVE_STORAGE.
PVE_STORAGE="local-zfs"
PVE_BRIDGE="vmbr0"
PVE_TEMPLATE_VMID=9000    # first VMID tried for the template
PVE_VMID_START=9101       # first VMID tried for the nodes
PVE_TAG="hs-autodeploy"   # set on every VM this script creates (--cleanup without --config)

ANVIL_VM_VCPUS=8
ANVIL_VM_MEMORY=16384
ANVIL_VM_DISK_DATA_SIZE=100

DSX_VM_VCPUS=4
DSX_VM_MEMORY=8192
DSX_VM_DISK_DATA_SIZE=50

VM_OS_VARIANT="centos8"
VM_IMPORT="--import"
VM_VNC_LISTEN="0.0.0.0"
VM_CONSOLE="pty,target_type=serial"
VM_VIDEO="virtio"

# Firmware: bios (default) or uefi (--uefi). UEFI runs without Secure Boot:
# the Hammerspace kernel is not signed with a key the firmware knows.
# Hammerspace 5.3.1-1242: EFI/rocky/grubenv in the image lacks the options below (present
# in /boot/grub2/grubenv for BIOS), so the NIC is not eth0 and the installer fails.
# With --uefi the script adds them to the grubenv in each node's overlay (base image untouched).
# No-op once an image already has net.ifnames=0 there. UEFI_GRUBENV_FIX=false turns it off.
BOOT_MODE="bios"
UEFI_GRUBENV_FIX=true
UEFI_GRUBENV_OPTS="net.ifnames=0 biosdevname=0 console=ttyS0,115200n8"
VM_BOOT_UEFI="uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=no"

# VNC password: empty = cluster.password from the installer YAML, "none" = no password.
# VNC only uses the first 8 characters.
VNC_PASSWORD=""

# Verify (--verify / --wait): login against the management API of the cluster VIP
# (cluster.metadata.ips) or, without a VIP, the Anvil node IP.
# "EULA not accepted" counts as up: the API runs and the password was accepted.
VERIFY_USER="admin"
VERIFY_PORT=8443
VERIFY_TIMEOUT=2700     # seconds --wait waits for the cluster
VERIFY_INTERVAL=30      # seconds between checks

#############################################
#              LOGGING / ERROR
#############################################

log()  { echo "[INFO] $*"; }
warn() { echo "[WARN] $*" >&2; }
err()  { echo "[ERROR] $*" >&2; }

log_cmd() {
    "$@" 2>&1 | while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        log "$line"
    done
}

# Proxmox commands: no "transferred x of y" progress lines, each repeated line (e.g. kvm CPUID
# warnings, one per vCPU) only once. Failures still count (pipefail).
pve_cmd() {
    "$@" 2>&1 | awk '!/^transferred / && NF && !seen[$0]++ {print "[INFO] " $0; fflush()}'
}

CD_MOUNTED=false
NODES_ALL_ONLINE=false

release_config_drive() {
    if [[ "$CD_MOUNTED" == "true" ]]; then
        umount "$MOUNT_POINT" 2>/dev/null || umount -l "$MOUNT_POINT" 2>/dev/null \
            || warn "Could not unmount $MOUNT_POINT"
        CD_MOUNTED=false
    fi
}

on_exit() {
    local rc=$?
    release_config_drive
    [[ -n "${GRUBENV_TMP:-}" && -d "$GRUBENV_TMP" ]] && rm -rf -- "$GRUBENV_TMP"
    exit "$rc"
}

trap on_exit EXIT
trap 'err "Command failed (line $LINENO): $BASH_COMMAND"' ERR

#############################################
#              ARGUMENTS
#############################################

show_help() {
    cat <<EOF
deploy.sh $SCRIPT_VERSION

Usage: ./deploy.sh --config FILE [OPTIONS]     (run as root)

Options:
  --config FILE         Installer YAML (required, except for --cleanup and --help);
                        copied to every node as installer.yaml on its config drive
  --image FILE          Hammerspace qcow2 base image (default: $HSIMAGE next to the script)
  --platform P          libvirt or proxmox (default: proxmox if 'qm' exists, else libvirt)
  --vnc-password PW     VNC password (default: cluster.password from the YAML, 'none' = no password;
                        libvirt only, on Proxmox use the console in the web UI)
  --uefi                Boot the VMs with UEFI firmware (OVMF, without Secure Boot).
                        Adds net.ifnames=0 biosdevname=0 console=ttyS0 to the EFI grubenv in each
                        overlay if the image lacks it (5.3.1-1242), otherwise the NIC is not eth0.
  --force               Skip all interactive prompts (non-interactive mode)
  --check               Only run the checks (KVM, STP, firewall, DNS) and exit
  --verify              Only check whether the deployed Hammerspace is up (API login) and exit
  --wait                Wait up to $((VERIFY_TIMEOUT / 60)) min until Hammerspace is up: after a deployment,
                        or together with --verify. When Hammerspace is up, --verify and --wait
                        detach and delete the config drives of all finished nodes (live, no reboot)
  --remove-config-drives Only detach and delete the config drives of finished nodes, no login
                        (Anvil: API answers, Secondary: cluster VIP answers, DSX: NFS); --wait: wait
  --cleanup             Remove Hammerspace VMs, node directories and libvirt pools (shows
                        everything and asks first). With --config: only the nodes of that
                        YAML; without: everything deployed below the script directory
  --help                Show this help message and exit

libvirt: the node disks are qcow2 overlays on the base image: keep the base image unchanged
and in place as long as a VM deployed from it exists.
Proxmox: the base image is imported once into a template VM (hs-tmpl-<image>, VMID from
$PVE_TEMPLATE_VMID) on $PVE_STORAGE; nodes are linked clones (VMIDs from $PVE_VMID_START) on $PVE_BRIDGE.
--cleanup keeps the template; remove it with 'qm destroy <VMID>' once no clone is left.
EOF
    exit 0
}

parse_args() {
    FORCE=false
    CLEANUP_ONLY=false
    CHECK_ONLY=false
    VERIFY_ONLY=false
    WAIT=false
    REMOVE_CD_ONLY=false
    CONFIG_SET=false
    IMAGE_SET=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --help|-h)       show_help ;;
            --force)         FORCE=true ;;
            --cleanup)       CLEANUP_ONLY=true ;;
            --check)         CHECK_ONLY=true ;;
            --uefi)          BOOT_MODE="uefi" ;;
            --verify)        VERIFY_ONLY=true ;;
            --wait)          WAIT=true ;;
            --remove-config-drives) REMOVE_CD_ONLY=true ;;
            --config)        [[ $# -ge 2 ]] || { err "--config needs a file"; exit 1; }
                             INSTALLERSOURCE="$2"; CONFIG_SET=true; shift ;;
            --config=*)      INSTALLERSOURCE="${1#*=}"; CONFIG_SET=true ;;
            --image)         [[ $# -ge 2 ]] || { err "--image needs a file"; exit 1; }
                             HSIMAGE="$2"; IMAGE_SET=true; shift ;;
            --image=*)       HSIMAGE="${1#*=}"; IMAGE_SET=true ;;
            --platform)      [[ $# -ge 2 ]] || { err "--platform needs libvirt or proxmox"; exit 1; }
                             PLATFORM="$2"; shift ;;
            --platform=*)    PLATFORM="${1#*=}" ;;
            --vnc-password)  [[ $# -ge 2 ]] || { err "--vnc-password needs a value"; exit 1; }
                             VNC_PASSWORD="$2"; shift ;;
            --vnc-password=*) VNC_PASSWORD="${1#*=}" ;;
            *) err "Unknown option: $1 (see --help)"; exit 1 ;;
        esac
        shift
    done
}

resolve_paths() {
    BASEDIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
    # Paths given on the command line are relative to the current directory,
    # the defaults are relative to the script directory.
    [[ "$CONFIG_SET" == "true" ]] && INSTALLERSOURCE="$(realpath -m -- "$INSTALLERSOURCE")"
    if [[ "$IMAGE_SET" == "true" ]]; then HSIMAGE="$(realpath -m -- "$HSIMAGE")"
    else HSIMAGE="$BASEDIR/$HSIMAGE"; fi
    ROOT_DISK="$(basename "$HSIMAGE" .qcow2).overlay.qcow2"
    cd "$BASEDIR"
}

select_platform() {
    if [[ -z "$PLATFORM" ]]; then
        if command -v qm >/dev/null 2>&1; then PLATFORM=proxmox; else PLATFORM=libvirt; fi
    fi
    case "$PLATFORM" in
        libvirt|proxmox) ;;
        *) err "Unknown platform '$PLATFORM' (libvirt or proxmox)"; exit 1 ;;
    esac
}

is_pve() { [[ "$PLATFORM" == "proxmox" ]]; }

#############################################
#              YAML HELPERS
#############################################

node_ids()      { yq '.nodes | keys | .[]' "$INSTALLERSOURCE"; }
node_hostname() { yq ".nodes.\"$1\".hostname" "$INSTALLERSOURCE"; }
node_ip()       { yq ".nodes.\"$1\".networks[].ips[0] // \"\"" "$INSTALLERSOURCE" | sed -n '1p' | cut -d/ -f1; }
node_dir()      { echo "$BASEDIR/$1"; }

# VMID of the Proxmox VM named $1 (empty if none)
pve_vmid() { qm list 2>/dev/null | awk -v n="$1" 'NR > 1 && $2 == n {print $1; exit}'; }

vm_exists() {
    if is_pve; then [[ -n "$(pve_vmid "$1")" ]]
    else virsh dominfo "$1" >/dev/null 2>&1; fi
}

#############################################
#              CORE CHECKS
#############################################

check_pve() {
    log "Checking Proxmox VE environment..."
    local tool
    for tool in qm pvesm pvesh qemu-img mkfs.vfat; do
        command -v "$tool" >/dev/null 2>&1 || { err "$tool not found"; exit 1; }
    done
    log "$(pveversion 2>/dev/null || echo "pveversion unknown")"
    [[ -e /dev/kvm ]] || { err "/dev/kvm missing – enable (nested) hardware virtualization"; exit 1; }
    ip link show "$PVE_BRIDGE" >/dev/null 2>&1 || { err "Bridge '$PVE_BRIDGE' not found (PVE_BRIDGE)"; exit 1; }
    local st
    st=$(pvesm status --storage "$PVE_STORAGE" 2>/dev/null | awk 'NR == 2 {print $2, $3, int($6 / 1048576) " GiB free"}')
    [[ -n "$st" ]] || { err "Storage '$PVE_STORAGE' not found (PVE_STORAGE, see pvesm status)"; exit 1; }
    [[ "$st" == *" active "* ]] || { err "Storage '$PVE_STORAGE' not active: $st"; exit 1; }
    log "Storage $PVE_STORAGE: $st"
    log "Bridge: $PVE_BRIDGE"
    log "Proxmox environment check passed"
}

check_kvm() {
    if is_pve; then check_pve; return; fi
    log "Checking KVM environment..."
    command -v virt-install >/dev/null 2>&1 || { err "virt-install not found"; exit 1; }
    grep -q '^kvm ' /proc/modules || { err "KVM module not loaded"; exit 1; }

    local cpuinfo
    cpuinfo=$(lscpu)
    if grep -iq 'GenuineIntel' <<<"$cpuinfo"; then
        grep -q '^kvm_intel ' /proc/modules || { err "kvm_intel not loaded"; exit 1; }
    elif grep -iq 'AuthenticAMD' <<<"$cpuinfo"; then
        grep -q '^kvm_amd ' /proc/modules || { err "kvm_amd not loaded"; exit 1; }
    fi

    ip link show "$LINUXBRIDGE" >/dev/null 2>&1 || { err "Bridge '$LINUXBRIDGE' not found"; exit 1; }

    if virsh net-info "$KVMBRIDGE" >/dev/null 2>&1; then
        log "Found Bridge: $KVMBRIDGE"
        virsh net-info "$KVMBRIDGE" | while IFS= read -r l; do log "$l"; done
    elif [[ "$CHECK_ONLY" == "true" ]]; then
        warn "KVM network '$KVMBRIDGE' does not exist yet (the deployment creates it)"
    else
        log "Creating KVM network '$KVMBRIDGE' linked to '$LINUXBRIDGE'..."
        local tmp_xml
        tmp_xml=$(mktemp)
        cat >"$tmp_xml" <<EOF
<network>
  <name>$KVMBRIDGE</name>
  <forward mode='bridge'/>
  <bridge name='$LINUXBRIDGE'/>
</network>
EOF
        log_cmd virsh net-define "$tmp_xml"
        log_cmd virsh net-autostart "$KVMBRIDGE"
        log_cmd virsh net-start "$KVMBRIDGE"
        rm -f "$tmp_xml"
    fi
    log "KVM environment check passed"
}

check_stp_settings() {
    local bridge=$LINUXBRIDGE
    is_pve && bridge=$PVE_BRIDGE
    log "Checking STP settings on '$bridge'..."
    local stp_status="unknown" port_type="unknown"
    if is_pve && [[ -f /etc/network/interfaces ]]; then
        stp_status=$(awk -v b="$bridge" '$1 == "iface" {f = ($2 == b)} f && $1 == "bridge-stp" {print $2}' \
            /etc/network/interfaces)
        port_type="(ifupdown)"
    elif command -v nmcli >/dev/null 2>&1; then
        stp_status=$(nmcli -t -f bridge.stp connection show "$LINUXBRIDGE" 2>/dev/null | cut -d: -f2 || true)
        port_type=$(nmcli -t -f bridge.port-type connection show "$LINUXBRIDGE" 2>/dev/null | cut -d: -f2 || true)
    elif command -v netplan >/dev/null 2>&1; then
        stp_status=$(grep -E "stp:" /etc/netplan/* 2>/dev/null | awk '{print $2}' | tr -d '"' || true)
        port_type="(netplan)"
    fi
    log "bridge.stp: ${stp_status:-unknown}, port-type: ${port_type:-unknown}"

    if [[ "$stp_status" =~ ^(yes|true|on)$ ]]; then
        warn "STP is enabled – may delay VM networking."
        if [[ "$FORCE" == "true" || "$CHECK_ONLY" == "true" ]]; then
            log "Continuing."
            return
        fi
        read -rp "[PROMPT] Continue anyway? (y/N): " ans
        [[ "$ans" =~ ^[Yy]$ ]] || { err "Aborted due to STP setting"; exit 1; }
    fi
}

check_firewall() {
    if is_pve; then
        log "Proxmox firewall: $(pve-firewall status 2>/dev/null || echo unknown)"
        return
    fi
    if ! command -v firewall-cmd >/dev/null 2>&1; then
        log "firewalld not installed."
        return
    fi
    if ! systemctl is-active --quiet firewalld; then
        log "firewalld inactive."
        return
    fi
    log "Host firewall configuration:"
    firewall-cmd --list-all | while IFS= read -r l; do log "$l"; done
}

# Compares hostname/IP from the YAML with DNS (A and PTR). Information only, never aborts.
check_dns() {
    log "Checking DNS for the nodes in $(basename "$INSTALLERSOURCE") (information only)..."
    if ! command -v dig >/dev/null 2>&1; then
        warn "dig not found (package bind-utils / dnsutils) – DNS check skipped"
        return 0
    fi
    local domain nid host ip fqdn a ptr findings=0 ok
    domain=$(yq '.cluster.domainname // ""' "$INSTALLERSOURCE")
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        host=$(node_hostname "$nid")
        ip=$(node_ip "$nid")
        fqdn="${host}${domain:+.$domain}"
        if [[ -z "$ip" ]]; then
            warn "  $fqdn: no static IP in the YAML – DNS check skipped"
            continue
        fi
        a=$(dig +short +time=2 +tries=1 A "$fqdn" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' | paste -sd, - || true)
        ptr=$(dig +short +time=2 +tries=1 -x "$ip" 2>/dev/null | sed 's/\.$//' | paste -sd, - || true)
        ok=true
        if [[ -z "$a" ]]; then
            warn "  $fqdn: no A record (YAML: $ip)"; ok=false
        elif [[ ",$a," != *",$ip,"* ]]; then
            warn "  $fqdn: A record is $a, YAML has $ip"; ok=false
        fi
        if [[ -z "$ptr" ]]; then
            warn "  $ip: no PTR record (expected $fqdn)"; ok=false
        elif [[ ",${ptr,,}," != *",${fqdn,,},"* ]]; then
            warn "  $ip: PTR is $ptr, expected $fqdn"; ok=false
        fi
        if ! vm_exists "$host" && ping -c1 -W1 "$ip" >/dev/null 2>&1; then
            warn "  $ip answers ping, but VM $host does not exist – address may be in use"; ok=false
        fi
        if [[ "$ok" == "true" ]]; then
            log "  OK  $fqdn  A=$a  PTR=$ptr"
        else
            findings=$((findings + 1))
        fi
    done
    local cip
    while IFS= read -r cip; do
        [[ -z "$cip" ]] && continue
        cip=${cip%%/*}
        ptr=$(dig +short +time=2 +tries=1 -x "$cip" 2>/dev/null | sed 's/\.$//' | paste -sd, - || true)
        log "  cluster IP $cip  PTR=${ptr:-none}"
    done < <(yq '.cluster.metadata.ips // [] | .[]' "$INSTALLERSOURCE")
    if [[ $findings -gt 0 ]]; then
        warn "DNS check: $findings node(s) with findings – continuing anyway"
    else
        log "DNS check passed"
    fi
}

#############################################
#             YQ / SNAP SUPPORT
#############################################

# deploy.sh needs mikefarah/yq v4. Debian/Ubuntu's "yq" package is a different tool
# (Python jq wrapper) with another syntax, so it is never installed from apt.
check_install_yq() {
    local ver
    if ! command -v yq >/dev/null 2>&1; then
        if command -v dnf >/dev/null 2>&1; then
            log "Installing yq..."
            log_cmd dnf install -y yq
        fi
    fi
    if ! command -v yq >/dev/null 2>&1; then
        err "yq (https://github.com/mikefarah/yq, v4) is missing. Install it, e.g.:"
        err "  curl -fsSLo /usr/local/bin/yq https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64"
        err "  chmod 755 /usr/local/bin/yq"
        err "(not 'apt install yq': that package is a different tool)"
        exit 1
    fi
    ver=$(yq --version 2>&1 || true)
    if [[ "$ver" != *mikefarah* ]]; then
        err "yq found, but not mikefarah/yq v4: ${ver%%$'\n'*}"
        err "Install https://github.com/mikefarah/yq (e.g. to /usr/local/bin/yq, ahead of $(command -v yq) in PATH)"
        exit 1
    fi
    log "yq: ${ver##* }"
}

fix_yq_snap_access() {
    local yq_path
    yq_path=$(readlink -f "$(command -v yq)" 2>/dev/null || true)
    if [[ "$yq_path" == *"/snap/"*  && -n "$INSTALLERSOURCE" ]]; then
        warn "Snap-based yq detected – limited access outside /mnt and /media."
        local SNAP_LINK_DIR="/var/snap/yq-access"
        mkdir -p "$SNAP_LINK_DIR"
        local TARGET_LINK="$SNAP_LINK_DIR/installer.yaml"
        ln -sf "$(realpath "$INSTALLERSOURCE")" "$TARGET_LINK"
        log "Created symlink $TARGET_LINK -> $INSTALLERSOURCE"
        INSTALLERSOURCE="$TARGET_LINK"
    fi
}

#############################################
#                 CLEANUP
#############################################

pool_path() { virsh pool-dumpxml "$1" 2>/dev/null | sed -n 's:.*<path>\(.*\)</path>.*:\1:p' | sed -n '1p'; }

add_unique() {  # add_unique ARRAYNAME VALUE
    local -n arr=$1
    local v
    for v in "${arr[@]}"; do [[ "$v" == "$2" ]] && return 0; done
    arr+=("$2")
}

# $1 = config: only the nodes of the installer YAML
#      all:    additionally every VM with a disk below BASEDIR, every node directory
#              and every libvirt pool below BASEDIR (also orphaned ones)
collect_cleanup_targets() {
    local mode=$1 h d dir p path disk id
    CL_DOMS=(); CL_DIRS=(); CL_POOLS=(); CL_TEMPLATES=()

    if [[ -f "$INSTALLERSOURCE" ]]; then
        mapfile -t NODE_IDS < <(node_ids)
        for h in "${NODE_IDS[@]}"; do
            h=$(node_hostname "$h")
            [[ -z "$h" || "$h" == "null" ]] && continue
            vm_exists "$h" && add_unique CL_DOMS "$h"
            [[ -d "$(node_dir "$h")" ]] && add_unique CL_DIRS "$(node_dir "$h")"
        done
    fi

    if is_pve; then
        # all: every VM tagged PVE_TAG (templates are kept) and every node directory
        if [[ "$mode" == "all" ]]; then
            while read -r id; do
                [[ -z "$id" ]] && continue
                local cfg
                cfg=$(qm config "$id" 2>/dev/null || true)
                [[ "$cfg" =~ (^|$'\n')tags:\ ([^$'\n']*) ]] || continue
                [[ ";${BASH_REMATCH[2]};" == *";$PVE_TAG;"* ]] || continue
                h=$(sed -n 's/^name: //p' <<< "$cfg")
                if [[ "$cfg" == *$'\ntemplate: 1'* ]]; then add_unique CL_TEMPLATES "$h ($id)"
                else add_unique CL_DOMS "$h"; fi
            done < <(qm list 2>/dev/null | awk 'NR > 1 {print $1}')
            for dir in "$BASEDIR"/*/; do
                dir=${dir%/}
                [[ -e "$dir/installer.yaml" || -e "$dir/$CONFIG_DRIVE_IMAGE" ]] && add_unique CL_DIRS "$dir"
            done
        fi
        return 0
    fi

    if [[ "$mode" == "all" ]]; then
        while IFS= read -r d; do
            [[ -z "$d" ]] && continue
            while IFS= read -r disk; do
                [[ "$disk" == "$BASEDIR"/* ]] && { add_unique CL_DOMS "$d"; break; }
            done < <(virsh domblklist "$d" --details 2>/dev/null | awk '$2=="disk"{print $4}')
        done < <(virsh list --all --name)

        for dir in "$BASEDIR"/*/; do
            dir=${dir%/}
            [[ -d "$dir" ]] || continue
            if [[ -e "$dir/installer.yaml" || -e "$dir/$CONFIG_DRIVE_IMAGE" || -e "$dir/data0.img" ]] \
               || compgen -G "$dir/*.qcow2" >/dev/null; then
                add_unique CL_DIRS "$dir"
            fi
        done
    fi

    while IFS= read -r p; do
        [[ -z "$p" ]] && continue
        path=$(pool_path "$p")
        path=${path%/}
        [[ -z "$path" ]] && continue
        for dir in "${CL_DIRS[@]}"; do
            [[ "$path" == "$dir" ]] && { add_unique CL_POOLS "$p"; continue 2; }
        done
        if [[ "$mode" == "all" && "$path" == "$BASEDIR"/* && ! -d "$path" ]]; then
            add_unique CL_POOLS "$p"
        fi
    done < <(virsh pool-list --all --name)
}

# $1 = config|all; sets CLEANUP_DECLINED=true if the user declines.
# Never call it as an if/|| condition: bash disables set -e there and errors would pass.
run_cleanup() {
    local mode=$1 d p dir f stale_mount=false
    CLEANUP_DECLINED=false
    collect_cleanup_targets "$mode"
    mountpoint -q "$MOUNT_POINT" 2>/dev/null && stale_mount=true

    if [[ ${#CL_DOMS[@]} -eq 0 && ${#CL_POOLS[@]} -eq 0 && ${#CL_DIRS[@]} -eq 0 && "$stale_mount" == "false" ]]; then
        log "Nothing to clean up."
        return 0
    fi

    log "The following will be removed:"
    if is_pve; then
        for d in "${CL_DOMS[@]}"; do
            local id
            id=$(pve_vmid "$d")
            log "  VM    $d (VMID $id, $(qm status "$id" 2>/dev/null | awk '{print $2}'), incl. its disks)"
        done
    else
        for d in "${CL_DOMS[@]}"; do log "  VM    $d ($(virsh domstate "$d" 2>/dev/null || echo unknown))"; done
    fi
    for p in "${CL_POOLS[@]}"; do log "  pool  $p ($(pool_path "$p"))"; done
    for dir in "${CL_DIRS[@]}"; do log "  dir   $dir ($(du -sh "$dir" 2>/dev/null | cut -f1))"; done
    [[ "$stale_mount" == "true" ]] && log "  mount $MOUNT_POINT (left over)"
    if [[ "$mode" == "all" ]]; then
        for f in "$BASEDIR"/*.qcow2; do
            [[ -f "$f" ]] && log "  keep  $(basename "$f") (base image)"
        done
        for f in "${CL_TEMPLATES[@]}"; do log "  keep  template $f (qm destroy <VMID> removes it)"; done
    fi

    local confirm
    if [[ "$FORCE" == "true" ]]; then confirm="y"
    else read -rp "[PROMPT] Remove all of this? (y/N): " confirm; fi
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        CLEANUP_DECLINED=true
        return 0
    fi

    if is_pve; then
        for d in "${CL_DOMS[@]}"; do
            local id
            id=$(pve_vmid "$d")
            [[ -z "$id" ]] && continue
            if [[ "$(qm status "$id" 2>/dev/null)" == *running* ]]; then
                log "Stopping $d ($id)..."
                log_cmd qm stop "$id"
            fi
            # --purge: also from backup jobs/HA; disks on PVE storage go with the VM.
            # The config drive (a plain file in the node directory) is removed with the directory.
            log_cmd qm destroy "$id" --purge 1 --destroy-unreferenced-disks 1
            log "Destroyed VM $d ($id)"
        done
        CL_DOMS=()
    fi
    for d in "${CL_DOMS[@]}"; do
        if [[ "$(virsh domstate "$d" 2>/dev/null)" == "running" ]]; then
            log "Destroying $d..."
            log_cmd virsh destroy "$d"
        fi
        # UEFI VMs have their own NVRAM file, which plain undefine refuses to leave behind
        # (no "virsh | grep -q": with pipefail an early grep exit makes the test fail)
        if [[ "$(virsh dumpxml "$d" 2>/dev/null)" == *"<nvram"* ]]; then
            log_cmd virsh undefine "$d" --nvram
        else
            log_cmd virsh undefine "$d"
        fi
    done
    for p in "${CL_POOLS[@]}"; do
        # active pools must be stopped before they can be undefined
        if [[ "$(virsh pool-info "$p" 2>/dev/null | awk '/^State:/{print $2}')" == "running" ]]; then
            log_cmd virsh pool-destroy "$p"
        fi
        log_cmd virsh pool-undefine "$p"
    done
    for dir in "${CL_DIRS[@]}"; do
        [[ "$dir" == "$BASEDIR"/?* ]] || { warn "Skipping unexpected path $dir"; continue; }
        rm -rf -- "$dir" && log "Removed directory $dir"
    done
    if [[ "$stale_mount" == "true" ]]; then
        umount "$MOUNT_POINT" && log "Unmounted $MOUNT_POINT"
    fi
    return 0
}

#############################################
#                DEPLOYMENT
#############################################

deploy_configs() {
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        HOSTNAME=$(node_hostname "$nid")
        mkdir -p "$(node_dir "$HOSTNAME")"
        cp "$INSTALLERSOURCE" "$(node_dir "$HOSTNAME")/installer.yaml"
        yq -i ".node_index = \"$nid\"" "$(node_dir "$HOSTNAME")/installer.yaml"
        chmod 600 "$(node_dir "$HOSTNAME")/installer.yaml"   # contains cluster.password
        log "Prepared $(node_dir "$HOSTNAME")/installer.yaml"
    done
}

# Proxmox: template VM with the imported base image (created once per image, then reused).
# Sets PVE_TEMPLATE_ID.
pve_free_vmid() {
    local id=$1
    while ! pvesh get /cluster/nextid --vmid "$id" >/dev/null 2>&1; do id=$((id + 1)); done
    echo "$id"
}

pve_ensure_template() {
    local name id b
    b=$(basename "$HSIMAGE" .qcow2)
    name="hs-tmpl-${b//[^A-Za-z0-9.-]/-}"
    id=$(pve_vmid "$name")
    if [[ -n "$id" ]]; then
        [[ "$(qm config "$id" 2>/dev/null)" == *$'\ntemplate: 1'* ]] \
            || { err "VM $name ($id) exists but is not a template – remove or rename it"; exit 1; }
        log "Using template $name (VMID $id)"
        PVE_TEMPLATE_ID=$id
        return 0
    fi
    id=$(pve_free_vmid "$PVE_TEMPLATE_VMID")
    log "Creating template $name (VMID $id): one-time import of $(basename "$HSIMAGE") to $PVE_STORAGE..."
    pve_cmd qm create "$id" --name "$name" --ostype l26 --machine q35 --memory 2048 \
        --virtio0 "$PVE_STORAGE:0,import-from=$HSIMAGE" --boot order=virtio0 \
        --tags "$PVE_TAG" --description "Hammerspace base image $HSIMAGE (imported by deploy.sh)"
    log_cmd qm template "$id"
    PVE_TEMPLATE_ID=$id
}

# Proxmox: one linked clone of the template per node (not started yet).
pve_create_root_disks() {
    local nid host id vol dev
    pve_ensure_template
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        host=$(node_hostname "$nid")
        id=$(pve_free_vmid "$PVE_VMID_START")
        log_cmd qm clone "$PVE_TEMPLATE_ID" "$id" --name "$host" --full 0
        log "Created $host (VMID $id, linked clone of template $PVE_TEMPLATE_ID)"
        if [[ "$BOOT_MODE" == "uefi" && "$UEFI_GRUBENV_FIX" == "true" ]]; then
            vol=$(qm config "$id" | sed -n 's/^virtio0: \([^,]*\).*/\1/p')
            dev=$(pvesm path "$vol")
            command -v udevadm >/dev/null 2>&1 && udevadm settle
            local fmt=raw
            [[ "$dev" == *.qcow2 ]] && fmt=qcow2
            fix_uefi_grubenv "$dev" "$fmt" "$host"
        fi
    done
}

# Each node gets a qcow2 overlay on the (unchanged, read-only used) base image.
create_root_disks() {
    if is_pve; then pve_create_root_disks; return; fi
    local fmt overlay
    fmt=$(qemu-img info "$HSIMAGE" | awk -F': ' '/^file format/{print $2; exit}')
    [[ "$fmt" == "qcow2" ]] || { err "$HSIMAGE is '$fmt', expected qcow2"; exit 1; }
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        HOSTNAME=$(node_hostname "$nid")
        overlay="$(node_dir "$HOSTNAME")/$ROOT_DISK"
        rm -f -- "$overlay"
        log_cmd qemu-img create -f qcow2 -F qcow2 -b "$HSIMAGE" "$overlay"
        log "Created $overlay (backing file $(basename "$HSIMAGE"))"
        if [[ "$BOOT_MODE" == "uefi" && "$UEFI_GRUBENV_FIX" == "true" ]]; then
            fix_uefi_grubenv "$overlay" qcow2 "$HOSTNAME"
        fi
    done
}

# Workaround for images whose EFI grubenv lacks UEFI_GRUBENV_OPTS (see CONFIG).
# Reads the EFI partition through the node's disk, replaces EFI/rocky/grubenv with mtools and
# writes only the changed 4 KiB blocks back (qemu-io). Base image / template untouched.
# $1 = node disk (qcow2 overlay, or the clone's zvol/LV/file on Proxmox), $2 = qcow2|raw, $3 = node
fix_uefi_grubenv() {
    local overlay=$1 dfmt=$2 node=$3 vsize start size part="" psize opts newopts env o blk n=0 check
    local tool
    for tool in mcopy qemu-io sfdisk cmp; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            err "$tool is missing (UEFI grubenv fix needs mtools, qemu-img, util-linux, diffutils)."
            err "Install it (e.g. dnf install mtools / apt install mtools) or set UEFI_GRUBENV_FIX=false."
            exit 1
        fi
    done
    GRUBENV_TMP=$(mktemp -d /dev/shm/hs-grubenv.XXXXXX)
    local t=$GRUBENV_TMP
    # GPT: first MiB of the disk in a sparse file of the virtual size
    vsize=$(qemu-img info --output=json "$overlay" | yq -p json '.["virtual-size"]')
    truncate -s "$vsize" "$t/disk.raw"
    qemu-img dd -f "$dfmt" -O raw bs=1M count=1 if="$overlay" of="$t/head.raw" >/dev/null
    dd if="$t/head.raw" of="$t/disk.raw" conv=notrunc status=none
    # small partitions (< 2 GiB): the one with EFI/rocky/grubenv
    # (qemu-img dd: count includes skip)
    while read -r start size; do
        qemu-img dd -f "$dfmt" -O raw bs=512 skip="$start" count=$((start + size)) \
            if="$overlay" of="$t/part.raw" >/dev/null
        if mcopy -n -i "$t/part.raw" ::EFI/rocky/grubenv "$t/grubenv" 2>/dev/null; then
            part=$start; psize=$size; break
        fi
    done < <(sfdisk -d "$t/disk.raw" 2>/dev/null \
             | sed -n 's/.*start= *\([0-9]*\), *size= *\([0-9]*\).*/\1 \2/p' \
             | awk '$2 < 4194304')
    rm -f "$t/disk.raw" "$t/head.raw"
    if [[ -z "$part" ]]; then
        warn "  $node: no EFI/rocky/grubenv in the image – UEFI grubenv fix skipped"
        rm -rf -- "$t"; return 0
    fi
    opts=$(sed -n 's/^kernelopts=//p' "$t/grubenv")
    if [[ " $opts " == *" net.ifnames=0 "* ]]; then
        log "  $node: EFI grubenv already has net.ifnames=0 – no fix needed"
        rm -rf -- "$t"; return 0
    fi
    newopts="${opts% } $UEFI_GRUBENV_OPTS"
    # grubenv = 1024-byte block: header, variables, padding with '#'
    env=$(grep -v -e '^#' -e '^kernelopts=' "$t/grubenv" || true)
    {
        echo "# GRUB Environment Block"
        [[ -n "$env" ]] && printf '%s\n' "$env"
        echo "kernelopts=$newopts"
    } > "$t/grubenv.new"
    size=$(stat -c %s "$t/grubenv.new")
    if (( size > 1024 )); then
        err "  $node: patched grubenv would be $size bytes (> 1024) – not patched"
        rm -rf -- "$t"; return 1
    fi
    head -c $((1024 - size)) /dev/zero | tr '\0' '#' >> "$t/grubenv.new"
    cp "$t/part.raw" "$t/part.new"
    mcopy -o -n -i "$t/part.new" "$t/grubenv.new" ::EFI/rocky/grubenv
    while read -r blk; do
        dd if="$t/part.new" of="$t/blk" bs=4096 skip="$blk" count=1 status=none
        o=$(( part * 512 + blk * 4096 ))
        qemu-io -f "$dfmt" -c "write -s $t/blk $o 4096" "$overlay" >/dev/null
        n=$((n + 1))
    done < <({ cmp -l "$t/part.raw" "$t/part.new" || true; } | awk '{print int(($1 - 1) / 4096)}' | uniq)
    # read back through the overlay (no "| grep -q": SIGPIPE with pipefail)
    qemu-img dd -f "$dfmt" -O raw bs=512 skip="$part" count=$((part + psize)) \
        if="$overlay" of="$t/check.raw" >/dev/null
    check=$(mcopy -n -i "$t/check.raw" ::EFI/rocky/grubenv - 2>/dev/null || true)
    rm -rf -- "$t"
    if [[ "$check" == *"kernelopts=$newopts"* ]]; then
        log "  $node: EFI grubenv patched (+ $UEFI_GRUBENV_OPTS, $n block(s) written to the node disk)"
    else
        err "  $node: EFI grubenv patch could not be verified"
        return 1
    fi
}

deploy_config_drive() {
    if mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
        warn "$MOUNT_POINT is still mounted from an earlier run – unmounting"
        umount "$MOUNT_POINT"
    fi
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        HOSTNAME=$(node_hostname "$nid")
        DIR="$(node_dir "$HOSTNAME")"
        IMAGE_PATH="$DIR/$CONFIG_DRIVE_IMAGE"
        rm -f -- "$IMAGE_PATH"
        truncate -s 16M "$IMAGE_PATH"
        chmod 644 "$IMAGE_PATH"
        log_cmd mkfs.vfat -F 32 "$IMAGE_PATH"
        mkdir -p "$MOUNT_POINT"
        mount -o loop "$IMAGE_PATH" "$MOUNT_POINT"
        CD_MOUNTED=true
        mkdir -p "$MOUNT_POINT/etc"
        touch "$MOUNT_POINT/COPY_TO_HAMMERSPACE"
        cp "$DIR/installer.yaml" "$MOUNT_POINT/etc/"
        release_config_drive
        log "Created config drive for $HOSTNAME"
    done
}

vnc_graphics() {
    local pw="$VNC_PASSWORD"
    [[ -z "$pw" ]] && pw=$(yq '.cluster.password // ""' "$INSTALLERSOURCE")
    if [[ -z "$pw" || "$pw" == "none" ]]; then
        echo "vnc,listen=$VM_VNC_LISTEN"
        return
    fi
    pw=${pw:0:8}
    if [[ "$pw" == *,* ]]; then
        warn "VNC password contains a comma (not supported by virt-install) – VNC without password"
        echo "vnc,listen=$VM_VNC_LISTEN"
        return
    fi
    echo "vnc,listen=$VM_VNC_LISTEN,password=$pw"
}

# Proxmox: size the clones, attach config drive and data disk, start them.
# Disk order as with libvirt: vda root, vdb config drive, vdc data.
# PVE only attaches volumes of a storage, so the config drive image is imported into a small
# volume on PVE_STORAGE (slot PVE_CD_SLOT) and the file (with cluster.password) deleted.
PVE_CD_SLOT="virtio1"
pve_deploy_vms() {
    local nid host dir id ha vcpus mem data
    local -a fw_args=()
    if [[ "$BOOT_MODE" == "uefi" ]]; then
        fw_args=(--bios ovmf --efidisk0 "$PVE_STORAGE:1,efitype=4m,pre-enrolled-keys=0")
        log "Firmware: UEFI (OVMF, Secure Boot off)"
    else
        log "Firmware: BIOS (SeaBIOS)"
    fi
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        host=$(node_hostname "$nid")
        dir="$(node_dir "$host")"
        id=$(pve_vmid "$host")
        [[ -n "$id" ]] || { err "VM $host not found"; exit 1; }
        ha=$(yq -r ".nodes[\"$nid\"].ha_mode" "$INSTALLERSOURCE" 2>/dev/null || echo "null")
        if [[ "$ha" != "null" ]]; then
            vcpus=$ANVIL_VM_VCPUS; mem=$ANVIL_VM_MEMORY; data=$ANVIL_VM_DISK_DATA_SIZE
        else
            vcpus=$DSX_VM_VCPUS; mem=$DSX_VM_MEMORY; data=$DSX_VM_DISK_DATA_SIZE
        fi
        log "Deploying $host (VMID $id, $vcpus vCPU, $mem MiB, data ${data}G)..."
        pve_cmd qm set "$id" --cores "$vcpus" --sockets 1 --memory "$mem" --balloon 0 \
            --cpu host --ostype l26 --machine q35 \
            --net0 "virtio,bridge=$PVE_BRIDGE" \
            --"$PVE_CD_SLOT" "$PVE_STORAGE:0,import-from=$dir/$CONFIG_DRIVE_IMAGE" \
            --virtio2 "$PVE_STORAGE:$data" \
            --serial0 socket --boot order=virtio0 \
            "${fw_args[@]}" \
            --tags "$PVE_TAG" \
            --description "Hammerspace node $host from $(basename "$INSTALLERSOURCE") (deploy.sh)"
        rm -f -- "$dir/$CONFIG_DRIVE_IMAGE"
        pve_cmd qm start "$id"
    done
}

deploy_vms() {
    if is_pve; then pve_deploy_vms; return; fi
    local graphics
    graphics=$(vnc_graphics)
    if [[ "$graphics" == *password=* ]]; then
        log "VNC password: first 8 characters of $([[ -n "$VNC_PASSWORD" ]] && echo "--vnc-password" || echo "cluster.password")"
    else
        warn "VNC without password"
    fi
    local -a boot_args=()
    if [[ "$BOOT_MODE" == "uefi" ]]; then
        boot_args=(--boot "$VM_BOOT_UEFI")
        log "Firmware: UEFI (OVMF, Secure Boot off)"
    else
        log "Firmware: BIOS"
    fi
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        HOSTNAME=$(node_hostname "$nid")
        DIR="$(node_dir "$HOSTNAME")"
        HA_MODE=$(yq -r ".nodes[\"$nid\"].ha_mode" "$INSTALLERSOURCE" 2>/dev/null || echo "null")

        if [[ "$HA_MODE" != "null" ]]; then
            # ha_mode present and not null -> Anvil
            VM_VCPUS=$ANVIL_VM_VCPUS
            VM_MEMORY=$ANVIL_VM_MEMORY
            VM_DISK_DATA_SIZE=$ANVIL_VM_DISK_DATA_SIZE
        else
            # ha_mode missing or null -> DSX
            VM_VCPUS=$DSX_VM_VCPUS
            VM_MEMORY=$DSX_VM_MEMORY
            VM_DISK_DATA_SIZE=$DSX_VM_DISK_DATA_SIZE
        fi

        DATA_DISK="$DIR/data0.img"
        [[ -f "$DATA_DISK" ]] || log_cmd qemu-img create -f raw "$DATA_DISK" "${VM_DISK_DATA_SIZE}G"
        log "Deploying $HOSTNAME..."
        log_cmd virt-install \
            --name "$HOSTNAME" \
            --vcpus "$VM_VCPUS" \
            --memory "$VM_MEMORY" \
            --cpu host-model,+topoext \
            --os-variant "$VM_OS_VARIANT" \
            $VM_IMPORT \
            "${boot_args[@]}" \
            --disk path="$DIR/$ROOT_DISK",format=qcow2,bus=virtio \
            --disk path="$DIR/$CONFIG_DRIVE_IMAGE",format=raw,bus=virtio \
            --disk path="$DATA_DISK",format=raw,bus=virtio \
            --network network="$KVMBRIDGE",model=virtio \
            --graphics "$graphics" \
            --console "$VM_CONSOLE" \
            --video "$VM_VIDEO" \
            --noautoconsole
    done
}

show_vnc_ports() {
    if is_pve; then
        local nid host id addr
        addr=$(hostname -I 2>/dev/null | awk '{print $1}')
        log "Consoles (Proxmox web UI, or 'qm terminal <VMID>' for the serial console):"
        mapfile -t NODE_IDS < <(node_ids)
        for nid in "${NODE_IDS[@]}"; do
            host=$(node_hostname "$nid")
            id=$(pve_vmid "$host")
            [[ -n "$id" ]] && log "  $host -> https://${addr:-<proxmox>}:8006/?console=kvm&novnc=1&vmid=$id&node=$(hostname -s)"
        done
        return 0
    fi
    log "Active VNC sessions:"
    local vm disp num
    mapfile -t RUNNING_VMS < <(virsh list --name | grep -v '^$' || true)
    for vm in "${RUNNING_VMS[@]}"; do
        disp=$(virsh vncdisplay "$vm" 2>/dev/null | tr -d '\r\n ' || true)
        [[ -z "$disp" ]] && continue
        num=${disp##*:}
        log "  $vm -> VNC port: $((5900 + num)) (display $disp)"
    done
}

#############################################
#                  VERIFY
#############################################

# Sets MGMT_IP / MGMT_KIND: cluster VIP (first cluster.metadata.ips) or, without one,
# the IP of the first Anvil. Not as $(...): the globals would stay in the subshell.
management_ip() {
    local ip="" nid ha
    ip=$(yq '.cluster.metadata.ips // [] | .[0] // ""' "$INSTALLERSOURCE" | cut -d/ -f1)
    if [[ -n "$ip" ]]; then
        MGMT_KIND="cluster VIP"
    else
        MGMT_KIND="Anvil IP"
        mapfile -t NODE_IDS < <(node_ids)
        for nid in "${NODE_IDS[@]}"; do
            ha=$(yq -r ".nodes[\"$nid\"].ha_mode" "$INSTALLERSOURCE" 2>/dev/null || echo "null")
            if [[ "$ha" != "null" ]]; then
                ip=$(node_ip "$nid")
                break
            fi
        done
    fi
    MGMT_IP="$ip"
}

# One login attempt. Return: 0 = up, 1 = not (yet) up, 2 = up but login denied.
# Sets VERIFY_STATE. The password goes to curl via stdin, never on the command line.
check_cluster_once() {
    local ip=$1 pw out code args
    pw=$(yq '.cluster.password // ""' "$INSTALLERSOURCE")
    out=$(mktemp)
    code=$(printf '%s' "$pw" | curl -sk --max-time 10 -o "$out" -w '%{http_code}' -X POST \
        --data-urlencode "username=$VERIFY_USER" --data-urlencode "password@-" \
        "https://$ip:$VERIFY_PORT/mgmt/v1.2/rest/login" 2>/dev/null || true)
    args=$(grep -o '"args":\[[^]]*\]' "$out" 2>/dev/null || true)
    rm -f "$out"
    case "$code" in
        200|204)
            VERIFY_STATE="up (login ok)"; return 0 ;;
        400)
            if [[ "$args" == *"EULA not accepted"* ]]; then
                VERIFY_STATE="up (password ok, EULA not accepted yet – accept it in the web UI)"; return 0
            elif [[ "$args" == *"Access denied"* ]]; then
                VERIFY_STATE="API up, but '$VERIFY_USER' with cluster.password from the YAML was denied"; return 2
            fi
            VERIFY_STATE="API answers 400 ${args:-without details}"; return 1 ;;
        000|"")
            VERIFY_STATE="not reachable yet"; return 1 ;;
        *)
            VERIFY_STATE="API answers HTTP $code ${args}"; return 1 ;;
    esac
}

node_reachability() {
    local nid host ip
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        host=$(node_hostname "$nid")
        ip=$(node_ip "$nid")
        [[ -z "$ip" ]] && continue
        if ping -c1 -W1 "$ip" >/dev/null 2>&1; then
            log "  node $host ($ip): reachable"
        else
            warn "  node $host ($ip): no ping answer"
        fi
    done
}

# GET /nodes with HTTP basic auth (works before the EULA is accepted) and compare it with
# the nodes in the YAML. Credentials go to curl in a 0600 config file, not on the command line.
# Sets NODES_TABLE / NODES_STATE / NODES_TOTAL.
# Return: 0 = all nodes ONLINE, 1 = node missing or not ONLINE, 2 = node list not available.
cluster_nodes_check() {
    local ip=$1 pw cfg resp code body list nid host line name type mode state missing=0
    pw=$(yq '.cluster.password // ""' "$INSTALLERSOURCE")
    cfg=$(umask 077; mktemp)
    esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
    printf 'user = "%s:%s"\n' "$(esc "$VERIFY_USER")" "$(esc "$pw")" > "$cfg"
    resp=$(curl -sk --max-time 20 -K "$cfg" -w '\n%{http_code}' \
        "https://$ip:$VERIFY_PORT/mgmt/v1.2/rest/nodes" 2>/dev/null || true)
    rm -f -- "$cfg"
    code=${resp##*$'\n'}
    body=${resp%$'\n'*}
    NODES_TABLE=""; NODES_TOTAL=0
    if [[ "$code" != "200" ]]; then
        NODES_STATE="GET /nodes: HTTP ${code:-000}"; return 2
    fi
    # name|type|mode|state|ip per cluster node
    list=$(printf '%s' "$body" | yq -p json '.[] | (.name // "") + "|" + (.productNodeType // "")
        + "|" + (.nodeMode // "") + "|" + (.nodeState // "") + "|" + (.swVersion.version // "")' \
        2>/dev/null) || { NODES_STATE="GET /nodes: unexpected answer"; return 2; }
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        host=$(node_hostname "$nid")
        NODES_TOTAL=$((NODES_TOTAL + 1))
        line=$(printf '%s\n' "$list" | awk -F'|' -v h="$host" '$1 == h || index($1, h ".") == 1' | head -1)
        if [[ -z "$line" ]]; then
            NODES_TABLE+=$(printf '%-14s %-7s %-10s %-10s %-14s %s' "$host" "-" "-" "-" "-" "NOT IN CLUSTER")$'\n'
            missing=$((missing + 1)); continue
        fi
        IFS='|' read -r name type mode state ver <<< "$line"
        if [[ "$mode" == "ONLINE" ]]; then
            NODES_TABLE+=$(printf '%-14s %-7s %-10s %-10s %-14s %s' "$host" "$type" "$mode" "$state" "${ver:--}" "ok")$'\n'
        else
            NODES_TABLE+=$(printf '%-14s %-7s %-10s %-10s %-14s %s' "$host" "$type" "${mode:--}" "${state:--}" "${ver:--}" "NOT ONLINE")$'\n'
            missing=$((missing + 1))
        fi
    done
    NODES_TABLE=${NODES_TABLE%$'\n'}
    if [[ $missing -gt 0 ]]; then
        NODES_STATE="$missing of $NODES_TOTAL node(s) not in the cluster or not ONLINE"; return 1
    fi
    NODES_STATE="all $NODES_TOTAL node(s) ONLINE"
    NODES_ALL_ONLINE=true   # remove_config_drives: no per-node port check needed
    return 0
}

# $1 = true: retry until VERIFY_TIMEOUT. Returns 0 if Hammerspace is up and all nodes are ONLINE.
verify_cluster() {
    local wait=$1 ip rc deadline
    management_ip
    ip="$MGMT_IP"
    if [[ -z "$ip" ]]; then
        warn "No cluster VIP or Anvil IP in $(basename "$INSTALLERSOURCE") – verify skipped"
        return 1
    fi
    log "Verifying Hammerspace on $ip ($MGMT_KIND)..."
    deadline=$(( $(date +%s) + VERIFY_TIMEOUT ))
    local nrc
    while true; do
        rc=0
        check_cluster_once "$ip" || rc=$?
        if [[ $rc -eq 0 ]]; then
            nrc=0
            cluster_nodes_check "$ip" || nrc=$?
            if [[ $nrc -eq 1 && "$wait" == "true" && $(date +%s) -lt $deadline ]]; then
                log "  $(date +%H:%M:%S) API up, $NODES_STATE – next check in ${VERIFY_INTERVAL}s"
                sleep "$VERIFY_INTERVAL"
                continue
            fi
            log "Hammerspace is $VERIFY_STATE"
            log "  Web UI / API: https://$ip:$VERIFY_PORT   (user: $VERIFY_USER)"
            if [[ $nrc -eq 2 ]]; then
                warn "Node list not available ($NODES_STATE) – only ping checked"
                node_reachability
                return 0
            fi
            log "Cluster nodes (GET /nodes):"
            local l
            while IFS= read -r l; do
                if [[ "$l" == *"  ok"* ]]; then log "  $l"; else warn "  $l"; fi
            done <<< "$NODES_TABLE"
            if [[ $nrc -eq 0 ]]; then
                log "All $NODES_TOTAL node(s) from $(basename "$INSTALLERSOURCE") are in the cluster and ONLINE"
                return 0
            fi
            err "Cluster incomplete: $NODES_STATE"
            [[ "$wait" == "true" ]] && err "Gave up after $((VERIFY_TIMEOUT / 60)) min"
            return 1
        fi
        if [[ $rc -eq 2 || "$wait" != "true" || $(date +%s) -ge $deadline ]]; then
            err "Hammerspace on $ip: $VERIFY_STATE"
            [[ $rc -eq 1 && "$wait" == "true" ]] && err "Gave up after $((VERIFY_TIMEOUT / 60)) min"
            return 1
        fi
        log "  $(date +%H:%M:%S) $VERIFY_STATE – next check in ${VERIFY_INTERVAL}s"
        sleep "$VERIFY_INTERVAL"
    done
}

api_answers() {  # any HTTP answer from the management API on $1
    local code
    code=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' \
        "https://$1:$VERIFY_PORT/mgmt/v1.2/rest/cntl" 2>/dev/null || true)
    [[ -n "$code" && "$code" != "000" ]]
}

port_open() { timeout 3 bash -c "</dev/tcp/$1/$2" 2>/dev/null; }

# Installation finished on a node? Without login:
#  - Standalone / Primary Anvil: answers on the API port
#  - Secondary Anvil (passive, own IP only has SSH, which is open early in the installer):
#    cluster VIP answers = HA pair formed (measured: Secondary was ONLINE then; --verify checks exactly)
#  - DSX: serves NFS (2049) once its volumes are exported
node_installed() {
    local nid=$1 ip ha vip
    ip=$(node_ip "$nid")
    [[ -z "$ip" ]] && return 1
    ha=$(yq -r ".nodes[\"$nid\"].ha_mode" "$INSTALLERSOURCE" 2>/dev/null || echo "null")
    case "$ha" in
        null)      port_open "$ip" 2049 ;;
        Secondary)
            vip=$(yq '.cluster.metadata.ips // [] | .[0] // ""' "$INSTALLERSOURCE" | cut -d/ -f1)
            [[ -n "$vip" ]] && api_answers "$vip" ;;
        *)         api_answers "$ip" ;;
    esac
}

# The config drive (installer.yaml incl. cluster.password) is only needed for the first
# installation. Detach it from each node whose installation is finished (live, no reboot)
# and delete the image. $1 = true: wait for unfinished nodes until VERIFY_TIMEOUT.
remove_config_drives() {
    local wait=$1 nid host vm img target state deadline pending
    deadline=$(( $(date +%s) + VERIFY_TIMEOUT ))
    mapfile -t NODE_IDS < <(node_ids)
    while true; do
        pending=0
        for nid in "${NODE_IDS[@]}"; do
            host=$(node_hostname "$nid")
            vm="$host"
            img="$(node_dir "$host")/$CONFIG_DRIVE_IMAGE"
            vm_exists "$vm" || continue
            if is_pve; then
                vm=$(pve_vmid "$host")
                # config drive: the 16 MiB volume in PVE_CD_SLOT (root and data disk are GiB-sized)
                target=$(qm config "$vm" | awk -v s="$PVE_CD_SLOT:" '$1 == s && /size=16M/ {sub(/:$/, "", $1); print $1}')
                [[ -z "$target" ]] && continue
            else
                target=$(virsh domblklist "$vm" | awk -v p="$img" '$2 == p {print $1}')
            fi
            if [[ -z "$target" ]]; then
                [[ -e "$img" ]] && rm -f -- "$img"
                continue
            fi
            if [[ "$NODES_ALL_ONLINE" != "true" ]] && ! node_installed "$nid"; then
                pending=$((pending + 1))
                [[ "$wait" == "true" ]] || log "  $host: installation not finished yet – config drive kept"
                continue
            fi
            if is_pve; then
                local vol unused
                vol=$(qm config "$vm" | sed -n "s/^$target: \([^,]*\).*/\1/p")
                # running VM: hot-unplug; the volume becomes unusedN. If it cannot be
                # unplugged, the removal stays a pending change until the VM is stopped.
                qm set "$vm" --delete "$target" >/dev/null
                if [[ $'\n'"$(qm config "$vm" --current)" == *$'\n'"$target: "* ]]; then
                    warn "  $host: config drive ($target) could not be hot-unplugged – removed at the next VM stop"
                    continue
                fi
                unused=$(qm config "$vm" | awk -v v="$vol" '$1 ~ /^unused[0-9]+:$/ && $2 == v {sub(/:$/, "", $1); print $1}')
                [[ -n "$unused" ]] && qm set "$vm" --delete "$unused" >/dev/null
                rm -f -- "$img"
                log "  $host: config drive ($target, $vol) detached and deleted"
                continue
            fi
            state=$(virsh domstate "$vm" 2>/dev/null || true)
            if [[ "$state" == "running" ]]; then
                virsh detach-disk "$vm" "$target" --persistent --live >/dev/null
            else
                virsh detach-disk "$vm" "$target" --config >/dev/null
            fi
            rm -f -- "$img"
            log "  $host: config drive ($target) detached and deleted"
        done
        [[ $pending -eq 0 ]] && return 0
        if [[ "$wait" != "true" ]]; then
            log "Run '$0 --remove-config-drives' again once all nodes are installed."
            return 0
        fi
        if [[ $(date +%s) -ge $deadline ]]; then
            warn "$pending node(s) not finished after $((VERIFY_TIMEOUT / 60)) min – config drives kept"
            return 1
        fi
        log "  $(date +%H:%M:%S) $pending node(s) still installing – next check in ${VERIFY_INTERVAL}s"
        sleep "$VERIFY_INTERVAL"
    done
}

#############################################
#                   MAIN
#############################################

main() {
    parse_args "$@"
    resolve_paths
    select_platform
    if [[ "$CONFIG_SET" != "true" && "$CLEANUP_ONLY" != "true" ]]; then
        err "--config FILE is required, e.g.:"
        err "  $0 --config $BASEDIR/examples/installer-standalone.yaml"
        err "  $0 --config $BASEDIR/examples/installer-cluster.yaml"
        exit 1
    fi
    [[ $EUID -eq 0 ]] || { err "Must run as root"; exit 1; }
    log "deploy.sh $SCRIPT_VERSION"
    log "config: ${INSTALLERSOURCE:-(none)}"
    log "image:  $HSIMAGE"
    log "boot:   $BOOT_MODE"
    log "platform: $PLATFORM"

    check_install_yq
    fix_yq_snap_access

    if [[ "$CLEANUP_ONLY" == "true" ]]; then
        if [[ "$CONFIG_SET" == "true" ]]; then
            [[ -f "$INSTALLERSOURCE" ]] || { err "Installer YAML missing: $INSTALLERSOURCE"; exit 1; }
            log "Cleanup limited to the nodes in $INSTALLERSOURCE"
            run_cleanup config
        else
            run_cleanup all
        fi
        if [[ "$CLEANUP_DECLINED" == "true" ]]; then
            log "Cleanup aborted, nothing removed."
        else
            log "Cleanup completed (no deployment executed)."
        fi
        exit 0
    fi

    [[ -f "$INSTALLERSOURCE" ]] || { err "Installer YAML missing: $INSTALLERSOURCE"; exit 1; }

    if [[ "$REMOVE_CD_ONLY" == "true" ]]; then
        local rrc=0
        remove_config_drives "$WAIT" || rrc=$?
        exit "$rrc"
    fi

    if [[ "$VERIFY_ONLY" == "true" ]]; then
        local vrc=0
        verify_cluster "$WAIT" || vrc=$?
        [[ $vrc -eq 0 ]] && { remove_config_drives "$WAIT" || vrc=$?; }
        exit "$vrc"
    fi

    [[ -f "$HSIMAGE" ]] || { err "HS image missing: $HSIMAGE"; exit 1; }

    local start_time
    start_time=$(date +%s)
    check_kvm
    check_stp_settings
    check_firewall
    check_dns
    if [[ "$CHECK_ONLY" == "true" ]]; then
        log "Checks completed (--check, no deployment executed)."
        exit 0
    fi

    run_cleanup config
    [[ "$CLEANUP_DECLINED" == "true" ]] && { err "Cleanup aborted."; exit 1; }
    deploy_configs
    create_root_disks
    deploy_config_drive
    deploy_vms
    if is_pve; then
        qm list | while IFS= read -r l; do log "$l"; done
    else
        virsh list --all | while IFS= read -r l; do log "$l"; done
    fi
    show_vnc_ports
    local duration=$(( $(date +%s) - start_time ))
    log "Total deployment time: ${duration}s ($(printf "%dm %ds" $((duration/60)) $((duration%60))))"

    local vrc=0
    if [[ "$WAIT" == "true" ]]; then
        verify_cluster true || vrc=$?
        [[ $vrc -eq 0 ]] && { remove_config_drives true || vrc=$?; }
        duration=$(( $(date +%s) - start_time ))
        log "Total time incl. installation: $(printf "%dm %ds" $((duration/60)) $((duration%60)))"
    else
        log "The installation inside the VMs takes several minutes. Check it later with:"
        log "  $0 --verify --config $INSTALLERSOURCE"
        management_ip
        [[ -n "$MGMT_IP" ]] && log "  Web UI / API afterwards: https://$MGMT_IP:$VERIFY_PORT ($MGMT_KIND)"
    fi
    exit "$vrc"
}

main "$@"
exit 0
