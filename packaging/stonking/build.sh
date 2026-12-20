#!/usr/bin/env bash
set -euo pipefail

[[ $# = 1 ]] || { echo "usage: $0 OUTPUT" >&2; exit 64; }
[[ $(dpkg --print-architecture) = arm64 ]] || { echo 'Native Ubuntu arm64 required' >&2; exit 65; }
. /etc/os-release
[[ $ID = ubuntu && $VERSION_CODENAME = stonking ]]
out=$(realpath -m "$1")
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

export DEBIAN_FRONTEND=noninteractive
export DEB_BUILD_OPTIONS="parallel=$(nproc) nocheck"
export LC_ALL=C.UTF-8
sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources
apt-get update
apt-get install -y --no-install-recommends \
    build-essential debhelper devscripts git ca-certificates cmake ninja-build pkgconf \
    nasm sudo libdrm-dev libudev-dev python3 ffmpeg
apt-get build-dep -y --arch-only --no-install-recommends -P nocheck ffmpeg

# Preserve Ubuntu's configured codec and filter dependencies on this release.
ffmpeg -buildconf > "$out/UBUNTU_FFMPEG" 2>&1
archive_version=$(dpkg-query -W -f '${Version}' ffmpeg)
dpkg-query -W -f '${Depends}\n' ffmpeg > "$out/UBUNTU_FFMPEG_DEPENDS"
mapfile -t features < <(sed -nE 's/^ +(--enable-(lib[^ ]*|gpl|version3|gnutls|ladspa|frei0r|openal|opencl|opengl|sdl2|pocketsphinx|lv2|omx|vaapi|vdpau|vulkan|chromaprint))$/\1/p' "$out/UBUNTU_FFMPEG")
(( ${#features[@]} > 20 ))
features+=(--enable-rkmpp --enable-rkrga --enable-version3)

cd "$work"
upstream=https://github.com/nyanmisaka/ffmpeg-rockchip.git
branch=$(git ls-remote --heads "$upstream" |
    sed -nE 's#^[^[:space:]]+[[:space:]]+refs/heads/([0-9]+(\.[0-9]+)+)$#\1#p' |
    sort -V | tail -n 1)
[[ -n $branch ]] || { echo "Rockchip FFmpeg has no version branch" >&2; exit 65; }
git clone --depth 1 --branch "$branch" "$upstream" ffmpeg
git clone --depth 1 --branch codex/av1-loop-filter-gcc15-20261117 https://github.com/StableKite/mpp.git mpp
git clone --depth 1 https://github.com/airockchip/librga.git rga
configuration=$(bash ffmpeg/configure --help)
compatible=()
unsupported=()
for feature in "${features[@]}"; do
    if grep -Fq -e "$feature " -e "--disable-${feature#--enable-} " <<< "$configuration"; then
        compatible+=("$feature")
        continue
    fi
    case "$feature" in
        --enable-libglslang|--enable-libmfx|--enable-opengl) printf 'Removed upstream: %s\n' "$feature" ;;
        *) unsupported+=("$feature") ;;
    esac
done
if (( ${#unsupported[@]} )); then
    printf 'Review unsupported Ubuntu configuration options: %s\n' "${unsupported[*]}" >&2
    exit 65
fi
for source in ffmpeg mpp rga; do
    printf '%s %s\n' "$source" "$(git -C "$source" rev-parse HEAD)"
done > "$out/SOURCES"

triplet=$(dpkg-architecture -qDEB_HOST_MULTIARCH)
sdk="$work/rockchip"
cmake -S mpp -B mpp-build -GNinja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_INSTALL_LIBDIR="lib/$triplet" \
    -DRKPLATFORM=ON -DHAVE_DRM=ON -DBUILD_TEST=OFF
cmake --build mpp-build
DESTDIR="$sdk" cmake --install mpp-build
install -d "$sdk/usr/lib/$triplet/pkgconfig" "$sdk/usr/include/rga"
install -m 644 rga/include/*.h "$sdk/usr/include/rga/"
install -m 644 rga/libs/Linux/gcc-aarch64/librga.so "$sdk/usr/lib/$triplet/"
read -r rga_major rga_minor rga_revision < <(
    printf 'RGA_API_MAJOR_VERSION RGA_API_MINOR_VERSION RGA_API_REVISION_VERSION\n' |
        cc -E -P -include rga/include/im2d_version.h -x c -
)
rga_version="$rga_major.$rga_minor.$rga_revision"
[[ $rga_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
cat > "$sdk/usr/lib/$triplet/pkgconfig/librga.pc" <<EOF
prefix=/usr
libdir=\${prefix}/lib/$triplet
includedir=\${prefix}/include/rga
Name: librga
Description: Rockchip RGA
Version: $rga_version
Libs: -L\${libdir} -lrga
Cflags: -I\${includedir}
EOF
# Native pkg-config also sees Ubuntu's codec development libraries.
# The two Rockchip packages must resolve into the staged SDK.
export PKG_CONFIG_PATH="$sdk/usr/lib/$triplet/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR="$sdk"
for module in rockchip_mpp librga; do
    pkg-config --path "$module" | grep -Fx "$PKG_CONFIG_PATH/$module.pc"
done
unset PKG_CONFIG_SYSROOT_DIR
export CPATH="$sdk/usr/include:$sdk/usr/include/rockchip:$sdk/usr/include/rga"
export LIBRARY_PATH="$sdk/usr/lib/$triplet"

cd ffmpeg
./configure --prefix=/usr --libdir="/usr/lib/$triplet" --incdir="/usr/include/$triplet" \
    --enable-shared --disable-static --disable-doc --enable-libdrm "${compatible[@]}"
make -j"$(nproc)"
stage="$PWD/debian/ffmpeg"
mkdir -p "$stage"
make DESTDIR="$stage" install
cp -a "$sdk/usr/lib/$triplet"/librockchip_mpp.so* "$sdk/usr/lib/$triplet/librga.so" "$stage/usr/lib/$triplet/"
cp -a "$sdk/usr/include/rockchip" "$sdk/usr/include/rga" "$stage/usr/include/"
install -m 644 "$sdk/usr/lib/$triplet/pkgconfig/"{rockchip_mpp,librga}.pc "$stage/usr/lib/$triplet/pkgconfig/"
# libavutil installs hwcontext_rkmpp.h, which includes drm_fourcc.h.
sed -i '/^Requires.private:/s/$/ libdrm/' "$stage/usr/lib/$triplet/pkgconfig/libavutil.pc"
find "$stage/usr/lib/$triplet" -type f -name '*.so*' -exec strip --strip-unneeded {} +
for program in ffmpeg ffplay ffprobe; do
    test -x "$stage/usr/bin/$program"
done
install -D -m 644 COPYING.GPLv3 "$stage/usr/share/doc/ffmpeg/COPYING.FFmpeg"
cp -a "$work/mpp/LICENSES" "$stage/usr/share/doc/ffmpeg/MPP-LICENSES"
install -D -m 644 "$work/rga/COPYING" "$stage/usr/share/doc/ffmpeg/COPYING.RGA"

revision=$(git rev-parse --short=12 HEAD)
epoch=
if [[ $archive_version = *:* ]]; then
    epoch="${archive_version%%:*}:"
fi
version="${epoch}${branch}+git$(git show -s --format=%ct HEAD).${revision}-1~stablekite2"
dpkg --compare-versions "$version" gt "$archive_version"
mkdir -p debian "$stage/DEBIAN"
printf 'Source: ffmpeg\nSection: video\nPriority: optional\nMaintainer: StableKite\n\nPackage: ffmpeg\nArchitecture: arm64\nDescription: Rockchip FFmpeg\n' > debian/control
python3 - "$stage" "$triplet" "$version" "$out/UBUNTU_FFMPEG_DEPENDS" <<'PY'
import pathlib
import re
import subprocess
import sys

root, triplet, version, ubuntu_depends = sys.argv[1:]
root = pathlib.Path(root)
families = ("avcodec", "avdevice", "avfilter", "avformat", "avutil", "swresample", "swscale")
archive_dependencies = pathlib.Path(ubuntu_depends).read_text()
directory = root / "usr/lib" / triplet
provides, conflicts, replaces, shlibs = [], [], [], []
for family in families:
    base = f"lib{family}"
    libraries = [path for path in directory.glob(f"{base}.so.*")
                 if re.fullmatch(rf"{base}\.so\.\d+", path.name)]
    if len(libraries) != 1:
        raise ValueError(f"{base} must supply exactly one major SONAME")
    library = libraries[0]
    new = library.name.rsplit(".", 1)[-1]
    if not library.resolve(strict=True).is_file():
        raise ValueError(f"{library} is missing")
    dynamic = subprocess.check_output(["readelf", "-d", library], text=True)
    if re.findall(r"\(SONAME\).*\[([^\]]+)\]", dynamic) != [library.name]:
        raise ValueError(f"Incorrect SONAME in {library}")
    provides.extend([f"{base}{new} (= {version})", f"{base}-dev (= {version})"])
    conflicts.extend([f"{base}{new}", f"{base}-dev"])
    conflicts.extend(sorted(set(re.findall(rf"\b{base}\d+\b", archive_dependencies)) - {f"{base}{new}"}))
    replaces.extend([f"{base}{new}", f"{base}-dev"])
    shlibs.append(f"{base} {new} ffmpeg (>= {version})")
    pc = library.parent / "pkgconfig" / f"{base}.pc"
    if not pc.is_file():
        raise ValueError(f"Missing development metadata {pc}")
(root / "DEBIAN/shlibs").write_text("\n".join(shlibs) + "\n")
# Only these exact private libraries need local mappings for dpkg-shlibdeps.
for library in sorted((root / "usr/lib" / triplet).glob("librockchip_mpp.so*")):
    if re.fullmatch(r"librockchip_mpp\.so\.\d+", library.name):
        shlibs.append(f"librockchip_mpp {library.name.rsplit('.', 1)[-1]} ffmpeg (>= {version})")
shlibs.append(f"librga 0 ffmpeg (>= {version})")
pathlib.Path("debian/shlibs.local").write_text("\n".join(shlibs) + "\n")
header = [
    "Package: ffmpeg", f"Version: {version}", "Architecture: arm64", "Section: video",
    "Priority: optional", "Maintainer: StableKite <StableKite@users.noreply.github.com>",
    "Provides: " + ", ".join(provides),
    "Conflicts: " + ", ".join(conflicts),
    "Replaces: " + ", ".join(replaces),
    "Description: Rockchip FFmpeg, shared libraries and development headers",
    " FFmpeg with Rockchip MPP/RGA and one system-wide libav ABI.",
]
(root / "DEBIAN/control").write_text("\n".join(header) + "\n")
PY
libs="$stage/usr/lib/$triplet"
# Inspect actual system dependencies rather than declaring them by hand.
dpkg-shlibdeps "-O$out/FFMPEG_SHLIBS" -xffmpeg "-l$libs" "$stage"/usr/bin/ff* \
    "$libs"/libav*.so "$libs"/libsw*.so "$libs"/librockchip_mpp.so "$libs"/librga.so
cat "$out/FFMPEG_SHLIBS"
dependencies=$(sed -n 's/^shlibs:Depends=//p' "$out/FFMPEG_SHLIBS")
[[ -n $dependencies && $dependencies = *libc6* ]]
if grep -Eq '\blib(avcodec|avdevice|avfilter|avformat|avutil|swresample|swscale)[0-9]+\b' <<< "$dependencies"; then
    echo "FFmpeg would depend on another packaged libav provider" >&2
    exit 1
fi
printf 'Depends: libdrm-dev, %s\n' "$dependencies" >>"$stage/DEBIAN/control"
printf '#!/bin/sh\nset -e\nldconfig\n' > "$stage/DEBIAN/postinst"
cp "$stage/DEBIAN/postinst" "$stage/DEBIAN/postrm"
chmod 755 "$stage/DEBIAN/postinst" "$stage/DEBIAN/postrm"
dpkg-deb --root-owner-group --build "$stage" "$out/ffmpeg-rockchip_arm64.deb"
apt-get -y --no-install-recommends install "$out/ffmpeg-rockchip_arm64.deb"
/usr/bin/ffmpeg -version > "$out/FFMPEG"
/usr/bin/ffmpeg -hide_banner -decoders | grep -F rkmpp
/usr/bin/ffmpeg -hide_banner -encoders | grep -F rkmpp
unset PKG_CONFIG_PATH CPATH LIBRARY_PATH
printf '#include <libavutil/hwcontext_rkmpp.h>\n' |
    cc -Werror -fsyntax-only $(pkg-config --cflags libavutil) -x c -
printf '#include <cstddef>\n#include <im2d.h>\n' |
    c++ -Werror -fsyntax-only $(pkg-config --cflags librga rockchip_mpp) -x c++ -
(cd "$out"; sha256sum -- ffmpeg-rockchip_arm64.deb > PROVIDER_SHA256)
