#!/usr/bin/env bash

# Create a libvirt VM and install the sean-os bootc container image to it.
#
# Mimics the baremetal installation process as much as possible. Boots a
# throwaway installer disk image as a standin for a live USB, which runs the
# universal installer script against the persisten system disk.
#
# The VM keeps its own UEFI NVRAM and TPM state, so the bootloader entry, secure
# boot key enrollment, and TPM2 enrollment behave as on real hardware.
#
# The host's rootless container storage is shared with the installer over
# virtiofs. A systemd oneshot that runs the installer, and its inputs, are
# passed to the installer as systemd credentials via SMBIOS OEM strings.
#
# Once the installer powers off, the installer disk, virtiofs share, status
# channel, and credentials are removed from the VM definition. On failure, the
# VM is deleted.

set -euo pipefail

userspace_dir="$(dirname "$0")/../userspace"
conn=qemu:///session
disk_size=20
timeout_min=20
users_file=""
user_pw_hashes_file=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --name)                         name=$2;                shift 2 ;;
        --image)                        image=$2;               shift 2 ;;
        --installer-disk)               installer_disk=$2;      shift 2 ;;
        --luks-passphrase-file)         passphrase_file=$2;     shift 2 ;;
        --users-file)                   users_file=$2;          shift 2 ;;
        --user-password-hashes-file)    user_pw_hashes_file=$2; shift 2 ;;
        --output-dir)                   output_dir=$2;          shift 2 ;;
        --disk-size)                    disk_size=$2;           shift 2 ;;
        --timeout)                      timeout_min=$2;         shift 2 ;;
        *) echo "ERROR: Unknown argument '$1'.";                 exit 2 ;;
    esac
done

: "${name:?--name is required}"
: "${image:?--image is required}"
: "${installer_disk:?--installer-disk is required}"
: "${passphrase_file:?--passphrase-file is required}"
: "${output_dir:?--output-dir is required}"

if [[ -n "${users_file}" && -z "${user_pw_hashes_file}" ]] \
    || [[ -z "${users_file}" && -n "${user_pw_hashes_file}" ]]; then
    echo "ERROR: --users-file and --user-password-hashes-file must be passed together."
    exit 1
fi

if virsh -c "${conn}" dominfo "${name}" &>/dev/null; then
    echo "ERROR: VM '${name}' already exists."
    exit 1
fi

passphrase=$(cat "${passphrase_file}" | tr -d '\n')
if [[ -z "${passphrase}" ]]; then
    echo "ERROR: LUKS passphrase file '${passphrase_file}' is empty."
    exit 1
fi

work_dir=$(mktemp -d "${output_dir}/create-vm.XXXXXX")
overlay="${work_dir}/installer.qcow2"
status_file="${work_dir}/status"
log_file="${output_dir}/${name}-install.log"
installed=0

cleanup() {
    set +e
    if [[ -n "${log_writer_pid:-}" ]]; then
        kill "${log_writer_pid}"
    fi
    if [[ ${installed} -eq 0 ]] && virsh -c "${conn}" dominfo "${name}" &>/dev/null; then
        echo "Deleting VM '${name}' after failed install."
        virsh -c "${conn}" destroy "${name}"
        virsh -c "${conn}" undefine --nvram --tpm --remove-all-storage "${name}"
    fi
    rm -rf "${work_dir}"
}
trap cleanup EXIT

# Convert a KEY:VALUE pair to a systemd credential, presented as a SMBIOS
# Type 11 OEM string.
# arg_1: Credential name
# arg_2: Credential payload
credential() {
    printf 'io.systemd.credential.binary:%s=%s' "$1" \
        "$(printf '%s' "$2" | base64 -w0)"
}

credentials=(
    "$(credential systemd.extra-unit.install-sean-os.service \
        "$(cat "${userspace_dir}/install-sean-os.service")")"
    "$(credential systemd.unit-dropin.multi-user.target \
        $'[Unit]\nWants=install-sean-os.service')"
    "$(credential install-sean-os.sh \
        "$(cat "${userspace_dir}/install-sean-os.sh")")"
    "$(credential image "${image}")"
    "$(credential luks-passphrase "${passphrase}")"
    "$(credential getty.auto 0)"
)
unset passphrase
if [[ -n "${users_file}" ]]; then
    credentials+=(
        "$(credential users "$(cat "${users_file}")")"
        "$(credential user-password-hashes "$(cat "${user_pw_hashes_file}")")"
    )
fi

# Join credentials as 'oemStrings.entry0=...,oemStrings.entry1=...' arguments
# for virt-install.
sysinfo=""
for i in "${!credentials[@]}"; do
    sysinfo+="${sysinfo:+,}oemStrings.entry${i}=${credentials[i]}"
done

# Create an overlay for our installer image, which acts like an ephemeral USB
# installer.
qemu-img create -q -f qcow2 -b "${installer_disk}" -F qcow2 "${overlay}"

# Host's rootless container storage, shared read-only with the installer over
# virtiofs.
graph_root=$(podman info --format '{{.Store.GraphRoot}}')

# Define and start the VM, booting the installer disk first. The target disk's
# serial shows up as /dev/disk/by-id/virtio-target in the installer. Shared
# memory is required by virtiofs.
virt-install \
    --connect "${conn}" \
    --name "${name}" \
    --machine q35 \
    --os-variant generic \
    --vcpus 4 \
    --memory 4096 \
    --boot "uefi,firmware.feature0.name=secure-boot,firmware.feature0.enabled=yes,firmware.feature1.name=enrolled-keys,firmware.feature1.enabled=no" \
    --tpm backend.type=emulator,backend.version=2.0,model=tpm-tis \
    --disk "path=${overlay},format=qcow2,bus=virtio,boot.order=1" \
    --disk "size=${disk_size},format=qcow2,bus=virtio,serial=target,boot.order=2" \
    --import \
    --filesystem "driver.type=virtiofs,source.dir=${graph_root},target.dir=host-storage,readonly=yes" \
    --memorybacking source.type=memfd,access.mode=shared \
    --sysinfo "${sysinfo}" \
    --channel "file,path=${status_file},target.type=virtio,target.name=status" \
    --serial "file,path=${log_file}" \
    --network default \
    --graphics spice \
    --noautoconsole

# Show the installer's console output while waiting for it to power off.
tail -F -n +1 "${log_file}" &
log_writer_pid=$!

# Poll until shutdown completes, indicating VM creation finished.
deadline=$((SECONDS + timeout_min * 60))
while [[ $(virsh -c "${conn}" domstate "${name}") != "shut off" ]]; do
    if [[ ${SECONDS} -ge ${deadline} ]]; then
        echo "ERROR: Install did not finish within ${timeout_min} minutes."
        exit 1
    fi
    sleep 5
done

kill "${log_writer_pid}"
unset log_writer_pid

if [[ "$(cat "${status_file}" 2>/dev/null)" != "ok" ]]; then
    echo "ERROR: Install of ${image} failed. See ${log_file}."
    exit 1
fi

# Remove everything installer-specific from the VM definition.
virt-xml -c "${conn}" -q "${name}" --remove-device --disk "path=${overlay}"
virt-xml -c "${conn}" -q "${name}" --remove-device --filesystem all
virt-xml -c "${conn}" -q "${name}" --remove-device --channel target.name=status
virt-xml -c "${conn}" -q "${name}" --remove-device --serial all
virt-xml -c "${conn}" -q "${name}" --add-device --serial pty
virt-xml -c "${conn}" -q "${name}" --edit --sysinfo clearxml=yes
installed=1
