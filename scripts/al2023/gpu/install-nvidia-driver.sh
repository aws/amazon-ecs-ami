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

# Configure DKMS for parallel compilation to reduce NVIDIA driver build time
# This optimization enables multi-threaded compilation using all available CPU cores,
sudo mkdir -p /etc/dkms
echo "MAKE[0]=\"'make' -j$(nproc --all) modules\"" | sudo tee /etc/dkms/nvidia.conf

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

### Determine NVIDIA driver version ###
# This script builds and archives three NVIDIA kernel module variants (proprietary,
# open, and GRID) in /var/lib/dkms-archive. All three must be on the same driver
# version to ensure proper functionality. The GRID kmod comes from the EC2 GRID
# .run file in S3, while proprietary and open come from the AL2023 nvidia repo.
#
# The exact driver version is determined by the security check script
# (check-update-security.sh) as the highest version available in BOTH the
# AL2023 nvidia repo AND the S3 GRID bucket within the pinned major,
# and tracked in the NVIDIA_DRIVER_VERSION file uploaded by Packer.

NVIDIA_DRIVER_FULL_VERSION=$(grep "^nvidia_driver_version_al2023_pb = " /tmp/NVIDIA_DRIVER_VERSION | awk -F'"' '{print $2}')
if [[ -z "$NVIDIA_DRIVER_FULL_VERSION" ]]; then
  echo "ERROR: Could not read nvidia_driver_version_al2023_pb from /tmp/NVIDIA_DRIVER_VERSION"
  exit 1
fi
echo "Using NVIDIA driver version: ${NVIDIA_DRIVER_FULL_VERSION}"

# Some regions do not have access to the GRID driver S3 bucket, skip GRID driver
skip_grid_driver=""
if [[ -n "$SKIP_GRID_DRIVER_REGIONS" ]] && echo "$SKIP_GRID_DRIVER_REGIONS" | grep -q -w "$REGION"; then
  skip_grid_driver="true"
  echo "Region ${REGION} is in list, skipping GRID driver"
fi

EC2_GRID_DRIVER_S3_BUCKET="ec2-linux-nvidia-drivers"

### Kernel Module Archive Functions ###
# These functions pre-compile and archive different NVIDIA driver variants
# This allows runtime switching between proprietary, open-source, and GRID drivers
# without rebuilding modules each time

# Build and archive proprietary NVIDIA driver
function archive-proprietary-kmod() {
  sudo dnf -y install "kmod-nvidia-latest-dkms-${NVIDIA_DRIVER_FULL_VERSION}"

  NVIDIA_PROPRIETARY_VERSION=$(kmod-util module-version nvidia)
  sudo dkms remove "nvidia/$NVIDIA_PROPRIETARY_VERSION" --all

  # Rename to avoid conflicts with other driver variants
  sudo sed -i 's/PACKAGE_NAME="nvidia"/PACKAGE_NAME="nvidia-proprietary"/' /usr/src/nvidia-$NVIDIA_PROPRIETARY_VERSION/dkms.conf
  sudo mv /usr/src/nvidia-$NVIDIA_PROPRIETARY_VERSION /usr/src/nvidia-proprietary-$NVIDIA_PROPRIETARY_VERSION

  # Build and install the renamed module
  sudo dkms add -m nvidia-proprietary -v $NVIDIA_PROPRIETARY_VERSION
  sudo dkms build -m nvidia-proprietary -v $NVIDIA_PROPRIETARY_VERSION
  sudo dkms install -m nvidia-proprietary -v $NVIDIA_PROPRIETARY_VERSION

  # Archive for later use and clean up
  sudo kmod-util archive nvidia-proprietary
  sudo kmod-util remove nvidia-proprietary
  sudo rm -rf /usr/src/nvidia-proprietary*
  sudo dnf -y remove --all "kmod-nvidia-latest-dkms*"
}

# Build and archive open-source NVIDIA driver
function archive-open-kmod() {
  sudo dnf -y install "kmod-nvidia-open-dkms-${NVIDIA_DRIVER_FULL_VERSION}"

  NVIDIA_OPEN_VERSION=$(kmod-util module-version nvidia)
  sudo kmod-util archive nvidia
  sudo kmod-util remove nvidia
  sudo rm -rf /usr/src/nvidia*
}

