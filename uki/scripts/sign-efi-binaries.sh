#!/usr/bin/env bash

# Sign EFI binaries that won't get split out in the ukify step with our
# personal secureboot keys.

set -euo pipefail

# arg_1: The input binary to be signed.
# arg_2: The output binary to place back in our image.
sign_binary() {
    sbsign --key /run/secrets/sb_db_key --cert /run/secrets/sb_db_cert \
           --output /tmp/signed.efi "$1"
    install -m 0644 /tmp/signed.efi "$2"

    # Fail the build now, rather than at boot, if the signature is bad.
    sbverify --cert /run/secrets/sb_db_cert "$2"
}

sign_binary /usr/lib/systemd/boot/efi/systemd-bootx64.efi \
     /usr/lib/systemd/boot/efi/systemd-bootx64.efi

sign_binary /usr/libexec/fwupd/efi/fwupdx64.efi \
     /usr/libexec/fwupd/efi/fwupdx64.efi.signed
