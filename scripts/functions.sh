# shellcheck shell=bash

# get_default_aws_host_suffix returns the default AWS host suffix for any given AWS region.
get_default_aws_host_suffix() {
    local region="$1"
    local host_suffix="amazonaws.com"
    if grep -q "^cn-" <<<"$region"; then
        host_suffix="${host_suffix}.cn"
    fi

    if grep -q "^eusc-" <<<"$region"; then
        host_suffix="amazonaws.eu"
    fi

    echo "${host_suffix}"
}

# retry_rm removes a path, retrying up to 5 times.
# A plain `rm -rf` of /var/cache/yum can fail with "Directory not empty" when another yum/dnf
# process creates files in it while rm is deleting. A retry removes the new files.
retry_rm() {
    local path="$1"
    for i in {1..5}; do
        sudo rm -rf "$path" && return 0
        sleep 3
    done
    return 1
}
