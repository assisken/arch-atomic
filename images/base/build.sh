#!/bin/bash
# Build-time setup of the base image, run by the Containerfile once every
# package and the bootc bits are in place: the bootable-container layout, the
# OS identity, the pacman database move, the cleanup of build residue, the
# enabled services, and the lint. It is copied in under /tmp, which its own
# cleanup empties, so nothing of it ships.
set -euo pipefail

# Bootable-container layout: the kernel and initramfs live beside their
# modules in /usr/lib/modules (where bootc looks for them), /boot is the
# ESP mountpoint at deploy time, and writable state lives in /var, provisioned by
# tmpfiles.d/archlinux-os.conf.
kvers=(/usr/lib/modules/*)
[[ ${#kvers[@]} -eq 1 ]] || { echo "exactly one kernel expected, found: ${kvers[*]}" >&2; exit 1; }
kver=${kvers[0]##*/}
install -m 0644 /boot/vmlinuz-linux "/usr/lib/modules/${kver}/vmlinuz"
dracut --force "/usr/lib/modules/${kver}/initramfs.img" "${kver}"

# Deliberate: they come back empty or as symlinks into /var.
# shellcheck disable=SC2114
rm -rf /boot /home /root /usr/local /srv /opt /mnt
install -d /boot /sysroot /usr/lib/composefs /var
ln -sT sysroot/ostree /ostree
ln -sT var/roothome /root
ln -sT var/srv /srv
ln -sT var/opt /opt
ln -sT var/mnt /mnt
ln -sT var/home /home
ln -sT ../var/usrlocal /usr/local

# Composefs-native backend: the mere presence of this file selects the
# composefs storage backend (systemd-boot's only supported path — the ostree
# backend implements grub only). bootc-root-setup.service, included in the
# initramfs by the 51bootc dracut module, mounts the sealed composefs root;
# /etc and /var stay persistent per-machine state.
cat > /usr/lib/composefs/setup-root-conf.toml <<'CONF'
[etc]
mount = "bind"
CONF

# First boot commits a real machine-id; the image must not ship one. D-Bus
# follows systemd's, as usual.
echo uninitialized > /etc/machine-id
ln -sfn /etc/machine-id /var/lib/dbus/machine-id

# Refresh the loader cache for the vendored libselinux/libsepol.
ldconfig

# Arch ships newuidmap/newgidmap with file capabilities (not setuid), but
# package extraction inside container builds does not apply
# security.capability xattrs — every image built this way ships them capless,
# which breaks rootless podman on installed systems ("newuidmap: Could not
# set caps"). Set them explicitly; setcap inside a build RUN does survive
# the commit, the rechunk tar step, and chunkah itself.
setcap cap_setuid+ep /usr/sbin/newuidmap
setcap cap_setgid+ep /usr/sbin/newgidmap

# Keep the Pacman database inside /usr so each deployment describes exactly
# the packages it contains; a database in /var would drift across
# deployments. Derived (layered) images run pacman against this database too.
# Unlike the old pacstrap pipeline the keyring stays in the image, because
# derived-image builds need to verify package signatures.
mv /var/lib/pacman /usr/lib/pacman
sed -i '/^\[options\]/a DBPath      = /usr/lib/pacman' /etc/pacman.conf

# Package-install hooks and dracut leave logs and caches in /run, /tmp and
# /var that must not ship (dracut even regenerates fontconfig caches, so
# this cleanup has to run last). The root-level container markers are
# defense-in-depth only: the real leak is downstream — docker injects
# /.dockerenv into every container rootfs and `docker export` ships it, so
# the Makefile rechunk step scrubs it from the exported tree (a booted
# system carrying it makes bootc refuse all host operations with
# "Detected container; this command requires a booted host system").
# /run/.containerenv is bind-mounted by buildah and cannot be removed here.
# Emptying /tmp also removes this script itself; bash keeps running from
# the open file.
rm -rf /usr/lib/pacman/sync /var/cache/pacman/pkg /etc/.pwd.lock
rm -f /.dockerenv /.containerenv
find /run -mindepth 1 ! -name .containerenv -delete
find /tmp -mindepth 1 -delete
rm -f /var/log/pacman.log
rm -rf /var/cache/fontconfig /var/cache/ldconfig

systemctl --root=/ enable \
    NetworkManager.service \
    sshd.service \
    systemd-timesyncd.service \
    firstboot.service \
    archlinux-upgrade.timer

bootc container lint
