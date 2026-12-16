#!/usr/bin/env bash
# Build the sealed, secure boot signed UKI. Runs in a throwaway stage, with
# inputs at the following mounts:
#   /run/target                 - The re-chunked kernel-less rootfs
#   /run/kernel/$kver/          - vmlinuz and initramfs
#   /run/secrets/secureboot_key - Secure Boot DB private key
#
# The final UKI is written to /out/$kver.efi.

set -euxo pipefail

rootfs_dir=/run/target
kernel_dir=/run/kernel
db_key=/run/secrets/secureboot_key
db_cert=/usr/share/sean-os/keys/db.pem
out_dir=/out

# Pin ukify to match the installed systemd that came from the base secureblue.
dnf install -y "systemd-ukify-$(rpm -q --qf '%{VERSION}-%{RELEASE}' systemd)"

kver=$(cd "${kernel_dir}" && echo *)
if [[ "${kver}" == *" "* ]]; then
    echo "Expected exactly one kernel in ${kernel_dir}, found: ${kver}"
    exit 1
fi

# bootc copies the whole rootfs into a temporary composefs repo under /var/tmp
# while computing the digest, which is too large for a tmpfs. Use the stage's
# disk-backed overlay instead, and empty it on exit so nothing is committed to
# the layer.
mkdir -p "${out_dir}" /var/tmp
trap 'rm -rf /var/tmp/.tmp*' EXIT

bootc container ukify \
    --rootfs "${rootfs_dir}" \
    --kernel-dir "${kernel_dir}/${kver}" \
    -- \
    --signtool sbsign \
    --secureboot-private-key "${db_key}" \
    --secureboot-certificate "${db_cert}" \
    --output "${out_dir}/${kver}.efi"
