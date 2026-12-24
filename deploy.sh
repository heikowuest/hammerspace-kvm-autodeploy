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

SCRIPT_VERSION="2026-12-24.2"

#############################################
#                 CONFIG
#############################################

# Defaults, relative to the script directory. Override with --config / --image.
INSTALLERSOURCE=""        # --config FILE (required), e.g. examples/installer-standalone.yaml
HSIMAGE="hammerspace-5.3.1-1242.qcow2"
CONFIG_DRIVE_IMAGE="config-drive.img"
LEGACY_MOUNT_POINT="/mnt/configdrive"   # used by versions before 2026-12-20; only cleaned up

# Per-run log files (deploy, cleanup, verify, remove-config-drives) and lock files,
# relative to the script directory. --log-file FILE / --no-log override the log.
LOG_DIR="logs"
LOCK_DIR=".locks"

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

# CPUs and memory (MiB) per node: these are the values of --size standard, the default.
# --size minimal / recommended use the minimum / recommended values of the Hammerspace
# installer (hardware check of 5.3.1-1242), see set_size.
VM_SIZE="standard"        # --size minimal|standard|recommended
HOST_RESERVE_MB=4096      # memory that must stay free for the host itself (MiB)
MEMORY_CHECK=true         # false or --no-memory-check: deploy even if the memory does not fit

ANVIL_VM_VCPUS=8
ANVIL_VM_MEMORY=16384
ANVIL_VM_DISK_DATA_SIZE=100   # GiB, --anvil-data-size

DSX_VM_VCPUS=4
DSX_VM_MEMORY=8192
DSX_VM_DISK_DATA_SIZE=50      # GiB per disk, --dsx-data-size
DSX_VM_DATA_DISKS=1           # data disks per DSX, --dsx-data-disks (1-8)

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

# --json: the result goes as one JSON object to stdout, all log lines to stderr.
JSON_MODE=false
JSON_DONE=false
JSON_FD=1               # fd for the JSON result (3 = original stdout after setup_output)
LAST_ERROR=""
LOG_FILE=""
TEE_PID=""

log()  { echo "[INFO] $*"; }
warn() { echo "[WARN] $*" >&2; }
err()  { echo "[ERROR] $*" >&2; LAST_ERROR="$*"; }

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

