# Installing by hand from the Arch live ISO

`installer/install` assumes an ordinary Linux host. The Arch live ISO
(archiso) is not one: it runs from a 256 MB RAM overlay, so podman has
nowhere to keep the 8.6 GB image. And bootc puts the boot files on the
first EFI partition of the disk, not the one mounted at `/mnt/boot`, which
matters on a disk that already has one. This is the by-hand procedure, one
plain command per step, that installed the workstation in December 2026
(archiso 2026.11 with podman 6.2.1; bootc 1.17.5 in the image).

Requirements:

- **UEFI boot** with Secure Boot off: the image's systemd-boot is unsigned.
- **Network** from the live session: Ethernet, or Wi-Fi through `iwctl`.
- **A boot partition** of 2 GB (vfat, type "EFI System Partition") and a
  root filesystem on the target disk. btrfs with a `root` subvolume is the
  layout used here.
- **About 20 GB free on a real disk** for podman's copy of the image.

## 1. Live session

```sh
ls /sys/firmware/efi                 # must exist: booted UEFI, not BIOS
iwctl station wlan0 connect "SSID"   # Wi-Fi (iwctl device lists the names)
passwd && systemctl start sshd       # optional: continue over SSH
```

## 2. Partition and mount the target

Fresh disk (standard layout):

```sh
DISK=/dev/sdX
sgdisk --zap-all $DISK                # wipes the partition table
sgdisk -n 1:0:+2G -t 1:EF00 $DISK     # boot partition, 2 GB
sgdisk -n 2:0:0    -t 2:8300 $DISK    # root
mkfs.fat -F32 -n BOOT ${DISK}1
mkfs.btrfs -L arch ${DISK}2
mount ${DISK}2 /mnt
btrfs subvolume create /mnt/root
umount /mnt && mount -o subvol=root ${DISK}2 /mnt
```

Reusing a disk that holds data: format nothing, and mount a new, empty
subvolume at `/mnt` (`btrfs subvolume create`, then
`mount -o subvol=<name> <root device> /mnt`).

Then the boot partition. Mind the order: the image store of step 3 is a
subvolume under `boot/`, so it must exist before the ESP covers it.

```sh
mkdir /mnt/boot
btrfs subvolume create /mnt/boot/podman
mount ${DISK}1 /mnt/boot
```

ESP already mounted there? Unmount it, create the subvolume, mount it again.

The boot partition is 2 GB because bootc keeps kernel and initramfs per
generation in `EFI/Linux/bootc_composefs-<digest>/`, about 280 MB each, and
writes a new generation before it garbage-collects: budget for three
(rollback, current, next).

**Keep one EFI-typed partition on that disk.** `bootc install` walks the
disk that holds the target root and takes the first partition of type "EFI
System Partition". The partition mounted at `/mnt/boot` only decides the
kernel arguments (`boot=UUID=…`, `systemd.mount-extra=…:/boot:auto:ro`).
With two EFI partitions the boot files land on the first one, usually the
old and small one. Give the disk a single ESP-typed partition, or move the
files afterwards (step 7).

## 3. Podman storage on a real disk

`bootc install` reads its own image through the host's podman at its default
store path, `/var/lib/containers/storage`. On the ISO that path is on the
RAM overlay and nothing can be pulled there; redirecting podman with
`CONTAINERS_STORAGE_CONF` is not seen by bootc and ends in `'overlay' is not
supported over overlayfs, a mount_program is required`. So mount a real
filesystem at that path and leave the configuration alone:

```sh
mount -o subvol=root/boot/podman ${DISK}2 /var/lib/containers
mkdir /var/lib/containers/vartmp
mount --bind /var/lib/containers/vartmp /var/tmp
rm -rf /run/containers/storage       # only if podman ran before the mount
```

- The subvolume hides under `/mnt/boot` because bootc refuses a target root
  that is not empty, apart from mount points.
- `/var/tmp`: podman unpacks blobs there, far beyond the RAM overlay. Without
  the bind the pull dies with `No space left on device` in
  `/var/tmp/container_images_storage…`.
- The `rm`: containers/storage caches a failed overlay probe in its run
  directory for the rest of the session (`kernel does not support overlay
  fs`), even after the store is on disk.
- Another disk works too: any Linux filesystem with room, mounted at
  `/var/lib/containers`. Only the btrfs layout above was exercised.

Check before going on:

