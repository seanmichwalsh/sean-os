#!/usr/bin/env bash
# Build the sealed, secure boot signed UKI. Runs in a throwaway stage, with
# inputs at the following mounts:
#   /run/target               - The re-chunked kernel-less rootfs
#   /run/kernel/$kver/        - vmlinuz and initramfs
#   /run/secrets/sb_db_key    - Secure Boot DB private key
#   /run/secrets/sb_db_cert   - Secure Boot DB public certificate
#   /run/secrets/pcr_key_priv - PCR measurement private key
#   /run/secrets/pcr_key_pub  - PCR measurement public key
#
# The final UKI is written to /out/$kver.efi.

set -euxo pipefail

rootfs_dir=/run/target
kernel_dir=/run/kernel
db_key=/run/secrets/sb_db_key
db_cert=/run/secrets/sb_db_cert
pcr_key_priv=/run/secrets/pcr_key_priv
pcr_key_pub=/run/secrets/pcr_key_pub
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
    --pcr-private-key "${pcr_key_priv}" \
    --pcr-public-key "${pcr_key_pub}" \
    --pcr-banks sha256 \
    --phases enter-initrd \
    --output "${out_dir}/${kver}.efi"
