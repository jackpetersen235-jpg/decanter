#!/bin/bash
# Rebuild Assets/VideoSupport/ — the part of GStreamer that Wine needs to play the movies in games.
#
# Wine hands every movie (.wmv, .mp4, .avi, .mpg …) to GStreamer. Decanter's engine has the bridge
# (winegstreamer.so) but not GStreamer itself, so a game that opens with a movie sat on a black
# window forever (Resident Evil HD Remaster, 2026-12-31). The official package fixes that but is
# 738 MB installed and needs an administrator; the plugins below and the libraries they load are
# about 45 MB, x86_64 only because Wine runs under Rosetta.
#
#   bash Scripts/build-video-support.sh                   # from the installed framework
#   bash Scripts/build-video-support.sh <package.pkg>     # from the official package, not installed
#
# The package: https://gstreamer.freedesktop.org/data/pkg/osx/<version>/ — unsigned, so its SHA-256
# is checked against PKG_SHA256 below. Update VERSION and PKG_SHA256 together.
set -euo pipefail

VERSION="1.28.10"
PKG_SHA256="aefcfc170d13fdefc88823bfd0705da5e6cf7d9e99fd4c6f97145777aa3a67b9"
# Bump when the plugin list or layout changes without a new GStreamer: installed copies are
# replaced when VERSION.txt differs (see VideoSupport.swift).
REVISION="1"

# What Wine's bridge asks for by name, then the containers and formats games ship movies in.
PLUGINS=(coreelements typefindfunctions playback audioconvert audioresample videoconvertscale
         videofilter deinterlace
         asf avi isomp4 matroska mpegpsdemux mpegtsdemux flv ogg wavparse id3demux
         audioparsers videoparsersbad libav vorbis theora opus)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Assets/VideoSupport"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if [ $# -gt 0 ]; then
  actual="$(shasum -a 256 "$1" | cut -d' ' -f1)"
  [ "$actual" = "$PKG_SHA256" ] || { echo "✗ $1 is not the pinned $VERSION package ($actual)" >&2; exit 1; }
  echo "▸ Unpacking $(basename "$1")"
  pkgutil --expand-full "$1" "$WORK/pkg"
  SRC="$WORK/src"
  # The package is split into component packages; lay their folders over each other.
  for part in lib bin; do
    mkdir -p "$SRC/$part"
    find "$WORK/pkg" -type d -path "*Versions/1.0/$part" -prune -print0 |
      while IFS= read -r -d '' dir; do cp -R "$dir/." "$SRC/$part/"; done
  done
else
  SRC="/Library/Frameworks/GStreamer.framework/Versions/1.0"
  got="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SRC/Resources/Info.plist" 2>/dev/null || true)"
  case "$got" in "$VERSION"*) ;; *) echo "✗ installed GStreamer is '${got:-missing}', expected $VERSION" >&2; exit 1 ;; esac
fi

STAGE="$WORK/gstreamer"; mkdir -p "$STAGE/gstreamer-1.0" "$STAGE/licenses"
deps() { otool -arch x86_64 -L "$1" | sed 1d | awk '$1 ~ /^@rpath\// {sub("@rpath/","",$1); print $1}'; }
# Every reference out of the bundle must be to macOS itself, or it won't load on another Mac.
foreign() { otool -arch x86_64 -L "$1" | sed 1d | awk '{print $1}' | grep -v -E '^(@rpath/|/usr/lib/|/System/)' || true; }
take() {  # take <source file> <destination folder>: x86_64 slice only, then what it links to
  local dst="$2/$(basename "$1")" dep
  [ -e "$dst" ] && return 0
  [ -f "$1" ] || { echo "✗ missing $1" >&2; exit 1; }
  if lipo -archs "$1" | grep -q ' '; then lipo -thin x86_64 "$1" -output "$dst"; else cp "$1" "$dst"; fi
  chmod 644 "$dst"
  [ -z "$(foreign "$dst")" ] || { echo "✗ $(basename "$dst") needs $(foreign "$dst")" >&2; exit 1; }
  for dep in $(deps "$dst"); do
    [ "$dep" = "$(basename "$dst")" ] || take "$SRC/lib/$dep" "$STAGE"
  done
}
for p in "${PLUGINS[@]}"; do take "$SRC/lib/gstreamer-1.0/libgst$p.dylib" "$STAGE/gstreamer-1.0"; done

# GStreamer's own checker: VideoSupport.swift runs it once after installing, to prove the decoders
# load on that Mac and to do the slow first-time work (Rosetta translating them) before any game.
take "$SRC/bin/gst-inspect-1.0" "$STAGE"
chmod 755 "$STAGE/gst-inspect-1.0"

# Refuse a GPL-only or non-free FFmpeg: the notices say LGPL.
for lib in "$STAGE"/libav*.dylib "$STAGE"/libsw*.dylib; do
  [ "$(strings -a "$lib" | grep -c 'license: LGPL')" -gt 0 ] || { echo "✗ $(basename "$lib") is not an LGPL build" >&2; exit 1; }
done

# The libraries sit beside each other here, not in ../lib. Changing a load command breaks the
# signature, and macOS kills a process that loads a library with a broken one, so sign again.
for lib in "$STAGE"/*.dylib "$STAGE/gst-inspect-1.0"; do install_name_tool -add_rpath @loader_path "$lib" 2>/dev/null; done
codesign --force --sign - "$STAGE/gst-inspect-1.0" "$STAGE"/*.dylib "$STAGE"/gstreamer-1.0/*.dylib 2>/dev/null

echo "GStreamer $VERSION, x86_64, Decanter revision $REVISION" > "$STAGE/VERSION.txt"
cp "$OUT/licenses/"* "$STAGE/licenses/"

mkdir -p "$OUT"
rm -f "$OUT/gstreamer.tar.xz"
( cd "$WORK" && COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname '' --gname '' \
    --options 'xz:compression-level=6,xz:threads=0' -cJf "$OUT/gstreamer.tar.xz" gstreamer )
cp "$STAGE/VERSION.txt" "$OUT/VERSION.txt"
echo "▸ $(find "$STAGE" -name '*.dylib' | wc -l | tr -d ' ') files, $(du -sh "$STAGE" | cut -f1 | tr -d ' ') unpacked, $(du -h "$OUT/gstreamer.tar.xz" | cut -f1 | tr -d ' ') packed → $OUT"
