#!/usr/bin/env bash

# Boot an installed sean-os VM and sequentially run the passed-in set of
# userspace tests.
#
# Scripts are passed as systemd credentials via SMBIOS OEM strings, along with a
# systemd service that runs them. The LUKS passphrase is passed the same way,
# but specified with a special flag.

set -euo pipefail

userspace_dir="$(dirname "$0")/../userspace"
test_dir="$(dirname "$0")/../tests"
conn=qemu:///session
timeout_min=10

while [[ $# -gt 0 ]]; do
    case $1 in
        --name)                 name=$2;            shift 2 ;;
        --luks-passphrase-file) passphrase_file=$2; shift 2 ;;
        --output-dir)           output_dir=$2;      shift 2 ;;
        --timeout)              timeout_min=$2;     shift 2 ;;
        -*) echo "ERROR: Unknown argument '$1'."; exit 2 ;;
        *)  break ;;
    esac
done

: "${name:?--name is required}"
: "${passphrase_file:?--luks-passphrase-file is required}"
: "${output_dir:?--output-dir is required}"

if [[ $# -eq 0 ]]; then
    echo "ERROR: At least one test script is required."
    exit 1
fi

for test in "$@"; do
    if [[ ! -f "$test_dir/${test}" ]]; then
        echo "ERROR: Test script '${test}' not found."
        exit 1
    fi
    # The file name becomes part of a credential name.
    if [[ ! "${test##*/}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "ERROR: Unsupported characters in test script name '${test}'."
        exit 1
    fi
done

passphrase=$(tr -d '\n' < "${passphrase_file}")
if [[ -z "${passphrase}" ]]; then
    echo "ERROR: LUKS passphrase file '${passphrase_file}' is empty."
    exit 1
fi

if ! state=$(virsh -c "${conn}" domstate "${name}"); then
    echo "ERROR: VM '${name}' not found."
    exit 1
fi
if [[ "${state}" != "shut off" ]]; then
    echo "ERROR: VM '${name}' must be shut off, but is '${state}'."
    exit 1
fi

log_file="${output_dir}/${name}-test.log"

cleanup() {
    set +e
    if [[ -n "${log_writer_pid:-}" ]]; then
        kill "${log_writer_pid}"
    fi
    if [[ $(virsh -c "${conn}" domstate "${name}") != "shut off" ]]; then
        virsh -c "${conn}" destroy "${name}"
    fi
    virt-xml -c "${conn}" -q "${name}" --edit --sysinfo clearxml=yes
    virt-xml -c "${conn}" -q "${name}" --remove-device --channel target.name=status
}
trap cleanup EXIT

# Convert a KEY:VALUE pair to a systemd credential, presented as a SMBIOS
# Type 11 OEM string.
# arg_1: Credential name
# arg_2: Credential payload
credential() {
    printf 'io.systemd.credential.binary:%s=%s' "$1" \
        "$(printf '%s' "$2" | base64 -w0)"
}

credentials=(
    "$(credential systemd.extra-unit.run-tests.service \
        "$(cat "${userspace_dir}/run-tests.service")")"
    "$(credential systemd.unit-dropin.multi-user.target \
        $'[Unit]\nWants=run-tests.service')"
    "$(credential run-tests.sh "$(cat "${userspace_dir}/run-tests.sh")")"
    "$(credential cryptsetup.passphrase "${passphrase}")"
)
# Number the tests, since run-tests.sh runs them in name order.
index=0
for test in "$@"; do
    credentials+=("$(credential \
        "$(printf 'test-script.%03d.%s' "${index}" "${test##*/}")" \
        "$(cat "${test_dir}/${test}")")")
    index=$((index + 1))
done

sysinfo="clearxml=yes"
for i in "${!credentials[@]}"; do
    sysinfo+=",oemStrings.entry${i}=${credentials[i]}"
done

virt-xml -c "${conn}" -q "${name}" --edit --sysinfo "${sysinfo}"
virt-xml -c "${conn}" -q "${name}" --add-device \
    --channel "file,path=${log_file},target.type=virtio,target.name=status"

echo "Booting VM '${name}' to run $# test script(s)..."
# Don't mistake a previous run's result for this one's.
rm -f "${log_file}"
virsh -c "${conn}" -q start "${name}"

# Show the output of the tests while waiting for the VM to power off.
tail -F -n +1 "${log_file}" &
log_writer_pid=$!

deadline=$((SECONDS + timeout_min * 60))
while [[ $(virsh -c "${conn}" domstate "${name}") != "shut off" ]]; do
    if [[ ${SECONDS} -ge ${deadline} ]]; then
        echo "ERROR: VM did not power off within ${timeout_min} minutes." \
             "See ${log_file}."
        exit 1
    fi
    sleep 2
done

# Give tail a moment to print the last lines.
sleep 1
kill "${log_writer_pid}"
unset log_writer_pid

if [[ ! -s "${log_file}" ]]; then
    echo "ERROR: VM powered off without running any tests."
    exit 1
fi

if [[ $(tail -n 1 "${log_file}") != "ok" ]]; then
    echo "ERROR: Tests failed. See ${log_file}."
    exit 1
fi

echo "All $# test script(s) passed."