```sh
findmnt -no FSTYPE -T /var/lib/containers    # btrfs here, not overlay
findmnt -no FSTYPE /var/tmp                  # the same
```

## 4. Pull the image

```sh
podman login ghcr.io/assisken        # only if the registry is private
systemd-run --unit=pull --collect \
    --property=StandardOutput=append:/tmp/pull.log \
    --property=StandardError=append:/tmp/pull.log \
    podman pull ghcr.io/assisken/arch-atomic:base
tail -f /tmp/pull.log                 # Writing manifest to image destination = done
```

Detached like this, the pull survives a dropped Wi-Fi or SSH connection.
The reference is the published base image; a desktop of your own (see the
README) is pulled and deployed the same way under its own reference.
Refer to the image by name in every command below, never by ID or digest:
bootc rejects 64-byte hexadecimal strings.

## 5. Preflight

```sh
podman run --rm --privileged --pid=host ghcr.io/assisken/arch-atomic:base \
    bootc exec-in-host-mount-namespace podman images
```

This is how bootc finds its own image during the install: it calls the
host's podman through PID 1's mount namespace. The image is listed and no
error: proceed. An overlay error here is the error `bootc install` would
hit.

## 6. Deploy

```sh
ROOT_UUID=$(blkid -s UUID -o value ${DISK}2)
podman run --rm --privileged --pid=host \
    --volume /mnt:/target --volume /dev:/dev \
    ghcr.io/assisken/arch-atomic:base \
    bootc install to-filesystem --bootloader systemd --skip-finalize \
        --karg=root=UUID=$ROOT_UUID --karg=rootflags=subvol=root --karg=rw \
        /target
```

- `--skip-finalize`: finalize remounts the target read-only, which btrfs
  refuses while the same filesystem is mounted read-write elsewhere, as it
  is with the store from step 3.
- `subvol=root`: the target subvolume as `findmnt -no SOURCE /mnt` shows it
  (`/dev/sdX2[/root]`). Leave `rootflags` out for a root without one.
- For key-based root login, add what `make vm SSH_KEY=` does:
  `--volume /path/key.pub:/ssh.pub:ro` and
  `--root-ssh-authorized-keys /ssh.pub`.

Expected output:

```
Installing image: docker://ghcr.io/assisken/arch-atomic:base
Digest: sha256:…
Bootloader: systemd
Installing bootloader via systemd-boot
Installation complete!
```

It leaves on the boot partition: `EFI/systemd/`, `EFI/BOOT/BOOTX64.EFI`,
`EFI/Linux/bootc_composefs-<digest>/` and `loader/entries/`. On the root:
`composefs/`, `ostree/` and `state/`. No `/etc/fstab` is written (kernel
arguments mount `/` and `/boot`) and no password is set.

A failed attempt leaves its digest-named directories on the boot partition,
and the next one will not overwrite them: empty it before trying again.

## 7. Check where the boot files went

```sh
lsblk -o NAME,SIZE,FSTYPE,PARTTYPENAME,MOUNTPOINTS $DISK
ls /mnt/boot/EFI/Linux /mnt/boot/loader/entries
bootctl --esp-path=/mnt/boot list
```

`bootc_composefs-<digest>` and one `bootc_*.conf` on the partition mounted at
`/mnt/boot`: done. If it is empty, the files are on the other EFI partition
(`/dev/sdX1` below). Copy them over:

```sh
mkdir /tmp/wrong && mount -o ro ${DISK}1 /tmp/wrong
cp -a /tmp/wrong/EFI /tmp/wrong/loader /mnt/boot/
(cd /tmp/wrong && find . -type f -exec sha256sum {} + | LC_ALL=C sort -k2) > /tmp/a
(cd /mnt/boot   && find . -type f -exec sha256sum {} + | LC_ALL=C sort -k2) > /tmp/b
diff /tmp/a /tmp/b && echo identical
bootctl --esp-path=/mnt/boot list   # the entry, now on /mnt/boot
```

Then empty the other partition again. Only if it was empty before the
install and now holds nothing but `EFI` and `loader`, otherwise this deletes
another OS's loader:

```sh
umount /tmp/wrong && mount ${DISK}1 /tmp/wrong
rm -rf /tmp/wrong/EFI /tmp/wrong/loader
sync && umount /tmp/wrong
```

Why not keep both: a booted system writes its upgrades to the partition
systemd-boot was started from. The boot files belong where the firmware
entry of the next step points, nowhere else.

## 8. Firmware boot entry

