#!/usr/bin/env bash

# Run test scripts in order, up to the first that fails, and report their output
# and the overall result to the host. Invoked from within the sean-os VM that
# test-vm.sh boots.

set -euo pipefail

# The host reads this channel from a file.
udevadm wait --timeout=60 /dev/virtio-ports/status
exec > /dev/virtio-ports/status 2>&1

# Report a failure to the host.
# arg_1: Error message
fail() {
    echo "--- Failed units"
    systemctl list-units --failed --no-pager || true
    echo "--- Pending jobs"
    systemctl list-jobs --no-pager || true
    echo "--- Journal errors"
    # Skip harmless udev errors, which would drown out everything else.
    journalctl --boot --priority=err --no-pager \
        | grep -vF "Failed to resolve group" | tail -n 100 || true
    echo "ERROR: $1"
    exit 1
}

# Wait for boot to finish, since powering off halfway through can hang. This
# exits non-zero if any unit failed, which is up to the tests to check.
boot_status=0
timeout 300 systemctl is-system-running --wait || boot_status=$?
if [[ ${boot_status} -eq 124 ]]; then
    fail "Boot did not finish within 5 minutes."
fi

# Credentials are named test-script.<index>.<file name>.
for script in "${CREDENTIALS_DIRECTORY}"/test-script.*; do
    name=${script##*/test-script.[0-9][0-9][0-9].}
    echo "==> Running ${name}"
    if ! bash "${script}"; then
        fail "Test ${name} failed."
    fi
    echo "==> PASSED: ${name}"
done

# test-vm.sh expects this to be the last line.
echo ok
