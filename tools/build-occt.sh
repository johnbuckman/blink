#!/bin/bash
# Builds the part of OpenCASCADE (OCCT) that Blink's STEP reader needs, as static
# libraries in .occt/install. Needed once, before build.sh can make blink-step.
# OCCT is LGPL-2.1 with an exception (compatible with Blink's GPL-3).
set -euo pipefail
cd "$(dirname "$0")/.."
TAG="${OCCT_TAG:-V7_9_3}"
ROOT="$PWD/.occt"
mkdir -p "$ROOT"
if [ ! -d "$ROOT/src/.git" ]; then
    git clone --depth 1 --branch "$TAG" https://github.com/Open-Cascade-SAS/OCCT.git "$ROOT/src"
fi
cmake -S "$ROOT/src" -B "$ROOT/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_INSTALL_PREFIX="$ROOT/install" \
    -DBUILD_LIBRARY_TYPE=Static \
    -DBUILD_MODULE_Draw=OFF \
    -DBUILD_MODULE_Visualization=OFF \
    -DBUILD_MODULE_ApplicationFramework=OFF \
    -DBUILD_MODULE_DETools=OFF \
    -DBUILD_DOC_Overview=OFF \
    -DBUILD_SAMPLES_QT=OFF \
    -DUSE_FREETYPE=OFF -DUSE_TK=OFF -DUSE_FREEIMAGE=OFF -DUSE_OPENGL=OFF -DUSE_GLES2=OFF \
    -DUSE_RAPIDJSON=OFF -DUSE_DRACO=OFF -DUSE_TBB=OFF -DUSE_VTK=OFF -DUSE_OPENVR=OFF -DUSE_XLIB=OFF \
    -DCMAKE_CXX_FLAGS="-ffunction-sections -fdata-sections"
cmake --build "$ROOT/build" --parallel "$(sysctl -n hw.ncpu)"
cmake --install "$ROOT/build" > /dev/null
echo "OCCT installed in $ROOT/install"