# JSON string (quotes, backslashes and control characters escaped)
jstr() {
    local s=$1
    s=${s//\\/\\\\}; s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}; s=${s//$'\t'/\\t}
    printf '"%s"' "$s"
}
jbool() { [[ "$1" == "true" ]] && printf true || printf false; }
jnum()  { [[ "$1" =~ ^[0-9]+$ ]] && printf '%s' "$1" || printf null; }

# $1 = JSON object without the closing brace; adds "log" and closes it
json_emit() {
    [[ "$JSON_MODE" == "true" ]] || return 0
    local log=null
    [[ -n "$LOG_FILE" ]] && log=$(jstr "$LOG_FILE")
    printf '%s,"log":%s}\n' "$1" "$log" >&"$JSON_FD"
    JSON_DONE=true
}

NODES_ALL_ONLINE=false
# results collected for --json
DNS_JSON=(); DNS_FINDINGS=0
NODES_JSON=(); NODES_STATE=""; NODES_TOTAL=0; VERIFY_STATE=""; VERIFY_URL=""
CD_REMOVED=(); CD_PENDING=()

on_exit() {
    local rc=$?
    [[ -n "${GRUBENV_TMP:-}" && -d "$GRUBENV_TMP" ]] && rm -rf -- "$GRUBENV_TMP"
    if [[ "$JSON_MODE" == "true" && "$JSON_DONE" != "true" ]]; then
        json_emit "{\"ok\":false,\"exit_code\":$rc,\"error\":$(jstr "${LAST_ERROR:-exit code $rc}")"
    fi
    if [[ -n "$TEE_PID" ]]; then
        # let tee write the last lines before the shell prompt returns
        exec 1>&- 2>&-
        wait "$TEE_PID" 2>/dev/null || true
    fi
    exit "$rc"
}

trap on_exit EXIT
trap '[[ -z "$LAST_ERROR" ]] && LAST_ERROR="Command failed (line $LINENO): $BASH_COMMAND"; echo "[ERROR] Command failed (line $LINENO): $BASH_COMMAND" >&2' ERR

# --json: keep stdout for the JSON result only
setup_output() {
    if [[ "$JSON_MODE" == "true" ]]; then
        exec 3>&1 1>&2
        JSON_FD=3
    fi
}

# Copy all output of this run to a log file (0600). $1 = action
start_log() {
    [[ "$NO_LOG" == "true" ]] && return 0
    local action=$1 name
    if [[ -z "$LOG_FILE" ]]; then
        name=$(basename "${INSTALLERSOURCE:-all}"); name=${name%.yaml}; name=${name%.yml}
        LOG_FILE="$BASEDIR/$LOG_DIR/${name}-${action}-$(date +%Y%m%d-%H%M%S).log"
    fi
    (umask 077; mkdir -p "$(dirname "$LOG_FILE")"; : >> "$LOG_FILE")
    if [[ "$JSON_MODE" == "true" ]]; then
        exec 1> >(tee -a "$LOG_FILE" >&2) 2>&1
    else
        exec 1> >(tee -a "$LOG_FILE") 2>&1
    fi
    TEE_PID=$!
    log "Log: $LOG_FILE"
}

# Locks below LOCK_DIR. $1 = name, $2 = seconds to wait (0 = fail at once). Held until exit.
take_lock() {
    local name=$1 wait=$2 fd
    (umask 077; mkdir -p "$BASEDIR/$LOCK_DIR")
    exec {fd}>"$BASEDIR/$LOCK_DIR/$name.lock"
    if ! flock -w "$wait" "$fd"; then
        err "Another deploy.sh run holds the lock '$name' – try again when it has finished"
        exit 1
    fi
    LOCK_FDS+=("$fd")
}
LOCK_FDS=()

# Run a command without the lock fds: daemons it starts (QEMU via qm start) must not keep the locks
without_locks() {
    local f
    ( for f in "${LOCK_FDS[@]}"; do exec {f}>&-; done; "$@" )
}

# One run per installer YAML at a time (deploy, cleanup, verify, remove-config-drives)
lock_config() {
    local id n
    id=$(printf '%s' "$INSTALLERSOURCE" | sha1sum | cut -c1-12)
    n=$(basename "$INSTALLERSOURCE"); n=${n//[^A-Za-z0-9._-]/_}
    take_lock "config-$n-$id" 0
}

#############################################
#              ARGUMENTS
#############################################

show_help() {
    cat <<EOF
deploy.sh $SCRIPT_VERSION

Usage: ./deploy.sh --config FILE [OPTIONS]     (run as root)

Exit codes: 0 = ok / cluster up, 1 = error or cluster not (yet) complete

Options:
  --config FILE         Installer YAML (required, except for --cleanup and --help);
                        copied to every node as installer.yaml on its config drive
  --image FILE          Hammerspace qcow2 base image (default: $HSIMAGE next to the script)
  --size NAME           CPUs and memory per node (default: standard):
                          minimal      Anvil  4 CPUs / 16 GiB, DSX 2 CPUs /  4 GiB
                          standard     Anvil $ANVIL_VM_VCPUS CPUs / $((ANVIL_VM_MEMORY / 1024)) GiB, DSX $DSX_VM_VCPUS CPUs / $((DSX_VM_MEMORY / 1024)) GiB (top of this script)
                          recommended  Anvil 16 CPUs / 64 GiB, DSX 8 CPUs / 16 GiB
                        minimal and recommended are the values of the Hammerspace installer
  --no-memory-check     Deploy even if the memory of all running VMs would not fit on the host
  --anvil-data-size N   Size of the Anvil data disk in GiB (default: $ANVIL_VM_DISK_DATA_SIZE)
  --dsx-data-size N     Size of each DSX data disk in GiB (default: $DSX_VM_DISK_DATA_SIZE)
  --dsx-data-disks N    Number of data disks per DSX, 1-8 (default: $DSX_VM_DATA_DISKS). How they are combined
                        is set per node in the YAML (storage.options): none = one volume per
                        disk, raid0 = stripe, raid1 = mirrored pairs (even number, min. 2),
                        raid0 + raid1 = RAID10 (even number, min. 4)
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
  --status              Show the VMs of the YAML (state, VMID, config drive attached), no login
  --dry-run             With a deployment or --cleanup: only show what would be removed and
                        created, change nothing (checks still run)
  --json                Print the result as one JSON object on stdout (log lines go to stderr);
                        for --status, --check, --verify, --dry-run, --cleanup, --remove-config-drives
                        and deployments. Errors: {"ok":false,"error":"..."}
  --log-file FILE       Log file of this run (default: logs/<yaml>-<action>-<time>.log next to
                        the script, mode 0600; written for deploy, cleanup, verify, remove-config-drives)
  --no-log              Write no log file
  --help                Show this help message and exit

libvirt: the node disks are qcow2 overlays on the base image: keep the base image unchanged
and in place as long as a VM deployed from it exists.
Proxmox: the base image is imported once into a template VM (hs-tmpl-<image>, VMID from
$PVE_TEMPLATE_VMID) on $PVE_STORAGE; nodes are linked clones (VMIDs from $PVE_VMID_START) on $PVE_BRIDGE.
--cleanup keeps the template; remove it with 'qm destroy <VMID>' once no clone is left.
Runs on the same YAML are mutually exclusive (lock file in $LOCK_DIR/ next to the script);
--status, --check and --dry-run take no lock.
EOF
    exit 0
}

# CPUs and memory of --size; standard = the values at the top of the script
set_size() {
    case "$1" in
        minimal)     ANVIL_VM_VCPUS=4;  ANVIL_VM_MEMORY=16384; DSX_VM_VCPUS=2; DSX_VM_MEMORY=4096 ;;
        standard)    ANVIL_VM_VCPUS=$STD_ANVIL_VCPUS; ANVIL_VM_MEMORY=$STD_ANVIL_MEMORY
                     DSX_VM_VCPUS=$STD_DSX_VCPUS; DSX_VM_MEMORY=$STD_DSX_MEMORY ;;
        recommended) ANVIL_VM_VCPUS=16; ANVIL_VM_MEMORY=65536; DSX_VM_VCPUS=8; DSX_VM_MEMORY=16384 ;;
        *) err "--size must be minimal, standard or recommended, not '$1'"; exit 1 ;;
    esac
    VM_SIZE=$1
}

