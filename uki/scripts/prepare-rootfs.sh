#!/usr/bin/env bash
# Modify sean-os-base rootfs image to support systemd-boot and fsverity.

set -euxo pipefail

# Install systemd-boot and fsverity tooling. Pin systemd-boot to match the
# systemd package from our secureblue base image, which may have been built
# from a different snapshot of Fedora repos with an older package.
systemd_ver=$(rpm -q --qf '%{VERSION}-%{RELEASE}' systemd)
dnf install -y "systemd-boot-unsigned-${systemd_ver}" fsverity-utils

# Remove legacy rpm-ostree tooling. Required packages 'tuned' / 'tuned-ppd'
# conditionally pull rpm-ostree if invoked from a bootc system, so remove them
# with rpm --no-deps for now.
rpm -e --nodeps \
    rpm-ostree \
    rpm-ostree-libs

# Remove GRUB and bootloader shim. Use rpm --nodeps since these are dnf
# protected packages (/etc/dnf/protected.d).
rpm -e --nodeps \
    grub2-common \
    grub2-efi-ia32 \
    grub2-efi-x64 \
    grub2-pc \
    grub2-pc-modules \
    grub2-tools \
    grub2-tools-minimal \
    shim-ia32 \
    shim-x64

# Remove additional legacy rpm-ostree and systemd-boot conflicting packages.
dnf remove -y \
    bootupd \
    os-prober \
    gnome-software-rpm-ostree \
    plasma-discover-rpm-ostree

dnf clean all
rm -vrf /usr/lib/bootupd
rm -vrf /usr/lib/ostree-boot
rm -vrf /usr/etc
# shellcheck disable=SC2114
rm -vrf /boot

# Apply systemd presets (including our custom bootc ones).
systemctl preset-all --preset-mode=enable-only

# The UKI is placed here in the final build stage.
mkdir -p /boot/EFI/Linux