bootc runs in a container and cannot write NVRAM. From the live session:

```sh
efibootmgr -c -d $DISK -p 1 -L "Linux Boot Manager" -l '\EFI\systemd\systemd-bootx64.efi'
efibootmgr                            # note the new entry, BootNNNN
NEW=0003                              # its number
ORDER=$(efibootmgr | sed -n 's/^BootOrder: //p')
efibootmgr -o $NEW,$(echo $ORDER | tr ',' '\n' | grep -v "^$NEW$" | paste -sd,)
```

`-p` takes the partition number of the boot partition. Should the entry ever
be lost, the fallback loader `\EFI\BOOT\BOOTX64.EFI` is on the partition too.

## 9. Accounts and fstab

The `/etc` of the installed system is a plain directory on the target,
`/mnt/state/deploy/<digest>/etc`, carried forward by a three-way merge on
every upgrade. `/var` is `/mnt/state/os/default/var`, shared by all
deployments. Edit them directly:

```sh
DEPL=$(ls -d /mnt/state/deploy/*/)            # exactly one, right after step 6

usermod -R "$DEPL" -p "$(openssl passwd -6)" root   # asks for the password twice
${EDITOR:-vi} "${DEPL}etc/fstab"                    # extra mounts only
```

Root is locked in the image, so without the `usermod` there is no login.
`fstab` gets lines for the data partitions only, for example a home
subvolume that lives outside the deployment:

```
UUID=<ROOT_UUID> /var/home btrfs rw,subvol=home2 0 0
```

`/home` is a symlink to `/var/home` in the image. No lines for `/` or
`/boot`: the kernel arguments from step 6 are what the installed system uses.

For a real root of the installed system, with its `/etc` and `/var` mounted
writable, there is bootc's offline view. The target directory must exist
first:

```sh
podman run --rm -it --privileged --pid=host \
    --volume /mnt:/target --volume /dev:/dev \
    --entrypoint /bin/bash ghcr.io/assisken/arch-atomic:base
mkdir -p /mnt/installed
bootc install mount --sysroot /target --latest /mnt/installed
# …chroot /mnt/installed, edit /mnt/installed/etc…
umount -R /mnt/installed
```

## 10. Clean up and reboot

```sh
sync
umount /var/tmp /var/lib/containers
umount /mnt/boot
btrfs subvolume delete /mnt/boot/podman
umount /mnt
reboot
```

`umount: /mnt: target is busy` means a shell is still sitting in `/mnt`: run
`cd /` in it.

## 11. First boot

A fresh install has one account (root), no display manager, and, because the
image is built as a container, empty `/etc/hostname` and `/etc/hosts`
(NetworkManager fills in `/etc/resolv.conf` itself). From the console or
SSH:

```sh
hostnamectl hostname myhost
printf '127.0.0.1\tlocalhost\n::1\t\tlocalhost\n' > /etc/hosts
useradd -m -G wheel -s /bin/bash user && passwd user
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
```

Then check:

```sh
bootc status                     # the registry reference, the booted digest
ls /boot/loader/entries/         # one bootc_*.conf
findmnt /var/home                # the subvolume from fstab
```

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `'overlay' is not supported over overlayfs, a mount_program is required` | podman store on the RAM overlay, or redirected with `CONTAINERS_STORAGE_CONF` | step 3 |
| `kernel does not support overlay fs: … operation not permitted` | a failed overlay probe cached from an earlier podman run | `rm -rf /run/containers/storage` |
| pull dies with `No space left on device` | store or `/var/tmp` on the RAM overlay | step 3 |
| `Non-empty root filesystem; found …` | something in `/mnt` besides mount points | the store subvolume under `/mnt/boot`, the ESP mounted over it |
| boot files on the wrong partition | two EFI-typed partitions on the disk | step 7 |
| `Opening mount target /mnt/installed: No such file or directory` | `bootc install mount` does not create its target | `mkdir -p /mnt/installed` first |
| `Finalizing filesystem root: mount point is busy` | finalize remounting a btrfs that is mounted read-write elsewhere | `--skip-finalize` |
| `umount: /mnt: target is busy` | a shell with `/mnt` as working directory | `cd /` in that shell |
| `Writing initrd … No space left on device` | boot partition full: too small, or leftovers of failed attempts | 2 GB, emptied before a retry |
| `cannot specify 64-byte hexadecimal strings` | image given as ID or digest | the full named reference |
