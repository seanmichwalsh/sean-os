# Pinned build tooling container images.
bluebuild_image := "ghcr.io/blue-build/cli@sha256:46153cc9a0089aaed427b306fdbcfdc915f7653d094d40a03ed32213b5edbf34"
chunkah_image := "quay.io/coreos/chunkah@sha256:71e593421c5de7dcc7c8c5c50e98d3bac572055a76f399f61a491d123c20a523"

# Pinned Fedora CoreOS QCOW2 image version.
fcos_version := "45.20261201.3.2"
fcos_sha256 := "69e7760943dcdb6c2dc8054632475c533cf15149b4cc9cad5505cad69ee3fbb1"

# Pinned hadolint release, since Ubuntu doesn't package it.
hadolint_version := "2.17.0"
hadolint_sha256 := "f6b18723466c74b16396a3d9a7018a7822592978a7246ddb6f4e2de1357706b3"

# Custom image metadata.
base_image_name := "sean-os-base"
uki_image_name := "sean-os"
