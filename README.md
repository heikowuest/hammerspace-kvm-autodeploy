Hammerspace Autodeployment Script for KVM-based cluster deployment (libvirt or Proxmox VE)

Overview
This script automates the deployment of a Hammerspace cluster (standalone Anvil or HA pair, plus DSX nodes) on a KVM host
with libvirt or on Proxmox VE.
It validates the environment, prepares per-node data, launches all VMs and can wait until the cluster is up.

Requirements:
- An installer YAML (passed with --config): definition of the Hammerspace cluster. deploy.sh copies it to every
  node as installer.yaml on a small config drive; the appliance sets itself up from it on first boot.
  Templates: examples/installer-standalone.yaml (Anvil + DSX) and examples/installer-cluster.yaml
  (HA Anvil pair with VIP + 2 DSX). Copy one, set your IPs, hostnames and password.
- Hammerspace qcow2 image (this version tested with 5.3.1-1242 on Rocky Linux 10.3; 5.1 and 5.2 ran with
  the previous version of the script)
- libvirt: KVM host with virt-install, a Linux bridge (default br0)
- Proxmox VE 9: a bridge (default vmbr0) and a VM storage (default local-zfs), see "Proxmox VE" below
- yq from https://github.com/mikefarah/yq (v4; not the Debian/Ubuntu "yq" package, which is a different
  tool), qemu-img, dosfstools, mtools (config drive and --uefi), curl; dig (bind-utils / dnsutils) for the
  DNS check; flock (util-linux)
- run as root

Key Features:
- Works with Rocky / RHEL 9 and 10, Ubuntu 22.04 or later (libvirt) and Proxmox VE 9
- Automatic detection of KVM bridges and STP configuration
- DNS check of all nodes (A and PTR record, IP already in use) – information only, never aborts
- Node root disks are thin qcow2 overlays on the base image: a deployment takes seconds and a few MB
- VNC protected with a password (default: cluster.password from the YAML, first 8 characters)
- Verify that the cluster is up via the management API, optionally waiting for the installation
- Cleanup of VMs, node directories, libvirt storage pools and UEFI NVRAM, with a preview and a prompt
- Removes the config drive (contains the cluster password) from every node once its installation is finished
- Snap-based yq auto-detection and fix for Ubuntu
- Interactive or fully automatic (--force) modes

Command Line Options
--config FILE      Installer YAML (required, except for --cleanup and --help)
--image FILE       Hammerspace qcow2 base image (default: HSIMAGE in deploy.sh, next to the script)
--size NAME        CPUs and memory per node: minimal, standard (default) or recommended, see "VM sizes"
--no-memory-check  Deploys even if the memory of all running VMs would not fit on the host
--anvil-data-size N  Size of the Anvil data disk in GiB (default: 100)
--dsx-data-size N  Size of each DSX data disk in GiB (default: 50)
--dsx-data-disks N  Number of data disks per DSX, 1-8 (default: 1), see "Data disks and RAID"
--platform P       libvirt or proxmox (default: proxmox if "qm" exists, else libvirt)
--vnc-password PW  VNC password (default: cluster.password from the YAML, 'none' = no password)
--uefi             UEFI firmware (OVMF, Secure Boot off) instead of BIOS, see Notes
--force            Skips all interactive prompts and runs in non-interactive mode
--check            Only runs the checks (KVM, STP, firewall, DNS), no deployment
--verify           Only checks whether the deployed Hammerspace is up and prints its URL
--wait             Waits up to 45 minutes until Hammerspace is up (after a deployment, or with --verify)
--remove-config-drives  Only detaches and deletes the config drives of finished nodes (no login)
--cleanup          Removes Hammerspace VMs, node directories and libvirt pools. With --config only the
                   nodes of that YAML (other deployments stay); without --config everything below the
                   script directory. Shows everything first and asks; base images are kept
--status           Shows the VMs of the YAML (state, VMID, config drive attached), no login
--dry-run          With a deployment or --cleanup: only shows what would be removed and created
--json             Prints the result as one JSON object on stdout, log lines go to stderr
--log-file FILE    Log file of this run (default: logs/<yaml>-<action>-<time>.log, mode 0600)
--no-log           Writes no log file
--help             Displays usage instructions and exits

Examples
./deploy.sh --config my-standalone.yaml                 deploy with the default image
./deploy.sh --config my-cluster.yaml --wait             deploy and wait until all nodes are ONLINE
./deploy.sh --config my-cluster.yaml --dsx-data-disks 3 --dsx-data-size 200   three 200 GiB data disks per DSX
./deploy.sh --config my-cluster.yaml --size minimal --wait   smallest nodes, e.g. for a cluster with many DSX
./deploy.sh --config my-cluster.yaml --verify           is the cluster up? prints https://<IP>:8443
./deploy.sh --cleanup                                   show and remove everything deployed (no --config needed)
./deploy.sh --cleanup --config my-standalone.yaml       remove only the nodes of this YAML
./deploy.sh --config my-cluster.yaml --status --json   state of all nodes as JSON
./deploy.sh --config my-cluster.yaml --dry-run          what a deployment would remove and create
./deploy.sh --config my-standalone.yaml --image /var/lib/vz/import/hammerspace-5.3.1-1242.qcow2 --wait
                                                        on Proxmox VE (image in the import directory)

