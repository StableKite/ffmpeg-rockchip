#!/usr/bin/env python3
"""Verify the Qt, VTK and C++ OpenCV libraries against the packaged provider."""

import argparse
import re
import subprocess
import tempfile
from pathlib import Path

FFMPEG = re.compile(r"lib(?:avcodec|avdevice|avfilter|avformat|avutil|swresample|swscale)\.so\.\d+")
CORE = {"libavcodec", "libavformat", "libavutil", "libswscale"}
TARGETS = {
    "Qt Multimedia": "libffmpegmediaplugin.so",
    "VTK": "libvtkIOFFMPEG-*.so.*",
    "C++ OpenCV": "libopencv_videoio.so.*",
}


def command(*args):
    return subprocess.check_output(args, text=True)


def needed(path):
    dynamic = command("readelf", "-d", str(path))
    return set(re.findall(r"\(NEEDED\).*\[([^\]]+)\]", dynamic))


def verify(packages):
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        artifacts = {}
        for deb in sorted(packages.glob("*.deb")):
            identity = command("dpkg-deb", "-f", deb, "Package").strip()
            if identity in artifacts or identity == "python3-opencv":
                raise ValueError(f"Unexpected package {identity}")
            dest = root / identity
            artifacts[identity] = dest
            subprocess.run(["dpkg-deb", "-x", deb, dest], check=True)
        provider = artifacts["ffmpeg"]
        cli = provider / "usr/bin/ffmpeg"
        libraries = {path.name for path in provider.rglob("*.so.*") if FFMPEG.fullmatch(path.name)}
        cli_dependencies = {name for name in needed(cli) if FFMPEG.fullmatch(name)}
        if not CORE <= {name.partition(".so")[0] for name in cli_dependencies} or not cli_dependencies <= libraries:
            raise ValueError("The provider does not link its own shared libraries")
        for name, pattern in TARGETS.items():
            paths = [path for path in root.rglob(pattern) if path.is_file() and not path.is_symlink()]
            if len(paths) != 1:
                raise ValueError(f"{name} must supply exactly one {pattern}, found {len(paths)}")
            path = paths[0]
            dependency = {item for item in needed(path) if FFMPEG.fullmatch(item)}
            if not any(item.startswith("libavcodec.so.") for item in dependency) or not dependency <= libraries:
                raise ValueError(f"{name} has a missing or foreign libav dependency: {sorted(dependency)}")
            print(f"{name} {path.name} {' '.join(sorted(dependency))}")
        if list(root.rglob("cv2*.so")):
            raise ValueError("The bundle includes another cv2 binding")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packages", type=Path)
    verify(parser.parse_args().packages)
