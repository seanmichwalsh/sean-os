#!/usr/bin/env bash

# Facilitate rootless installation of a bootc container image to a qcow2 disk
# image via ephemeral VM. The host's rootless container storage is shared with
# the build VM over virtiofs. A systemd oneshot that invokes the build script
# is passed to the VM as a systemd credential via SMBIOS vendor record.
#
# All credentials use SMBIOS rather than QEMU fw_cfg: fw_cfg names are limited
# to 55 characters, which 'opt/io.systemd.credentials/systemd.extra-unit.<unit>'
# and 'opt/io.systemd.credentials/systemd.unit-dropin.<unit>' exceed.
#
# Usage:
# run-build-vm.sh --build-image <image> --output-qcow2 <output.qcow2> \
#                 --vm-qcow2 <vm-image.qcow2> [--disk-size <size>]

set -euo pipefail

script_dir=$(dirname "$0")
disk_size=20G

while [[ $# -gt 0 ]]; do
    case $1 in
        --build-image)  build_image=$2;  shift 2 ;;
        --output-qcow2) output_qcow2=$2; shift 2 ;;
        --vm-qcow2)     vm_qcow2=$2;     shift 2 ;;
        --disk-size)    disk_size=$2;    shift 2 ;;
        *) echo "ERROR: Unknown argument '$1'." >&2; exit 2 ;;
    esac
done

: "${build_image:?--build-image is required}"
: "${output_qcow2:?--output-qcow2 is required}"
: "${vm_qcow2:?--vm-qcow2 is required}"

work_dir=$(mktemp -d "$(dirname "${output_qcow2}")/build-vm.XXXXXX")
socket="${work_dir}/virtiofs.sock"
target_qcow2="${work_dir}/disk.qcow2"

# Cleanup build directory regardless of VM exit status.
trap 'pkill -f "socket-path=${socket}" || true; rm -rf "${work_dir}"' EXIT

# Convert a KEY:VALUE pair to a systemd credential that can be presented to
# QEMU as a SMBIOS record. SMBIOS Type 11 records are OEM strings, and systemd
# parses these for credentials that can be installed as services, etc.
credential() {
    echo "type=11,value=io.systemd.credential.binary:$1=$(base64 -w0 <<< "$2")"
}

qemu-img create -q -f qcow2 "${target_qcow2}" "${disk_size}"

# Share host's unprivileged container storage directory with the VM guest over
# virtiofsd socket. Run with 'podman unshare' to re-map ownership UIDs of shared
# files from host UID to root UID from perspective of the VM guest.
podman unshare /usr/libexec/virtiofsd \
    --socket-path="${socket}" \
    --shared-dir="$(podman info --format '{{.Store.GraphRoot}}')" \
    --readonly \
    --sandbox=none \
    &

# Block until virtiofsd socket exists.
while [[ ! -S "${socket}" ]]; do sleep 0.1; done

# Kill the VM if the build hangs. '--foreground' keeps QEMU in the terminal's
# process group, so '-serial stdio' can still read the TTY.
vm_status=0
timeout --foreground "10m" qemu-system-x86_64 \
    -machine q35,accel=kvm,memory-backend=mem \
    -cpu host \
    -smp 4 \
    -m 4G \
    -object memory-backend-memfd,id=mem,size=4G,share=on \
    -drive "if=none,id=root,format=qcow2,snapshot=on,file=${vm_qcow2}" \
    -device virtio-blk-pci,drive=root,bootindex=0 \
    -drive "if=none,id=target,format=qcow2,file=${target_qcow2}" \
    -device virtio-blk-pci,drive=target,serial=target \
    -chardev "socket,id=virtiofs,path=${socket}" \
    -device vhost-user-fs-pci,chardev=virtiofs,tag=host-storage \
    -device virtio-serial \
    -chardev "file,id=status,path=${work_dir}/status" \
    -device virtserialport,chardev=status,name=status \
    -smbios "$(credential systemd.extra-unit.install-qcow2.service \
        "$(< "${script_dir}/install-qcow2.service")")" \
    -smbios "$(credential systemd.unit-dropin.multi-user.target \
        $'[Unit]\nWants=install-qcow2.service')" \
    -smbios "$(credential install-qcow2.sh \
        "$(< "${script_dir}/install-qcow2.sh")")" \
    -smbios "$(credential image "${build_image}")" \
    -smbios "$(credential getty.auto 0)" \
    -nic none \
    -display none \
    -serial stdio \
    || vm_status=$?

if [[ $vm_status -eq 124 ]]; then
    echo "ERROR: Build VM timed out."
    exit 1
elif [[ $vm_status -ne 0 ]]; then
    echo "ERROR: Build VM exited with status ${vm_status}."
    exit 1
fi

build_result=$(cat "${work_dir}/status")
if [[ "$build_result" != "ok" ]]; then
    echo "ERROR: VM build of qcow2 for image ${build_image} failed." >&2
    exit 1
fi
mv "${target_qcow2}" "${output_qcow2}"
