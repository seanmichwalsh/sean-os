#!/usr/bin/env bash
# Regenerate the initramfs in-place now that the composefs dracut configs are
# present. It is written to /usr/lib/modules/$kver/initramfs.img so that
# `bootc container split-kernel-and-rootfs` picks it up alongside vmlinuz.

set -euxo pipefail

kver=$(cd /usr/lib/modules && echo *)
if [[ "${kver}" == *" "* ]]; then
    echo "Expected exactly one kernel in /usr/lib/modules, found: ${kver}"
    exit 1
fi

dracut \
    --verbose \
    --force \
    --no-hostonly \
    --reproducible \
    --install "/etc/passwd /etc/group" \
    --kver "${kver}" \
    "/usr/lib/modules/${kver}/initramfs.img"
