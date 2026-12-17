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

## What is it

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

## Install

⚠️ Still WIP. I wanna make the installation script be less variable at my setup.

⚠️ This section provides proof of concept script.
Use at VM, do not just copy-paste at your system unless you know what you're doing.

At this guide I'll use two partitions to simplify guide: EFI and root (ext4) at gpt table.
You may use different layouts or filesystems — it will works unless you forget to generate fstab.

There's some black magic used to store podman images at disk using ext4.
To prevent doing such wizzardy I'd rather recoment to use subvolume filesystem, e.g. btrfs.

If you already have a partitioned table, skip partitioning and go to `mount` commands.

### From Archiso

```bash
ls /sys/firmware/efi  # ensure directory exists

# Disk preparing section.
# Use `cfdisk` or whatever. At this section I'll use parted to clarify
parted /dev/vda --script mktable gpt                   # let's make a partition table
parted /dev/vda --script mkpart BOOT fat32 1MiB 2GiB   # boot section with efi files for uefi systems
parted /dev/vda --script mkpart root ext4  2GiB 100%   # the whole system will be here
parted /dev/vda --script set 1 esp on
mkfs.vfat -F32 -n BOOT /dev/vda1
mkfs.ext4 -O verity -L root /dev/vda2
mount -L root /mnt

# Podman preparation.
pacman -Sy podman
mkdir -p /mnt/boot/podman /mnt/boot/podman-tmp     # The image size is too high to store at tmpfs,
mount --bind /mnt/boot/podman /var/lib/containers  # so drop it at the disk
mount --bind /mnt/boot/podman-tmp /var/tmp
mount -L BOOT /mnt/boot  # This black magic stores podman images at ext4 but hides from installator making rootfs clean
podman pull ghcr.io/assisken/arch-atomic:base

podman run --rm --privileged --pid=host \
    --volume /mnt:/target --volume /dev:/dev \
    ghcr.io/assisken/arch-atomic:base \
    bootc install to-filesystem --bootloader systemd --skip-finalize \
        --karg=root=LABEL=root --karg=rw \
        /target

usermod -R "$(ls -d /mnt/state/deploy/*/)" -p "$(openssl passwd -6)" root
```

### From Archlinux

WIP

## Update and rollback

Leave it to bootc:

```bash
sudo bootc status            # current image, deployments
sudo bootc upgrade           # pull latest image, stage new deployment
sudo systemctl reboot        # activate the staged deployment
                             # or plug out your power (not recomended)
sudo bootc rollback          # swap the boot order to the previous one
                             # or just choose second item at bootloading
```

## Adding packages

Use layers:

```bash
make layer NAME=desktop
```

## Tips

Some usability tips:

- [Cache packages](https://wiki.archlinux.org/title/Package_proxy_cache) to prevent rate-limiting using public mirrors when testing too much
- Self host image registry. Use [forgejo](https://forgejo.org/), [harbor](https://goharbor.io/) or something to prevent same rate-limits

## Testing

Use vm for smoke tests or else:

```bash
make vm
```

## Credits

Many thanks to

- [Levente Polyak and Arch Linux Team](https://archlinux.org/people/developers/)
- [M1cha](https://wiki.archlinux.org/title/User:M1cha/Install_Arch_Linux_inside_OSTree) — this guide was inspiring, thanks
