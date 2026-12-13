# Installing this system

The image is a bootable OCI container (below: the published base,
`ghcr.io/assisken/arch-atomic:base` — a desktop of your own goes in under
its own reference):
it carries its own kernel, initramfs and systemd-boot loader entries,
deployed transactionally through bootc's composefs backend. `installer/install`
wraps the whole deployment; this guide covers the supported paths and the
traps each one has already produced in practice.

Requirements, all paths:

- **UEFI boot** (BIOS/SeaBIOS will find nothing bootable).
- **An EFI system partition mounted at `<sysroot>/boot`** — kernels, initrams
  and BLS entries live on the ESP, there is no separate `/boot` filesystem.
  Size it **2G**: one deployment generation is ~280M and two generations
  (current + rollback) must fit.
- **A plain btrfs root** (a subvolume mount works; the installer detects it
  and generates `rootflags=subvol=` automatically). ext4/xfs roots are
  untested.
- podman on the installing host, and network access to the registry.

Rehearse risk-free first: `make vm VM_REF=ghcr.io/assisken/arch-atomic:base
SSH_KEY=~/.ssh/somekey.pub` produces a bootable test disk (see README).

## Path A — fresh disk, from any live UEFI environment

The canonical flow. Partition (ESP 2G vfat + one btrfs), then:

```sh
mount /dev/sdX2 /mnt                 # btrfs root (add -o subvol=… if any)
mkdir /mnt/boot
mount /dev/sdX1 /mnt/boot            # ESP
./installer/install --sysroot /mnt --image ghcr.io/assisken/arch-atomic:base
```

The installer pulls the image, deploys it, installs systemd-boot, writes the
fstab and prompts for a root password (`--skip-password` leaves root locked
for key-based provisioning). Reboot into it.

### archiso-specific fixes

The official Arch ISO needs three adjustments before that works:

1. **podman storage must live on disk, not in the RAM-disk.** The ISO runs
   from tmpfs; the ~8.5G chunked image plus extracted layers exhaust it.

   ```sh
   mkdir /podman-storage
   cat > /root/storage.conf <<'EOF'
   [storage]
   driver = "overlay"
   graphroot = "/podman-storage"
   runroot = "/run/podman-run"
   EOF
   export CONTAINERS_STORAGE_CONF=/root/storage.conf
   ```

   Put `graphroot` on the target disk or any real disk (a plain dir is fine —
   the btrfs there backs overlay without complaint). Without this the pull
   dies with "No space left on device" and podman storage on the ISO's own
   overlay root dies with "kernel does not support overlay fs" /
   "'overlay' is not supported over overlayfs".

2. **Pass the image by name, never by ID or digest.** A bare `sha256:…` as
   `--image` fails with "cannot specify 64-byte hexadecimal strings".

3. **Wipe the ESP between failed attempts.** Deployments are written into
   digest-named directories (`EFI/Linux/bootc_composefs-<digest>/…`), so a
   retry never overwrites the previous attempt's files — failures accumulate
   until the ESP is full ("Writing initrd to path: No space left on device").
   `mkfs.fat` the ESP again before retrying.

## Path B — reinstall keeping data (the workstation layout)

Data lives in dedicated btrfs subvolumes (`home2`, `var2`) that the install
never touches; the system deploys into a fresh subvol. From a live
environment:

```sh
mount -o subvolid=5 /dev/sdX2 /bt            # top level
btrfs subvolume create /bt/root              # fresh root subvol
mkfs.fat -n BOOT /dev/sdX1                   # ESP (point of no return)
mount -o subvol=root /dev/sdX2 /mnt
mkdir /mnt/boot && mount /dev/sdX1 /mnt/boot
./installer/install --sysroot /mnt --image ghcr.io/assisken/arch-atomic:base
```

Then re-attach the data subvolumes before rebooting. Easiest from a root
shell on the first boot:

```sh
uuid=$(lsblk -no UUID /dev/sdX2)
mount -o subvol=home2 /dev/sdX2 /var/home
echo "UUID=$uuid /var/home btrfs rw,subvol=home2 0 0" >> /etc/fstab

mount -o subvolid=5 /dev/sdX2 /bt
cp -a --reflink=always /bt/var2/lib/tailscale /var/lib/   # instant, same btrfs
cp -a --reflink=always /bt/var2/lib/flatpak  /var/lib/
```

User accounts are not migrated automatically:

```sh
id user || useradd -u 1000 -M -s /bin/zsh user   # -M: the home in home2 already exists
usermod -aG wheel user && passwd user
```

Once verified, reclaim the old system: `btrfs subvolume delete /bt/root2`
(keep `var2` around as a cheap safety copy for a while).

## Path C — sidegrade from the running system (advanced)