Deployment Workflow

1. KVM & Bridge Validation
- Checks KVM kernel modules, virt-install availability, and bridge setup.

2. STP / Edge-Port Check
- Warns if STP is enabled on the bridge (delays VM networking).

3. Firewall Overview
- Displays the current firewall configuration.

4. DNS Check
- Compares hostname and IP of every node with its A and PTR record and pings IPs of nodes that do not exist yet.

5. Cleanup
- Removes existing VMs, directories and libvirt pools of the nodes in the YAML (asks first unless --force).

6. Configuration & Deployment
- Creates per-node YAMLs, qcow2 overlays on the base image, config drives, and runs virt-install for each VM.

7. Summary, VNC Ports and Verify
- Displays the VM list and VNC ports. With --wait it waits until the management API answers.

Verify
--verify logs in to https://<IP>:8443/mgmt/v1.2/rest/login as admin with cluster.password from the YAML,
then reads GET /nodes (HTTP basic auth, works before the EULA is accepted) and checks that every node of the
YAML is in the cluster and ONLINE (with type and software version). Exit code 0 only if all nodes are ONLINE.
<IP> is the cluster VIP (cluster.metadata.ips) or, without one, the IP of the Anvil.
- "EULA not accepted" or a successful login: the cluster is up and the password works.
  Accept the EULA once in the web UI.
- "Access denied.": the API is up, but the password from the YAML was not accepted.
The password is passed to curl via stdin or a temporary 0600 file, never on the command line.

Config drives
Each node gets a small config drive with its installer.yaml (incl. cluster.password). It is only needed for
the first installation. --verify and --wait detach the drives once GET /nodes reports every node ONLINE
(live, no reboot) and delete them. --remove-config-drives does only this, without logging in;
then "finished" is detected per node from open ports: a Standalone or Primary Anvil answers on port 8443,
a Secondary Anvil (passive; SSH on its own IP opens early in the installer, so it is no signal) when the cluster VIP answers,
a DSX when it serves NFS (port 2049). Nodes that are not finished keep their drive; run the command again later.
The per-node installer.yaml copies are created with mode 600.

Automation (--json, --dry-run, logs, locks)
For scripts and tools (e.g. an MCP server) deploy.sh can be driven without prompts:
- --json prints exactly one JSON object on stdout; all log lines go to stderr. Every object has
  "ok", "action", "version", "platform", "config" and "log"; errors are {"ok":false,"error":"..."}.
  Actions: status (nodes with role, IP, VM state, VMID, config drive), check (DNS results per node),
  deploy with --dry-run (what would be removed and created), deploy (nodes, with --wait also the
  verify result), verify (URL, nodes from GET /nodes, config drives removed), cleanup, remove-config-drives.
- --dry-run shows the plan of a deployment or cleanup and changes nothing. With --json, cleanup never
  asks: preview with --dry-run, then run with --force.
- Every deploy, cleanup, verify and remove-config-drives run writes a log file (logs/, mode 0600).
- Runs on the same YAML are mutually exclusive (lock files in .locks/); creating VMs and cleanup without
  --config also take a host-wide lock. --status, --check and --dry-run take no lock.
- The config drive is written with mtools (no loop mount), so parallel runs share no mount point.
- Exit codes: 0 = ok / cluster up, 1 = error or cluster not (yet) complete.

VM sizes (--size)
--size         Anvil               DSX
minimal        4 CPUs / 16 GiB     2 CPUs /  4 GiB     minimum of the Hammerspace installer; many nodes on one host
standard       8 CPUs / 16 GiB     4 CPUs /  8 GiB     default
recommended   16 CPUs / 64 GiB     8 CPUs / 16 GiB     recommendation of the Hammerspace installer

--size only sets CPUs and memory, the disks have their own options. It is not stored in the YAML, so repeat it
when you deploy the same YAML again. --dry-run shows the totals of the deployment and what the host has left.
Before anything is changed, the script compares the memory of all nodes with the host: total memory minus the
memory assigned to other running VMs minus 4 GiB for the host (HOST_RESERVE_MB in deploy.sh). VMs of the same YAML
do not count, they are replaced. If it does not fit, the script stops; --no-memory-check turns this into a warning.
More vCPUs than the host has CPUs only give a warning: that works, but is slow.

Minimum and recommended values of the installer
The Hammerspace installer has minimum and recommended values per node type (read from the hardware check of
5.3.1-1242). With an installer YAML, as used here, the installer does not stop at this check, so
a node that is too small goes unnoticed.

                      Anvil                             DSX
                      minimum  recommended  script      minimum  recommended  script
