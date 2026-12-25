#!/bin/sh
# make-xpkg.sh VERSION PACKAGE_DIR OUT.tar.gz - package "koreader" for xreal-installer
# (paths from /usrdata). Settings are written on the glasses and are not part of the package.
# The disk of the glasses is small: the sources of the translations stay out, and of the
# compiled ones only Russian and Ukrainian go in (English is built in).
set -eu
here=$(cd "$(dirname "$0")" && pwd); s=$(mktemp -d); p=$s/root; d=$p/opt/packages/koreader
mkdir -p "$p/pkg" "$p/opt/packages"
echo koreader > "$p/pkg/ID"; echo "$1" > "$p/pkg/VERSION"; : > "$p/pkg/conffiles"
printf '#!/bin/sh\n[ -n "$XPKG_ROOT" ] || ! grep -q " /media_data " /proc/mounts || mkdir -p /media_data/books /media_data/fonts\nexit 0\n' > "$p/pkg/postinst.sh"
cp -a "$2" "$d"
rm -f "$d/install.sh" "$d/update_once.marker"
rm -rf "$d/resources/fonts"      # a second copy of fonts/
for l in "$d"/l10n/*/; do case "$l" in */ru/|*/uk/) rm -f "$l"*.po ;; *) rm -rf "$l" ;; esac; done
[ -f "$d/l10n/ru/koreader.mo" ]
( cd "$p" && tar czf "$3" --owner=0 --group=0 pkg opt ); du -sm "$p"; rm -rf "$s"
