SHELL := /bin/bash

# The image is built from images/base: a Containerfile, the package list, an
# os-release, a rootfs-overlay/ with the files that go into the system, and
# build.sh, the setup the Containerfile runs inside the image.
IMAGE_DIR := images/base

# Registry and image naming, the upstream and tool images, the timezone and
# the test disk size are make variables, overridable on the command line:
# REGISTRY=host/owner make push keeps working.
# Empty REGISTRY builds local tags — the explicit localhost/ prefix keeps
# `podman save`/`run` from resolving the bare name to the
# docker.io/library/archlinux base image. `make push` requires REGISTRY.
REGISTRY ?=
IMAGE_NAME ?= arch-atomic
TAG ?= base
TIMEZONE ?= UTC
# A mirrorlist built into the image in place of the build host's own
# /etc/pacman.d/mirrorlist.
MIRRORLIST_FILE ?=
# The vanilla Arch Linux container image the system image is built FROM.
UPSTREAM_IMAGE ?= docker.io/library/archlinux:base
# chunkah rechunks the built image into the chunked OCI layout the composefs
# backend boots from; the helper image provides GNU tar and setcap for that
# step.
CHUNKAH ?= quay.io/coreos/chunkah:latest
HELPER_IMG ?= $(UPSTREAM_IMAGE)
VM_SIZE ?= 32G
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || date -u +%Y%m%d%H%M%S)
REF := $(if $(REGISTRY),$(REGISTRY)/,localhost/)$(IMAGE_NAME):$(TAG)

# Bootable disk image produced by `make vm`. All paths passed to containers
# or qemu are absolute: relative --volume sources become podman volume
# names, the Boxes flatpak sandbox cannot see /home symlink paths or its own
# installation tree, and make expands recipes before running them, so
# runtime realpath does not work either (abspath is lexical and safe).
VM_IMAGE ?= $(CURDIR)/build-output/archlinux-vm.img
VM_DISK := $(abspath $(VM_IMAGE))
# Image the test disk is installed from. Defaults to the local build;
# override with a registry reference to rehearse the install-from-registry
# and bootc-upgrade lifecycle (the image must be publicly pullable or
# preloaded into root podman storage).
VM_REF ?= $(REF)
# Public key injected into root's authorized_keys at install time
# (--root-ssh-authorized-keys); empty leaves root locked.
SSH_KEY ?=

# The build script (the setup the Containerfile runs inside the image), and
# every executable file in the overlay.
SCRIPTS := $(IMAGE_DIR)/build.sh \
	$(shell find $(IMAGE_DIR)/rootfs-overlay -type f -perm -u+x)

.PHONY: image mirrorlist rechunk rechunk-load push push-ref vm vm-run lint clean

# Build the image: its Containerfile on the upstream image, then the rechunk.
# Plain OCI builds: no pacstrap, no root, no privileged container — works
# natively on the immutable host. Host networking avoids the rootless
# slirp/pasta proxy, which times out on pacman's parallel downloads of large
# packages. The mirrorlist comes from `mirrorlist` below, so any host with
# podman can build, not just Arch.
image: mirrorlist
	podman build \
		--network=host \
		--build-arg BASE_IMAGE=$(UPSTREAM_IMAGE) --build-arg TZ=$(TIMEZONE) \
		--build-arg VERSION=$(VERSION) \
		-f $(IMAGE_DIR)/Containerfile \
		-t $(REF) .
	$(MAKE) rechunk

# mirrorlist.local is COPY'd into the build: MIRRORLIST_FILE when set, else
# the build host's own /etc/pacman.d/mirrorlist, else the geo mirror.
mirrorlist:
	@if [[ -n "$(MIRRORLIST_FILE)" ]]; then \
		[[ -f "$(MIRRORLIST_FILE)" ]] || { echo "mirrorlist: no such file: $(MIRRORLIST_FILE)" >&2; exit 1; }; \
		cp "$(MIRRORLIST_FILE)" mirrorlist.local; \
	elif [[ -f /etc/pacman.d/mirrorlist ]]; then \
		cp /etc/pacman.d/mirrorlist mirrorlist.local; \
	else \
		printf 'Server = https://geo.mirror.pkgbuild.com/$$repo/os/$$arch\n' > mirrorlist.local; \
		echo "mirrorlist: no host mirrorlist, using the geo mirror" >&2; \
	fi