CPUs                        4           16       8            2            8       4
Memory (GiB)               16           64      16            4           16       8
Boot disk (GB)             55          200     200*          50          100     200*
Data disks                  1            2       1            0            0       1
Size per data disk (GB)    20          200     100**         10           10      50**
*  virtual size of the base image; the node disk is a thin overlay (libvirt) or linked clone (Proxmox)
** GiB; change it with --anvil-data-size and --dsx-data-size, the number of DSX disks with --dsx-data-disks

The column "script" is --size standard. It is meant for a lab: at or above the minimum, mostly below the
recommendation. Its CPUs and memory are set at the top of deploy.sh (ANVIL_VM_VCPUS, ANVIL_VM_MEMORY, DSX_VM_VCPUS,
DSX_VM_MEMORY; memory in MiB), for libvirt and Proxmox alike. The Anvil already runs with the minimum memory, do
not go lower.

Data disks and RAID
Every Anvil gets one data disk, every DSX one or more (--dsx-data-disks). How the DSX combines its disks is
decided by the Hammerspace installer from storage.options of that node in the YAML (checked with 5.3.1-1242):
- no options:      every disk becomes a volume of its own (XFS)
- raid0:           one stripe (md RAID0, 64 KiB chunk) over all disks; no effect with a single disk
- raid1:           mirrored pairs, one volume per pair; even number of disks, at least 2
- raid0 and raid1: RAID10; even number of disks, at least 4
Example for a DSX node:
    storage:
      options:
        - raid0
The script refuses raid1 and RAID10 with too few or an odd number of disks before it changes anything, and
--dry-run shows the resulting layout per node. All data disks of a DSX have the same size.
The config drive is a USB disk (libvirt) or a CD-ROM (Proxmox): the DSX installer uses every virtio disk except
vda as a data disk. Versions before 2026-12-24.1 attached it as a virtio disk, so it ended up as an 11 MiB
volume /hsvol0 that is gone once the config drive has been removed (with raid0 the whole stripe is lost).

MAC addresses
Every VM gets a fixed MAC address made from the last three octets of its IPv4 address (x.1.2.30 ->
52:54:00:01:02:1e), on libvirt and Proxmox. A new VM on a reused IP therefore looks like the same device to
switches and network controllers; with random addresses UniFi, for example, reports an IP conflict for a few
minutes after a redeployment. --dry-run --json shows the address of each node.

Proxmox VE
On a Proxmox VE host (qm present, or --platform proxmox) the script uses qm/pvesm instead of virt-install/virsh:
- The base image is imported once into a template VM "hs-tmpl-<image name>" (first free VMID from 9000) on
  PVE_STORAGE (default local-zfs). Later deployments reuse it.
- Every node is a linked clone of the template (first free VMIDs from 9101): q35, CPU type host, virtio NIC on
  PVE_BRIDGE (default vmbr0), virtio disks as with libvirt (vda root, vdb... data), serial console.
  All VMs get the tag hs-autodeploy.
- PVE only attaches volumes of a storage: the config drive is imported as a 16 MiB volume, attached as CD-ROM (ide2), and the local image
  file (with cluster.password) is deleted right away. Removing the config drive deletes that volume.
- --uefi: OVMF with an EFI disk without pre-enrolled keys (Secure Boot off); the grubenv fix (see Notes) is
  written to the clone's disk.
- No VNC ports: the script prints links to the console in the Proxmox web UI ("qm terminal <VMID>" for the
  serial console). --vnc-password is ignored.
- --cleanup destroys the VMs incl. their disks (qm destroy --purge). Without --config it removes every VM
  tagged hs-autodeploy, but keeps the template; remove that with "qm destroy <VMID>" once no clone is left.
- Settings at the top of deploy.sh: PVE_STORAGE, PVE_BRIDGE, PVE_TEMPLATE_VMID, PVE_VMID_START, PVE_TAG.

Notes
- Keep the base image unchanged and in place as long as a VM deployed from it exists: the node disks are
  overlays and read from it.
- UEFI (--uefi) and the 5.3.1-1242 image: EFI/rocky/grubenv in the image lacks
  "net.ifnames=0 biosdevname=0 console=ttyS0,115200n8" (present in /boot/grub2/grubenv for BIOS).
  Without it the NIC is not named eth0 and the installer stops with
  "Device eth0 in pd-first-boot.cfg does not exist".
  With --uefi the script therefore adds these options to the grubenv inside each node's overlay
  (mtools + qemu-img/qemu-io, a few KB; the base image is not changed). If the image already has
  net.ifnames=0 there, nothing is changed, so the workaround switches itself off once the image is fixed.
  Set UEFI_GRUBENV_FIX=false in deploy.sh to disable it.
- VNC only uses the first 8 characters of a password.
- libvirt: virt-install creates a storage pool per node directory; --cleanup removes these as well.
