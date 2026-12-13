#!/bin/bash
# 有 Mac 时本地编译：./build.sh
set -e

SDK=$(xcrun --sdk iphoneos --show-sdk-path)

xcrun --sdk iphoneos clang \
  -arch arm64 -arch arm64e \
  -miphoneos-version-min=14.0 \
  -isysroot "$SDK" \
  -dynamiclib -fobjc-arc -O2 \
  -framework UIKit -framework Foundation \
  Snatch.m -o EleSnatch.dylib

file EleSnatch.dylib
lipo -info EleSnatch.dylib
echo "built: $(pwd)/EleSnatch.dylib"
