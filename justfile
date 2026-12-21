import 'vars.just'

set default-list := true

output_dir := f"{{justfile_dir()}}/.output"
keyfile_dir := f"{{justfile_dir()}}/keys"
uki_dir := f"{{justfile_dir()}}/uki"
build_vm_dir := f"{{justfile_dir()}}/build-vm"

_init_output_dir:
    #!/usr/bin/env bash
    set -euo pipefail

    mkdir -p {{output_dir}}

_validate_container_exists name:
    #!/usr/bin/env bash
    set -euo pipefail

    if ! podman image exists "localhost/{{name}}:latest"; then
        echo "ERROR: Container image 'localhost/{{name}}:latest' not found." \
             "Build it first (see 'just --list')."
        exit 1
    fi

_validate_vm_exists name:
    #!/usr/bin/env bash
    set -euo pipefail

    if ! virsh list --all --name | grep '{{name}}'; then
        echo "ERROR: libvirt VM '{{name}}' not found." \
             "Create it first (see 'just --list')".
         exit 1
    fi

# Generate container image cosign keypair.
[group('keys')]
gen-keys-cosign:
    #!/usr/bin/env bash
    set -euo pipefail

    rm -rf {{keyfile_dir}}/cosign
    mkdir -p {{keyfile_dir}}/cosign
    skopeo generate-sigstore-key --output-prefix {{keyfile_dir}}/cosign/cosign

# Generate secure boot PK, KEK, and DB keys / certs.
[group('keys')]
gen-keys-secureboot:
    #!/usr/bin/env bash
    set -euo pipefail

    rm -rf "{{keyfile_dir}}/secureboot"
    {{keyfile_dir}}/scripts/gen-secureboot-keys.sh \
        --secureboot-dir "{{keyfile_dir}}/secureboot"

# Generate keypair for signing measurement checks expected in PCR 11.
[group('keys')]
gen-keys-pcr:
    #!/usr/bin/env bash
    set -euo pipefail

    pcr_dir="{{keyfile_dir}}/pcr"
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

    luks_dir="{{keyfile_dir}}/luks"
    rm -rf "$luks_dir"
    mkdir -p "$luks_dir"
    openssl rand -base64 32 > "$luks_dir/luks-recovery-passphrase"

# Remove build directory and output files.
[group('environment')]
clean:
    #!/usr/bin/env bash
    set -euo pipefail

    rm -rf {{output_dir}}

# Install CLI tools required by build recipes.
[group('environment')]
install-deps:
    #!/usr/bin/env bash
    set -euo pipefail

    arch="unknown"
    if grep -q '^ID=fedora' /etc/os-release >/dev/null 2>&1; then
        arch="fedora"
    elif grep -q '^ID=ubuntu' /etc/os-release >/dev/null 2>&1; then
        arch="ubuntu"
    fi

    fedora_pkgs="libvirt podman skopeo virt-install qemu-kvm qemu-img virtiofsd edk2-ovmf xz curl efitools openssl virt-viewer swtpm swtpm-tools"
    ubuntu_pkgs="libvirt-daemon-system podman skopeo virtinst qemu-system-x86 qemu-utils virtiofsd ovmf xz-utils curl efitools openssl virt-viewer swtpm swtpm-tools"

    for pkg in $([[ $arch == "ubuntu" ]] && echo "$ubuntu_pkgs" || echo "$fedora_pkgs"); do
        case $arch in
        "fedora")
            sudo dnf install -y $pkg
            ;;
        "ubuntu")
            sudo apt install -y $pkg
            ;;
        *)
            echo "ERROR: Only Fedora and Ubuntu are supported build environments."
            exit 1
            ;;
        esac
    done
    echo "All dependencies installed."

# Generate raw Containerfile from BlueBuild template recipes.
[group('container')]
gen-containerfile: _init_output_dir
    #!/usr/bin/env bash
    set -euo pipefail

    podman run \
        --privileged \
        --rm \
        --entrypoint bluebuild \
        -v "{{output_dir}}/bluebuild-storage:/var/lib/containers/storage" \
        -v "{{justfile_dir()}}:/build" \
        -w /build \
        {{bluebuild_image}} \
        generate \
        -o /build/.output/Containerfile \
        /build/recipes/recipe.yml

# Build bootc compatible base container image from BlueBuild template recipes.
[group('container')]
build-base-container: _init_output_dir
    #!/usr/bin/env bash
    set -euo pipefail

    mkdir -p {{output_dir}}/bluebuild-storage
    rm -f "{{output_dir}}/{{base_image_name}}-image.tar"

    podman run \
        --privileged \
        --rm \
        --entrypoint /bin/sh \
        -v "{{output_dir}}/bluebuild-storage:/var/lib/containers/storage" \
        -v "{{justfile_dir()}}:/build" \
        -w /build \
        {{bluebuild_image}} \
        -ec 'bluebuild build --build-driver podman --run-driver podman /build/recipes/recipe.yml &&
            podman save -o /build/.output/{{base_image_name}}-image.tar localhost/{{base_image_name}}:latest'

    podman load -i "{{output_dir}}/{{base_image_name}}-image.tar"