# $1 = option, $2 = value: whole GiB (1-16384) or number of disks (1-8)
set_disk_option() {
    local max=16384
    [[ "$1" == "--dsx-data-disks" ]] && max=8
    if ! [[ "$2" =~ ^[1-9][0-9]{0,4}$ ]] || (( $2 > max )); then
        err "$1 needs a whole number from 1 to $max, not '$2'"
        exit 1
    fi
    case "$1" in
        --anvil-data-size) ANVIL_VM_DISK_DATA_SIZE=$2 ;;
        --dsx-data-size)   DSX_VM_DISK_DATA_SIZE=$2 ;;
        --dsx-data-disks)  DSX_VM_DATA_DISKS=$2 ;;
    esac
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
    STATUS_ONLY=false
    DRY_RUN=false
    NO_LOG=false
    STD_ANVIL_VCPUS=$ANVIL_VM_VCPUS; STD_ANVIL_MEMORY=$ANVIL_VM_MEMORY
    STD_DSX_VCPUS=$DSX_VM_VCPUS; STD_DSX_MEMORY=$DSX_VM_MEMORY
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
            --status)        STATUS_ONLY=true ;;
            --dry-run)       DRY_RUN=true ;;
            --json)          JSON_MODE=true ;;
            --no-log)        NO_LOG=true ;;
            --log-file)      [[ $# -ge 2 ]] || { err "--log-file needs a file"; exit 1; }
                             LOG_FILE="$2"; shift ;;
            --log-file=*)    LOG_FILE="${1#*=}" ;;
            --config)        [[ $# -ge 2 ]] || { err "--config needs a file"; exit 1; }
                             INSTALLERSOURCE="$2"; CONFIG_SET=true; shift ;;
            --config=*)      INSTALLERSOURCE="${1#*=}"; CONFIG_SET=true ;;
            --image)         [[ $# -ge 2 ]] || { err "--image needs a file"; exit 1; }
                             HSIMAGE="$2"; IMAGE_SET=true; shift ;;
            --image=*)       HSIMAGE="${1#*=}"; IMAGE_SET=true ;;
            --platform)      [[ $# -ge 2 ]] || { err "--platform needs libvirt or proxmox"; exit 1; }
                             PLATFORM="$2"; shift ;;
            --platform=*)    PLATFORM="${1#*=}" ;;
            --size)          [[ $# -ge 2 ]] || { err "--size needs minimal, standard or recommended"; exit 1; }
                             set_size "$2"; shift ;;
            --size=*)        set_size "${1#*=}" ;;
            --no-memory-check) MEMORY_CHECK=false ;;
            --anvil-data-size|--dsx-data-size|--dsx-data-disks)
                             [[ $# -ge 2 ]] || { err "$1 needs a number"; exit 1; }
                             set_disk_option "$1" "$2"; shift ;;
            --anvil-data-size=*|--dsx-data-size=*|--dsx-data-disks=*)
                             set_disk_option "${1%%=*}" "${1#*=}" ;;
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
    [[ -n "$LOG_FILE" ]] && LOG_FILE="$(realpath -m -- "$LOG_FILE")"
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
# Fixed MAC address from the last three octets of the node's IPv4 address, e.g. x.49.101.32 ->
# 52:54:00:31:65:20. A redeployed IP keeps its MAC, so switches and network controllers do not
# see two devices with one IP (random MACs: false "IP conflict" alarms). Empty without an IPv4.
node_mac() {
    local ip a b c d
    ip=$(node_ip "$1")
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 0
    IFS=. read -r a b c d <<< "$ip"
    printf '52:54:00:%02x:%02x:%02x' "$((10#$b))" "$((10#$c))" "$((10#$d))"
}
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
    elif [[ "$CHECK_ONLY" == "true" || "$DRY_RUN" == "true" ]]; then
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
        if [[ "$FORCE" == "true" || "$CHECK_ONLY" == "true" || "$DRY_RUN" == "true" || "$JSON_MODE" == "true" ]]; then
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
    DNS_JSON=(); DNS_FINDINGS=0
    if ! command -v dig >/dev/null 2>&1; then
        warn "dig not found (package bind-utils / dnsutils) – DNS check skipped"
        return 0
    fi
    local domain nid host ip fqdn a ptr ok f fj
    local -a fnd
    domain=$(yq '.cluster.domainname // ""' "$INSTALLERSOURCE")
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        host=$(node_hostname "$nid")
        ip=$(node_ip "$nid")
        fqdn="${host}${domain:+.$domain}"
        fnd=(); a=""; ptr=""
        if [[ -z "$ip" ]]; then
            fnd+=("no static IP in the YAML – DNS check skipped")
        else
            a=$(dig +short +time=2 +tries=1 A "$fqdn" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' | paste -sd, - || true)
            ptr=$(dig +short +time=2 +tries=1 -x "$ip" 2>/dev/null | sed 's/\.$//' | paste -sd, - || true)
            if [[ -z "$a" ]]; then
                fnd+=("$fqdn: no A record (YAML: $ip)")
            elif [[ ",$a," != *",$ip,"* ]]; then
                fnd+=("$fqdn: A record is $a, YAML has $ip")
            fi
            if [[ -z "$ptr" ]]; then
                fnd+=("$ip: no PTR record (expected $fqdn)")
            elif [[ ",${ptr,,}," != *",${fqdn,,},"* ]]; then
                fnd+=("$ip: PTR is $ptr, expected $fqdn")
            fi
            if ! vm_exists "$host" && ping -c1 -W1 "$ip" >/dev/null 2>&1; then
                fnd+=("$ip answers ping, but VM $host does not exist – address may be in use")
            fi
        fi
        fj=""
        for f in "${fnd[@]}"; do warn "  $f"; fj+="${fj:+,}$(jstr "$f")"; done
        ok=true
        if [[ ${#fnd[@]} -gt 0 ]]; then ok=false; DNS_FINDINGS=$((DNS_FINDINGS + 1))
        else log "  OK  $fqdn  A=$a  PTR=$ptr"; fi
        DNS_JSON+=("{\"node\":$(jstr "$host"),\"fqdn\":$(jstr "$fqdn"),\"ip\":$(jstr "$ip"),\"a\":$(jstr "$a"),\"ptr\":$(jstr "$ptr"),\"ok\":$ok,\"findings\":[$fj]}")
    done
    local cip
    while IFS= read -r cip; do
        [[ -z "$cip" ]] && continue
        cip=${cip%%/*}
        ptr=$(dig +short +time=2 +tries=1 -x "$cip" 2>/dev/null | sed 's/\.$//' | paste -sd, - || true)
        log "  cluster IP $cip  PTR=${ptr:-none}"
    done < <(yq '.cluster.metadata.ips // [] | .[]' "$INSTALLERSOURCE")
    if [[ $DNS_FINDINGS -gt 0 ]]; then
        warn "DNS check: $DNS_FINDINGS node(s) with findings – continuing anyway"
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
    mountpoint -q "$LEGACY_MOUNT_POINT" 2>/dev/null && stale_mount=true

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
    [[ "$stale_mount" == "true" ]] && log "  mount $LEGACY_MOUNT_POINT (left over)"
    if [[ "$mode" == "all" ]]; then
        for f in "$BASEDIR"/*.qcow2; do
            [[ -f "$f" ]] && log "  keep  $(basename "$f") (base image)"
        done
        for f in "${CL_TEMPLATES[@]}"; do log "  keep  template $f (qm destroy <VMID> removes it)"; done
    fi

    local confirm
    if [[ "$FORCE" == "true" ]]; then confirm="y"
    elif [[ "$JSON_MODE" == "true" ]]; then
        err "Nothing removed: --json cannot ask – preview with --dry-run, then run again with --force"
        confirm="n"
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
    fi
    # libvirt VMs (on Proxmox they are gone already; CL_DOMS stays for the JSON result)
    is_pve || for d in "${CL_DOMS[@]}"; do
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
        umount "$LEGACY_MOUNT_POINT" && log "Unmounted $LEGACY_MOUNT_POINT"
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

pve_template_name() { local b; b=$(basename "$HSIMAGE" .qcow2); echo "hs-tmpl-${b//[^A-Za-z0-9.-]/-}"; }

pve_ensure_template() {
    local name id
    name=$(pve_template_name)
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

# Config drive: 16 MiB FAT image with /COPY_TO_HAMMERSPACE and /etc/installer.yaml.
# Written with mtools, without a loop mount: parallel runs share no mount point.
deploy_config_drive() {
    local empty
    local -a fat_args
    command -v mcopy >/dev/null 2>&1 && command -v mmd >/dev/null 2>&1 \
        || { err "mtools missing (mcopy/mmd) – install it: dnf install mtools / apt install mtools"; exit 1; }
    empty=$(mktemp)
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        HOSTNAME=$(node_hostname "$nid")
        DIR="$(node_dir "$HOSTNAME")"
        IMAGE_PATH="$DIR/$CONFIG_DRIVE_IMAGE"
        rm -f -- "$IMAGE_PATH"
        truncate -s 16M "$IMAGE_PATH"
        chmod 644 "$IMAGE_PATH"
        # a CD-ROM (PVE) has 2048-byte sectors, the file system must use them too
        if is_pve; then fat_args=(-S 2048); else fat_args=(-F 32); fi
        mkfs.vfat "${fat_args[@]}" "$IMAGE_PATH" >/dev/null 2>&1 || { err "mkfs.vfat failed for $IMAGE_PATH"; exit 1; }
        mmd -i "$IMAGE_PATH" ::/etc
        mcopy -n -i "$IMAGE_PATH" "$empty" ::/COPY_TO_HAMMERSPACE
        mcopy -n -i "$IMAGE_PATH" "$DIR/installer.yaml" ::/etc/installer.yaml
        log "Created config drive for $HOSTNAME"
    done
    rm -f -- "$empty"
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
# Disk order as with libvirt: vda root, vdb... data. The config drive must not be a virtio/SCSI
# disk: the DSX installer (5.3.1) takes every such disk as a data disk - also into a RAID - and
# only skips CD-ROMs and USB disks. libvirt: USB disk, PVE: CD-ROM.
# PVE only attaches volumes of a storage, so the config drive image is imported into a small
# volume on PVE_STORAGE (CD-ROM in slot PVE_CD_SLOT) and the file (with cluster.password) deleted.
PVE_CD_SLOT="ide2"
pve_deploy_vms() {
    local nid host dir id ha vcpus mem data disks i cd_vol mac
    local -a fw_args=() data_args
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
            vcpus=$ANVIL_VM_VCPUS; mem=$ANVIL_VM_MEMORY; data=$ANVIL_VM_DISK_DATA_SIZE; disks=1
        else
            vcpus=$DSX_VM_VCPUS; mem=$DSX_VM_MEMORY; data=$DSX_VM_DISK_DATA_SIZE; disks=$DSX_VM_DATA_DISKS
        fi
        data_args=()
        for ((i = 0; i < disks; i++)); do data_args+=(--"virtio$((i + 1))" "$PVE_STORAGE:$data"); done
        log "Deploying $host (VMID $id, $vcpus vCPU, $mem MiB, data ${disks}x${data}G)..."
        # import-from does not work together with media=cdrom: import first, then attach
        pve_cmd qm disk import "$id" "$dir/$CONFIG_DRIVE_IMAGE" "$PVE_STORAGE"
        cd_vol=$(qm config "$id" | sed -n 's/^unused[0-9]*: \([^,]*\).*/\1/p' | tail -1)
        [[ -n "$cd_vol" ]] || { err "$host: import of the config drive failed"; exit 1; }
        mac=$(node_mac "$nid")
        pve_cmd qm set "$id" --cores "$vcpus" --sockets 1 --memory "$mem" --balloon 0 \
            --cpu host --ostype l26 --machine q35 \
            --net0 "virtio${mac:+=$mac},bridge=$PVE_BRIDGE" \
            --"$PVE_CD_SLOT" "$cd_vol,media=cdrom" \
            "${data_args[@]}" \
            --serial0 socket --boot order=virtio0 \
            "${fw_args[@]}" \
            --tags "$PVE_TAG" \
            --description "Hammerspace node $host from $(basename "$INSTALLERSOURCE") (deploy.sh)"
        rm -f -- "$dir/$CONFIG_DRIVE_IMAGE"
        pve_cmd without_locks qm start "$id"
    done
}

deploy_vms() {
    if is_pve; then pve_deploy_vms; return; fi
    local graphics i data_disk mac
    local -a data_args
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
            VM_DATA_DISKS=1
        else
            # ha_mode missing or null -> DSX
            VM_VCPUS=$DSX_VM_VCPUS
            VM_MEMORY=$DSX_VM_MEMORY
            VM_DISK_DATA_SIZE=$DSX_VM_DISK_DATA_SIZE
            VM_DATA_DISKS=$DSX_VM_DATA_DISKS
        fi

        data_args=()
        for ((i = 0; i < VM_DATA_DISKS; i++)); do
            data_disk="$DIR/data$i.img"
            [[ -f "$data_disk" ]] || log_cmd qemu-img create -f raw "$data_disk" "${VM_DISK_DATA_SIZE}G"
            data_args+=(--disk "path=$data_disk,format=raw,bus=virtio")
        done
        log "Deploying $HOSTNAME (data ${VM_DATA_DISKS}x${VM_DISK_DATA_SIZE}G)..."
        mac=$(node_mac "$nid")
        log_cmd virt-install \
            --name "$HOSTNAME" \
            --vcpus "$VM_VCPUS" \
            --memory "$VM_MEMORY" \
            --cpu host-model,+topoext \
            --os-variant "$VM_OS_VARIANT" \
            $VM_IMPORT \
            "${boot_args[@]}" \
            --disk path="$DIR/$ROOT_DISK",format=qcow2,bus=virtio \
            --disk path="$DIR/$CONFIG_DRIVE_IMAGE",format=raw,bus=usb \
            "${data_args[@]}" \
            --network "network=$KVMBRIDGE,model=virtio${mac:+,mac=$mac}" \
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
    NODES_TABLE=""; NODES_TOTAL=0; NODES_JSON=()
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
            NODES_JSON+=("{\"name\":$(jstr "$host"),\"in_cluster\":false,\"online\":false}")
            missing=$((missing + 1)); continue
        fi
        IFS='|' read -r name type mode state ver <<< "$line"
        NODES_JSON+=("{\"name\":$(jstr "$host"),\"in_cluster\":true,\"type\":$(jstr "$type"),\"mode\":$(jstr "$mode"),\"state\":$(jstr "$state"),\"version\":$(jstr "$ver"),\"online\":$( [[ "$mode" == "ONLINE" ]] && echo true || echo false)}")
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
            VERIFY_URL="https://$ip:$VERIFY_PORT"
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
                local vol
                vol=$(qm config "$vm" | sed -n "s/^$target: \([^,]*\).*/\1/p")
                # eject the CD (also in a running VM), then delete its volume
                qm set "$vm" --"$target" none,media=cdrom >/dev/null
                if [[ "$(qm config "$vm" --current)" == *"$vol"* ]]; then
                    warn "  $host: config drive ($target) could not be ejected – run --remove-config-drives again after a VM stop"
                    CD_PENDING+=("$host")
                    continue
                fi
                pvesm free "$vol" >/dev/null || warn "  $host: volume $vol could not be deleted"
                rm -f -- "$img"
                log "  $host: config drive ($target, $vol) detached and deleted"
                CD_REMOVED+=("$host")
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
            CD_REMOVED+=("$host")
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
#            STATUS / PLAN / JSON
#############################################

jarr() { local o="" x; for x in "$@"; do o+="${o:+,}$(jstr "$x")"; done; printf '[%s]' "$o"; }

# Sets N_ROLE (anvil|dsx), N_HA, N_VCPUS, N_MEM (MiB), N_DATA (GiB per disk), N_DISKS for node id $1
node_size() {
    N_HA=$(yq -r ".nodes[\"$1\"].ha_mode" "$INSTALLERSOURCE" 2>/dev/null || echo "null")
    if [[ "$N_HA" != "null" ]]; then
        N_ROLE=anvil; N_VCPUS=$ANVIL_VM_VCPUS; N_MEM=$ANVIL_VM_MEMORY; N_DATA=$ANVIL_VM_DISK_DATA_SIZE; N_DISKS=1
    else
        N_ROLE=dsx; N_HA=""; N_VCPUS=$DSX_VM_VCPUS; N_MEM=$DSX_VM_MEMORY; N_DATA=$DSX_VM_DISK_DATA_SIZE; N_DISKS=$DSX_VM_DATA_DISKS
    fi
}

# Data layout the Hammerspace installer (5.3.1) builds from the node's storage.options in the YAML:
# none = one volume per disk, raid0 = one stripe, raid1 = mirrored pairs, raid0+raid1 = RAID10.
# Sets N_RAID (none|raid0|raid1|raid10) and N_LAYOUT (text) for node id $1; needs node_size first.
node_raid() {
    local o r0=false r1=false
    while IFS= read -r o; do
        case "$o" in
            raid0) r0=true ;;
            raid1) r1=true ;;
            ""|null) ;;
            *) warn "$(node_hostname "$1"): unknown storage option '$o' in the YAML (known: raid0, raid1)" ;;
        esac
    done < <(yq -r "(.nodes[\"$1\"].storage.options // []) | .[]" "$INSTALLERSOURCE" 2>/dev/null || true)
    case "$r0$r1" in
        truetrue)  N_RAID=raid10; N_LAYOUT="RAID10 over $N_DISKS disks" ;;
        truefalse) N_RAID=raid0;  N_LAYOUT="RAID0 over $N_DISKS disks"
                   [[ $N_DISKS -eq 1 ]] && N_LAYOUT="1 disk, raid0 has no effect" ;;
        falsetrue) N_RAID=raid1;  N_LAYOUT="$((N_DISKS / 2)) RAID1 pair(s)" ;;
        *)         N_RAID=none;   N_LAYOUT="$N_DISKS single disk(s)" ;;
    esac
    return 0
}

