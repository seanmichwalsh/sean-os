import 'vars.just'

set default-list

output_dir := f"{{ justfile_dir() }}/.output"
recipe_dir := f"{{ justfile_dir() }}/recipes"
keyfile_dir := f"{{ justfile_dir() }}/keys"
uki_dir := f"{{ justfile_dir() }}/uki"
build_vm_dir := f"{{ justfile_dir() }}/build-vm"
users_dir := f"{{ justfile_dir() }}/users"

[private]
init_output_dir:
    #!/usr/bin/env bash
    set -euo pipefail

    mkdir -p {{ output_dir }}

[private]
validate_key_exists +keys:
    #!/usr/bin/env bash
    set -euo pipefail

    for key in {{ keys }}; do
        if [[ ! -f "{{ keyfile_dir }}/$key" ]]; then
            echo "ERROR: Key 'keys/$key' not found." \
                 "Generate it first (see 'just --list')."
            exit 1
        fi
    done

[private]
validate_container_exists name:
    #!/usr/bin/env bash
    set -euo pipefail

    if ! podman image exists "localhost/{{ name }}:latest"; then
        echo "ERROR: Container image 'localhost/{{ name }}:latest' not found." \
             "Build it first (see 'just --list')."
        exit 1
    fi

[private]
validate_vm_exists name:
    #!/usr/bin/env bash
    set -euo pipefail

    if ! virsh list --all --name | grep '{{ name }}'; then
        echo "ERROR: libvirt VM '{{ name }}' not found." \
             "Create it first (see 'just --list')".
         exit 1
    fi

# Generate container image cosign keypair.
[group('keys')]
gen-keys-cosign:
    #!/usr/bin/env bash
    set -euo pipefail

    rm -rf {{ keyfile_dir }}/cosign
    mkdir -p {{ keyfile_dir }}/cosign
    skopeo generate-sigstore-key --output-prefix {{ keyfile_dir }}/cosign/cosign

# Generate secure boot PK, KEK, and DB keys / certs.
[group('keys')]
gen-keys-secureboot:
    #!/usr/bin/env bash
    set -euo pipefail

    rm -rf "{{ keyfile_dir }}/secureboot"
    {{ keyfile_dir }}/scripts/gen-secureboot-keys.sh \
        --secureboot-dir "{{ keyfile_dir }}/secureboot"

# Generate keypair for signing measurement checks expected in PCR 11.
[group('keys')]
gen-keys-pcr:
    #!/usr/bin/env bash
    set -euo pipefail

    pcr_dir="{{ keyfile_dir }}/pcr"
    rm -rf "$pcr_dir"
    mkdir -p "$pcr_dir"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
            -out "$pcr_dir/PCR.key"
    openssl pkey -in "$pcr_dir/PCR.key" -pubout -out "$pcr_dir/PCR.pem"

# Generate LUKS recovery phrase.
[group('keys')]
gen-keys-luks:
    #!/usr/bin/env bash
    set -euo pipefail

    luks_dir="{{ keyfile_dir }}/luks"
    rm -rf "$luks_dir"
    mkdir -p "$luks_dir"
    openssl rand -base64 32 > "$luks_dir/luks-recovery-passphrase"

# Generate password hash record for a user account.
[group('keys')]
gen-user-password-hash user password:
    #!/usr/bin/env bash
    set -euo pipefail

    users_file="{{ users_dir }}/users.json"
    hashes_file="{{ users_dir }}/password-hashes.json"

    if ! jq -e --arg user "{{ user }}" \
        'any(.[]; .userName == $user)' "$users_file" > /dev/null; then
        echo "ERROR: User '{{ user }}' not found in '$users_file'."
        exit 1
    fi

    # Create the hashes file if needed, readable only by the current user.
    if [[ ! -f "$hashes_file" ]]; then
        (umask 077 && echo '{}' > "$hashes_file")
    fi

    # Add the user's hash, replacing any existing one.
    hash=$(printf '%s' "{{ password }}" | mkpasswd --stdin --method=yescrypt)
    hashes=$(jq --arg user "{{ user }}" --arg hash \
        "$hash" '.[$user] = $hash' "$hashes_file")
    echo "$hashes" > "$hashes_file"
    echo "Saved password hash for '{{ user }}' to '$hashes_file'."

