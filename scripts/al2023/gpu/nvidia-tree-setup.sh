#!/usr/bin/env bash

set -Eeuo pipefail

# Sets up the instance's NVIDIA driver at boot from its driver tree: copies the driver's files into place, installs its
# kernel modules, registers its packages with rpm and dnf, and starts its services. build-nvidia-trees.sh builds each
# branch's tree under /opt/nvidia/<branch>.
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

# Unpack a tree part the build compressed (PATH.tar.zst) the first time it's needed. The archive is deleted only after
# the unpack finishes, so a boot interrupted partway removes what it had unpacked and starts again.
unpack-if-compressed() {
    local path=$1

    if [[ -f ${path}.tar.zst ]]; then
        rm -rf "${path}"
        zstd -dcq "${path}.tar.zst" | tar -C "$(dirname "${path}")" -xf -
        rm -f "${path}.tar.zst"
    fi
}

# Copy the branch's driver files over /usr and /etc, then the flavor's own files if it has any (the grid flavor's
# license daemon, nvidia-gridd). /etc gets the driver's configuration, such as the OpenCL ICD and, for lts, the
# nvidia-drm modeset option. --reflink=auto shares the data blocks instead of copying them on XFS, the AMI's root
# filesystem, so the copy is nearly instant. ldconfig then lets programs find the tree's libraries. This only writes the
# driver packages' own files: packages every branch shares were installed normally at build time and kept out of the
# tree.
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
# place, and --replacepkgs lets it run again after an interrupted boot. The checks it skips don't apply here:
#   --nodeps                 nvidia-kmod-common requires nvidia-kmod, which only the DKMS packages provide, and the
#                            tree has prebuilt modules instead. The shared dependencies were installed at build time.
#   --noscripts --notriggers the install scripts' steps are done separately (see install-nvidia-driver.sh)
#   --nosignature --nodigest the records have no files to check; the full packages were checked at build time
# The version locks stop dnf from installing a different driver version. Lines already in the list are skipped, so an
# interrupted boot that runs this again doesn't add them twice.
register-tree-packages() {
    local branch=$1 line

    rpm -U --justdb --replacepkgs --nodeps --noscripts --notriggers --nosignature --nodigest \
        "${TREES_DIR}/${branch}/package-records"/*.rpm
    touch "${VERSIONLOCK_LIST}"
    while read -r line; do
        grep -qxF "${line}" "${VERSIONLOCK_LIST}" || echo "${line}" >>"${VERSIONLOCK_LIST}"
    done <"${TREES_DIR}/${branch}/versionlock.list"
}

# Install the flavor's prebuilt modules into updates/nvidia-tree, and tell depmod to prefer them over any other module
# of the same name. Nothing here loads them: the persistence daemon opens the GPU when it starts, and that loads them.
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
#   - The fabric manager and nvidia-powerd start everywhere, as on today's AMI, since NVIDIA's presets turn them on.
#     The fabric manager only does anything on NVSwitch types (P4d, P5), and nvidia-powerd only on laptops with
#     Dynamic Boost. Elsewhere they exit right away.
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

    unpack-if-compressed "${TREES_DIR}/${branch}"
    unpack-if-compressed "${TREES_DIR}/${branch}/flavors/${flavor}"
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
