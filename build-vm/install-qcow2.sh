#!/usr/bin/env bash

# Install target bootc image to a qcow2 disk image. Script is invoked from
# within a VM, which allows the installation to be done without root.

set -euo pipefail

image=$(cat "${CREDENTIALS_DIRECTORY}/image")

# Mount the host container store as an additional container store within the
# VM guest.
mount -t virtiofs host-storage /usr/lib/containers/storage -o ro

# Mount the VM guest's container policy to the bootc container image, since
# secureblue's policy blocks the 'containers-storage' transport type required
# by the installation.
podman run \
    --pull=never \
    --privileged \
    --pid=host \
    --security-opt label=type:unconfined_t \
    -v /dev:/dev \
    -v /var/lib/containers:/var/lib/containers \
    -v /usr/lib/containers/storage:/usr/lib/containers/storage:ro \
    -v /usr/share/containers/policy.json:/etc/containers/policy.json:ro \
    "${image}" \
    bootc install to-disk --generic-image /dev/disk/by-id/virtio-target

# Report completion status to host via chardev file.
echo ok > /dev/virtio-ports/status