# Refuse RAID modes the number of data disks does not allow (before anything is changed)
check_data_disks() {
    local nid min
    while IFS= read -r nid; do
        node_size "$nid"
        node_raid "$nid"
        case "$N_RAID" in
            raid1)  min=2 ;;
            raid10) min=4 ;;
            *)      continue ;;
        esac
        if (( N_DISKS < min || N_DISKS % 2 )); then
            err "$(node_hostname "$nid"): $N_RAID needs an even number of data disks, at least $min, not $N_DISKS (storage.options in the YAML, --dsx-data-disks)"
            exit 1
        fi
    done < <(node_ids)
}

# Memory (MiB) of all running VMs except the nodes of this YAML (those get replaced)
other_vms_memory() {
    local own="" nid name kib sum=0
    while IFS= read -r nid; do own+=" $(node_hostname "$nid") "; done < <(node_ids)
    if is_pve; then
        while read -r name kib; do
            [[ "$own" == *" $name "* ]] || sum=$((sum + kib))
        done < <(qm list 2>/dev/null | awk 'NR > 1 && $3 == "running" {print $2, $4}')
    else
        while IFS= read -r name; do
            [[ -z "$name" || "$own" == *" $name "* ]] && continue
            kib=$(virsh dominfo "$name" 2>/dev/null | awk '/^Max memory:/ {print $3}')
            sum=$((sum + ${kib:-0} / 1024))
        done < <(virsh list --name 2>/dev/null)
    fi
    echo "$sum"
}

