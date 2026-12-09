#!/usr/bin/env bash
# Functions that build a per-version NVIDIA driver tree for each branch in nvidia_driver_branches_al2023, under
# /opt/nvidia/<branch>. install-nvidia-driver.sh sources this file and calls them. They download each branch's packages,
# unpack them into its tree and build its kernel modules. At boot, nvidia-tree-setup.sh sets up the instance's tree.

TREES_BUILD_DIR=/opt/nvidia-build # scratch space for the build, removed at the end
TREES_DIR=/opt/nvidia             # the trees, one per branch
NVIDIA_DRIVER_VERSION_FILE=${NVIDIA_DRIVER_VERSION_FILE:-/tmp/NVIDIA_DRIVER_VERSION}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# read_driver_branches: fill NAMES, FLAVORS and VERSION from NVIDIA_DRIVER_BRANCHES and NVIDIA_DRIVER_VERSION.
#
# Packer passes nvidia_driver_branches_al2023 as "name=flavor,flavor" pairs. Each branch's full version is pinned in
# NVIDIA_DRIVER_VERSION as nvidia_driver_version_al2023_<name>, which check-update.sh keeps current; a branch without
# one fails the build.
NAMES=()                         # branch names
declare -A FLAVORS=() VERSION=() # flavors and version of each branch, by name
read_driver_branches() {
    local pair name flavor
    # Each "pb=open,grid" pair adds "pb" to NAMES and "open grid" to FLAVORS[pb]
    for pair in ${NVIDIA_DRIVER_BRANCHES:-}; do
        name=${pair%%=*}
        NAMES+=("$name")
        FLAVORS[$name]=${pair#*=}
        FLAVORS[$name]=${FLAVORS[$name]//,/ }
    done
    [[ ${#NAMES[@]} -gt 0 ]] || die "no branches in NVIDIA_DRIVER_BRANCHES"

    # VERSION[pb] from nvidia_driver_version_al2023_pb, VERSION[lts] from nvidia_driver_version_al2023_lts
    for name in "${NAMES[@]}"; do
        VERSION[$name]=$(pinned_version "nvidia_driver_version_al2023_$name")
    done

    # Each branch needs a version and at least one flavor, and every flavor must be open, proprietary or grid
    for name in "${NAMES[@]}"; do
        [[ -n ${VERSION[$name]:-} ]] || die "no driver version for branch '$name' in $NVIDIA_DRIVER_VERSION_FILE"
        [[ -n ${FLAVORS[$name]} ]] || die "no kernel module flavors for branch '$name'"
        for flavor in ${FLAVORS[$name]}; do
            case $flavor in
            open | proprietary | grid) ;;
            *) die "branch $name: unknown flavor '$flavor'" ;;
            esac
        done
        # Logged so the build log shows each branch's version and flavors
        echo "branch $name: ${VERSION[$name]} (flavors: ${FLAVORS[$name]})"
    done
}
# pinned_version KEY: the version NVIDIA_DRIVER_VERSION pins for KEY, by exact key, so _al2023 doesn't match _al2023_pb
pinned_version() {
    awk -F'"' -v key="$1" '$1 ~ "^" key " *= *$" {print $2}' "$NVIDIA_DRIVER_VERSION_FILE"
}

# import_repo_keys: import the signing keys of the Amazon Linux and NVIDIA repos (their gpgkey= lines), which
# download_branch_packages checks every package against. dnf imports a repo's key only when it installs a package, and
# the driver packages are downloaded, not installed.
import_repo_keys() {
    local key keys
    # A gpgkey= line can list several keys, separated by spaces, so the lines are split into words
    read -ra keys <<<"$(sed -n 's|^gpgkey=file://||p' /etc/yum.repos.d/amazonlinux.repo \
        /etc/yum.repos.d/amazonlinux-nvidia.repo | tr '\n' ' ')"
    for key in "${keys[@]}"; do
        sudo rpm --import "$key" || die "cannot import the signing key $key"
    done
}

# download_branch_packages NAME PACKAGE...: download branch NAME's version of the driver PACKAGEs, the
# DKMS source packages its flavors build from, and check every signature.
#
# Each branch's packages are downloaded in one dnf transaction, so dnf resolves them together and every dependency comes
# out at the branch's version, plus the other dependencies the host doesn't have yet (such as the X libraries the
# driver needs, egl-wayland for 580 and egl-wayland2 for 595). No driver is installed on the host, so dnf downloads all
# of them.
download_branch_packages() {
    local name=$1 version=${VERSION[$1]} download_dir=$TREES_BUILD_DIR/download/$1 dkms_dir=$TREES_BUILD_DIR/dkms/$1
    shift
    local package flavor rpm_file result
    local package_specs=() dkms_packages=() rpm_files=()
    sudo mkdir -p "$download_dir" "$dkms_dir"

    for package in "$@"; do package_specs+=("$package-$version"); done
    sudo dnf -y install --downloadonly --downloaddir="$download_dir" "${package_specs[@]}"

    # dnf has to resolve a kmod-nvidia-*-dkms package, since nvidia-kmod-common requires nvidia-kmod at the same version
    # and only those provide it, so they can't be excluded from the transaction. They're build inputs, downloaded per
    # flavor below, so the resolved copy is removed.
    sudo rm -f "$download_dir"/kmod-nvidia-*-dkms-*.rpm
    # Logged so the build log shows exactly which packages went into each tree
    echo "branch $name: packages:"
    rpm -qp --nosignature --qf '  %{NAME} %{VERSION}\n' "$download_dir"/*.rpm | sort

    # The DKMS source packages each branch builds its kernel modules from, one per flavor it lists. They conflict with
    # each other, so they're downloaded without dependency resolution. The GRID flavor comes from the GRID runfile
    # instead.
    for flavor in ${FLAVORS[$name]}; do
        case $flavor in
        open) dkms_packages+=("kmod-nvidia-open-dkms-$version") ;;
        proprietary) dkms_packages+=("kmod-nvidia-latest-dkms-$version") ;;
        esac
    done
    [[ ${#dkms_packages[@]} -eq 0 ]] ||
        sudo dnf -y download --destdir="$dkms_dir" "${dkms_packages[@]}"

    # dnf checks the packages only against the repo metadata, which isn't signed (repo_gpgcheck=0), and the packages are
    # unpacked rather than installed, so no install transaction checks their signatures either. Each one must be signed
    # by one of the repos' keys, which import_repo_keys imports. rpmkeys exits 0 for an unsigned package, so the output
    # is matched.
    shopt -s nullglob
    rpm_files=("$download_dir"/*.rpm "$dkms_dir"/*.rpm)
    shopt -u nullglob
    for rpm_file in "${rpm_files[@]}"; do
        result=$(rpmkeys --checksig "$rpm_file") || die "branch $name: $result"
        [[ $result == *"signatures OK" ]] || die "branch $name: not signed by an imported key: $result"
    done
    echo "branch $name: ${#rpm_files[@]} packages signed by an imported key"
}

# set_aside_shared_packages: move the packages every branch downloaded at the same version (the same file in every
# branch's download), such as the X libraries the driver needs, into the scratch space's shared/. They're the same in
# every tree, so they're installed once, the usual way (install_shared_packages), and kept out of the trees. Every other
# downloaded package is specific to its branch and stays in its download for unpack_branch. Called after
# download_branch_packages has run for every branch.
set_aside_shared_packages() {
    local shared_dir=$TREES_BUILD_DIR/shared package file_name branch
    sudo mkdir -p "$shared_dir"
    # A shared package is in every branch's download, so looking through the first branch's finds them all
    for package in "$TREES_BUILD_DIR/download/${NAMES[0]}"/*.rpm; do
        file_name=$(basename "$package")
        # Shared only if every other branch downloaded the same file
        for branch in "${NAMES[@]:1}"; do
            [[ -f $TREES_BUILD_DIR/download/$branch/$file_name ]] || continue 2
        done
        for branch in "${NAMES[@]}"; do
            sudo mv -f "$TREES_BUILD_DIR/download/$branch/$file_name" "$shared_dir/"
        done
    done
}

# install_shared_packages: install the packages set_aside_shared_packages set aside. Called only after every tree is
# built: when a dnf install succeeds, dnf deletes the packages it downloaded earlier, the trees' downloads included.
install_shared_packages() {
    shopt -s nullglob
    local shared_packages=("$TREES_BUILD_DIR/shared"/*.rpm)
    shopt -u nullglob
    if [[ ${#shared_packages[@]} -gt 0 ]]; then
        sudo dnf -y install "${shared_packages[@]}"
    fi
}

# unpack_branch BRANCH: unpack each of the branch's downloaded packages into its tree, /opt/nvidia/<branch>. The tree
# ends up holding the driver's files at the same paths an install would put them under /, e.g.
# /opt/nvidia/pb/usr/bin/nvidia-smi. The packages are unpacked, not installed, because one host can't install two
# versions of the same package.
unpack_branch() {
    local branch=$1 package
    local tree_dir=$TREES_DIR/$branch
    sudo mkdir -p "$tree_dir"
    for package in "$TREES_BUILD_DIR/download/$branch"/*.rpm; do
        unpack_package "$package" "$tree_dir" || die "branch $branch: cannot unpack $package"
    done
}

# unpack_package PACKAGE TARGET_DIR: unpack the files in an RPM package into TARGET_DIR, without installing it.
# rpm2cpio turns the package into a cpio archive, and cpio extracts it (-i), creating directories as needed (-d) and
# keeping each file's modification time from the package (-m), as an install would.
unpack_package() {
    local package=$1 target_dir=$2
    local - # pipefail for this function only, so a failed rpm2cpio fails the unpack too
    set -o pipefail
    # cpio extracts into the current directory, so cd into TARGET_DIR first; the parentheses run that in a subshell,
    # so the build's own current directory doesn't change
    rpm2cpio "$package" | (cd "$target_dir" && sudo cpio -idm --quiet)
}

# build_branch_modules BRANCH KERNEL SKIP_GRID: build the branch's kernel modules for KERNEL, once for each flavor the
# branch lists (open, proprietary, grid), into its tree at flavors/<flavor>/lib/modules/<kernel>/extra. SKIP_GRID is
# install-nvidia-driver.sh's skip_grid_driver: set in the regions that have no GRID bucket, where there's no grid
# source to build from.
#
# The modules are built now, at build time, so that at boot an instance only copies its flavor's modules into
# /lib/modules: no DKMS build and no initramfs rebuild at boot.
build_branch_modules() {
    local branch=$1 kernel=$2 skip_grid=$3 flavor source_dir
    for flavor in ${FLAVORS[$branch]}; do
        # Each flavor builds from a different source: open and proprietary from the DKMS source packages downloaded
        # with the branch's packages, grid from NVIDIA's GRID runfile in S3
        case $flavor in
        open) source_dir=$(unpack_dkms_source "$branch" open kmod-nvidia-open-dkms) ;;
        proprietary) source_dir=$(unpack_dkms_source "$branch" proprietary kmod-nvidia-latest-dkms) ;;
        grid)
            if [[ -n $skip_grid ]]; then
                continue
            fi
            source_dir=$(extract_grid_source "$branch")
            ;;
        esac
        build_flavor_modules "$branch" "$flavor" "$source_dir" "$kernel"
    done
}

# build_flavor_modules BRANCH FLAVOR SOURCE_DIR KERNEL: build the kernel modules from the DKMS source in
# SOURCE_DIR/nvidia-<version> and copy them into the branch's tree.
build_flavor_modules() {
    local branch=$1 flavor=$2 source_dir=$3 kernel=$4
    local version=${VERSION[$branch]}
    # DKMS keeps its own record of every module it has built. A separate one in the scratch space (--dkmstree) keeps
    # these builds apart from each other.
    local dkms_dir=$TREES_BUILD_DIR/dkms-tree/$branch-$flavor
    local module_dir=$TREES_DIR/$branch/flavors/$flavor/lib/modules/$kernel/extra
    sudo mkdir -p "$dkms_dir" "$module_dir"

    # Register the source with DKMS, then build it for KERNEL. On a failed build, show the end of the compiler's log,
    # since DKMS itself only says that the build failed.
    sudo dkms add -m nvidia -v "$version" --sourcetree "$source_dir" --dkmstree "$dkms_dir"
    if ! sudo dkms build -m nvidia -v "$version" -k "$kernel" --sourcetree "$source_dir" --dkmstree "$dkms_dir"; then
        sudo tail -n 40 "$dkms_dir/nvidia/$version/build/make.log" >&2
        die "branch $branch: building the $flavor kernel modules failed"
    fi

    # Copy the modules into the tree. DKMS has already stripped their debug symbols.
    sudo cp "$dkms_dir/nvidia/$version/$kernel/$(uname -m)/module"/*.ko "$module_dir/"
}

# unpack_dkms_source BRANCH FLAVOR PACKAGE: unpack the DKMS source package the open or proprietary flavor builds from
# (downloaded by download_branch_packages into the scratch space's dkms/<branch>), and print the directory to build
# from. The package puts its source in usr/src/nvidia-<version>.
unpack_dkms_source() {
    local branch=$1 flavor=$2 package=$3
    local unpack_dir=$TREES_BUILD_DIR/source/$branch-$flavor
    sudo mkdir -p "$unpack_dir"
    unpack_package "$TREES_BUILD_DIR/dkms/$branch/$package-${VERSION[$branch]}"-*.rpm "$unpack_dir" ||
        die "branch $branch: cannot unpack $package"
    echo "$unpack_dir/usr/src"
}

# extract_grid_source BRANCH: get the grid flavor's source from NVIDIA's GRID runfile for the branch's version, in
# install-nvidia-driver.sh's EC2_GRID_DRIVER_S3_BUCKET, and print the directory to build from.
#
# The runfile's kernel-open directory is the open modules' source with the GRID changes. Its dkms.conf is only a
# template that NVIDIA's installer fills in, and the installer would install the driver natively, so the runfile is
# only extracted and the dkms.conf is written here. The GRID license daemon, nvidia-gridd, is also taken from it.
extract_grid_source() {
    local branch=$1
    local version=${VERSION[$branch]}
    local source_dir=$TREES_BUILD_DIR/source/$branch-grid
    local extract_dir=$TREES_BUILD_DIR/grid-runfile
    local listing runfile_key runfile

    # Find the runfile: list the bucket, keep this version's runfiles, and take the newest upload (sort by the
    # listing's date and time columns). The 4th column is the file's path in the bucket. The listing and the search
    # fail separately, so each failure says what went wrong.
    listing=$(aws s3 ls --recursive "s3://${EC2_GRID_DRIVER_S3_BUCKET}/" --no-sign-request) ||
        die "branch $branch: cannot list s3://${EC2_GRID_DRIVER_S3_BUCKET}"
    runfile_key=$(grep -F "$version" <<<"$listing" | sort -k1,2 | tail -1 | awk '{print $4}') || true
    [[ -n $runfile_key ]] || die "branch $branch: no GRID runfile for $version in s3://${EC2_GRID_DRIVER_S3_BUCKET}"

    # Download it as the build user, into a temporary directory that user owns, and extract it without installing.
    # The previous branch's extracted runfile is removed first, since the extract needs an empty directory. Each step
    # that can fail calls die, since set -e is off in the command substitution that runs this function.
    runfile=$(mktemp -d)/grid.run
    aws s3 cp "s3://${EC2_GRID_DRIVER_S3_BUCKET}/$runfile_key" "$runfile" --no-sign-request --no-progress >&2 ||
        die "branch $branch: cannot download s3://${EC2_GRID_DRIVER_S3_BUCKET}/$runfile_key"
    chmod +x "$runfile"
    sudo rm -rf "$extract_dir"
    sudo "$runfile" --extract-only --target "$extract_dir" >&2 || die "branch $branch: cannot extract $runfile_key"
    rm -rf "$(dirname "$runfile")"

    # DKMS builds from <source_dir>/nvidia-<version>
    sudo mkdir -p "$source_dir/nvidia-$version"
    sudo cp -a "$extract_dir/kernel-open/." "$source_dir/nvidia-$version/" ||
        die "branch $branch: cannot copy kernel-open from $runfile_key"

    # The GRID license daemon, which G6f and Gr6f need for their vGPU license, ships only in the runfile, so it and its
    # systemd unit go into the tree's grid flavor while the runfile is extracted
    sudo install -D -m 0755 "$extract_dir/nvidia-gridd" "$TREES_DIR/$branch/flavors/grid/usr/bin/nvidia-gridd" ||
        die "branch $branch: cannot copy nvidia-gridd from $runfile_key"
    sudo install -D -m 0644 "$extract_dir/init-scripts/systemd/nvidia-gridd.service" \
        "$TREES_DIR/$branch/flavors/grid/usr/lib/systemd/system/nvidia-gridd.service" ||
        die "branch $branch: cannot copy nvidia-gridd.service from $runfile_key"

    # The same settings as the dkms.conf in the open flavor's DKMS package, except that the modules are built in the
    # source directory itself, so there's no BUILT_MODULE_LOCATION. The \$ are left for DKMS to fill in at build time.
    # The five modules are the ones that dkms.conf lists. NVIDIA's list of the modules the source can build is
    # NV_KERNEL_MODULES in kernel-open/Makefile
    # (https://github.com/NVIDIA/open-gpu-kernel-modules/blob/main/kernel-open/Makefile); check it for new modules when
    # moving a branch to a new major.
    sudo tee "$source_dir/nvidia-$version/dkms.conf" >/dev/null <<EOF
PACKAGE_NAME="nvidia"
PACKAGE_VERSION="$version"
AUTOINSTALL="yes"

MAKE[0]="'make' \${parallel_jobs+-j\$parallel_jobs} KERNEL_UNAME=\${kernelver} IGNORE_PREEMPT_RT_PRESENCE=1 IGNORE_XEN_PRESENCE=1 modules"

BUILT_MODULE_NAME[0]="nvidia"
DEST_MODULE_LOCATION[0]="/extra"
BUILT_MODULE_NAME[1]="nvidia-modeset"
DEST_MODULE_LOCATION[1]="/extra"
BUILT_MODULE_NAME[2]="nvidia-drm"
DEST_MODULE_LOCATION[2]="/extra"
BUILT_MODULE_NAME[3]="nvidia-uvm"
DEST_MODULE_LOCATION[3]="/extra"
BUILT_MODULE_NAME[4]="nvidia-peermem"
DEST_MODULE_LOCATION[4]="/extra"
EOF
    echo "$source_dir"
}

# save_package_records BRANCH: save what rpm and dnf need at boot to know the branch's driver is installed:
#   versionlock.list  one dnf lock line per package, so dnf won't install a different driver version
#   package-records/  each package with its files stripped out, for rpm --justdb
save_package_records() {
    local branch=$1 tree_dir=$TREES_DIR/$1 package
    rpm -qp --qf '%{name}-%{epochnum}:%{version}-%{release}.*\n' "$TREES_BUILD_DIR/download/$branch"/*.rpm |
        sudo tee "$tree_dir/versionlock.list" >/dev/null
    sudo mkdir -p "$tree_dir/package-records"
    for package in "$TREES_BUILD_DIR/download/$branch"/*.rpm; do
        write_package_record "$package" "$tree_dir/package-records/$(basename "$package")"
    done
}

# Python that prints where an RPM's headers end. An RPM is a 96-byte lead, a signature header padded to 8 bytes, the
# main header, then the compressed files. Each header's size is in its first 16 bytes. The headers fit in 16 MiB.
PRINT_HEADERS_END='
import struct, sys

with open(sys.argv[1], "rb") as package:
    data = package.read(16 << 20)

def header_end(start):
    entries, data_size = struct.unpack(">II", data[start + 8 : start + 16])
    return start + 16 + entries * 16 + data_size

signature_end = header_end(96)
signature_end += (8 - signature_end % 8) % 8
print(header_end(signature_end))
'

# write_package_record PACKAGE RECORD: copy just PACKAGE's headers to RECORD. That's all rpm --justdb needs.
write_package_record() {
    local package=$1 record=$2 headers_end
    headers_end=$(python3 -c "$PRINT_HEADERS_END" "$package")
    head -c "$headers_end" "$package" | sudo tee "$record" >/dev/null
}

# compress_rarely_used_parts: compress the tree parts most instances never use, to make the AMI smaller.
# nvidia-tree-setup.sh unpacks a part the first time an instance needs it. Most GPUs use the open kernel modules, so:
#   - a branch without the open flavor (lts, for P3, P3dn and G3) is compressed whole
#   - a branch with it (pb) is left as it is, except its other flavors' modules (grid, for G6f)
# zstd -19 is slow to compress but fast to unpack, so the slow part happens once, at build time.
compress_rarely_used_parts() {
    local name flavor part parts=()
    local - # pipefail for this function only, so a failed tar fails the build instead of deleting the part
    set -o pipefail
    for name in "${NAMES[@]}"; do
        if [[ " ${FLAVORS[$name]} " != *" open "* ]]; then
            parts+=("$TREES_DIR/$name")
            continue
        fi
        for flavor in ${FLAVORS[$name]}; do
            if [[ $flavor != open ]]; then
                parts+=("$TREES_DIR/$name/flavors/$flavor")
            fi
        done
    done
    for part in "${parts[@]}"; do
        if [[ -d $part ]]; then
            # Archive the directory by name from its parent (-C), so it unpacks back to the same place
            sudo tar -C "$(dirname "$part")" -cf - "$(basename "$part")" | sudo zstd -q -19 -T0 -o "$part.tar.zst" ||
                die "cannot compress $part"
            sudo rm -rf "$part"
        fi
    done
}
