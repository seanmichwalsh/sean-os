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

_validate_image_exists name:
    #!/usr/bin/env bash
    set -euo pipefail

    if [[ ! -f "{{output_dir}}/{{name}}.qcow2" ]]; then
        echo "ERROR: qcow2 image {{output_dir}}/{{name}}.qcow2 not found." \
             "Build it first (see 'just --list')."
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

    rm -rf {{keyfile_dir}}/secureboot
    mkdir -p \
        {{keyfile_dir}}/secureboot/PK \
        {{keyfile_dir}}/secureboot/KEK \
        {{keyfile_dir}}/secureboot/db

    guid_file="{{keyfile_dir}}/secureboot/GUID.txt"
    uuidgen --random > "$guid_file"

    # arg_1: The key and associated certs to generate.
    # arg_2: The parent key used to sign the generated key's certs.
    gen_key_and_certs() {
        key="$1"
        sig_key="$2"
        key_dir="{{keyfile_dir}}/secureboot/$key"
        sig_key_dir="{{keyfile_dir}}/secureboot/$sig_key"

        openssl req -newkey rsa:4096 -noenc -keyout "$key_dir/$key.key" \
            -new -x509 -sha256 -days 3650 -subj "/CN=sean-os/" \
            -out "$key_dir/$key.crt"
        openssl x509 -outform DER -in "$key_dir/$key.crt" \
            -out "$key_dir/$key.cer"
        cert-to-efi-sig-list -g "$(cat $guid_file)" "$key_dir/$key.crt" \
            "$key_dir/$key.esl"
        sign-efi-sig-list -g "$(cat $guid_file)" -k "$sig_key_dir/$sig_key.key" \
            -c "$sig_key_dir/$sig_key.crt" "$key" "$key_dir/$key.esl" \
            "$key_dir/$key.auth"
    }

    gen_key_and_certs "PK" "PK"
    gen_key_and_certs "KEK" "PK"
    gen_key_and_certs "db" "KEK"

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

    fedora_pkgs="libvirt podman skopeo virt-install qemu-kvm qemu-img virtiofsd edk2-ovmf xz curl efitools openssl"
    ubuntu_pkgs="libvirt-daemon-system podman skopeo virtinst qemu-system-x86 qemu-utils virtiofsd ovmf xz-utils curl efitools openssl"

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

    secureboot_dir="{{keyfile_dir}}/secureboot"

    for f in "$secureboot_dir/db/db.key" "$secureboot_dir/db/db.crt" \
             "$secureboot_dir/db/db.auth" "$secureboot_dir/KEK/KEK.auth" \
             "$secureboot_dir/PK/PK.auth"; do
        if [[ ! -f "$f" ]]; then
            echo "ERROR: Secure Boot key/cert '$f' not found." \
                 "Generate keys with 'just gen-keys-secureboot'."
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
        --secret id=sb_db_key,src="$secureboot_dir/db/db.key" \
        --secret id=sb_db_cert,src="$secureboot_dir/db/db.crt" \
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

# Build a qcow2 image from the sealed UKI container image in a rootless VM.
[group('vm')]
build-qcow2: _init_output_dir (_validate_container_exists uki_image_name) _fetch-fcos-qcow2
    #!/usr/bin/env bash
    set -euo pipefail

    rm -f "{{output_dir}}/{{uki_image_name}}.qcow2"

    "{{build_vm_dir}}/run-build-vm.sh" \
        --build-image "localhost/{{uki_image_name}}:latest" \
        --output-qcow2 "{{output_dir}}/{{uki_image_name}}.qcow2" \
        --disk-size 20G \
        --vm-qcow2 "{{output_dir}}/fedora-coreos-{{fcos_version}}.qcow2"

# Boot the base qcow2 image in a QEMU VM.
[group('vm')]
create-vm: (_validate_image_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    virt-install \
        --connect="qemu:///session" \
        --name "{{uki_image_name}}" \
        --os-variant "generic" \
        --vcpus "4" \
        --memory "4096" \
        --disk "size=20,backing_store={{output_dir}}/{{uki_image_name}}.qcow2" \
        --boot uefi \
        --network default \
        --import \
        --graphics spice \
        --autoconsole graphical

# Show virsh commands used in VM lifecycle.
[group('vm')]
vm-commands:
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