# Totals of this deployment against the host. Counts the assigned memory, not the used one: a VM
# may use all of it later, and a host without swap then kills VMs. Too little memory is refused
# before anything is changed, overbooked CPUs are only slow and get a warning. Sets TOTALS_JSON.
check_host_capacity() {
    local nid nodes=0 cpus=0 mem=0 host_cpus host_mem others free
    while IFS= read -r nid; do
        node_size "$nid"
        nodes=$((nodes + 1)); cpus=$((cpus + N_VCPUS)); mem=$((mem + N_MEM))
    done < <(node_ids)
    host_cpus=$(getconf _NPROCESSORS_ONLN)   # online CPUs; nproc --all counts hot-plug slots
    host_mem=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
    others=$(other_vms_memory)
    free=$((host_mem - HOST_RESERVE_MB - others))
    (( free < 0 )) && free=0
    TOTALS_JSON="\"size\":$(jstr "$VM_SIZE"),\"totals\":{\"nodes\":$nodes,\"vcpus\":$cpus,\"memory_mib\":$mem},\"host\":{\"cpus\":$host_cpus,\"memory_mib\":$host_mem,\"other_vms_mib\":$others,\"reserve_mib\":$HOST_RESERVE_MB,\"available_mib\":$free}"
    log "Size $VM_SIZE: $nodes nodes, $cpus vCPUs, $((mem / 1024)) GiB memory; host: $host_cpus CPUs, $((free / 1024)) of $((host_mem / 1024)) GiB available"
    (( cpus > host_cpus )) && warn "CPUs overbooked: $cpus vCPUs on $host_cpus host CPUs"
    if (( mem > free )); then
        local msg="not enough memory: $nodes nodes need $mem MiB, available are $free MiB ($host_mem MiB minus $others MiB for other running VMs and $HOST_RESERVE_MB MiB for the host)"
        if [[ "$MEMORY_CHECK" == "true" ]]; then
            err "$msg; use a smaller --size, fewer nodes or --no-memory-check"
            exit 1
        fi
        warn "$msg"
    fi
    return 0
}