# The composefs backend boots from chunked ("splitstream") layers, which the
# plain podman build does not produce: rebuild the image with chunkah,
# carrying over the config and adding the bootable labels, and retag the
# result under the same reference. The image rootfs travels through a named
# volume, streamed in by a GNU-tar helper (the chunkah image has no tar).
# The helper MUST extract with --xattrs: GNU tar without the flag drops
# security.capability xattrs, shipping an image whose newuidmap is capless —
# which breaks rootless podman on every installed system. The setcap calls
# are belt-and-braces for export paths that strip xattrs outright. The
# helper also scrubs the container-runtime markers from the tree: a booted
# system carrying /.dockerenv makes bootc refuse all host operations
# ("Detected container"). podman export does not ship a root-level marker,
# but scrub both anyway. The ostree.bootable label name is historical —
# bootc install refuses images without it regardless of storage backend, so
# it stays. CHUNKAH_CONFIG_STR must be the .Config ELEMENT of the inspect
# output, not the full entry list: chunkah tolerates the full array but then
# silently ignores --label, shipping images without ostree.bootable.
CHUNK_DATA := arch-chunk-data
CHUNK_ARCHIVE ?= $(CURDIR)/build-output/chunkah-$(TAG).tar
rechunk:
	install -d $(dir $(CHUNK_ARCHIVE))
	podman rm -f arch-rechunk-src >/dev/null 2>&1 || true
	podman volume rm -f $(CHUNK_DATA) >/dev/null 2>&1 || true
	podman volume create $(CHUNK_DATA) >/dev/null
	podman create --name arch-rechunk-src $(REF) /bin/true >/dev/null
	podman export arch-rechunk-src \
		| podman run -i --rm --volume $(CHUNK_DATA):/data \
			--entrypoint /usr/bin/bash $(HELPER_IMG) \
			-c 'tar --xattrs --xattrs-include="*" -x -C /data \
				&& setcap cap_setuid+ep /data/usr/sbin/newuidmap \
				&& setcap cap_setgid+ep /data/usr/sbin/newgidmap \
				&& rm -f /data/.dockerenv /data/.containerenv /data/run/.containerenv' >/dev/null
	podman run --rm --volume $(CHUNK_DATA):/chunkah \
		-e CHUNKAH_CONFIG_STR="$$(podman inspect --format '{{json .Config}}' $(REF))" \
		$(CHUNKAH) build \
			--label ostree.bootable=1 \
			--label containers.bootc=1 \
		--compressed \
		--max-layers 64 \
	> $(CHUNK_ARCHIVE)
	$(MAKE) rechunk-load
	podman rm -f arch-rechunk-src >/dev/null
	podman volume rm -f $(CHUNK_DATA) >/dev/null

# podman's load handles the chunkah archive natively; the image is
# identified by the config digest read out of index.json and the manifest
# blob, which dedupes safely on identical reruns.
rechunk-load:
	chunked="sha256:$$(mid=$$(tar -xOf $(CHUNK_ARCHIVE) index.json \
			| sed -n 's/.*"digest": *"sha256:\([0-9a-f]\{64\}\)".*/\1/p' | head -n1); \
		tar -xOf $(CHUNK_ARCHIVE) blobs/sha256/$$mid \
			| sed -n 's/.*"config": *{[^}]*"digest": *"sha256:\([0-9a-f]\{64\}\)".*/\1/p' | head -n1)" && \
	[[ -n "$${chunked#sha256:}" ]] || { echo "rechunk: no config digest in the chunkah archive" >&2; exit 1; } && \
	podman load -i $(CHUNK_ARCHIVE) >/dev/null 2>&1 && \
	podman tag "$$chunked" $(REF) && \
	rm -f $(CHUNK_ARCHIVE)

# `push` builds and pushes the image; `push-ref` only pushes what is already
# built — what CI does after `make image` on a run that may build without
# publishing. Both require REGISTRY.
push: image
	$(MAKE) push-ref
push-ref:
	[[ -n "$(REGISTRY)" ]] || { echo "push: set REGISTRY — make push REGISTRY=host/owner" >&2; exit 2; }
	podman push $(REF)

