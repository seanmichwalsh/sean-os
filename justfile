import 'vars.just'

set default-list := true

output_dir := f"{{justfile_dir()}}/.output"
keyfile_dir := f"{{justfile_dir()}}/keys"
uki_dir := f"{{justfile_dir()}}/uki"
container_file := f"{{output_dir}}/Containerfile"
recipe_file := f"{{justfile_dir()}}/recipes/recipe.yml"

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

    rm -rf {{keyfile_dir}}/PK {{keyfile_dir}}/KEK {{keyfile_dir}}/db
    sudo sbctl create-keys --disable-landlock --export {{keyfile_dir}}
    sudo chown -R "$USER:$USER" {{keyfile_dir}}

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
        # Enable sbctl COPR. Fedora-only, used in local secureboot keygen flows,
        # not in CI.
        sudo dnf copr enable chenxiaolong/sbctl
    elif grep -q '^ID=ubuntu' /etc/os-release >/dev/null 2>&1; then
        arch="ubuntu"
    fi

    for pkg in libvirt podman sbctl skopeo virt-install; do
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

    for f in "{{keyfile_dir}}/db/db.key" "{{keyfile_dir}}/db/db.pem" \
             "{{keyfile_dir}}/KEK/KEK.pem" "{{keyfile_dir}}/PK/PK.pem"; do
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
        --secret id=secureboot_key,src="{{keyfile_dir}}/db/db.key" \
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

# Build a qcow2 image from the base container image.
[group('vm')]
build-qcow2: _init_output_dir (_validate_container_exists base_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    # image-builder container needs to be run as root, non-root image storage DB
    # conflicts with root one when mounted inside image-builder image.
    podman image scp \
        "$USER@localhost::localhost/{{base_image_name}}:latest" \
        "root@localhost::localhost/{{base_image_name}}:latest"

    # Rootless builds are supported by image-builder via `--in-vm` flag, but
    # currently fail on Fedora hosts enforcing SELinux.
    #
    # Separate build image is required since image-builder defaults to using
    # target image as the build container. Secureblue's container policy rejects
    # transport layer of type 'containers-storage' entirely, which prevents the
    # build container from loading target image as an overlay.
    sudo podman run \
        --privileged \
        --rm \
        -v "{{output_dir}}:/output" \
        -v "/var/lib/containers/storage:/var/lib/containers/storage" \
        {{osbuild_image}} \
        build \
        --bootc-ref "localhost/{{base_image_name}}:latest" \
        --bootc-build-ref "{{build_image}}" \
        --bootc-default-fs btrfs \
        --output-dir "/output" \
        --output-name "{{base_image_name}}.qcow2" \
        qcow2

    sudo chown -R $USER:$USER {{output_dir}}

# Boot the base qcow2 image in a QEMU VM.
[group('vm')]
create-vm: (_validate_image_exists uki_image_name)
    #!/usr/bin/env bash
    set -euo pipefail

    virt-install \
        --connect="qemu:///session" \
        --name "{{base_image_name}}" \
        --os-variant "generic" \
        --vcpus "4" \
        --memory "4096" \
        --disk "size=20,backing_store={{output_dir}}/{{base_image_name}}.qcow2" \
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
    virsh list          - Show available VMs
    virsh start <vm>    - Boot target VM.
    virsh shutdown <vm> - Gracefully shutdown target VM.
    virsh destroy <vm>  - Hard shutdown target VM.
    virsh reboot <vm>   - Gracefully reboot target VM.
    virsh reset <vm>    - Hard reboot target VM.
    virsh suspend <vm>  - Pause active VM without releasing its RAM state.
    virsh resume <vm>   - Unpause target suspended VM.
    virsh undefine <vm> - Destroy VM definition and release it from namespace.
    virt-viewer <vm>    - Connect to graphical session for running target VM.
    EOF
