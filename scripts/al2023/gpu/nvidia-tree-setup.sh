#!/usr/bin/env bash

set -Eeuo pipefail

# Sets up the instance's NVIDIA driver at boot from its driver tree: copies the driver's files into place, installs its
# kernel modules, registers its packages with rpm and dnf, and starts its services. Each branch's tree is built by
# build-nvidia-trees.sh under /opt/nvidia/<branch>; with nvidia_driver_trees_al2023 on, no driver is installed into
# /usr at build time.
#
# Called by nvidia-driver-load.sh at every boot, with the instance's branch (pb or lts) and the kernel module it picked
# (nvidia, nvidia-proprietary or nvidia-grid). The work is done once, on the instance's first boot; later boots only
# check that it was. Fails if the tree has no modules for the running kernel, as after a customer removes the kernel's
# version lock and updates it.

KERNEL_VERSION=$(uname -r) # the running kernel, which the tree's prebuilt modules must match
readonly KERNEL_VERSION
readonly TREES_DIR="/opt/nvidia"                                               # one tree per branch
readonly STATE_FILE="/var/lib/nvidia-driver-trees/setup"                       # the branch, flavor and kernel set up
readonly TREE_MODULES_DIR="/lib/modules/${KERNEL_VERSION}/updates/nvidia-tree" # where the tree's modules are installed
readonly VERSIONLOCK_LIST="/etc/dnf/plugins/versionlock.list"                  # dnf's version locks

# The tree's directory of prebuilt modules for FLAVOR and the running kernel
tree-modules-dir() {
    local branch=$1 flavor=$2
    echo "${TREES_DIR}/${branch}/flavors/${flavor}/lib/modules/${KERNEL_VERSION}/extra"
}

# Copy the branch's driver files over /usr and /etc, then the flavor's own files if it has any (the grid flavor's
# license daemon, nvidia-gridd). /etc gets the driver's configuration, such as the OpenCL ICD and, for lts, the
# nvidia-drm modeset option. --reflink=auto shares the data blocks instead of copying them on XFS, the AMI's root
# filesystem, so the copy is nearly instant. ldconfig then lets programs find the tree's libraries.
copy-tree-files() {
    local branch=$1 flavor=$2

    cp -a --reflink=auto "${TREES_DIR}/${branch}/usr/." /usr/
    cp -a --reflink=auto "${TREES_DIR}/${branch}/etc/." /etc/
    if [[ -d ${TREES_DIR}/${branch}/flavors/${flavor}/usr ]]; then
        cp -a --reflink=auto "${TREES_DIR}/${branch}/flavors/${flavor}/usr/." /usr/
    fi
    ldconfig
}

# Tell rpm and dnf the driver is installed. rpm --justdb only updates rpm's database, since the files are already in
# place, and --replacepkgs lets it run again after an interrupted boot. The locks stop dnf from installing a different
# driver version.
register-tree-packages() {
    local branch=$1

    rpm -U --justdb --replacepkgs --nodeps --noscripts --notriggers --nosignature --nodigest \
        "${TREES_DIR}/${branch}/package-records"/*.rpm
    cat "${TREES_DIR}/${branch}/versionlock.list" >>"${VERSIONLOCK_LIST}"
}

# Install the flavor's prebuilt modules into updates/nvidia-tree, and tell depmod to prefer them over any other module
# of the same name. udev, nvidia-persistenced and nvidia-smi then load them as usual.
install-tree-modules() {
    local branch=$1 flavor=$2 module

    mkdir -p "${TREE_MODULES_DIR}"
    cp -a --reflink=auto "$(tree-modules-dir "${branch}" "${flavor}")"/*.ko "${TREE_MODULES_DIR}/"
    for module in nvidia nvidia_modeset nvidia_drm nvidia_uvm nvidia_peermem; do
        echo "override ${module} * updates/nvidia-tree"
    done >/etc/depmod.d/00-nvidia-tree.conf
    depmod -a
}

# Turn on the driver's services and start them.
#   - systemctl preset turns on the same services the packages would on install. The GRID license daemon has no
#     preset, so we turn it on ourselves for GRID GPUs.
#   - Services turned on mid-boot wait for the next boot, so we start them now. --no-block starts them right after
#     this boot step finishes.
#   - set-nvidia-clocks needs the persistence daemon, which didn't exist yet when this boot started, so we start it too.
start-driver-daemons() {
    local branch=$1 flavor=$2 units=() daemons=(nvidia-persistenced nvidia-fabricmanager nvidia-powerd)

    systemctl daemon-reload
    mapfile -t units < <(basename -a "${TREES_DIR}/${branch}/usr/lib/systemd/system"/nvidia-*.service)
    systemctl preset "${units[@]}"
    if [[ ${flavor} == "grid" ]]; then
        systemctl enable nvidia-gridd
        daemons+=(nvidia-gridd)
    fi
    systemctl start --no-block "${daemons[@]}" set-nvidia-clocks.service
}

main() {
    local branch=$1 module_name=$2 flavor

    # The tree's name for the flavor of each kernel module nvidia-driver-load.sh picks
    case "${module_name}" in
    nvidia-grid) flavor="grid" ;;
    nvidia-proprietary) flavor="proprietary" ;;
    *) flavor="open" ;;
    esac

    # Logged at every boot, so the boot journal shows which tree is in use
    echo "Using the ${branch} NVIDIA driver tree, ${flavor} kernel modules"

    # Already set up on an earlier boot, for this branch, flavor and kernel
    if [[ $(cat "${STATE_FILE}" 2>/dev/null) == "${branch} ${flavor} ${KERNEL_VERSION}" ]]; then
        return 0
    fi

    if [[ ! -d $(tree-modules-dir "${branch}" "${flavor}") ]]; then
        echo >&2 "the ${branch} tree has no ${flavor} modules for kernel ${KERNEL_VERSION}"
        exit 1
    fi

    copy-tree-files "${branch}" "${flavor}"
    register-tree-packages "${branch}"
    install-tree-modules "${branch}" "${flavor}"
    start-driver-daemons "${branch}" "${flavor}"
    # Recorded only after every step finished, so a boot interrupted partway sets up again next time
    mkdir -p "$(dirname "${STATE_FILE}")"
    echo "${branch} ${flavor} ${KERNEL_VERSION}" >"${STATE_FILE}"
}

main "$@"
