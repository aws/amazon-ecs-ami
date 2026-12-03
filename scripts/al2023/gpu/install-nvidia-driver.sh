#!/usr/bin/env bash
set -ex

# Only proceed for AL2023 GPU AMIs
if [[ $AMI_TYPE != "al2023"*"gpu" ]]; then
    exit 0
fi

# Set executable permissions and move kmod utils to /usr/bin
# kmod utilities are copied to /tmp by Packer
sudo chmod +x "/tmp/kmod-util"
sudo mv "/tmp/kmod-util" /usr/bin/

### Base System Preparation ###
# Install kernel development packages for current running kernel
RUNNING_KERNEL=$(uname -r)
sudo dnf install -y \
  "dnf-command(versionlock)" \
  "kernel-devel-${RUNNING_KERNEL}" \
  "kernel-headers-${RUNNING_KERNEL}" \
  "kernel-modules-extra-${RUNNING_KERNEL}" \
  "kernel-modules-extra-common-${RUNNING_KERNEL}" \
  dkms

# Lock kernel version to prevent automatic updates that could break DKMS modules
sudo dnf versionlock 'kernel*'

# Enable DKMS service
sudo systemctl enable --now dkms

# nvidia-release creates an nvidia repo file at /etc/yum.repos.d/amazonlinux-nvidia.repo
sudo dnf install -y nvidia-release

# Temporary fix: ISO regions cannot use dualstack URLs, remove them from the repo file
if [ -n "$AIR_GAPPED" ]; then
    echo "ISO regions cannot use dualstack URLs, removing from nvidia repo"
    sudo sed -i 's/\$dualstack//g' /etc/yum.repos.d/amazonlinux-nvidia.repo
fi

### NVIDIA driver trees ###
# The driver isn't installed into /usr here: each branch in nvidia_driver_branches_al2023 gets a driver tree under
# /opt/nvidia/<branch> (build-nvidia-trees.sh), with its kernel modules prebuilt for each flavor (open, proprietary,
# grid), and at boot each instance puts its branch's tree in place (nvidia-tree-setup.sh). Each branch's exact version
# is nvidia_driver_version_al2023_<branch> in the NVIDIA_DRIVER_VERSION file uploaded by Packer, kept current by
# check-update.sh; read_driver_branches reads them and fails the build if one is missing.

# Some regions do not have access to the GRID driver S3 bucket, skip GRID driver
skip_grid_driver=""
if [[ -n "$SKIP_GRID_DRIVER_REGIONS" ]] && echo "$SKIP_GRID_DRIVER_REGIONS" | grep -q -w "$REGION"; then
  skip_grid_driver="true"
  echo "Region ${REGION} is in list, skipping GRID driver"
fi

EC2_GRID_DRIVER_S3_BUCKET="ec2-linux-nvidia-drivers"

### Install the packages that don't depend on the driver's version ###
# NVIDIA installation doc: https://docs.nvidia.com/datacenter/tesla/driver-installation-guide/amazon-linux.html
# Amazon Linux 2023 repost: https://repost.aws/articles/ARwfQMxiC-QMOgWykD9mco1w/install-nvidia-gpu-driver-cuda-toolkit-nvidia-container-toolkit-on-amazon-ec2-instances-running-amazon-linux-2023-al2023
sudo dnf install -y \
    pciutils \
    xorg-x11-server-Xorg \
    nvidia-container-toolkit

### Per-version Driver Trees ###
# A tree for each driver branch, built from the driver packages at the branch's version; dnf adds the packages they
# depend on. At boot, each instance puts its branch's tree in place.
NVIDIA_DRIVER_PACKAGES=(
  nvidia-driver
  nvidia-driver-cuda
  libnvidia-fbc
  nvidia-libXNVCtrl
  nvidia-settings
  nvidia-fabricmanager
  nvidia-persistenced
)
source /tmp/build-nvidia-trees.sh
read_driver_branches
import_repo_keys
# Download and check every branch's packages first, since set_aside_shared_packages compares the branches' downloads
for branch in "${NAMES[@]}"; do
  download_branch_packages "$branch" "${NVIDIA_DRIVER_PACKAGES[@]}"
