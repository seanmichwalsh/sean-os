#!/usr/bin/env bash

# Install sean-os to a disk with a LUKS-encrypted root partition.
#
# bootc leaves root filesystem encryption to the image owner and recommends
# preparing the filesystem externally, then running 'bootc install
# to-filesystem' against it. This script handles this:
#   1. Partition and format the disk declaratively with systemd-repart, using
#      /usr/lib/sean-os/repart.d.
#   2. Open the LUKS volume and mount the root and ESP.
#   3. Run 'bootc install to-filesystem' against the mounted root.
#   4. Create the initial user accounts.
#
# TPM2 unlock is enrolled after first boot, so the LUKS passphrase passed as a
# secret here remains the recovery key.
#
# Inputs are passed as podman secrets:
#   luks-passphrase      - LUKS passphrase, without a trailing newline.
#   users                - Optional JSON array of user accounts to create.
#   user-password-hashes - JSON object of username to password hash. Required if
#                          'users' is passed.

set -euo pipefail

repart_dir=/usr/lib/sean-os/repart.d
key_file=/run/secrets/luks-passphrase
users_file=/run/secrets/users
pw_hashes_file=/run/secrets/user-password-hashes
users_json=""
luks_name=sean-os-root
confirm=1
bootc_args=()

while [[ $# -gt 0 ]]; do
    case $1 in
        --disk) disk=$2;   shift 2 ;;
        --yes)  confirm=0; shift ;;
        --)                shift; bootc_args=("$@"); break ;;
        *) echo "ERROR: Unknown argument '$1'." >&2; exit 2 ;;
    esac
done

: "${disk:?--disk is required}"

if [[ $(id -u) -ne 0 ]]; then
    echo "ERROR: The installer must be run as root."
    exit 1
fi

# Only accept a whole, unused disk.
if [[ ! -b "${disk}" ]] || [[ $(lsblk -ndo TYPE "${disk}") != "disk" ]]; then
    echo "ERROR: '${disk}' is not a whole disk block device."
    exit 1
fi

# Refuse a disk with anything on it mounted or used as swap. Run lsblk in the
# host's mount namespace (PID 1, visible through --pid=host), since this
# container's own mount table doesn't show what the host has mounted.
mountpoints=$(nsenter --target 1 --mount -- lsblk -nro MOUNTPOINTS "${disk}")
if [[ -n "${mountpoints//[[:space:]]/}" ]]; then
    echo "ERROR: '${disk}' is in use:"
    nsenter --target 1 --mount -- lsblk -o NAME,MOUNTPOINTS "${disk}"
    exit 1
fi

# Validate the passphrase secret. Refuse an empty file or trailing newline.
if [[ ! -s "${key_file}" ]]; then
    echo "ERROR: LUKS passphrase secret '${key_file}' is missing or empty." \
         "Pass it with 'podman run --secret luks-passphrase'."
    exit 1
fi
if [[ $(tail -c 1 "${key_file}" | wc -l) -ne 0 ]]; then
    echo "ERROR: LUKS passphrase secret '${key_file}' ends with a newline."
    exit 1
fi

# Create the accounts in users_json. Any failure is fatal.
# arg_1: Root directory holding the /etc and /var to create them in
create_users() {
    local root=$1 users user name hash groups uid real_name args

    # Create users with a fixed uid first, so useradd can't assign it to another.
    users=$(jq -c 'sort_by(.uid == null)[]' <<< "${users_json}")
    while IFS= read -r user; do
        name=$(jq -er '.userName' <<< "${user}")
        hash=$(jq -er '.hashedPassword' <<< "${user}")
        groups=$(jq -r '.memberOf // [] | join(",")' <<< "${user}")
        uid=$(jq -r '.uid // empty' <<< "${user}")
        real_name=$(jq -r '.realName // empty' <<< "${user}")

        # useradd --prefix only checks /etc, not the image's /usr/lib/passwd.
        if getent passwd "${name}" || getent group "${name}"; then
            echo "ERROR: '${name}' already exists in the image."
            exit 1
        fi

        args=(--prefix "${root}" --create-home)
        if [[ -n "${groups}" ]]; then args+=(--groups "${groups}"); fi
        if [[ -n "${uid}" ]]; then args+=(--uid "${uid}"); fi
        if [[ -n "${real_name}" ]]; then args+=(--comment "${real_name}"); fi
        useradd "${args[@]}" -- "${name}"

        # Pass the hash over stdin to keep it out of the process list.
        chpasswd --prefix "${root}" --encrypted <<< "${name}:${hash}"
    done <<< "${users}"
}