# Remove build directory and output files.
[group('environment')]
clean:
    #!/usr/bin/env bash
    set -euo pipefail

    rm -rf {{ output_dir }}

# Install CLI tools required by justfile recipe.
[group('environment')]
install-deps:
    #!/usr/bin/env bash
    set -euo pipefail

    source /etc/os-release
    case "$ID" in
        fedora) pkg_mgr=dnf; csv_col=2 ;;
        ubuntu) pkg_mgr=apt; csv_col=3 ;;
        *) echo "ERROR: Only Fedora and Ubuntu are supported build environments."; exit 1 ;;
    esac

    echo "Installing system packages from $pkg_mgr..."
    pkgs=$(tail -n +2 deps.csv | cut -d, -f"$csv_col")
    if [[ $pkg_mgr == apt ]]; then
        sudo apt update
    fi
    sudo "$pkg_mgr" install -y $pkgs

    # hadolint isn't packaged for Ubuntu, install explicitly from upstream.
    if [[ $ID == ubuntu ]]; then
        echo "Installing hadolint {{ hadolint_version }} from GitHub..."
        hadolint_tmp=$(mktemp)
        trap 'rm -f "$hadolint_tmp"' EXIT
        curl -fL --retry 3 -o "$hadolint_tmp" \
            "https://github.com/hadolint/hadolint/releases/download/{{ hadolint_version }}/hadolint-linux-x86_64"
        echo "{{ hadolint_sha256 }}  $hadolint_tmp" | sha256sum -c -
        sudo install -m 0755 "$hadolint_tmp" /usr/local/bin/hadolint
    fi

    echo "Installing BlueBuild from container..."
    podman run --pull always --rm "{{ bluebuild_image }}" | bash

    echo "Installing pre-commit hooks..."
    pre-commit install

    echo "All dependencies installed."

# Run pre-commit lints.
[group('environment')]
lint:
    #!/usr/bin/env bash
    set -euo pipefail

    pre-commit run --all-files --show-diff-on-failure

# Generate raw Containerfile from BlueBuild template recipe.
[group('container')]
gen-containerfile: init_output_dir
    #!/usr/bin/env bash
    set -euo pipefail

    bluebuild generate \
        -o "{{ output_dir }}/Containerfile" \
        "{{ recipe_dir }}/recipe.yml"

# Build bootc base container image from BlueBuild template recipe.
[group('container')]
build-image-base: init_output_dir
    #!/usr/bin/env bash
    set -euo pipefail

    bluebuild build \
        --build-driver podman \
        --run-driver podman \
        "{{ recipe_dir }}/recipe.yml"

# Build sealed, secure boot-signed UKI bootc image from BlueBuild base image.
[group('container')]
build-image-uki: (validate_container_exists base_image_name) (validate_key_exists "secureboot/sean/db/sean-db.key" "secureboot/sean/db/sean-db.crt" "secureboot/sean/db/sean-db.auth" "secureboot/sean/KEK/sean-KEK.auth" "secureboot/sean/PK/sean-PK.auth" "pcr/PCR.key" "pcr/PCR.pem") init_output_dir
    #!/usr/bin/env bash
    set -euo pipefail

    oci_dir="{{ output_dir }}/uki-oci"
    rm -rf "$oci_dir"
    mkdir -p "$oci_dir"

    sb_dir="{{ keyfile_dir }}/secureboot/sean"
    pcr_dir="{{ keyfile_dir }}/pcr"
    podman build \
        -f "{{ uki_dir }}/Containerfile" \
        --build-arg CHUNKAH_IMAGE="{{ chunkah_image }}" \
        --build-arg CHUNKAH_BUST="$(date +%s)" \
        --volume "$oci_dir:/run/oci-out" \
        --security-opt label=disable \
        --secret id=sb_db_key,src="$sb_dir/db/sean-db.key" \
        --secret id=sb_db_cert,src="$sb_dir/db/sean-db.crt" \
        --secret id=pcr_key_priv,src="$pcr_dir/PCR.key" \
        --secret id=pcr_key_pub,src="$pcr_dir/PCR.pem" \
        --skip-unused-stages=false \
        -t "localhost/{{ uki_image_name }}:latest" \
        "{{ justfile_dir() }}"

