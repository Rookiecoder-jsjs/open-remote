#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# OpenRemote original portions only. Copyright (c) 2026 pepedd864.
# See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
# Third-party materials retain their own licenses. See THIRD_PARTY.md.

# Ubuntu x86_64. Build the same worker and CLI as the headless distribution.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
[[ $(uname -sm) == 'Linux x86_64' ]] || { echo 'Requires amd64 Linux' >&2; exit 1; }
export OPENREMOTE_FFMPEG_DIR="${FFMPEG_DIR:-$root/.build/linux-ffmpeg/out}"
sdk=$OPENREMOTE_FFMPEG_DIR
out=${OUT_DIR:-$root/.build/linux-app-dist}
version=${VERSION:-$(awk '/^version:/{split($2,v,"+"); print v[1]}' apps/openremote/pubspec.yaml)}
[[ $version =~ ^[0-9]+(\.[0-9]+)+$ ]]
name="openremote-$version-linux-amd64"
work="$out/work"
mkdir -p "$work"
command -v dpkg-deb >/dev/null
command -v ldd >/dev/null
# A previous encoder-only SDK cannot receive the viewer stream.
python3 - "$sdk/lib" <<'PY'
import ctypes as c,sys
lib=c.CDLL(sys.argv[1]+'/libavcodec.so')
for name in ('avcodec_license','avcodec_configuration'):
    fn=getattr(lib,name)
    fn.restype=c.c_char_p
    info=fn().decode()
    print(info)
    if 'license' in name and not info.startswith('LGPL'): sys.exit('Non-LGPL FFmpeg')
    if '--enable-gpl' in info or '--enable-nonfree' in info: sys.exit('Invalid configuration')
if not lib.avcodec_find_decoder_by_name(b'h264'): sys.exit('Rebuild SDK for H.264 decode')
PY
FFMPEG_DIR="$sdk" OUT_DIR="$work/host" BUILD_ONLY=1 SKIP_BUILD=0 bash scripts/package-linux-host.sh
(
  cd apps/openremote
  flutter pub get
  flutter build linux --release --no-pub
)
deb="$work/deb"
rm -rf "$deb"
stage="$deb/opt/openremote"
mkdir -p "$stage/ffmpeg/lib" "$stage/licenses" "$deb/DEBIAN" "$deb/usr/share/applications" \
  "$deb/usr/share/icons/hicolor/512x512/apps" "$deb/usr/lib/systemd/user"
cp -a apps/openremote/build/linux/x64/release/bundle/. "$stage/"
install -m755 "$work/host/work/"{open-remote,open-remote-linux-worker} "$stage/"
cp -a "$sdk/lib/." "$stage/ffmpeg/lib/"
cp -a "$sdk/licenses/." "$stage/licenses/"
cp deploy/linux/THIRD_PARTY_LICENSES.txt "$stage/licenses/"
cp deploy/linux/openremote-desktop.service "$stage/"
cp deploy/linux/openremote-desktop.service "$deb/usr/lib/systemd/user/"
cp deploy/linux/org.openremote.desktop.desktop "$deb/usr/share/applications/"
cp "$stage/data/openremote.png" "$deb/usr/share/icons/hicolor/512x512/apps/org.openremote.desktop.png"
# The shared UI uses HarmonyOS font assets on other platforms. Leave Linux
# font selection to fontconfig and the distribution's installed CJK fonts.
python3 - "$stage/data/flutter_assets" <<'PY'
import json,sys,pathlib
assets=pathlib.Path(sys.argv[1])
p=assets/'FontManifest.json'
fonts=json.loads(p.read_text())
p.write_text(json.dumps([f for f in fonts if 'HarmonyOS' not in f['family']]))
for f in assets.rglob('HarmonyOS*.ttf'): f.unlink()
PY
audit="$out/ldd.txt"
: > "$audit"
for file in "$stage/OpenRemote" "$stage/open-remote-linux-worker" "$stage"/{lib,ffmpeg/lib}/*.so*; do
  [[ ! -L $file ]] || continue
  echo "$file" >> "$audit"
  env -u LD_LIBRARY_PATH ldd "$file" >> "$audit"
done
if grep -Ei 'not found|lib(x264|x265|xvidcore|postproc|vidstab|rubberband|davs2|uavs3d|zimg)\.' "$audit"; then
  echo 'Dependency audit failed' >&2; exit 1
fi
for lib in avcodec avutil swscale; do
  grep -F "lib$lib.so" "$audit" | grep -vF "$stage/ffmpeg/lib/" && { echo 'Unexpected FFmpeg library' >&2; exit 1; }
  grep -F "lib$lib.so" "$audit" >/dev/null
done
# The optional GPU converter directly links these system libraries.
gpu_deps=""
if readelf -d "$stage/open-remote-linux-worker" | grep -F "libgbm.so." >/dev/null; then
  gpu_deps=", libgbm1, libegl1, libgles2"
fi
cat > "$deb/DEBIAN/control" <<META
Package: openremote-desktop
Version: $version
Architecture: amd64
Maintainer: Open Remote <maintainers@openremote.local>
Section: net
Priority: optional
Depends: libgtk-3-0, libavahi-client3, libavahi-common3, libavahi-glib1, libstdc++6, libepoxy0, libva2, libva-drm2, libdrm2, libopus0, libpulse0, pipewire-bin, libx11-6, libxext6, libxdamage1, libxrandr2, libxtst6, libxfixes3, libwayland-client0, libxkbcommon0, xkb-data, zlib1g$gpu_deps
Recommends: fonts-noto-cjk, avahi-daemon
Description: Open Remote desktop viewer and host for Linux (X11 or compatible Wayland)
META
dpkg-deb --root-owner-group --build "$deb" "$out/$name.deb"
tar -C "$deb/opt" -czf "$out/$name.tar.gz" openremote
(cd "$out" && sha256sum "$name.deb" "$name.tar.gz" > SHA256SUMS && sha256sum -c SHA256SUMS)