# Sets N_EXISTS, N_STATE, N_VMID, N_CD (config drive attached) for host $1
node_vm_state() {
    local host=$1 img
    N_EXISTS=false; N_STATE=""; N_VMID=""; N_CD=false
    if is_pve; then
        N_VMID=$(pve_vmid "$host")
        [[ -z "$N_VMID" ]] && return 0
        N_EXISTS=true
        N_STATE=$(qm status "$N_VMID" 2>/dev/null | awk '{print $2}')
        [[ "$(qm config "$N_VMID" 2>/dev/null | awk -v s="$PVE_CD_SLOT:" '$1 == s && /size=16M/')" ]] && N_CD=true
    else
        virsh dominfo "$host" >/dev/null 2>&1 || return 0
        N_EXISTS=true
        N_STATE=$(virsh domstate "$host" 2>/dev/null | head -1)
        img="$(node_dir "$host")/$CONFIG_DRIVE_IMAGE"
        [[ "$(virsh domblklist "$host" 2>/dev/null | awk -v p="$img" '$2 == p')" ]] && N_CD=true
    fi
    return 0
}

# --status: VMs of the YAML, no login. Sets STATUS_JSON.
show_status() {
    local nid host ip line
    STATUS_JSON=()
    log "Nodes in $(basename "$INSTALLERSOURCE") on $PLATFORM:"
    log "$(printf '  %-16s %-6s %-15s %-10s %-6s %s' NODE ROLE IP STATE VMID CONFIG-DRIVE)"
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        host=$(node_hostname "$nid")
        ip=$(node_ip "$nid")
        node_size "$nid"
        node_vm_state "$host"
        log "$(printf '  %-16s %-6s %-15s %-10s %-6s %s' "$host" "$N_ROLE" "${ip:--}" \
            "$([[ "$N_EXISTS" == "true" ]] && echo "${N_STATE:-?}" || echo "no VM")" "${N_VMID:--}" \
            "$([[ "$N_CD" == "true" ]] && echo attached || echo -)")"
        STATUS_JSON+=("{\"name\":$(jstr "$host"),\"role\":$(jstr "$N_ROLE"),\"ha_mode\":$(jstr "$N_HA"),\"ip\":$(jstr "$ip"),\"vm\":$(jbool "$N_EXISTS"),\"state\":$(jstr "$N_STATE"),\"vmid\":$(jnum "$N_VMID"),\"config_drive\":$(jbool "$N_CD")}")
    done
    management_ip
    [[ -n "$MGMT_IP" ]] && log "Management: https://$MGMT_IP:$VERIFY_PORT ($MGMT_KIND)"
}

