#!/usr/bin/env bash

# Install sean-os to the VM's target disk, by running the image's own install
# script, the same way as on bare metal. Invoked from within the Fedora CoreOS
# installer VM that create-vm.sh boots inside the target VM.

set -euo pipefail

image=$(cat "${CREDENTIALS_DIRECTORY}/image")

# Mount the host container store as an additional container store within the
# VM guest.
mount -t virtiofs host-storage /usr/lib/containers/storage -o ro

# install.sh reads the LUKS passphrase from this podman secret.
podman secret create luks-passphrase "${CREDENTIALS_DIRECTORY}/luks-passphrase"

# User accounts are optional. install.sh checks that both secrets are present.
user_args=()
for secret in users user-password-hashes; do
    if [[ -e "${CREDENTIALS_DIRECTORY}/${secret}" ]]; then
        podman secret create "${secret}" "${CREDENTIALS_DIRECTORY}/${secret}"
        user_args+=(--secret "${secret}")
    fi
done

# Mount the VM guest's container policy to the bootc container image, since
# secureblue's policy blocks the 'containers-storage' transport type required
# by the installation.
podman run \
    --rm \
    --pull=never \
    --privileged \
    --pid=host \
    --ipc=host \
    --security-opt label=type:unconfined_t \
    --secret luks-passphrase \
    "${user_args[@]}" \
    -v /dev:/dev \
    -v /var/lib/containers:/var/lib/containers \
    -v /usr/lib/containers/storage:/usr/lib/containers/storage:ro \
    -v /usr/share/containers/policy.json:/etc/containers/policy.json:ro \
    "${image}" \
    /usr/libexec/sean-os/install.sh \
        --disk /dev/disk/by-id/virtio-target \
        --yes

# Report completion status to host via chardev file.
echo ok > /dev/virtio-ports/status
