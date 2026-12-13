# Arch Atomic

Turns your Arch Linux to atomic distro using [bootc](https://bootc.dev/)

## Overview

- [What is it](#what-is-it)
- [Install](#install)
  - [From Archiso](#from-archiso)
  - [From Archlinux](#from-archlinux)
- [Update and rollback](#update-and-rollback)
- [Adding packages](#adding-packages)
- [Tips](#tips)

### What is it

This repo provides some boilerplate to build an archlinux image from scratch and apply it to your system and turn it into atomic.

Atomic — means to turn your system directories (except `/home`, `/etc`) to read-only.
This means no `pacman -S` will works, you need to edit your image, build, (maybe) test and apply it using bootc.

What it feels like to use an atomic distro:

| Pros                                                      | Cons                                                                                                    |
|-----------------------------------------------------------|---------------------------------------------------------------------------------------------------------|
| Reproducibility                                           |                                                                                                         |
| Fast rollback                                             | Longer update                                                                                           |
| Test breaking changes before applying it to your system   | No `pacman -S`                                                                                          |
| Installed packages have less changes to break your system | Installing AUR packages may be pain in the ass                                                          |
| Ship your system to your devices as you expect            | Difficult to hotfix at running system                                                                   |
| Still arch                                                | Actually no difference with [Bazzite](https://bazzite.gg/) or else atomic distro since pacman is broken |

### Install

⚠️ This section provides proof of concept script.
Use at VM, do not just copy-paste at your system unless you know what you're doing.

At this guide I'll use two partitions to simplify guide: EFI and root (ext4) at gpt table.
You may use different layouts or filesystems — it will works unless you forget to generate fstab.

If you already have a partitioned table, skip partitioning and go to `mount` commands.

#### From Archiso

```bash
ls /sys/firmware/efi  # ensure directory exists

# Disk preparing section.
# Use `cfdisk` or whatever. At this section I'll use parted to clarify
parted /dev/vda --script mktable gpt                   # let's make a partition table
parted /dev/vda --script mkpart BOOT fat32 1MiB 2GiB   # boot section with efi files for uefi systems
parted /dev/vda --script mkpart root ext4  2GiB 100%   # the whole system will be here
mkfs.vfat -F32 -n BOOT /dev/vda1
mkfs.ext4 -L root /dev/vda2
mount -L root /mnt
mkdir /mnt/boot
mount -L BOOT /mnt/boot

# Podman preparation.
pacman -Sy podman
mkdir -p /mnt/var/lib/containers /mnt/var/tmp             # The image size is too high to store at tmpfs,
mount --bind /mnt/var/lib/containers /var/lib/containers  # so drop it at the disk
mount --bind /mnt/var/tmp /var/tmp
podman pull ghcr.io/assisken/arch-atomic:base
podman run --rm --privileged --pid=host ghcr.io/assisken/arch-atomic:base \
    bootc exec-in-host-mount-namespace podman images
podman run --rm --privileged --pid=host \
    --volume /mnt:/target --volume /dev:/dev \
    ghcr.io/assisken/arch-atomic:base \
    bootc install to-filesystem --bootloader systemd --skip-finalize \
        --karg=root=LABEL=root --karg=rw \
        /target
```

#### From Archlinux



### Update and rollback

Leave it to bootc:

```bash
sudo bootc status            # current image, deployments
sudo bootc upgrade           # pull latest image, stage new deployment
sudo systemctl reboot        # activate the staged deployment
                             # or plug out your power (not recomended)
sudo bootc rollback          # swap the boot order to the previous one
                             # or just choose second item at bootloading
```

### Adding packages

Use layers:

```bash
```

### Tips

Some usability tips:

- [Cache packages](https://wiki.archlinux.org/title/Package_proxy_cache) to prevent rate-limiting using public mirrors when testing too much
- Self host image registry. Use [forgejo](https://forgejo.org/), [harbor](https://goharbor.io/) or something to prevent same rate-limits

## Configuration


No desktop ships with the repository: the published image is the minimal,
headless base, and a desktop is a layer of your own on top of it. `make
layer NAME=desktop` renders `images/desktop` with the essential code to
build it — a `Containerfile` that appends to the base and enables the
multilib repository and the fontconfig cache service, an empty
`packages.txt`, and the `layer.toml` naming the parent:

```sh
make layer NAME=desktop
```

Drop packages into `packages.txt`, files that belong to the image under
`rootfs-overlay/`, and build steps into the `Containerfile`. The setup the
image runs while it is built lives in `build.sh`; enable the services the
layer adds in it, where it says so. Then build and try it:

```sh
make image                 # base first, then the desktop on top of it
make vm                    # a test disk with the top of the chain
make push REGISTRY=…       # publish it where you like
```

A layer is rebuilt as a full synchronized upgrade every time, so it carries
the newest packages, kernel included, however old the base is.

Building the base compiles bootc, which takes a while. To skip it, put the
layer straight on the published base instead: `make image NAME=desktop
REGISTRY=ghcr.io/assisken` pulls `:base` from the registry.

To install a desktop that was only built locally, copy it into the target's
root podman storage first — `make image` builds into the user's:

```sh
podman save --format oci-archive localhost/arch-atomic:desktop | sudo podman load
sudo bootc switch containers-storage:localhost/arch-atomic:desktop
sudo systemctl reboot
```

A deployment switched to a local image no longer follows a registry tag. To
return to the published stream, switch back:

```sh
sudo bootc switch ghcr.io/assisken/arch-atomic:base
```

Rebuild the layer (with an updated parent or package list) and re-run
`bootc switch` to refresh it.

More layers stack the same way: `make layer NAME=laptop` starts one on top
of the desktop, the top of the chain, and `make image NAME=laptop` builds
only that layer on its parent's image. Once the chain has several tops, name
the one to build on with `PARENT=`.

## VM testing

`make vm` writes a bootable raw disk image (default `build-output/`,
32 GiB sparse, btrfs) via `bootc install to-disk`; boot it in GNOME Boxes
or qemu. It needs sudo once for the loopback device.

## GitHub Actions

Nothing to configure: the image jobs run the same `make` targets on
GitHub-hosted `ubuntu-24.04` runners with the stock podman, and push with
the workflow's own token. That token can only publish into the
repository's namespace, so the images live at
`ghcr.io/<owner>/<repository>` and the image name is kept equal to the
repository name; a fork builds and publishes its own copy the same way.

The base image builds on pushes to `main` that touch its inputs, and on
manual runs with `rebuild-base` checked; pull requests run lint only.
Layers above the base — a desktop committed in a fork, say — are rebuilt
on every push, weekly, and on manual runs, each on its parent's image from
the registry; in this repository that job has nothing to do and is
skipped. A container package is private when it is first published: to let
machines pull without logging in, change its visibility to public once, in
the package's settings.

One optional repository secret, `BUILD_CONFIG`, holds a full config.toml
written into the workspace before the build — a timezone, mirrors
(`mirrorlist.servers`); without it the job builds with the committed
example defaults. The builds pull the vanilla
`archlinux` image from Docker Hub anonymously, and that is rate-limited per
address: if the shared runners hit the limit, point `upstream.image` at a
mirror. Stable-channel promotion, automatic QEMU boot tests, boot-health
rollback, and image signing (cosign) remain to be implemented.

## Important constraints

- Do not run `pacman -Syu` on a booted deployment. Change the image
  manifest, build a new image, test it, and deploy it. (`pacman -Q` is
  fine — the database lives in `/usr/lib/pacman` inside each deployment.)
- Keep package sets fully synchronized; Arch does not support partial
  upgrades.
- `/var` persists across deployments and is not migrated or rolled back by
  bootc. Use `tmpfiles.d`, systemd `StateDirectory=`, and explicit
  migrations.
- bootc performs a three-way `/etc` merge, but configuration changes still
  need upgrade testing.
- Pin package snapshots if reproducible historical builds are required.

## Credits

Many thanks to

- [Levente Polyak and Arch Linux Team](https://archlinux.org/people/developers/)
- [M1cha](https://wiki.archlinux.org/title/User:M1cha/Install_Arch_Linux_inside_OSTree) — this guide was inspiring, thanks