# Base image / Proxmox template as JSON object
image_json() {
    local o="{\"path\":$(jstr "$HSIMAGE"),\"exists\":$([[ -f "$HSIMAGE" ]] && echo true || echo false)"
    if is_pve; then
        local tn tid
        tn=$(pve_template_name); tid=$(pve_vmid "$tn")
        o+=",\"template\":$(jstr "$tn"),\"template_vmid\":$(jnum "$tid")"
    fi
    printf '%s}' "$o"
}

cleanup_targets_json() {
    printf '{"vms":%s,"dirs":%s,"pools":%s,"kept_templates":%s}' \
        "$(jarr "${CL_DOMS[@]}")" "$(jarr "${CL_DIRS[@]}")" "$(jarr "${CL_POOLS[@]}")" "$(jarr "${CL_TEMPLATES[@]}")"
}

show_cleanup_targets() {
    local d
    if [[ ${#CL_DOMS[@]} -eq 0 && ${#CL_DIRS[@]} -eq 0 && ${#CL_POOLS[@]} -eq 0 ]]; then
        log "  nothing to remove"
    fi
    for d in "${CL_DOMS[@]}";  do log "  remove VM    $d"; done
    for d in "${CL_POOLS[@]}"; do log "  remove pool  $d"; done
    for d in "${CL_DIRS[@]}";  do log "  remove dir   $d"; done
    for d in "${CL_TEMPLATES[@]}"; do log "  keep template $d"; done
}

# --dry-run of a deployment: what would be removed and created. Sets PLAN_JSON.
show_plan() {
    local nid host ip create="" tn tid
    collect_cleanup_targets config
    log "Plan (dry run, nothing changed):"
    show_cleanup_targets
    if is_pve; then
        tn=$(pve_template_name); tid=$(pve_vmid "$tn")
        if [[ -n "$tid" ]]; then log "  use template $tn (VMID $tid)"
        else log "  import $(basename "$HSIMAGE") into a new template $tn"; fi
    else
        log "  qcow2 overlays on $HSIMAGE"
    fi
    [[ -f "$HSIMAGE" || -n "${tid:-}" ]] || warn "  base image $HSIMAGE does not exist"
    mapfile -t NODE_IDS < <(node_ids)
    for nid in "${NODE_IDS[@]}"; do
        host=$(node_hostname "$nid")
        ip=$(node_ip "$nid")
        node_size "$nid"
        node_raid "$nid"
        log "$(printf '  create %-16s %-6s %-15s %2s vCPU %6s MiB  data %sx%sG (%s)  %s' "$host" "$N_ROLE" "${ip:--}" \
            "$N_VCPUS" "$N_MEM" "$N_DISKS" "$N_DATA" "$N_LAYOUT" "$BOOT_MODE")"
        create+="${create:+,}{\"name\":$(jstr "$host"),\"role\":$(jstr "$N_ROLE"),\"ha_mode\":$(jstr "$N_HA"),\"ip\":$(jstr "$ip"),\"mac\":$(jstr "$(node_mac "$nid")"),\"vcpus\":$N_VCPUS,\"memory_mib\":$N_MEM,\"data_gib\":$N_DATA,\"data_disks\":$N_DISKS,\"raid\":$(jstr "$N_RAID"),\"layout\":$(jstr "$N_LAYOUT")}"
    done
    PLAN_JSON="\"remove\":$(cleanup_targets_json),\"create\":[$create],\"firmware\":$(jstr "$BOOT_MODE"),\"image\":$(image_json)"
}

verify_json_fields() {   # $1 = return code of verify_cluster
    local url=$VERIFY_URL
    if [[ -z "$url" ]]; then
        management_ip
        [[ -n "$MGMT_IP" ]] && url="https://$MGMT_IP:$VERIFY_PORT"
    fi
    printf '"cluster_ok":%s,"state":%s,"url":%s,"nodes_state":%s,"nodes":[%s],"config_drives_removed":%s,"config_drives_pending":%s' \
        "$([[ $1 -eq 0 ]] && echo true || echo false)" "$(jstr "$VERIFY_STATE")" "$(jstr "$url")" \
        "$(jstr "$NODES_STATE")" "$(IFS=,; echo "${NODES_JSON[*]}")" \
        "$(jarr "${CD_REMOVED[@]}")" "$(jarr "${CD_PENDING[@]}")"
}

json_head() {   # $1 = action, $2 = ok (true|false)
    printf '{"ok":%s,"action":%s,"version":%s,"platform":%s,"config":%s' "$2" "$(jstr "$1")" \
        "$(jstr "$SCRIPT_VERSION")" "$(jstr "$PLATFORM")" "$(jstr "$INSTALLERSOURCE")"
}

#############################################
#                   MAIN
#############################################

main() {
    parse_args "$@"
    setup_output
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
        local scope=all
        if [[ "$CONFIG_SET" == "true" ]]; then
            [[ -f "$INSTALLERSOURCE" ]] || { err "Installer YAML missing: $INSTALLERSOURCE"; exit 1; }
            scope=config
            log "Cleanup limited to the nodes in $INSTALLERSOURCE"
        fi
        if [[ "$DRY_RUN" == "true" ]]; then
            collect_cleanup_targets "$scope"
            log "Cleanup plan (dry run, nothing changed):"
            show_cleanup_targets
            json_emit "$(json_head cleanup true),\"scope\":\"$scope\",\"dry_run\":true,\"would_remove\":$(cleanup_targets_json)"
            exit 0
        fi
        [[ "$scope" == "config" ]] && lock_config
        take_lock global 900
        start_log cleanup
        run_cleanup "$scope"
        if [[ "$CLEANUP_DECLINED" == "true" ]]; then
            log "Cleanup aborted, nothing removed."
            json_emit "$(json_head cleanup false),\"scope\":\"$scope\",\"dry_run\":false,\"error\":$(jstr "${LAST_ERROR:-declined}"),\"would_remove\":$(cleanup_targets_json)"
            [[ "$JSON_MODE" == "true" ]] && exit 1
        else
            log "Cleanup completed (no deployment executed)."
            json_emit "$(json_head cleanup true),\"scope\":\"$scope\",\"dry_run\":false,\"removed\":$(cleanup_targets_json)"
        fi
        exit 0
    fi

    [[ -f "$INSTALLERSOURCE" ]] || { err "Installer YAML missing: $INSTALLERSOURCE"; exit 1; }

    if [[ "$STATUS_ONLY" == "true" ]]; then
        show_status
        json_emit "$(json_head status true),\"image\":$(image_json),\"management\":$(jstr "${MGMT_IP:+https://$MGMT_IP:$VERIFY_PORT}"),\"nodes\":[$(IFS=,; echo "${STATUS_JSON[*]}")]"
        exit 0
    fi

    if [[ "$REMOVE_CD_ONLY" == "true" ]]; then
        local rrc=0
        lock_config
        start_log remove-config-drives
        remove_config_drives "$WAIT" || rrc=$?
        show_status >/dev/null
        json_emit "$(json_head remove-config-drives "$([[ $rrc -eq 0 ]] && echo true || echo false)"),\"config_drives_removed\":$(jarr "${CD_REMOVED[@]}"),\"config_drives_pending\":$(jarr "${CD_PENDING[@]}"),\"nodes\":[$(IFS=,; echo "${STATUS_JSON[*]}")]"
        exit "$rrc"
    fi

    if [[ "$VERIFY_ONLY" == "true" ]]; then
        local vrc=0 crc=0
        lock_config
        start_log verify
        verify_cluster "$WAIT" || vrc=$?
        [[ $vrc -eq 0 ]] && { remove_config_drives "$WAIT" || crc=$?; }
        json_emit "$(json_head verify "$([[ $vrc -eq 0 && $crc -eq 0 ]] && echo true || echo false)"),$(verify_json_fields "$vrc")"
        [[ $vrc -ne 0 ]] && exit "$vrc"
        exit "$crc"
    fi

    [[ "$CHECK_ONLY" == "true" ]] || check_data_disks
    if [[ "$DRY_RUN" != "true" && "$CHECK_ONLY" != "true" ]]; then
        if ! is_pve || [[ -z "$(pve_vmid "$(pve_template_name)")" ]]; then
            [[ -f "$HSIMAGE" ]] || { err "HS image missing: $HSIMAGE"; exit 1; }
        fi
        lock_config
        start_log deploy
    fi

    local start_time
    start_time=$(date +%s)
    check_kvm
    check_stp_settings
    check_firewall
    check_dns
    if [[ "$CHECK_ONLY" == "true" ]]; then
        log "Checks completed (--check, no deployment executed)."
        json_emit "$(json_head check true),\"dns_findings\":$DNS_FINDINGS,\"dns\":[$(IFS=,; echo "${DNS_JSON[*]}")],\"image\":$(image_json)"
        exit 0
    fi
    check_host_capacity
    if [[ "$DRY_RUN" == "true" ]]; then
        show_plan
        json_emit "$(json_head deploy true),\"dry_run\":true,$TOTALS_JSON,$PLAN_JSON,\"dns_findings\":$DNS_FINDINGS,\"dns\":[$(IFS=,; echo "${DNS_JSON[*]}")]"
        exit 0
    fi

    run_cleanup config
    [[ "$CLEANUP_DECLINED" == "true" ]] && { err "Cleanup aborted."; exit 1; }
    deploy_configs
    # VMIDs / template import / clones: one run at a time on this host
    take_lock global 900
    create_root_disks
    deploy_config_drive
    deploy_vms
    flock -u "${LOCK_FDS[-1]}"
    if is_pve; then
        qm list | while IFS= read -r l; do log "$l"; done
    else
        virsh list --all | while IFS= read -r l; do log "$l"; done
    fi
    show_vnc_ports
    local duration=$(( $(date +%s) - start_time ))
    log "Total deployment time: ${duration}s ($(printf "%dm %ds" $((duration/60)) $((duration%60))))"

    local vrc=0 crc=0
    if [[ "$WAIT" == "true" ]]; then
        verify_cluster true || vrc=$?
        [[ $vrc -eq 0 ]] && { remove_config_drives true || crc=$?; }
        duration=$(( $(date +%s) - start_time ))
        log "Total time incl. installation: $(printf "%dm %ds" $((duration/60)) $((duration%60)))"
    else
        log "The installation inside the VMs takes several minutes. Check it later with:"
        log "  $0 --verify --config $INSTALLERSOURCE"
        management_ip
        [[ -n "$MGMT_IP" ]] && log "  Web UI / API afterwards: https://$MGMT_IP:$VERIFY_PORT ($MGMT_KIND)"
    fi
    show_status >/dev/null
    local vj=""
    [[ "$WAIT" == "true" ]] && vj=",\"verify\":{$(verify_json_fields "$vrc")}"
    json_emit "$(json_head deploy "$([[ $vrc -eq 0 && $crc -eq 0 ]] && echo true || echo false)"),\"dry_run\":false,\"size\":$(jstr "$VM_SIZE"),\"waited\":$(jbool "$WAIT"),\"duration_s\":$(( $(date +%s) - start_time )),\"nodes\":[$(IFS=,; echo "${STATUS_JSON[*]}")]$vj"
    [[ $vrc -ne 0 ]] && exit "$vrc"
    exit "$crc"
}

main "$@"
exit 0