# Run the specified bootc image interactively.
[group('container')]
run-image name: (validate_container_exists name)
    #!/usr/bin/env bash
    set -euo pipefail

    podman run -it "localhost/{{ name }}:latest" /bin/bash

# Download pinned Fedora CoreOS QCOW2 for build VM.
[private]
fetch-fcos-qcow2: init_output_dir
    #!/usr/bin/env bash
    set -euo pipefail

    fcos_qcow2="{{ output_dir }}/fedora-coreos-{{ fcos_version }}.qcow2"
    fcos_xz="${fcos_qcow2}.xz"
    fcos_url="https://builds.coreos.fedoraproject.org/prod/streams/stable/builds/{{ fcos_version }}/x86_64/fedora-coreos-{{ fcos_version }}-qemu.x86_64.qcow2.xz"

    if [[ -f "$fcos_qcow2" ]]; then
        echo "Fedora CoreOS {{ fcos_version }} already downloaded."
        exit 0
    fi

    echo "Downloading Fedora CoreOS {{ fcos_version }} for VM build..."
    curl -fL --retry 3 -o "$fcos_xz" "$fcos_url"

    if ! echo "{{ fcos_sha256 }}  $fcos_xz" | sha256sum -c -; then
        rm -f "$fcos_xz"
        echo "ERROR: Fedora CoreOS {{ fcos_version }} qcow2 SHA256 mismatch."
        exit 1
    fi

    xz -d "$fcos_xz"

# Create a VM and install the sealed UKI image to it via installer image.
[group('vm')]
create-vm: (validate_container_exists uki_image_name) (validate_key_exists "luks/luks-recovery-passphrase") init_output_dir fetch-fcos-qcow2
    #!/usr/bin/env bash
    set -euo pipefail

    passphrase_file="{{ keyfile_dir }}/luks/luks-recovery-passphrase"

    users_file="{{ users_dir }}/users.json"
    user_password_hashes_file="{{ users_dir }}/password-hashes.json"
    for file in "$users_file" "$user_password_hashes_file"; do
        if [[ ! -f "$file" ]]; then
            echo "ERROR: User account file '$file' not found."
            exit 1
        fi
    done

    "{{ build_vm_dir }}/create-vm.sh" \
        --name "{{ uki_image_name }}" \
        --image "localhost/{{ uki_image_name }}:latest" \
        --installer-disk "{{ output_dir }}/fedora-coreos-{{ fcos_version }}.qcow2" \
        --output-dir "{{ output_dir }}" \
        --disk-size 20 \
        --luks-passphrase-file "$passphrase_file" \
        --users-file "$users_file" \
        --user-password-hashes-file "$user_password_hashes_file"

# Boot a VM built from a sealed UKI.
[group('vm')]
launch-vm: (validate_vm_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    virsh start "{{ uki_image_name }}"
    virt-viewer --connect qemu:///session "{{ uki_image_name }}"

# Shutdown a VM built from a sealed UKI.
[group('vm')]
shutdown-vm: (validate_vm_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    virsh shutdown "{{ uki_image_name }}"

# Destroy a VM built from a sealed UKI.
[group('vm')]
destroy-vm: (validate_vm_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    virsh destroy "{{ uki_image_name }}"
    virsh undefine --nvram --tpm --remove-all-storage "{{ uki_image_name }}"

# Show virsh commands used in VM lifecycle.
[group('vm')]
vm-cheatsheet:
    #!/usr/bin/env bash
    set -euo pipefail

    cat << EOF
    virsh list                  - Show available VMs
    virsh start <vm>            - Boot target VM.
    virsh shutdown <vm>         - Gracefully shutdown target VM.
    virsh destroy <vm>          - Hard shutdown target VM.
    virsh reboot <vm>           - Gracefully reboot target VM.
    virsh reset <vm>            - Hard reboot target VM.
    virsh suspend <vm>          - Pause active VM without releasing its RAM state.
    virsh resume <vm>           - Unpause target suspended VM.
    virsh undefine --nvram <vm> - Destroy VM definition and release it from namespace.
    virt-viewer <vm>            - Connect to graphical session for running target VM.
    EOF