Installing onto a fresh subvol while the old system keeps running works, and
needs no live media — but every mount of the target btrfs is read-write, and
old installs leave landmines. What the workstation migration (2026-12-10)
actually required, beyond Path B:

- **`--skip-finalize` is mandatory** (now built into `installer/install`):
  bootc's finalize step remounts the target read-only, and btrfs refuses the
  same filesystem mounted ro in one place and rw in another — the error is
  `Finalizing filesystem root: mount point is busy`.
- **Formatting an old mounted partition can fail EBUSY with nothing visible
  holding it**: boot-time mounts survive in *ghost mount namespaces* kept
  alive by daemon fds (check `for p in /proc/[0-9]*; do readlink $p/fd/*; done`
  for `mnt:[…]` entries). Enter and unmount via
  `nsenter --mount=/proc/<pid>/fd/<n> -- umount /boot` where possible.
- **The bypass for unformattable partitions**: map the partition's byte range
  onto a loop device and format that — a fresh device with no exclusivity
  conflict:

  ```sh
  losetup -f --show -o $((1230848*512)) --sizelimit $((4194304*512)) /dev/sdb
  dd if=/dev/zero of=/dev/loopN bs=1M count=1   # kill the old superblock first:
  mkfs.fat -n BOOT /dev/loopN                   # FAT leaves bytes at +1024 intact
  ```

  The zeroing matters: `mkfs.fat` alone leaves an ext4 superblock alive inside
  FAT's reserved area. Afterwards the partition node may keep serving stale
  page cache (verify with `dd iflag=direct`, mount via the loop).
- **bootc's ESP writer scans for a mounted ESP** and may not use
  `<sysroot>/boot` if that mount didn't propagate into the container — make
  sure the target ESP is the only vfat ESP visible, or check afterwards and
  copy `EFI/` + `loader/` to the right partition.
- **NVRAM entry** (if installing from a container, where efibootmgr lacks
  efivars): `nsenter -t 1 -m -- /proc/$$/root/usr/sbin/efibootmgr -c -d
  /dev/sdX -p <esp-part-nr> -L "Linux Boot Manager" -l
  '\EFI\systemd\systemd-bootx64.efi'`, then put it first in BootOrder.

On that host, root podman is the only passwordless sudo; host-side root
operations (mount, mkfs, btrfs) run through
`sudo podman run --rm --privileged --pid=host --entrypoint /usr/bin/nsenter
<image> -t 1 -m -- <cmd>`, and image binaries execute against the host mount
namespace as `/proc/$$/root/<path>`.

## First boot

If the installer set a root password, log in on the console. Otherwise
(`--skip-password` or Path C injection) the only login is an ssh key
injected at `/root/.ssh/authorized_keys` — set passwords immediately:

```sh
passwd root && passwd user
```

Verification battery (all should pass on a healthy install):

```sh
bootc status                    # spec.image = the registry ref, booted version+digest
ls /.dockerenv                  # must not exist (container-marker bug, see git log)
findmnt -no OPTIONS / | grep -o 'verity=[a-z]*'   # composefs, ro
ls /boot/loader/entries/        # one BLS entry per generation
systemctl is-active NetworkManager sshd systemd-timesyncd
bootc rollback                  # "No rollback available" until the first upgrade
```

From then on: `archlinux-upgrade.timer` stages daily `bootc upgrade` pulls
from the registry, `bootc rollback` undoes a bad generation, and CI
republishes the image whenever its inputs change. AUR/missing packages are
never layered at runtime — add them to a layer and upgrade.

## Troubleshooting quick table

| Symptom | Cause | Fix |
| --- | --- | --- |
| `cannot specify 64-byte hexadecimal strings` | `--image` given an ID/digest | use the full named ref |
| pull dies `No space left on device` (live ISO) | podman graphroot on the RAM-disk | `CONTAINERS_STORAGE_CONF` with disk-backed graphroot |
| `kernel does not support overlay fs` / `not supported over overlayfs` | storage stacked on the ISO's overlay root | same as above |
| `Writing initrd … No space left on device` | ESP full of leftovers from retries | wipe the ESP, retry once |
| `Finalizing filesystem root: mount point is busy` | btrfs mounted ro+rw simultaneously | `--skip-finalize` (default in the installer now) |
| `mkfs` on a partition: `Device or resource busy`, nothing holds it | ghost mount namespace (fd-pinned) | unmount inside it, or format via range-mapped loop |
| ext4 still auto-detected after formatting | ext4 sb at +1024 survived FAT; or stale page cache | zero first MiB via the loop; verify `iflag=direct` |
| bootloader on the wrong ESP | bootc picked another mounted vfat | copy `EFI/`+`loader/`, set the NVRAM entry |
| `EFI variables are not supported` (efibootmgr in container) | efivars not in the container ns | run via `nsenter -t 1 -m -- /proc/$$/root/…` |
