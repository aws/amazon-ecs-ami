# ECS-optimized AMI Build Recipes
> [!IMPORTANT]
> The ECS-optimized Amazon Linux 1 AMI (AL1) has reached its end-of-life (EOL) on September 15, 2025.
> The ECS-optimized Amazon Linux 2 AMI (AL2) has reached its EOL on June 30, 2026, mirroring the same EOL date of the upstream [Amazon Linux 2 Operating System](https://aws.amazon.com/amazon-linux-2/faqs).
> We encourage customers to upgrade their applications to use Amazon Linux 2023, which includes long term support [through 2029](https://docs.aws.amazon.com/linux/al2023/release-notes/support-info-by-support-statement.html#support-info-by-support-statement-eol).

This is a [packer](https://packer.io) recipe for creating an ECS-optimized AMI.
It will create a private AMI in whatever account you are running it in.

## Instructions

1. Setup AWS cli credentials.
2. Make the recipe that you want, REGION must be specified. Options are: al2, al2arm, al2gpu, al2keplergpu, al2inf,
al2kernel5dot10, al2kernel5dot10arm, al2kernel5dot10gpu, al2kernel5dot10inf, al2023, al2023arm, al2023neu, al2023gpu.
```
REGION=us-west-2 make al2023
```

**NOTE**: `al2keplergpu` is a build recipe that this package supports to build ECS-Optimized GPU AMIs for instances with GPUs
with Kepler architecture (such as P2 type instances). ECS-Optimized GPU AMIs for this target are not officially built and published.

## Configuration

This recipe allows for configuration of your AMI. All configuration variables are defined and documented
in the file: `./variables.pkr.hcl`. This is also where some defaults are defined.

Variables can be set in `./release.auto.pkrvars.hcl` or `./overrides.auto.pkrvars.hcl`.

#### Overrides

If you would like to override any of the defaults provided here without committing any changes to git, you
can use the `overrides.auto.pkrvars.hcl` file, which is ignored by source control.

For example, if you want your AMI to have a smaller root block device, you can override the default value
of 30 GB like this:

```
export REGION=us-west-2
echo "block_device_size_gb = 8" > ./overrides.auto.pkrvars.hcl
make al2023
```

## Additional Packages

Any rpm package placed into the additional-packages/ directory will be uploaded to the instance and installed.

**NOTE**: All packages must end with extension `"$(uname -m).rpm"`, ie `.x86_64.rpm` or `.aarch64.rpm`.

## ECS Logs Collector

The ECS logs collector is a shell script that helps gather diagnostic information for troubleshooting ECS-related issues. This script is automatically installed on all ECS-optimized AMIs built with this recipe.

### Installation Details

The ECS logs collector is installed during the AMI build process with the following characteristics:

- **Installation Location**: `/opt/amazon/ecs/ecs-logs-collector.sh`
- **Version Tracking**: A version file is stored at `/opt/amazon/ecs/ECS_LOGS_COLLECTOR_VERSION` containing the git commit hash
- **Permissions**: The script is executable and ready to use immediately after AMI launch
- **Source**: Installed from the local script directory `./amazon-ecs-logs-collector/`

> For detailed usage information, visit: https://github.com/aws/amazon-ecs-logs-collector/?tab=readme-ov-file#usage

## Cleanup

1. Deregister the AMI from EC2 Images via cli or console.
2. Delete the snapshot from EC2 EBS via cli or console.

## IAM Permissions

For details on the minimum IAM permissions required to build the AMI, please see the
packer docs: https://www.packer.io/docs/builders/amazon#iam-task-or-instance-role

## Version-locked packages in AL2023 ECS GPU AMIs

Certain packages are critical for correct, performant behavior of GPU functionality in AL2023 ECS GPU AMIs. These include:

- NVIDIA drivers (`nvidia*`)
- Kernel modules (`kmod*`)
- NVIDIA libraries (`libnvidia*`)
- Kernel packages (`kernel*`)
- Xorg server packages (`xorg*`)
- DCGM library (`datacenter-gpu-manager-*`)

> [!NOTE]
> This is not an exhaustive list. The complete list of locked packages are available with `dnf versionlock list`

These packages are version-locked to ensure stability and prevent unintentional changes that could disrupt GPU workloads. As a result, these packages should generally be modified within the bounds of a managed process that gracefully handles potential issues and maintains GPU functionality.

To prevent unintended modifications, the `dnf versionlock` plugin is used on these packages.

If you wish to modify a locked package, you can:
```
# unlock a single package
sudo dnf versionlock delete $PACKAGE_NAME
# unlock all packages
sudo dnf versionlock clear
```
> [!IMPORTANT]
> When updates to these packages are necessary, customers should consider using the latest AMI version that includes the required updates. If updating existing instances is required, a careful approach involving unlocking, updating, and re-locking packages should be employed, always ensuring GPU functionality is maintained throughout the process.

## NVIDIA driver branches in AL2023 ECS GPU AMIs

AL2023 ECS GPU AMIs carry two NVIDIA driver branches. Each branch's major version is in `nvidia_driver_majors_al2023` and its kernel module flavors in `nvidia_driver_branches_al2023` (`variables.pkr.hcl`), and its full version is `nvidia_driver_version_al2023_<branch>` in `NVIDIA_DRIVER_VERSION`. The build fails if a branch has no version.

- **pb** (595, open and grid flavors): used by every GPU except the ones below.
- **lts** (580, proprietary flavor): used by the GPUs NVIDIA's newer drivers no longer support, listed in `NVIDIA_LTS_SUBDEVICES` in `scripts/al2023/gpu/nvidia-driver-load.sh` (P3, P3dn and G3 instances).

At build time, `scripts/al2023/gpu/build-nvidia-trees.sh` builds a driver tree for each branch under `/opt/nvidia/<branch>`: the branch's driver packages, unpacked, with its kernel modules prebuilt for each flavor. No driver is installed into `/usr` at build time.

At boot, `nvidia-driver-load.sh` picks the instance's branch and flavor from the GPU's PCI IDs, and on the instance's first boot `nvidia-tree-setup.sh` puts that tree in place: it copies the driver's files into `/usr` and `/etc`, registers the driver's packages with rpm and dnf, installs the prebuilt modules, starts the driver's daemons, and removes the other branch's tree. Its log is in `journalctl -u nvidia-kmod-load`. An AMI made from a GPU instance has only that instance's branch, so customers who run GPUs of both branches need an AMI made on an instance of each.

The prebuilt modules match the AMI's kernel, which is version-locked (see above). An instance whose kernel is updated has no modules for the new kernel, and `nvidia-kmod-load.service` fails; use a newer AMI instead.

### Driver updates within a major

`scripts/check-update.sh` keeps each branch's version in `NVIDIA_DRIVER_VERSION` at NVIDIA's newest release within the branch's major, and a change starts a new AMI release. pb's version must also be in every partition's GRID bucket, since pb builds the grid flavor. If either branch's version can't be checked, the check fails.

### Moving pb to a new major (for example 615)

1. Qualify the new driver on the GPU families pb serves, including the grid flavor and its vGPU license on G6f and Gr6f.
2. Check that the new major still has every package in `NVIDIA_DRIVER_PACKAGES` (`scripts/al2023/gpu/install-nvidia-driver.sh`), and that its `kernel-open/Makefile` (`NV_KERNEL_MODULES`) lists no kernel module beyond the five in the grid flavor's `dkms.conf` (`extract_grid_source` in `build-nvidia-trees.sh`).
3. If the new major drops any GPU pb serves, add that GPU's PCI device and subsystem IDs (`<device>:<subsystem>`, as `lspci -n -mm` shows them) to `NVIDIA_LTS_SUBDEVICES`, so it stays on lts. lts builds only the flavors in its `nvidia_driver_branches_al2023` entry, today only proprietary, so also add the GPU to `NVIDIA_PROPRIETARY_SUBDEVICES`, or add the flavor it uses to lts's entry.
4. Set pb's major in `nvidia_driver_majors_al2023` (`pb = "615"`) and its version in `NVIDIA_DRIVER_VERSION` (`nvidia_driver_version_al2023_pb`), to a version that's in every GRID bucket.
5. Build the AMI and test each GPU family pb and lts serve before releasing.

## Memory Overcommit Fix for g6f.large instance type

`g6f.large` instances require memory overcommit configuration to run ECS tasks with NVIDIA GPU support. Add this to your EC2 UserData or run directly on the instance:

```bash
echo 'vm.overcommit_memory = 1' | sudo tee -a /etc/sysctl.conf && sudo sysctl -p
```

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This project is licensed under the Apache-2.0 License.
