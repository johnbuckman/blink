#!/bin/bash
# Builds `blink render` for Linux x86_64 on this Mac, as static executables that run on any
# Linux (glibc 2.23 and up, no libraries needed), and packs them with their resources:
#
#   tools/linux/build.sh          blink + blink-step -> dist/blink-linux-x86_64.tar.gz
#   tools/linux/build.sh occt     first build OpenCASCADE for Linux (once, ~20 min)
#
# Uses Docker (the official swift:6.4.2 image plus cmake, see Dockerfile) and the Swift
# Static Linux SDK (musl), installed once with:
#   swift sdk install https://download.swift.org/swift-6.4.2-release/static-sdk/swift-6.4.2-RELEASE/swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz \
#       --checksum 3786b179936d9cc9e266dd506bd1654176358d7b25288e243359f4d17cc4dc5a
# (Xcode's own Swift can't use that SDK, hence the container.)
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO="$PWD"
SDKS="$HOME/Library/org.swift.swiftpm/swift-sdks"
SDKNAME=swift-6.4.2-RELEASE_static-linux-0.1.0
[ -d "$SDKS/$SDKNAME.artifactbundle" ] || { echo "Install the Swift Static Linux SDK first (see the top of $0)" >&2; exit 1; }
IMAGE=blink-linux-builder
docker image inspect $IMAGE >/dev/null 2>&1 || docker build -t $IMAGE tools/linux
SDK_IN=/root/.swiftpm/swift-sdks/$SDKNAME.artifactbundle/$SDKNAME/swift-linux-musl/musl-1.2.5.sdk/x86_64
run() { docker run --rm -v "$SDKS":/root/.swiftpm/swift-sdks:ro -v "$REPO":/src -w /src -e BLINK_SDK="$SDK_IN" $IMAGE bash -c "$1"; }

if [ "${1:-}" = occt ]; then
    [ -d .occt/src ] || git clone --depth 1 --branch "${OCCT_TAG:-V7_9_3}" https://github.com/Open-Cascade-SAS/OCCT.git .occt/src
    run 'set -e
        cmake -G Ninja -S .occt/src -B .occt/linux-build -DCMAKE_TOOLCHAIN_FILE=/src/tools/linux/musl-x86_64.cmake \
          -DCMAKE_BUILD_TYPE=Release -DBUILD_LIBRARY_TYPE=Static \
          -DBUILD_MODULE_Draw=OFF -DBUILD_MODULE_Visualization=OFF -DBUILD_MODULE_ApplicationFramework=OFF \
          -DBUILD_MODULE_DETools=OFF -DBUILD_DOC_Overview=OFF -DBUILD_SAMPLES_QT=OFF \
          -DUSE_FREETYPE=OFF -DUSE_TK=OFF -DUSE_FREEIMAGE=OFF -DUSE_OPENGL=OFF -DUSE_GLES2=OFF -DUSE_RAPIDJSON=OFF \
          -DUSE_DRACO=OFF -DUSE_TBB=OFF -DUSE_VTK=OFF -DUSE_OPENVR=OFF -DUSE_XLIB=OFF -DUSE_D3D=OFF > /dev/null
        # Only the STEP reader and the mesher, and what they need (about half of OCCT).
        cmake --build .occt/linux-build --parallel $(nproc) --target TKDESTEP TKMesh
        echo "OCCT for Linux built in .occt/linux-build"'
    exit 0
fi

echo "== blink (static, x86_64 Linux) =="
run 'set -o pipefail
     swift build -c release --swift-sdk x86_64-swift-linux-musl --product blink-linux --scratch-path /src/.build-linux \
        -Xlinker -s 2>&1 | { grep -vE "^\[|Compiling|Write|Linking|Building" || true; } || exit 1
     f=$(find /src/.build-linux -type f -name blink-linux -perm -u+x | head -1); cp "$f" /src/.build-linux/blink && file /src/.build-linux/blink'

OCLIB=$(ls -d .occt/linux-build/lin64/*/lib 2>/dev/null | head -1)
if [ -n "$OCLIB" ] && ls "$OCLIB"/libTKDESTEP.a >/dev/null 2>&1; then
    echo "== blink-step (STEP reader, OpenCASCADE) =="
    run "set -e; OL=/src/$OCLIB; OI=/src/.occt/linux-build/include/opencascade
        clang++ --target=x86_64-unknown-linux-musl --sysroot=\$BLINK_SDK -resource-dir \$BLINK_SDK/usr/lib/swift/clang \
          -std=c++17 -O2 -stdlib=libc++ -I\$OI tools/blink-step.cpp \
          -Wl,--start-group \$OL/libTK*.a -Wl,--end-group \
          -static -fuse-ld=lld -rtlib=compiler-rt -unwindlib=libunwind -lc++abi -Wl,--gc-sections -s -o /src/.build-linux/blink-step
        file /src/.build-linux/blink-step"
else
    echo "(no OpenCASCADE for Linux in .occt/linux-build: run '$0 occt' once for STEP files)"
fi

echo "== Packing =="
D=dist/blink-linux-x86_64
rm -rf "$D" && mkdir -p "$D/bin" "$D/share/blink"
cp .build-linux/blink "$D/bin/"
[ -f .build-linux/blink-step ] && cp .build-linux/blink-step "$D/bin/"
cp Resources/*.hdr "$D/share/blink/"
cp -R Resources/linux/fonts "$D/share/blink/"
cp Resources/CREDITS.md LICENSE "$D/"
cp tools/linux/README.md "$D/"
COPYFILE_DISABLE=1 tar --no-xattrs -czf dist/blink-linux-x86_64.tar.gz -C dist blink-linux-x86_64
ls -la dist/blink-linux-x86_64.tar.gz "$D/bin"