# Build sealed, secure boot-signed UKI image from the BlueBuild base image.
[group('container')]
build-uki-container: _init_output_dir (_validate_container_exists base_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    secureboot_dir="{{keyfile_dir}}/secureboot/sean"
    for f in "$secureboot_dir/db/sean-db.key" \
             "$secureboot_dir/db/sean-db.crt" \
             "$secureboot_dir/db/sean-db.auth" \
             "$secureboot_dir/KEK/sean-KEK.auth" \
             "$secureboot_dir/PK/sean-PK.auth"; do
        if [[ ! -f "$f" ]]; then
            echo "ERROR: Secure Boot key/cert '$f' not found." \
                 "Generate keys with 'just gen-keys-secureboot'."
            exit 1
        fi
    done

    for f in "{{keyfile_dir}}/pcr/PCR.key" "{{keyfile_dir}}/pcr/PCR.pem"; do
        if [[ ! -f "$f" ]]; then
            echo "ERROR: PCR key '$f' not found." \
                 "Generate keys with 'just gen-keys-pcr'."
            exit 1
        fi
    done

    oci_dir="{{output_dir}}/uki-oci"
    rm -rf "$oci_dir"
    mkdir -p "$oci_dir"

    podman build \
        -f "{{uki_dir}}/Containerfile" \
        --build-arg CHUNKAH_IMAGE="{{chunkah_image}}" \
        --build-arg CHUNKAH_BUST="$(date +%s)" \
        --volume "$oci_dir:/run/oci-out" \
        --security-opt label=disable \
        --secret id=sb_db_key,src="$secureboot_dir/db/sean-db.key" \
        --secret id=sb_db_cert,src="$secureboot_dir/db/sean-db.crt" \
        --secret id=pcr_key_priv,src="{{keyfile_dir}}/pcr/PCR.key" \
        --secret id=pcr_key_pub,src="{{keyfile_dir}}/pcr/PCR.pem" \
        --skip-unused-stages=false \
        -t "localhost/{{uki_image_name}}:latest" \
        "{{justfile_dir()}}"

# Run base bootc image interactively.
[group('container')]
run-base-container: (_validate_container_exists base_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    podman run -it localhost/{{base_image_name}}:latest /bin/bash

# Run sealed, secure boot-signed UKI image interactively.
[group('container')]
run-uki-container: (_validate_container_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    podman run -it localhost/{{uki_image_name}}:latest /bin/bash

# Download pinned Fedora CoreOS QCOW2 for build VM.
_fetch-fcos-qcow2: _init_output_dir
    #!/usr/bin/env bash
    set -euo pipefail

    fcos_qcow2="{{output_dir}}/fedora-coreos-{{fcos_version}}.qcow2"
    fcos_xz="${fcos_qcow2}.xz"
    fcos_url="https://builds.coreos.fedoraproject.org/prod/streams/stable/builds/{{fcos_version}}/x86_64/fedora-coreos-{{fcos_version}}-qemu.x86_64.qcow2.xz"

    if [[ -f "$fcos_qcow2" ]]; then
        echo "Fedora CoreOS {{fcos_version}} already downloaded."
        exit 0
    fi

    echo "Downloading Fedora CoreOS {{fcos_version}} for VM build..."
    curl -fL --retry 3 -o "$fcos_xz" "$fcos_url"

    if ! echo "{{fcos_sha256}}  $fcos_xz" | sha256sum -c -; then
        rm -f "$fcos_xz"
        echo "ERROR: Fedora CoreOS {{fcos_version}} qcow2 SHA256 mismatch."
        exit 1
    fi

    xz -d "$fcos_xz"

# Create a VM and install the sealed UKI image to it via installer image.
[group('vm')]
create-vm: _init_output_dir (_validate_container_exists uki_image_name) _fetch-fcos-qcow2
    #!/usr/bin/env bash
    set -euo pipefail

    passphrase_file="{{keyfile_dir}}/luks/luks-recovery-passphrase"
    if [[ ! -f "$passphrase_file" ]]; then
        echo "ERROR: LUKS passphrase '$passphrase_file' not found." \
             "Generate it with 'just gen-keys-luks'."
        exit 1
    fi

    "{{build_vm_dir}}/create-vm.sh" \
        --name "{{uki_image_name}}" \
        --image "localhost/{{uki_image_name}}:latest" \
        --installer-disk "{{output_dir}}/fedora-coreos-{{fcos_version}}.qcow2" \
        --luks-passphrase-file "$passphrase_file" \
        --output-dir "{{output_dir}}" \
        --disk-size 20

# Boot a VM built from a sealed UKI.
[group('vm')]
launch-vm: (_validate_vm_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    virsh start "{{uki_image_name}}"
    virt-viewer --connect qemu:///session "{{uki_image_name}}"

# Shutdown a VM built from a sealed UKI.
[group('vm')]
shutdown-vm: (_validate_vm_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    virsh shutdown "{{uki_image_name}}"

# Destroy a VM built from a sealed UKI.
[group('vm')]
destroy-vm: (_validate_vm_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    virsh destroy "{{uki_image_name}}"
    virsh undefine --nvram --tpm --remove-all-storage "{{uki_image_name}}"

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
