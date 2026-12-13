SHELL := /bin/bash

# Everything the build honours lives in config.toml, parsed with yq
# (mikefarah yq v4.44+ for TOML): registry and image naming, the upstream
# vanilla image, tool images, and the per-layer build arguments. config.toml
# is personal, gitignored state — the first make invocation seeds it from
# the committed config.toml.example (a CONFIG pointing at another file is
# never seeded). The equivalent make variables and the environment still
# win, so REGISTRY=host/owner make push keeps working.
# Empty REGISTRY builds local tags — the explicit localhost/ prefix keeps
# `podman save`/`run` from resolving the bare name to the
# docker.io/library/archlinux base image. `make push` requires REGISTRY.
CONFIG ?= config.toml
# mikefarah yq v4.44+ (TOML input support) is required. Several
# distributions — Arch included — ship the unrelated python-yq as `yq`
# (a jq wrapper with no TOML support); detect that and fail with
# instructions instead of cryptic jq errors.
YQ_VERSION := $(shell yq --version 2>/dev/null)
ifeq ($(findstring mikefarah,$(YQ_VERSION)),)
$(error yq (mikefarah, v4.44+ for TOML) is required — found: $(if $(YQ_VERSION),$(YQ_VERSION),nothing). Install it from https://github.com/mikefarah/yq; the `yq` package of some distros is an unrelated python-yq)
endif
cfg = $(shell yq e '$(1) // ""' $(CONFIG))

# Seed config.toml on first use. This must happen at parse time, before
# the yq reads below (REF/BASE_REF expand config values immediately), so a
# plain recipe would run too late.
ifeq ($(CONFIG),config.toml)
ifeq ($(wildcard config.toml),)
SEEDED := $(shell cp config.toml.example config.toml 2>/dev/null \
	&& echo "make: created config.toml from config.toml.example — edit it to customize the build" >&2)
endif
endif

# The image is a chain of layers, one directory each under images/: a
# Containerfile, packages.txt, an optional rootfs-overlay/ and a layer.toml
# naming the layer it builds FROM and the tag it is published under. Only
# base ships with the repository: it has no parent, builds FROM the upstream
# image, and everything else — a desktop of your own, say — is a layer that
# appends to it, started with `make layer NAME=x`. NAME selects the layer
# the per-layer targets act on: the top of the chain by default.
LAYERS := $(patsubst images/%/layer.toml,%,$(wildcard images/*/layer.toml))
# (key, name): a value from a layer's layer.toml; empty when the layer or
# the key does not exist.
lcfg = $(if $(wildcard images/$(2)/layer.toml),$(shell yq e '$(1) // ""' images/$(2)/layer.toml))
parent_of = $(call lcfg,.parent,$(1))
# The top of the chain: the one layer no other builds on, when there is
# exactly one. The per-layer targets default to it, and `make layer` starts
# a new layer on top of it.
TOP := $(filter-out $(foreach l,$(LAYERS),$(call parent_of,$(l))),$(LAYERS))
TOP := $(if $(word 2,$(TOP)),,$(TOP))
# (layer, visited): stops the parse on a parent chain that loops.
walk = $(if $(filter $(1),$(2)),$(error circular layer chain through $(1)),$(if $(call parent_of,$(1)),$(call walk,$(call parent_of,$(1)),$(2) $(1)),))
$(foreach l,$(LAYERS),$(call walk,$(l),))
# The editions: every layer above the root, which every run rebuilds and
# publishes.
ROOTS := $(foreach l,$(LAYERS),$(if $(call parent_of,$(l)),,$(l)))
EDITIONS := $(filter-out $(ROOTS),$(LAYERS))
NAME ?= $(or $(TOP),base)
REGISTRY ?= $(call cfg,.global.registry)
IMAGE_NAME ?= $(or $(call cfg,.global.image_name),arch-atomic)
TIMEZONE ?= $(call cfg,.global.timezone)
MIRRORLIST_FILE ?= $(call cfg,.mirrorlist.file)
UPSTREAM_IMAGE ?= $(or $(call cfg,.upstream.image),docker.io/library/archlinux:base)
CHUNKAH ?= $(or $(call cfg,.tools.chunkah),quay.io/coreos/chunkah:latest)
HELPER_IMG ?= $(or $(call cfg,.tools.helper),$(UPSTREAM_IMAGE))
VM_SIZE ?= $(or $(call cfg,.vm.size),32G)
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || date -u +%Y%m%d%H%M%S)

# A layer name is a directory, an image tag and a word in generated files:
# allow lowercase letters, digits and hyphens, nothing else. $(sq) quotes a
# value for the single-quoted shell word it lands in.
sq = $(subst ','\'',$(1))
name_ok = $(shell printf %s '$(call sq,$(1))' | LC_ALL=C grep -Exc '[a-z0-9][a-z0-9-]{0,62}')
ifneq ($(call name_ok,$(NAME)),1)
$(error invalid layer name "$(NAME)": use lowercase letters, digits and hyphens)
endif

LAYER := images/$(NAME)
# The tag defaults to the layer's name. The parent comes from the layer's
# own layer.toml — none for a root layer — except for a layer that does not
# exist yet, what `make layer NAME=x` starts: that one takes PARENT from the
# command line and defaults to the top of the chain, which it has to name
# itself when the chain has several.
TAG ?= $(or $(call lcfg,.tag,$(NAME)),$(NAME))
PARENT ?= $(if $(wildcard $(LAYER)/layer.toml),$(call parent_of,$(NAME)),$(TOP))
ifneq ($(PARENT),)
ifneq ($(call name_ok,$(PARENT)),1)
$(error invalid parent layer "$(PARENT)": use lowercase letters, digits and hyphens)
endif
endif
PARENT_TAG := $(or $(call lcfg,.tag,$(PARENT)),$(PARENT))
REF := $(if $(REGISTRY),$(REGISTRY)/,localhost/)$(IMAGE_NAME):$(TAG)
BASE_REF := $(if $(PARENT),$(if $(REGISTRY),$(REGISTRY)/,localhost/)$(IMAGE_NAME):$(PARENT_TAG))

# (name) → the --build-arg options of a layer's build arguments: every
# scalar key of its table in config.toml reaches the Containerfile as the
# key in upper case (base.bootc_version becomes BOOTC_VERSION). A make
# variable of that name overrides the file; an empty value is left out, so
# the Containerfile's own ARG default applies. tag is not one: it lives in
# the layer.toml, and is skipped here so an old config that still carries it
# does no harm.
upper = $(shell printf '%s' '$(1)' | tr '[:lower:]' '[:upper:]')
layer_arg = $(or $($(call upper,$(2))),$(call cfg,.$(1).$(2)))
layer_args = $(strip $(foreach k,$(shell yq e '.$(1) | select(tag == "!!map") | to_entries | .[] | select(.value | tag != "!!map") | select(.key != "tag") | .key' $(CONFIG)),\
	$(if $(call layer_arg,$(1),$(k)),--build-arg $(call upper,$(k))=$(call layer_arg,$(1),$(k)))))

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

PODMAN ?= podman
# The installer, the layers' build scripts (the setup the Containerfiles run
# inside the image), and every executable file in the layers' overlays.
SCRIPTS := installer/install \
	$(wildcard images/*/build.sh) templates/layer/build.sh \
	$(shell find images -path '*/rootfs-overlay/*' -type f -perm -u+x)

.PHONY: image image-chain image-one editions layers publish layer-check layer mirrorlist stage rechunk rechunk-load push push-base push-ref vm vm-run lint clean

# `make image` builds every layer, parents first, so each one finds its
# parent's image freshly built. With NAME given it builds only that layer,
# on top of its parent's image — local, or pulled from the registry when it
# is not there (what CI does for the editions on a run that left the base
# alone).
ifneq ($(filter command line environment,$(origin NAME)),)
image: image-one
else
image: image-chain
endif

# (prefix, layers): a target per layer under that prefix, each depending on
# its parent's among them, so make itself keeps a chain in order — parents
# first, each layer once, also under -j. The pattern targets that run them
# cannot be declared phony: nothing may be named build-<layer>,
# edition-<layer> or push-<layer> in the repository root.
chain = $(foreach l,$(2),$(eval $(1)$(l): $(addprefix $(1),$(filter $(call parent_of,$(l)),$(2)))))
# One layer in a sub-make, so NAME is set for the prerequisites of image-one.
one-layer = $(MAKE) image-one NAME=$*

$(call chain,build-,$(LAYERS))
image-chain: $(addprefix build-,$(LAYERS))
build-%:
	$(one-layer)

# The editions alone, each on its parent's image — local, or from the
# registry: what CI builds on a run that left the base alone.
$(call chain,edition-,$(EDITIONS))
editions: $(addprefix edition-,$(EDITIONS))
edition-%:
	$(one-layer)

# The layers that exist, one per line.
layers:
	@printf '%s\n' $(LAYERS)

# One layer: stage its overlay, build its Containerfile on its parent (the
# upstream image for a root layer) and rechunk the result. Plain OCI builds:
# no pacstrap, no root, no privileged container — works natively on the
# immutable host. Host networking avoids the rootless slirp/pasta proxy,
# which times out on pacman's parallel downloads of large packages. The
# mirrorlist comes from `mirrorlist` below, so any host with podman can
# build, not just Arch.
image-one: layer-check mirrorlist stage
	$(PODMAN) build \
		--network=host \
		$(if $(PARENT),--build-arg BASE=$(BASE_REF),--build-arg BASE_IMAGE=$(UPSTREAM_IMAGE)$(if $(TIMEZONE), --build-arg TZ=$(TIMEZONE))) \
		--build-arg VERSION=$(VERSION) $(call layer_args,$(NAME)) \
		-f $(LAYER)/Containerfile \
		-t $(REF) .
	$(MAKE) rechunk

# mirrorlist.local is COPY'd into the builds: the configured servers
# (config.toml mirrorlist.servers) prepended to the base list — the
# configured mirrorlist file (mirrorlist.file) when set, else the build
# host's own /etc/pacman.d/mirrorlist, else the geo mirror.
mirrorlist:
	@base=; \
	if [[ -n "$(MIRRORLIST_FILE)" ]]; then \
		[[ -f "$(MIRRORLIST_FILE)" ]] || { echo "mirrorlist: no such file: $(MIRRORLIST_FILE)" >&2; exit 1; }; \
		base="$(MIRRORLIST_FILE)"; \
	elif [[ -f /etc/pacman.d/mirrorlist ]]; then \
		base=/etc/pacman.d/mirrorlist; \
	fi; \
	{ \
		yq e '.mirrorlist.servers // [] | .[]' $(CONFIG) | sed '/^$$/d;s#^#Server = #'; \
		if [[ -n "$$base" ]]; then \
			cat "$$base"; \
		else \
			printf 'Server = https://geo.mirror.pkgbuild.com/$$repo/os/$$arch\n'; \
			echo "mirrorlist: no host mirrorlist, using the geo mirror" >&2; \
		fi; \
	} > mirrorlist.local

# Fails unless NAME is a layer of this repository.
layer-check:
	@[[ -f $(LAYER)/Containerfile && -f $(LAYER)/layer.toml ]] || { \
		echo "no layer '$(NAME)': expected $(LAYER)/Containerfile and $(LAYER)/layer.toml" \
			"(start one with: make layer NAME=$(NAME) PARENT=<layer>)" >&2; exit 1; }

# overlay.staged/NAME is what the Containerfiles COPY: the repository
# overlay plus the [files] table from config.toml rendered in — a config
# entry overrides a same-path repository file. Generated state, rebuilt on
# every image build; rendered files are 0644 with exactly one trailing
# newline (yq itself appends another, hence the printf normalization).
stage: layer-check
	install -d overlay.staged
	rm -rf overlay.staged/$(NAME)
	install -d overlay.staged/$(NAME)
	if [[ -d $(LAYER)/rootfs-overlay ]]; then \
		cp -a $(LAYER)/rootfs-overlay/. overlay.staged/$(NAME)/; \
	fi
	while IFS= read -r f; do \
		[[ -n "$$f" ]] || continue; \
		content=$$(yq e ".$(NAME).files[\"$$f\"]" $(CONFIG)) || exit 1; \
		install -d "overlay.staged/$(NAME)/$$(dirname "$$f")"; \
		printf '%s\n' "$$content" > "overlay.staged/$(NAME)/$$f"; \
	done < <(yq e '.$(NAME).files // {} | keys | .[]' $(CONFIG))

# The composefs backend boots from chunked ("splitstream") layers, which the
# plain podman build does not produce: rebuild the image with chunkah,
# carrying over the config and adding the bootable labels, and retag the
# result under the same reference. The image rootfs travels through a named
# volume (streamed in by a GNU-tar helper — the chunkah image has no tar):
# under a shared docker daemon (a dind sidecar), bind-mount host paths would
# resolve in the daemon's filesystem, not the client's, and silently come
# up empty. The helper
# MUST extract with --xattrs: busybox tar (and GNU tar without the flag)
# drops security.capability xattrs, shipping images whose newuidmap is
# capless — which breaks rootless podman on every installed system. The
# setcap calls are belt-and-braces for export paths that strip xattrs
# outright. The helper also scrubs the container-runtime markers from the
# tree: docker injects /.dockerenv into every container rootfs and docker
# export ships it, so without this the rechunked image would carry it — and
# a booted system with /.dockerenv makes bootc refuse all host operations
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
	$(PODMAN) rm -f arch-rechunk-src >/dev/null 2>&1 || true
	$(PODMAN) volume rm -f $(CHUNK_DATA) >/dev/null 2>&1 || true
	$(PODMAN) volume create $(CHUNK_DATA) >/dev/null
	$(PODMAN) create --name arch-rechunk-src $(REF) /bin/true >/dev/null
	$(PODMAN) export arch-rechunk-src \
		| $(PODMAN) run -i --rm --volume $(CHUNK_DATA):/data \
			--entrypoint /usr/bin/bash $(HELPER_IMG) \
			-c 'tar --xattrs --xattrs-include="*" -x -C /data \
				&& setcap cap_setuid+ep /data/usr/sbin/newuidmap \
				&& setcap cap_setgid+ep /data/usr/sbin/newgidmap \
				&& rm -f /data/.dockerenv /data/.containerenv /data/run/.containerenv' >/dev/null
	$(PODMAN) run --rm --volume $(CHUNK_DATA):/chunkah \
		-e CHUNKAH_CONFIG_STR="$$($(PODMAN) inspect --format '{{json .Config}}' $(REF))" \
		$(CHUNKAH) build \
			--label ostree.bootable=1 \
			--label containers.bootc=1 \
		--compressed \
		--max-layers 64 \
	> $(CHUNK_ARCHIVE)
	$(MAKE) rechunk-load
	$(PODMAN) rm -f arch-rechunk-src >/dev/null
	$(PODMAN) volume rm -f $(CHUNK_DATA) >/dev/null

# docker load cannot ingest chunkah's OCI-layout archives (it misparses
# them as import tars), so under docker the archive is copied into the
# daemon with skopeo, which also applies the tag. podman's load handles
# these archives natively; the image is identified by the config digest
# read out of index.json and the manifest blob, which dedupes safely on
# identical reruns.
ifeq ($(PODMAN),docker)
rechunk-load:
	skopeo copy oci-archive:$(CHUNK_ARCHIVE) docker-daemon:$(REF)
else
rechunk-load:
	chunked="sha256:$$(mid=$$(tar -xOf $(CHUNK_ARCHIVE) index.json \
			| sed -n 's/.*"digest": *"sha256:\([0-9a-f]\{64\}\)".*/\1/p' | head -n1); \
		tar -xOf $(CHUNK_ARCHIVE) blobs/sha256/$$mid \
			| sed -n 's/.*"config": *{[^}]*"digest": *"sha256:\([0-9a-f]\{64\}\)".*/\1/p' | head -n1)" && \
	[[ -n "$${chunked#sha256:}" ]] || { echo "rechunk: no config digest in the chunkah archive" >&2; exit 1; } && \
	$(PODMAN) load -i $(CHUNK_ARCHIVE) >/dev/null 2>&1 && \
	$(PODMAN) tag "$$chunked" $(REF) && \
	rm -f $(CHUNK_ARCHIVE)
endif

# docker push would rewrite the chunked image to classic docker media
# types, destroying the splitstream layers the composefs backend boots
# from — under docker the archive is pushed directly with skopeo instead
# (REGISTRY_USER and REGISTRY_TOKEN from the environment supply auth).
# `push` builds and pushes one layer — NAME, the top of the chain by
# default — on top of its parent's image, which must already exist locally
# or in the registry; `push-base` is the same for the base.
push: image-one
	$(MAKE) push-ref
push-base:
	$(MAKE) push NAME=base

# Pushes the editions as built, parents first: what CI does for them on
# every run, after `make editions`. The root is left alone, as it only
# changes with its own inputs — `push-base` publishes it.
publish: $(addprefix push-,$(EDITIONS))
$(call chain,push-,$(EDITIONS))
push-%:
	$(MAKE) push-ref NAME=$*

ifeq ($(PODMAN),docker)
push-ref: layer-check
	[[ -n "$(REGISTRY)" ]] || { echo "push: set global.registry in config.toml, or make push REGISTRY=host/owner" >&2; exit 2; }
	skopeo copy --dest-creds "$${REGISTRY_USER}:$${REGISTRY_TOKEN}" \
		oci-archive:$(CHUNK_ARCHIVE) docker://$(REF)
	rm -f $(CHUNK_ARCHIVE)
else
push-ref: layer-check
	[[ -n "$(REGISTRY)" ]] || { echo "push: set global.registry in config.toml, or make push REGISTRY=host/owner" >&2; exit 2; }
	$(PODMAN) push $(REF)
endif

# Start a new layer NAME: images/NAME copied from templates/layer and
# rendered — a Containerfile appending to PARENT (the top of the chain,
# unless given), an empty packages.txt, the build.sh the Containerfile runs
# inside the image, the layer.toml naming that parent and a rootfs-overlay/
# with the fontconfig cache service. From there, drop packages into
# packages.txt, files that belong to the image under rootfs-overlay/ and
# build steps into the Containerfile; `make image NAME=x` builds the result.
# An existing layer is never touched.
layer:
	[[ -n "$(PARENT)" ]] || { echo "layer: several layers to build on — pass PARENT=<layer>" >&2; exit 1; }
	[[ ! -e $(LAYER)/Containerfile && ! -e $(LAYER)/layer.toml ]] || { \
		echo "layer: $(LAYER) already exists" >&2; exit 1; }
	[[ -f images/$(PARENT)/Containerfile && -f images/$(PARENT)/layer.toml ]] || { \
		echo "layer: $(PARENT) is not a layer to build on (pass PARENT=<layer>)" >&2; exit 1; }
	install -d $(LAYER)
	cp -a templates/layer/. $(LAYER)/
	sed -i -e 's|@IMAGE@|$(IMAGE_NAME)|g' -e 's|@NAME@|$(NAME)|g' \
		-e 's|@PARENT_TAG@|$(PARENT_TAG)|g' -e 's|@PARENT@|$(PARENT)|g' \
		$(LAYER)/Containerfile $(LAYER)/layer.toml $(LAYER)/packages.txt
	@echo
	@echo "$(LAYER): a layer on top of $(PARENT), tagged $(REF)"
	@echo "  $(LAYER)/packages.txt     packages to add"
	@echo "  $(LAYER)/Containerfile    build steps and overrides"
	@echo "  $(LAYER)/build.sh         the setup run inside the image: services, and more"
	@echo "  $(LAYER)/rootfs-overlay/  files that go into the image"
	@echo "Then:  make image NAME=$(NAME)"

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
		$(PODMAN) save --format oci-archive $(REF) | sudo $(PODMAN) load -q; \
	fi
	ssh_vol=(); \
	if [[ -n "$(SSH_KEY)" ]]; then ssh_vol=(--volume "$(abspath $(SSH_KEY)):/ssh.pub:ro"); fi; \
	sudo $(PODMAN) run --rm --privileged --pid=host $(if $(filter $(VM_REF),$(REF)),,--pull=always) \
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
	yq e '.' $(CONFIG) >/dev/null
	bash -n $(SCRIPTS)
	shellcheck -x $(SCRIPTS)
	# Every layer's build and push recipes, expanded but not run.
	$(MAKE) -n image editions publish push-base >/dev/null

clean:
	rm -f $(VM_IMAGE)
	rm -rf overlay.staged