# Bootable raw disk for UEFI VM testing. Needs root for the loopback
# install; the image is piped into root podman's storage first, since the
# build lives in the user's. The disk carries systemd-boot on an ESP and NO
# BIOS boot code: it only starts under UEFI firmware (SeaBIOS prints "No
# bootable device"). The serial console karg lets `make vm-run` capture the
# boot log.
vm:
	install -d $(dir $(VM_DISK))
	truncate -s $(VM_SIZE) $(VM_DISK)
	if [[ "$(VM_REF)" == "$(REF)" ]]; then \
		podman save --format oci-archive $(REF) | sudo podman load -q; \
	fi
	ssh_vol=(); \
	if [[ -n "$(SSH_KEY)" ]]; then ssh_vol=(--volume "$(abspath $(SSH_KEY)):/ssh.pub:ro"); fi; \
	sudo podman run --rm --privileged --pid=host $(if $(filter $(VM_REF),$(REF)),,--pull=always) \
		--volume "$(VM_DISK):/data/disk.img" \
		--volume /dev:/dev \
		"$${ssh_vol[@]}" \
		$(VM_REF) \
		bootc install to-disk \
			--bootloader systemd \
			--filesystem btrfs \
			--wipe \
			--via-loopback \
			--karg console=ttyS0,115200n8 \
			"$${ssh_vol[@]:+--root-ssh-authorized-keys}" "$${ssh_vol[@]:+/ssh.pub}" \
			/data/disk.img

# qemu and UEFI firmware come from the Boxes flatpak when installed; the
# firmware paths are host-side (the cp below runs on the host, and qemu
# inside the flatpak sandbox can read them through host filesystem access).
# Override QEMU, OVMF_CODE and OVMF_VARS together for a native qemu +
# edk2-ovmf setup.
BOXES_FILES := $(shell flatpak info --show-location org.gnome.Boxes 2>/dev/null)/files
ifeq ($(shell flatpak info --show-location org.gnome.Boxes >/dev/null 2>&1 && echo yes),yes)
QEMU ?= flatpak run --command=qemu-system-x86_64 org.gnome.Boxes
OVMF_CODE ?= $(BOXES_FILES)/share/qemu/edk2-x86_64-code.fd
OVMF_VARS ?= $(BOXES_FILES)/share/qemu/edk2-i386-vars.fd
else
QEMU ?= qemu-system-x86_64
OVMF_CODE ?= /usr/share/edk2/x64/OVMF_CODE.fd
OVMF_VARS ?= /usr/share/edk2/x64/OVMF_VARS.fd
endif
VM_SERIAL ?= $(CURDIR)/build-output/vm-serial.log
VM_MONITOR ?= $(CURDIR)/build-output/vm-monitor.sock
VM_LOG := $(abspath $(VM_SERIAL))
VM_MON := $(abspath $(VM_MONITOR))
comma := ,
QEMU_DISPLAY ?= none

# Boot the test disk under qemu with UEFI firmware. Headless by default,
# with the serial console logged to $(VM_SERIAL) and an HMP monitor socket
# at $(VM_MONITOR); run with QEMU_DISPLAY=gtk for a window. Guest port 22
# is forwarded to 127.0.0.1:2222 on the host (set VM_SSH_FWD empty to
# disable). The firmware is copied into build-output/ first: the Boxes
# flatpak sandbox exposes the project directory but not its own
# installation tree or /home symlink paths, so every path qemu sees must
# live under a sandbox-visible prefix.
VM_SSH_FWD ?= hostfwd=tcp:127.0.0.1:2222-:22
vm-run:
	install -d $(dir $(VM_DISK)) $(dir $(VM_LOG))
	cp -f $(OVMF_CODE) $(dir $(VM_LOG))vm-code.fd
	cp -f $(OVMF_VARS) $(dir $(VM_LOG))vm-vars.fd
	$(QEMU) -machine q35 -cpu host -enable-kvm -m 4096 -smp 2 \
		-drive if=pflash,format=raw,readonly=on,file=$(dir $(VM_LOG))vm-code.fd \
		-drive if=pflash,format=raw,file=$(dir $(VM_LOG))vm-vars.fd \
		-drive file=$(VM_DISK),format=raw,if=virtio \
		-netdev user,id=net0$(comma)$(VM_SSH_FWD) -device virtio-net-pci,netdev=net0 \
		-serial file:$(VM_LOG) \
		-monitor unix:$(VM_MON),server,nowait \
		-display $(QEMU_DISPLAY)

lint:
	bash -n $(SCRIPTS)
	shellcheck -x $(SCRIPTS)
	# The build and push recipes, expanded but not run.
	$(MAKE) -n image push >/dev/null

clean:
	rm -f $(VM_IMAGE) mirrorlist.local