# Build and archive GRID driver from EC2 .run file
function archive-grid-kmod() {
  local GRID_INSTALLATION_TEMP_DIR
  local EXTRACT_DIR
  local NVIDIA_GRID_RUNFILE_KEY
  local GRID_RUNFILE_NAME

  GRID_INSTALLATION_TEMP_DIR=$(mktemp -d)
  EXTRACT_DIR="${GRID_INSTALLATION_TEMP_DIR}/NVIDIA-GRID-extract"

  echo "Archiving NVIDIA GRID kernel modules (version ${NVIDIA_DRIVER_FULL_VERSION})"

  NVIDIA_GRID_RUNFILE_KEY=$(aws s3 ls --recursive s3://${EC2_GRID_DRIVER_S3_BUCKET}/ --no-sign-request \
    | grep "NVIDIA-Linux-x86_64-${NVIDIA_DRIVER_FULL_VERSION}" \
    | sort -k1,2 \
    | tail -1 \
    | awk '{print $4}')

  if [[ -z "$NVIDIA_GRID_RUNFILE_KEY" ]]; then
    echo "ERROR: No GRID driver found for version ${NVIDIA_DRIVER_FULL_VERSION} in S3"
    exit 1
  fi

  echo "Found GRID runfile: ${NVIDIA_GRID_RUNFILE_KEY}"
  GRID_RUNFILE_NAME=$(basename "${NVIDIA_GRID_RUNFILE_KEY}")

  echo "Downloading GRID driver runfile..."
  aws s3 cp "s3://${EC2_GRID_DRIVER_S3_BUCKET}/${NVIDIA_GRID_RUNFILE_KEY}" "${GRID_INSTALLATION_TEMP_DIR}/${GRID_RUNFILE_NAME}" --no-sign-request
  chmod +x "${GRID_INSTALLATION_TEMP_DIR}/${GRID_RUNFILE_NAME}"

  echo "Extracting NVIDIA GRID driver runfile..."
  sudo "${GRID_INSTALLATION_TEMP_DIR}/${GRID_RUNFILE_NAME}" --extract-only --target "${EXTRACT_DIR}"

  pushd "${EXTRACT_DIR}"

  # Install GRID kernel modules via nvidia-installer
  echo "Installing NVIDIA GRID kernel modules..."
  sudo ./nvidia-installer \
    --dkms \
    --kernel-module-type open \
    --silent

  # Rename DKMS package to nvidia-grid to avoid conflicts with other variants
  sudo dkms remove "nvidia/$NVIDIA_DRIVER_FULL_VERSION" --all
  sudo sed -i 's/PACKAGE_NAME="nvidia"/PACKAGE_NAME="nvidia-grid"/' /usr/src/nvidia-$NVIDIA_DRIVER_FULL_VERSION/dkms.conf
  sudo mv /usr/src/nvidia-$NVIDIA_DRIVER_FULL_VERSION /usr/src/nvidia-grid-$NVIDIA_DRIVER_FULL_VERSION
  sudo dkms add -m nvidia-grid -v $NVIDIA_DRIVER_FULL_VERSION
  sudo dkms build -m nvidia-grid -v $NVIDIA_DRIVER_FULL_VERSION
  sudo dkms install -m nvidia-grid -v $NVIDIA_DRIVER_FULL_VERSION

  sudo kmod-util archive nvidia-grid
  sudo kmod-util remove nvidia-grid
  sudo rm -rf /usr/src/nvidia-grid*

  popd
  sudo rm -rf "${GRID_INSTALLATION_TEMP_DIR}"
}

### Build All Driver Variants ###
# Only for the native install: with the per-version driver trees (nvidia_driver_trees_al2023), each tree's prebuilt
# modules replace these
if [[ ${NVIDIA_DRIVER_TREES:-false} != "true" ]]; then
  if [[ -z "$skip_grid_driver" ]]; then
    archive-grid-kmod
  fi
  archive-proprietary-kmod
  archive-open-kmod
fi

### Install GPU Drivers and Required Packages ###
# NVIDIA installation doc: https://docs.nvidia.com/datacenter/tesla/driver-installation-guide/amazon-linux.html
# Amazon Linux 2023 repost: https://repost.aws/articles/ARwfQMxiC-QMOgWykD9mco1w/install-nvidia-gpu-driver-cuda-toolkit-nvidia-container-toolkit-on-amazon-ec2-instances-running-amazon-linux-2023-al2023
# The driver packages, at the driver version. With the per-version driver trees, they're unpacked into each tree
# instead (below), so only the packages that don't depend on the driver's version are installed here.
NVIDIA_DRIVER_PACKAGES=(
  nvidia-driver
  nvidia-driver-cuda
  libnvidia-fbc
  nvidia-libXNVCtrl
  nvidia-settings
  nvidia-fabricmanager
  nvidia-persistenced
)
native_driver_packages=()
if [[ ${NVIDIA_DRIVER_TREES:-false} != "true" ]]; then
  for package in "${NVIDIA_DRIVER_PACKAGES[@]}"; do
    native_driver_packages+=("${package}-${NVIDIA_DRIVER_FULL_VERSION}")
  done
fi
sudo dnf install -y \
    "${native_driver_packages[@]}" \
    pciutils \
    xorg-x11-server-Xorg \
    nvidia-container-toolkit

### Per-version Driver Trees ###
# Off by default (nvidia_driver_trees_al2023): in place of the native install, a tree for each driver branch, built
# from the driver packages at the branch's version. At boot, each instance puts its branch's tree in place.
if [[ ${NVIDIA_DRIVER_TREES:-false} == "true" ]]; then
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
  #   - nvidia-persistenced's creates the user and group the persistence daemon runs as, created here with the same
  #     commands (its pre-install script in the AL2023 nvidia repo's package; rpm -qp --scripts on the package shows it)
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
fi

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

### NVIDIA Service Configuration ###
# Only for the native install, whose packages put these units on: with the per-version driver trees, the units come
# with each tree, and nvidia-tree-setup.sh enables them at boot
if [[ ${NVIDIA_DRIVER_TREES:-false} != "true" ]]; then
  # The Fabric Manager service needs to be started and enabled on EC2 P4d instances
  # in order to configure NVLinks and NVSwitches
  sudo systemctl enable nvidia-fabricmanager

  # NVIDIA Persistence Daemon needs to be started and enabled on P5 instances
  # to maintain persistent software state in the NVIDIA driver.
  sudo systemctl enable nvidia-persistenced
fi

### Cleanup Build-Time Configuration ###
# Remove the hardcoded DKMS configuration to prevent it from being baked into the AMI
sudo rm -f /etc/dkms/nvidia.conf
