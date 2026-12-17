Hammerspace Autodeployment Script for KVM-based cluster deployment

Overview
This script automates the deployment of a Hammerspace cluster (standalone Anvil or HA pair, plus DSX nodes) on a KVM host.
It validates the environment, prepares per-node data, launches all VMs and can wait until the cluster is up.

Requirements:
- installer.yaml: definition of the Hammerspace cluster, which sets up the Hammerspace appliance after the VM was started
- Hammerspace qcow2 image (this version tested with 5.3.1-1242 on Rocky Linux 10.3; 5.1 and 5.2 ran with
  the previous version of the script)
- KVM host with virt-install, a Linux bridge (default br0), yq (mikefarah v4), qemu-img, dosfstools, curl,
  mtools (for --uefi); dig (bind-utils) for the DNS check
- run as root

Key Features:
- Works with Rocky / RHEL 9 and 10 and Ubuntu 22.04 or later
- Automatic detection of KVM bridges and STP configuration
- DNS check of all nodes (A and PTR record, IP already in use) – information only, never aborts
- Node root disks are thin qcow2 overlays on the base image: a deployment takes seconds and a few MB
- VNC protected with a password (default: cluster.password from the YAML, first 8 characters)
- Verify that the cluster is up via the management API, optionally waiting for the installation
- Cleanup of VMs, node directories, libvirt storage pools and UEFI NVRAM, with a preview and a prompt
- Snap-based yq auto-detection and fix for Ubuntu
- Interactive or fully automatic (--force) modes

Command Line Options
--config FILE      Installer YAML (default: installer.yaml next to the script)
--image FILE       Hammerspace qcow2 base image (default: HSIMAGE in deploy.sh, next to the script)
--vnc-password PW  VNC password (default: cluster.password from the YAML, 'none' = no password)
--uefi             UEFI firmware (OVMF, Secure Boot off) instead of BIOS, see Notes
--force            Skips all interactive prompts and runs in non-interactive mode
--check            Only runs the checks (KVM, STP, firewall, DNS), no deployment
--verify           Only checks whether the deployed Hammerspace is up and prints its URL
--wait             Waits up to 45 minutes until Hammerspace is up (after a deployment, or with --verify)
--cleanup          Removes all Hammerspace VMs, node directories and libvirt pools below the script
                   directory. Shows everything first and asks; base images are kept
--help             Displays usage instructions and exits

Examples
./deploy.sh                                       deploy installer.yaml with the default image
./deploy.sh --config installer-cluster.yaml --wait   deploy and wait until the cluster is up
./deploy.sh --verify                              is the cluster up? prints https://<IP>:8443
./deploy.sh --cleanup                             show and remove everything deployed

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
--verify logs in to https://<IP>:8443/mgmt/v1.2/rest/login as admin with cluster.password from the YAML.
<IP> is the cluster VIP (cluster.metadata.ips) or, without one, the IP of the Anvil.
- "EULA not accepted" or a successful login: the cluster is up and the password works.
  Accept the EULA once in the web UI.
- "Access denied.": the API is up, but the password from the YAML was not accepted.
The password is passed to curl via stdin, not on the command line.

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
- virt-install creates a libvirt storage pool per node directory; --cleanup removes these as well.
