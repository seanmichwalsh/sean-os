#!/usr/bin/env bash

# Generate a complete set of secureboot keys, certs, and signatures. Include
# relevant Microsoft firmware certs.

set -euo pipefail

while [[ $# -gt 0 ]]; do
    case $1 in
        --secureboot-dir) secureboot_dir=$2; shift 2 ;;
        *) echo "ERROR: Unknown argument '$1'."; exit 2 ;;
    esac
done

: "${secureboot_dir:?--secureboot-dir is required}"

sean_dir="$secureboot_dir/sean"
ms_dir="$secureboot_dir/microsoft"

mkdir -p \
    "$sean_dir/PK" \
    "$sean_dir/KEK" \
    "$sean_dir/db" \
    "$ms_dir/KEK" \
    "$ms_dir/db"

sean_guid=$(uuidgen --random)
echo "$sean_guid" > "$sean_dir/GUID.txt"

ms_guid="77fa9abd-0359-4d32-bd60-28f4e78f784b"
echo "$ms_guid" >> "$ms_dir/GUID.txt"

# Download Microsoft's certs, verify them against pinned hashes, and
# convert them into per-variable signature lists (microsoft/<type>/ms-<type>-combined.esl).
# Format: <variable>|<file name>|<go.microsoft.com linkid>|<sha256 of .cer>
ms_certs=(
    # Microsoft Corporation KEK CA 2011
    "KEK|ca-2011|321185|a1117f516a32cefcba3f2d1ace10a87972fd6bbe8fe0d0b996e09e65d802a503"
    # Microsoft Corporation KEK 2K CA 2023
    "KEK|2k-ca-2023|2239775|3cd3f0309edae228767a976dd40d9f4affc4fbd5218f2e8cc3c9dd97e8ac6f9d"
    # Microsoft Corporation UEFI CA 2011 (signs existing option ROMs)
    "db|uefi-ca-2011|321194|48e99b991f57fc52f76149599bff0a58c47154229b9f8d603ac40d3500248507"
    # Microsoft Option ROM UEFI CA 2023 (signs new option ROMs only)
    "db|option-rom-uefi-ca-2023|2284009|e5be3e64c6e66a281457ecdece0d6d0787577aad2a3a0144262c10c14ba8d8f1"
)

# Generate ESL signature lists for all relevant Microsoft certs.
for entry in "${ms_certs[@]}"; do
    IFS='|' read -r type name linkid sha256 <<< "$entry"
    curl -fsSL -o "$ms_dir/$type/ms-$type-$name.cer" \
        "https://go.microsoft.com/fwlink/?linkid=$linkid"
    echo "$sha256  $ms_dir/$type/ms-$type-$name.cer" | sha256sum --check --quiet
    openssl x509 -inform DER -in "$ms_dir/$type/ms-$type-$name.cer" \
        -out "$ms_dir/$type/ms-$type-$name.crt"
    cert-to-efi-sig-list -g "$ms_guid" "$ms_dir/$type/ms-$type-$name.crt" \
        "$ms_dir/$type/ms-$type-$name.esl"
    cat "$ms_dir/$type/ms-$type-$name.esl" >> "$ms_dir/$type/ms-$type-combined.esl"
done

# Generate personal secureboot keys, certs, and signatures per key type.
# arg_1: The key type and associated certs to generate.
# arg_2: The parent key type used to sign the generated key's certs.
gen_key_and_certs() {
    key="$1"
    sig_key="$2"
    key_dir="$sean_dir/$key"
    sig_key_dir="$sean_dir/$sig_key"

    openssl req -newkey rsa:4096 -noenc -keyout "$key_dir/sean-$key.key" \
        -new -x509 -sha256 -days 3650 -subj "/CN=sean-os/" \
        -out "$key_dir/sean-$key.crt"
    openssl x509 -outform DER -in "$key_dir/sean-$key.crt" \
        -out "$key_dir/sean-$key.cer"
    cert-to-efi-sig-list -g "$sean_guid" "$key_dir/sean-$key.crt" \
        "$key_dir/sean-$key.esl"

    # Append Microsoft's certs for this variable, if any, before signing.
    signed_esl="$key_dir/sean-$key.esl"
    if [[ -f "$ms_dir/$key/ms-$key-combined.esl" ]]; then
        signed_esl="$key_dir/sean-$key-combined.esl"
        cat "$key_dir/sean-$key.esl" "$ms_dir/$key/ms-$key-combined.esl" > "$signed_esl"
    fi

    sign-efi-sig-list -g "$sean_guid" -k "$sig_key_dir/sean-$sig_key.key" \
        -c "$sig_key_dir/sean-$sig_key.crt" "$key" "$signed_esl" \
        "$key_dir/sean-$key.auth"
}

gen_key_and_certs "PK" "PK"
gen_key_and_certs "KEK" "PK"
gen_key_and_certs "db" "KEK"
