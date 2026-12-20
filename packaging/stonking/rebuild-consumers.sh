#!/usr/bin/env bash
set -euo pipefail

out=$(realpath "$1")
script_dir=$(dirname "$(realpath "$0")")
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

export DEB_BUILD_OPTIONS="parallel=$(nproc) nocheck"
export DEB_BUILD_PROFILES=nocheck
export LC_ALL=C.UTF-8
export DEBIAN_FRONTEND=noninteractive
unset LD_LIBRARY_PATH PKG_CONFIG_PATH PKG_CONFIG_LIBDIR CPATH LIBRARY_PATH

(cd "$out"; sha256sum --strict -c PROVIDER_SHA256)
sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources
apt-get update
apt-get install -y --no-install-recommends build-essential debhelper devscripts \
    ca-certificates pkgconf python3 "$out/ffmpeg-rockchip_arm64.deb"
apt-mark hold ffmpeg

mkdir "$out/debs"
cp "$out/ffmpeg-rockchip_arm64.deb" "$out/debs/"
for source in qt6-multimedia vtk9 opencv; do
    workdir="$work/$source"
    mkdir "$workdir"
    cd "$workdir"
    apt-get source --download-only "$source"
    dsc=(*.dsc)
    [[ ${#dsc[@]} = 1 ]]
    dpkg-source -x "${dsc[0]}" source
    cd source
    previous=$(dpkg-parsechangelog --show-field Version)
    printf '%s %s\n' "$source" "$previous" >> "$out/SOURCES"
    export DEBFULLNAME=StableKite
    export DEBEMAIL=StableKite@users.noreply.github.com
    dch --force-distribution --distribution stonking --newversion "${previous}+stablekite1" \
        'Rebuild against the system Rockchip FFmpeg 9 ABI.'
    apt-get build-dep -y --arch-only -P nocheck --no-install-recommends .
    for lib in libavcodec libavformat libavutil libswscale; do
        dpkg-query -S "$(pkg-config --path "$lib")" | grep -Eq '^ffmpeg(:arm64)?: '
    done
    dpkg-buildpackage -B -us -uc >"$out/$source.build.log" 2>&1 || {
        tail -n 160 "$out/$source.build.log" >&2
        exit 1
    }

    # Keep the distribution package ABI and omit the extra system cv2 module.
    stage=()
    for deb in ../*.deb; do
        package=$(dpkg-deb -f "$deb" Package)
        case "$package" in
            *-dbgsym|python3-opencv) continue ;;
        esac
        stage+=("$(realpath "$deb")")
        cp "$deb" "$out/debs/"
    done
    if [[ $source = vtk9 ]]; then
        # Stonking OpenCV's Build-Depends includes libvtk9-dev.
        apt-get install -y --no-install-recommends "${stage[@]}"
    fi
    cd "$work"
    rm -rf -- "$workdir"
done

python3 "$script_dir/verify.py" "$out/debs" | tee "$out/LINKAGE"
apt-get -s --no-install-recommends install "$out"/debs/*.deb | tee "$out/INSTALL_PLAN"
if grep -Eq '^Inst (lib(avcodec|avdevice|avfilter|avformat|avutil|swresample|swscale)[0-9]+|python3-opencv)([ :]|$)' "$out/INSTALL_PLAN"; then
    echo 'APT would reinstall a retired media package' >&2
    exit 1
fi
apt-get -y --no-install-recommends install "$out"/debs/*.deb >"$out/install.log" 2>&1
ldconfig -p | grep -E 'lib(avcodec|avdevice|avfilter|avformat|avutil|swresample|swscale)\.so' | tee "$out/INSTALLED_LIBS"
while read -r library _ _ path; do
    dpkg-query -S "$(realpath -e "$path")" | grep -Eq '^ffmpeg(:arm64)?: '
done < "$out/INSTALLED_LIBS"
(cd "$out/debs"; sha256sum -- *.deb > SHA256SUMS)
