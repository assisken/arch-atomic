#!/bin/bash
# Build-time setup of this layer, run by the Containerfile once its packages
# are installed: the bootable-container layout for a kernel this layer
# brought in, this layer's services, the cleanup of build residue, and the
# lint. It is copied in under /tmp, which its own cleanup empties, so
# nothing of it ships.
set -euo pipefail

# A kernel update landing in this layer: the base image keeps /boot empty and
# carries the kernel beside its modules, so rebuild that layout for the new
# version. The 51bootc dracut module and 30-archlinux.conf are inherited
# from the base, so the regenerated initramfs boots the composefs root.
if [[ -e /boot/vmlinuz-linux ]]; then
    kvers=(/usr/lib/modules/*)
    [[ ${#kvers[@]} -eq 1 ]] || { echo "exactly one kernel expected, found: ${kvers[*]}" >&2; exit 1; }
    kver=${kvers[0]##*/}
    install -m 0644 /boot/vmlinuz-linux "/usr/lib/modules/${kver}/vmlinuz"
    dracut --force "/usr/lib/modules/${kver}/initramfs.img" "${kver}"
    # Deliberate: emptied and recreated below, as the base image has it.
    # shellcheck disable=SC2114
    rm -rf /boot
    install -d /boot
fi

# The fontconfig cache service from rootfs-overlay: deployment checkouts
# carry epoch timestamps, so fontconfig's mtime-based cache validation
# cannot tell deployments apart — without a rebuild on every boot, fonts
# that arrived with an upgrade stay invisible. It skips itself where the
# layer installed no fontconfig. Enable this layer's own services next to
# it; the parent's are inherited through FROM.
systemctl --root=/ enable archlinux-fontconfig-cache.service
# systemctl --root=/ enable foo.service

# Same build-residue cleanup as the base image: the pacman database lives in
# /usr (DBPath in /etc/pacman.conf, inherited), and package hooks leave
# caches and logs in /var and /run that must not ship. Emptying /tmp also
# removes this script itself; bash keeps running from the open file.
rm -rf /usr/lib/pacman/sync /var/cache/pacman/pkg /etc/.pwd.lock
rm -rf /var/cache/fontconfig /var/cache/ldconfig
rm -f /var/log/pacman.log /.dockerenv /.containerenv
find /run -mindepth 1 ! -name .containerenv -delete
find /tmp -mindepth 1 -delete

bootc container lint