done
set_aside_shared_packages
# Then unpack each branch's own packages into its tree, build its kernel modules into it, and save its package records
for branch in "${NAMES[@]}"; do
  unpack_branch "$branch"
  build_branch_modules "$branch" "$RUNNING_KERNEL" "$skip_grid_driver"
  save_package_records "$branch"
done
install_shared_packages
sudo rm -rf "$TREES_BUILD_DIR"

# The driver packages are unpacked, not installed, so their install scripts don't run. They do three things, which are
# done here or at boot instead:
#   - nvidia-persistenced's creates the user and group the persistence daemon runs as, created here the same way
#   - nvidia-kmod-common's (nvidia-boot-update post) adds the kernel command line options that keep the open-source
#     nouveau and nova-core drivers from claiming the GPU. It's the same in every branch, so the first tree's copy runs.
#   - the others apply the systemd presets of the driver's units, which nvidia-tree-setup.sh applies at boot, once
#     the units are in /usr
sudo getent group nvidia-persistenced >/dev/null || sudo groupadd -r nvidia-persistenced
sudo getent passwd nvidia-persistenced >/dev/null ||
  sudo useradd -r -g nvidia-persistenced -d /var/run/nvidia-persistenced -s /sbin/nologin \
    -c "NVIDIA Persistence Daemon" nvidia-persistenced
sudo "$TREES_DIR/${NAMES[0]}/usr/sbin/nvidia-boot-update" post

# nvidia-driver-load.sh calls this at boot to put the instance's tree in place
sudo install -m 0755 /tmp/nvidia-tree-setup.sh /etc/ecs/nvidia-tree-setup.sh

# Lock NVIDIA packages to prevent automatic updates
# Updates can break compatibility between driver and kernel modules
sudo dnf versionlock 'nvidia*' 'kmod*' 'libnvidia*' 'xorg*'

# Ensure gridd.conf exists for the nvidia-gridd service when it starts up
sudo mkdir -p /etc/nvidia
echo "EnableUI=FALSE" | sudo tee /etc/nvidia/gridd.conf

### P6 Instance Support ###
# Install base requirements
sudo dnf install -y libibumad infiniband-diags nvlsm

# Load the User Mode API driver for InfiniBand
sudo modprobe ib_umad

# Ensure the ib_umad module is loaded at boot
echo ib_umad | sudo tee /etc/modules-load.d/ib_umad.conf


### Dynamic Driver Loading Setup ###
# Install boot-time service that detects GPU hardware and loads the right driver
# This service runs early in boot to ensure the correct driver is loaded before applications start
sudo mv /tmp/nvidia-driver-load.sh /etc/ecs/
sudo mv /tmp/nvidia-kmod-load.service /etc/systemd/system/nvidia-kmod-load.service

### GPU Clock Pinning Setup ###
# Pin GPU memory and graphics clocks to max at boot for consistent, predictable performance.
# Disables dynamic GPU Boost to eliminate clock fluctuation and reduce tail latency jitter.
# see: https://developer.nvidia.com/blog/advanced-api-performance-setstablepowerstate/
sudo chmod +x /tmp/set-nvidia-clocks
sudo mv /tmp/set-nvidia-clocks /usr/bin/set-nvidia-clocks
sudo mv /tmp/set-nvidia-clocks.service /etc/systemd/system/set-nvidia-clocks.service

### NVIDIA MPS Control Daemon Setup ###
# Start the NVIDIA MPS control daemon at boot so containers can 
# utilize MPS for GPU sharing
sudo mv /tmp/nvidia-mps.service /etc/systemd/system/nvidia-mps.service

sudo systemctl daemon-reload
sudo systemctl enable nvidia-kmod-load.service
sudo systemctl enable set-nvidia-clocks.service
sudo systemctl enable nvidia-mps.service
