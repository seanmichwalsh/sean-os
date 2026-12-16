# Pinned build tooling images.
bluebuild_image := "ghcr.io/blue-build/cli@sha256:9761fee03b09fdcc99c3f72addf16bd10a81a6afd5c9600a1a53c8c29c2f7f6c"
osbuild_image := "ghcr.io/osbuild/image-builder@sha256:66851f5ab08495b189334fb61d5baf5a10cd153fb634b167041944240d0a7381"
chunkah_image := "quay.io/coreos/chunkah@sha256:71e593421c5de7dcc7c8c5c50e98d3bac572055a76f399f61a491d123c20a523"
build_image := "quay.io/fedora/fedora-bootc@sha256:2342f957281b061919c48a12227f9cd04f2d9825d17629fd914083aaa672002c"

# Custom image metadata.
base_image_name := "sean-os-base"
uki_image_name := "sean-os"