# Merge the optional user accounts with their password hashes. Check for mistakes
# that useradd accepts, but that would lock the user out.
if [[ -e "${users_file}" && -e "${pw_hashes_file}" ]]; then
    users_json=$(
        jq -nc \
            --slurpfile users "${users_file}" \
            --slurpfile pw_hashes "${pw_hashes_file}" \
            '[$users[0][] | .hashedPassword = $pw_hashes[0][.userName]]'
    )
    if ! jq -e 'all(.[]; .hashedPassword // "" | test("^\\$(y|6)\\$[^:\\s]+$"))
                and any(.[]; .memberOf // [] | index("wheel"))' \
            <<< "${users_json}" > /dev/null; then
        echo "ERROR: Every user needs a yescrypt or SHA-512 password hash, and at" \
             "least one must be in the wheel group."
        exit 1
    fi
elif [[ -e "${users_file}" || -e "${pw_hashes_file}" ]]; then
    echo "ERROR: Secrets 'users' and 'user-password-hashes' must be passed" \
         "together."
    exit 1
else
    echo "No 'users' secret passed, so no user accounts will be created."
fi

# We can't use /tmp for tempdirs, since 'bootc install' mounts a fresh tmpfs.
work_dir=$(mktemp -d /run/sean-os-install.XXXXXX)

# Raw root filesystem, with the ESP on /boot.
sysroot="${work_dir}/sysroot"
 # Installed system, as it looks when booted.
deploy_root="${work_dir}/deploy_root"
# Copy of /etc to check user accounts against.
user_rehearsal="${work_dir}/user_rehearsal"

mkdir "${sysroot}" "${deploy_root}" "${user_rehearsal}"

cleanup() {
    set +e
    if mountpoint -q "${deploy_root}"; then
        umount -R "${deploy_root}"
    fi
    if mountpoint -q "${sysroot}"; then
        umount -R "${sysroot}"
    fi
    if [[ -e "/dev/mapper/${luks_name}" ]]; then
        cryptsetup close "${luks_name}"
    fi
    rm -rf "${user_rehearsal}"
    # Don't use rm -rf, which would erase the new system if an unmount failed.
    rmdir "${deploy_root}" "${sysroot}" "${work_dir}"
}
trap cleanup EXIT

# Rehearse user creation on a copy of the image's /etc, so that invalid accounts
# are caught before the disk is erased.
if [[ -n "${users_json}" ]]; then
    echo "Validating user accounts..."
    cp -a /etc "${user_rehearsal}/etc"
    mkdir -p "${user_rehearsal}/var/home"
    create_users "${user_rehearsal}"
fi

if [[ ${confirm} -eq 1 ]]; then
    lsblk -o NAME,SIZE,FSTYPE,MODEL,LABEL "${disk}"
    read -r -p "This will erase ALL data on ${disk}. Proceed? [y/N] " answer
    if [[ ! "${answer}" =~ ^[Yy]$ ]]; then
        echo "Aborting install."
        exit 1
    fi
fi

# Partition and format the disk. Use a random seed so partition and filesystem
# UUIDs differ between installs (the default seed derives from machine-id).
# --offline=no formats the partitions in place, rather than staging full-size
# images under /var/tmp.
echo "Partitioning ${disk}..."
repart_json=$(
    systemd-repart \
        --dry-run=no \
        --empty=force \
        --offline=no \
        --seed=random \
        --definitions="${repart_dir}" \
        --key-file="${key_file}" \
        --json=short \
        "${disk}"
)

# Find partition device nodes from repart's output, rather than udev symlinks,
# which may not be maintained inside a container.
part_node() {
    jq -er --arg type "$1" '.[] | select(.type == $type) | .node' \
        <<< "${repart_json}"
}
esp_part=$(part_node esp)
root_part=$(part_node root-x86-64)

# Wait for the kernel to create the new partition device nodes.
for _ in {1..100}; do
    [[ -b "${esp_part}" && -b "${root_part}" ]] && break
    sleep 0.1
done
if [[ ! -b "${esp_part}" || ! -b "${root_part}" ]]; then
    echo "ERROR: Partitions ${esp_part} and ${root_part} did not appear."
    exit 1
fi

# Open the LUKS volume and mount the root and ESP for bootc.
cryptsetup open --key-file="${key_file}" "${root_part}" "${luks_name}"
mount -o compress=zstd:1 "/dev/mapper/${luks_name}" "${sysroot}"
mkdir "${sysroot}/boot"
mount "${esp_part}" "${sysroot}/boot"

# Bootloader (systemd-boot) and other install config come from the image's
# /usr/lib/bootc/install/ drop-ins. Skip finalizing, which remounts the sysroot
# read-only, since we may still have to create users.
echo "Installing sean-os..."
bootc install to-filesystem \
    --composefs-backend \
    --skip-finalize \
    "${bootc_args[@]}" \
    "${sysroot}"

# Create the user accounts in the installed system's /etc and /var.
if [[ -n "${users_json}" ]]; then
    echo "Creating user accounts..."
    bootc install mount --sysroot "${sysroot}" --latest "${deploy_root}"
    mkdir -p "${deploy_root}/var/home"
    create_users "${deploy_root}"

    # Files written from this container don't get the installed system's SELinux
    # labels. Logins fail if /etc/shadow is mislabeled. Don't use setfiles, which
    # fails if the installer's policy lacks any label known to the image.
    #
    # restorecon silently does nothing without /proc and /sys, so mount them in a
    # private mount namespace, and check that it sees SELinux as enabled.
    # shellcheck disable=SC2016
    unshare --mount bash -euc '
        mount --bind /proc "$1/proc"
        mount --rbind /sys "$1/sys"
        chroot "$1" selinuxenabled
        chroot "$1" restorecon -v -F -R \
            /etc/{passwd,shadow,group,gshadow,subuid,subgid}{,-} /var/home
    ' _ "${deploy_root}"
    umount -R "${deploy_root}"
fi

# Flush and unmount here, rather than in cleanup, so that errors are fatal.
sync -f "${sysroot}"
umount -R "${sysroot}"

echo "Installation to ${disk} complete."
