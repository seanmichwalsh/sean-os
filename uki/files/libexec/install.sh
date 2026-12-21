#!/usr/bin/env bash

# Install sean-os to a disk with a LUKS2-encrypted btrfs root partition.
#
# bootc leaves root filesystem encryption to the image owner and recommends
# preparing the filesystem externally, then running 'bootc install
# to-filesystem' against it. This script handles this:
#   1. Partition and format the disk declaratively with systemd-repart, using
#      /usr/lib/sean-os/repart.d.
#   2. Open the LUKS volume and mount the root and ESP.
#   3. Run 'bootc install to-filesystem' against the mounted root.
#
# TPM2 unlock is enrolled after first boot, so the LUKS passphrase passed as a
# secret here remains the recovery key.

set -euo pipefail

repart_dir=/usr/lib/sean-os/repart.d
key_file=/run/secrets/luks-passphrase
luks_name=sean-os-root
confirm=1
bootc_args=()

while [[ $# -gt 0 ]]; do
    case $1 in
        --disk) disk=$2;   shift 2 ;;
        --yes)  confirm=0; shift ;;
        --)                shift; bootc_args=("$@"); break ;;
        *) echo "ERROR: Unknown argument '$1'." >&2; exit 2 ;;
    esac
done

: "${disk:?--disk is required}"

if [[ $(id -u) -ne 0 ]]; then
    echo "ERROR: The installer must be run as root."
    exit 1
fi

# Only accept a whole, unused disk.
if [[ ! -b "${disk}" ]] || [[ $(lsblk -ndo TYPE "${disk}") != "disk" ]]; then
    echo "ERROR: '${disk}' is not a whole disk block device."
    exit 1
fi

# Refuse a disk with anything on it mounted or used as swap. Run lsblk in the
# host's mount namespace (PID 1, visible through --pid=host), since this
# container's own mount table doesn't show what the host has mounted.
mountpoints=$(nsenter --target 1 --mount -- lsblk -nro MOUNTPOINTS "${disk}")
if [[ -n "${mountpoints//[[:space:]]/}" ]]; then
    echo "ERROR: '${disk}' is in use:"
    nsenter --target 1 --mount -- lsblk -o NAME,MOUNTPOINTS "${disk}"
    exit 1
fi

# Validate the passphrase secret. Refuse an empty file or trailing newline.
if [[ ! -s "${key_file}" ]]; then
    echo "ERROR: LUKS passphrase secret '${key_file}' is missing or empty." \
         "Pass it with 'podman run --secret luks-passphrase'."
    exit 1
fi
if [[ $(tail -c 1 "${key_file}" | wc -l) -ne 0 ]]; then
    echo "ERROR: LUKS passphrase secret '${key_file}' ends with a newline."
    exit 1
fi

# We can't use /tmp for tempdirs, since 'bootc install' mounts a fresh tmpfs.
target=$(mktemp -d /run/sean-os-target.XXXXXX)

cleanup() {
    set +e
    if mountpoint -q "${target}"; then
        umount -R "${target}"
    fi
    if [[ -e "/dev/mapper/${luks_name}" ]]; then
        cryptsetup close "${luks_name}"
    fi
    rmdir "${target}"
}
trap cleanup EXIT

if [[ ${confirm} -eq 1 ]]; then
    lsblk -o NAME,SIZE,FSTYPE,MODEL,LABEL "${disk}"
    read -r -p "This will erase ALL data on ${disk}. Proceed? [y/N] " answer
    if [[ ! "${answer}" =~ ^[Yy]$ ]]; then
        echo "Aborting install."
        exit 1
    fi
fi

# Partition and format the disk. Use a random seed so partition and filesystem
# UUIDs differ between installs (the default seed derives from machine-id).
# --offline=no formats the partitions in place, rather than staging full-size
# images under /var/tmp.
echo "Partitioning ${disk}..."
repart_json=$(
    systemd-repart \
        --dry-run=no \
        --empty=force \
        --offline=no \
        --seed=random \
        --definitions="${repart_dir}" \
        --key-file="${key_file}" \
        --json=short \
        "${disk}"
)

# Find partition device nodes from repart's output, rather than udev symlinks,
# which may not be maintained inside a container.
part_node() {
    jq -er --arg type "$1" '.[] | select(.type == $type) | .node' \
        <<< "${repart_json}"
}
esp_part=$(part_node esp)
root_part=$(part_node root-x86-64)

# Wait for the kernel to create the new partition device nodes.
for _ in {1..100}; do
    [[ -b "${esp_part}" && -b "${root_part}" ]] && break
    sleep 0.1
done
if [[ ! -b "${esp_part}" || ! -b "${root_part}" ]]; then
    echo "ERROR: Partitions ${esp_part} and ${root_part} did not appear."
    exit 1
fi

# Open the LUKS volume and mount the root and ESP for bootc.
cryptsetup open --key-file="${key_file}" "${root_part}" "${luks_name}"
mount -o compress=zstd:1 "/dev/mapper/${luks_name}" "${target}"
mkdir "${target}/boot"
mount "${esp_part}" "${target}/boot"

# Bootloader (systemd-boot) and other install config come from the image's
# /usr/lib/bootc/install/ drop-ins.
echo "Installing sean-os..."
bootc install to-filesystem \
    --composefs-backend \
    "${bootc_args[@]}" \
    "${target}"

echo "Installation to ${disk} complete."
