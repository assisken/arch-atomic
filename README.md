# Arch Atomic

Turns your Arch Linux into an atomic distro using [bootc](https://bootc.dev/)

## Overview

- [What is it](#what-is-it)
- [Install](#install)
- [Update and rollback](#update-and-rollback)
- [Tips](#tips)

## What is it

This repo provides some boilerplate to build an archlinux image from scratch and apply it to your system and turn it into an atomic one.

Atomic — means turning your system directories (except `/home`, `/etc`) read-only.
This means no `pacman -S` will work, you need to edit your image, build, (maybe) test and apply it using bootc.

What it feels like to use an atomic distro:

| Pros                                                       | Cons                                                                                                         |
|------------------------------------------------------------|--------------------------------------------------------------------------------------------------------------|
| Reproducibility                                            |                                                                                                              |
| Fast rollback                                              | Longer update                                                                                                |
| Test breaking changes before applying it to your system    | No `pacman -S`                                                                                               |
| Installed packages have fewer changes to break your system | Installing AUR packages may be a pain in the ass                                                             |
| Ship your system to your devices as you expect             | Difficult to hotfix a running system                                                                         |
| Still Arch                                                 | Actually no difference with [Bazzite](https://bazzite.gg/) or any other atomic distro since pacman is broken |

## Install

⚠️ This section provides a proof of concept script.
Use in a VM, do not just copy-paste on your system unless you know what you're doing.

In this guide I'll use two partitions to simplify it: EFI and root (ext4) on a GPT table.
You may use different layouts or filesystems — it will work unless you forget to generate an fstab.

There's some black magic used to store podman images on disk using ext4.
To prevent doing such wizardry I'd rather recommend using a subvolume filesystem, e.g. btrfs.

If you already have a partition table, skip partitioning and go to the `mount` commands.

Run from Archiso:

```bash
ls /sys/firmware/efi  # ensure directory exists

# Disk preparing section.
# Use `cfdisk` or whatever. In this section I'll use parted to clarify
parted /dev/vda --script mktable gpt                   # let's make a partition table
parted /dev/vda --script mkpart BOOT fat32 1MiB 2GiB   # boot section with efi files for uefi systems
parted /dev/vda --script mkpart root ext4  2GiB 100%   # the whole system will be here
parted /dev/vda --script set 1 esp on
mkfs.vfat -F32 -n BOOT /dev/vda1
mkfs.ext4 -O verity -L root /dev/vda2
mount -L root /mnt

# Podman preparation.
pacman -Sy podman
mkdir -p /mnt/boot/podman /mnt/boot/podman-tmp     # The image size is too high to store on tmpfs,
mount --bind /mnt/boot/podman /var/lib/containers  # so drop it on the disk
mount --bind /mnt/boot/podman-tmp /var/tmp
mount -L BOOT /mnt/boot  # This black magic stores podman images on ext4 but hides them from the installer, making the rootfs clean
podman pull ghcr.io/assisken/arch-atomic:base

podman run --rm --privileged --pid=host \
    --volume /mnt:/target --volume /dev:/dev \
    ghcr.io/assisken/arch-atomic:base \
    bootc install to-filesystem --bootloader systemd --skip-finalize \
        --karg=root=LABEL=root --karg=rw \
        /target

usermod -R "$(ls -d /mnt/state/deploy/*/)" -p "$(openssl passwd -6)" root
```

## How to use it

Check `images/base/packages.txt` to add more packages.

Check `images/base/rootfs-overlay` to overwrite some settings like systemd configs.

Check `images/base/Containerfile` to tune some other configs during the build.

## Update and rollback

Leave it to bootc:

```bash
sudo bootc status            # current image, deployments
sudo bootc upgrade           # pull latest image, stage new deployment
sudo systemctl reboot        # activate the staged deployment
                             # or plug out your power (not recommended)
sudo bootc rollback          # swap the boot order to the previous one
                             # or just choose the second entry at boot
```

## Tips

Some usability tips:

- [Cache packages](https://wiki.archlinux.org/title/Package_proxy_cache) to prevent rate-limiting using public mirrors when testing too much
- Self host image registry. Use [forgejo](https://forgejo.org/), [harbor](https://goharbor.io/) or something to prevent the same rate-limits

## Testing

Generate an image usable in a VM for smoke tests and the like:

```bash
make vm
```

## Credits

Many thanks to

- [Levente Polyak and Arch Linux Team](https://archlinux.org/people/developers/)
- [M1cha](https://wiki.archlinux.org/title/User:M1cha/Install_Arch_Linux_inside_OSTree) — this guide was inspiring, thanks
