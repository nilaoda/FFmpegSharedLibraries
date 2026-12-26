#!/usr/bin/env bash
set -euo pipefail

# Build a self-contained macOS FFmpeg runtime (arm64 or x64):
# - FFmpeg shared dylibs are packaged
# - libuavs3d is built as a static dependency and linked into FFmpeg
# - unexpected external dylib dependencies are treated as build failures
# 软件编码器由公共依赖脚本构建，并通过显式白名单启用。

FFMPEG_VERSION="${1:?usage: build_ffmpeg_runtime_macos.sh <ffmpeg-version> <gpl|lgpl> [work-root] [osx-arm64|osx-x64] }"
LICENSE_FLAVOR="${2:?usage: build_ffmpeg_runtime_macos.sh <ffmpeg-version> <gpl|lgpl> [work-root] [osx-arm64|osx-x64] }"
WORK_ROOT="${3:-$PWD/.ffmpeg-runtime-build}"
TARGET_ARCH="${4:-}"
if [[ -z "$TARGET_ARCH" ]]; then
  case "$(uname -m)" in
    arm64) TARGET_ARCH=osx-arm64 ;;
    x86_64) TARGET_ARCH=osx-x64 ;;
    *) echo "Cannot detect a supported macOS architecture from '$(uname -m)'; pass osx-arm64 or osx-x64 explicitly" >&2; exit 1 ;;
  esac
fi
case "$TARGET_ARCH" in
  osx-arm64|osx-x64)
    ;;
  *)
    echo "Unsupported macOS target architecture: $TARGET_ARCH" >&2
    exit 1
    ;;
esac
mkdir -p "$WORK_ROOT"
WORK_ROOT="$(cd "$WORK_ROOT" && pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

case "$LICENSE_FLAVOR" in
  gpl|lgpl)
    ;;
  *)
    echo "Unsupported license flavor: $LICENSE_FLAVOR" >&2
    exit 1
    ;;
esac

ARCHIVE_NAME="ffmpeg-$FFMPEG_VERSION.tar.xz"
SOURCE_URL="https://ffmpeg.org/releases/$ARCHIVE_NAME"
UAVS3D_GIT_URL="https://github.com/uavs3/uavs3d.git"
UAVS3D_GIT_REF="0e20d2c291853f196c68922a264bcd8471d75b68"
DAVS2_GIT_URL="https://github.com/xatabhk/davs2-10bit.git"
DAVS2_GIT_REF="21d64c8f8e36af71fc7a488cd6f789c86cdd1200"
SOURCE_ROOT="$WORK_ROOT/src"
SOURCE_ARCHIVE="$SOURCE_ROOT/$ARCHIVE_NAME"
SOURCE_DIR="$SOURCE_ROOT/ffmpeg-$FFMPEG_VERSION"
UAVS3D_SOURCE_DIR="$SOURCE_ROOT/uavs3d"
UAVS3D_BUILD_DIR="$UAVS3D_SOURCE_DIR/build/cmake"
UAVS3D_INSTALL_ROOT="$WORK_ROOT/uavs3d-install"
DAVS2_SOURCE_DIR="$SOURCE_ROOT/davs2"
DAVS2_BUILD_DIR="$DAVS2_SOURCE_DIR/build"
DAVS2_INSTALL_ROOT="$WORK_ROOT/davs2-install"
DAVS2_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0001-enable-10bit-build-and-propagate-frame-packet-position.patch"
DAVS2_COMPAT_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0002-x86-build-avx-codepaths-as-dispatch-only.patch"
DAVS2_COLOR_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0004-export-sequence-display-color-description.patch"
DAVS2_EOF_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0006-preprocess-buffered-bitstream-on-eof.patch"
FFMPEG_RUNTIME_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0001-avs-dra-runtime.patch"
FFMPEG_AV3A_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0002-av3a-demux-probing.patch"
FFMPEG_AV3A_CONTAINER_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0003-av3a-container-remux.patch"
FFMPEG_AV3A_METADATA_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0006-av3a-stream-metadata.patch"
FFMPEG_DAVS2_COLOR_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0004-libdavs2-export-sequence-display-color-metadata.patch"
FFMPEG_DAVS2_RESET_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0008-libdavs2-reset-reference-state-on-seek.patch"
FFMPEG_LIBASS_EMBED_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0005-embed-libass-in-avfilter.patch"
SUBTITLE_INSTALL_ROOT="$WORK_ROOT/subtitle-install"
ENCODER_INSTALL_ROOT="$WORK_ROOT/encoder-install"
HWACCEL_INSTALL_ROOT="$WORK_ROOT/hwaccel-install"
DISC_INSTALL_ROOT="$WORK_ROOT/disc-install"
FFMPEG_DISC_EMBED_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0007-embed-disc-libraries-in-avformat.patch"
INSTALL_ROOT="$WORK_ROOT/install"
PACKAGE_ROOT="$WORK_ROOT/package"
RUNTIME_ROOT="$PACKAGE_ROOT"
ARTIFACT_ROOT="$WORK_ROOT/artifacts"
CPU_COUNT="${BUILD_JOBS:-$(sysctl -n hw.ncpu)}"
PKG_CONFIG_BIN="${PKG_CONFIG_BIN:-pkg-config}"
ENABLE_LIBDAVS2=false

case "$FFMPEG_VERSION" in
  9.0.*) ;;
  *) echo "This patch set targets FFmpeg 9.0.x: $FFMPEG_VERSION" >&2; exit 1 ;;
esac
if [[ ! "$CPU_COUNT" =~ ^[1-9][0-9]*$ ]]; then
  echo "BUILD_JOBS must be a positive integer" >&2
  exit 1
fi
# Keep peak compiler memory bounded; an explicit BUILD_JOBS overrides the cap.
if [[ -z "${BUILD_JOBS:-}" && "$CPU_COUNT" -gt 4 ]]; then
  CPU_COUNT=4
fi

LIBRARY_NAMES=(
  libavutil.61.dylib
  libswresample.7.dylib
  libswscale.10.dylib
  libavcodec.63.dylib
  libavformat.63.dylib
  libavfilter.12.dylib
  libavdevice.63.dylib
)

PACKAGE_NAME="ffmpeg-runtime-$TARGET_ARCH-$LICENSE_FLAVOR-shared-$FFMPEG_VERSION"
ARTIFACT_PATH="$ARTIFACT_ROOT/$PACKAGE_NAME.zip"

mkdir -p "$SOURCE_ROOT" "$INSTALL_ROOT" "$RUNTIME_ROOT" "$ARTIFACT_ROOT"

if [[ ! -f "$SOURCE_ARCHIVE" ]]; then
  curl -fL --retry 3 "$SOURCE_URL" -o "$SOURCE_ARCHIVE"
fi

rm -rf "$SOURCE_DIR"
tar -xf "$SOURCE_ARCHIVE" -C "$SOURCE_ROOT"

# Apply exactly to this extracted tree, even when WORK_ROOT is inside this repository.
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_RUNTIME_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_RUNTIME_PATCH_PATH"
# AV3A 只增加探测和帧头解析，不依赖音频解码 SDK。
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_AV3A_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_AV3A_PATCH_PATH"
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_AV3A_CONTAINER_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_AV3A_CONTAINER_PATCH_PATH"
# AVS2 色彩补丁作用于使用扩展 davs2 头的 GPL 构建。
if [[ "$LICENSE_FLAVOR" == "gpl" ]]; then
  patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_DAVS2_COLOR_PATCH_PATH" >/dev/null
  patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_DAVS2_COLOR_PATCH_PATH"
  patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_DAVS2_RESET_PATCH_PATH" >/dev/null
  patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_DAVS2_RESET_PATCH_PATH"
fi
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_LIBASS_EMBED_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_LIBASS_EMBED_PATCH_PATH"
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_DISC_EMBED_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_DISC_EMBED_PATCH_PATH"
# 声道床和对象分别写入轨道元数据，保留原生总通道数。
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_AV3A_METADATA_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_AV3A_METADATA_PATCH_PATH"

rm -rf "$INSTALL_ROOT" "$PACKAGE_ROOT" "$UAVS3D_INSTALL_ROOT" "$UAVS3D_SOURCE_DIR" "$DAVS2_INSTALL_ROOT" "$DAVS2_SOURCE_DIR"
mkdir -p "$INSTALL_ROOT" "$RUNTIME_ROOT" "$UAVS3D_INSTALL_ROOT"

git init "$UAVS3D_SOURCE_DIR" >/dev/null
git -C "$UAVS3D_SOURCE_DIR" remote add origin "$UAVS3D_GIT_URL"
git -C "$UAVS3D_SOURCE_DIR" fetch --depth 1 origin "$UAVS3D_GIT_REF"
git -C "$UAVS3D_SOURCE_DIR" checkout --detach FETCH_HEAD
# Windows COFF 汇编宏与 CMake ARM64 处理器大小写匹配；ELF/Mach-O 行为不变。
patch -d "$UAVS3D_SOURCE_DIR" -p1 --batch --forward --fuzz=0 \
  <"$REPO_ROOT/patches/uavs3d/0001-arm64-windows-coff-assembly-and-cmake-arch.patch"

cmake -S "$UAVS3D_SOURCE_DIR" \
  -B "$UAVS3D_BUILD_DIR" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_INSTALL_PREFIX="$UAVS3D_INSTALL_ROOT" \
  -DBUILD_SHARED_LIBS=OFF \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DCOMPILE_10BIT=1
cmake --build "$UAVS3D_BUILD_DIR" -j"$CPU_COUNT"
cmake --install "$UAVS3D_BUILD_DIR"

if [[ ! -f "$UAVS3D_INSTALL_ROOT/lib/libuavs3d.a" ]]; then
  echo "Static libuavs3d archive was not produced" >&2
  exit 1
fi

if find "$UAVS3D_INSTALL_ROOT/lib" -maxdepth 1 -name 'libuavs3d*.dylib' | grep -q .; then
  echo "Dynamic libuavs3d artifacts were produced unexpectedly" >&2
  exit 1
fi

if [[ ! -f "$UAVS3D_INSTALL_ROOT/lib/pkgconfig/uavs3d.pc" ]]; then
  mkdir -p "$UAVS3D_INSTALL_ROOT/lib/pkgconfig"
  cat >"$UAVS3D_INSTALL_ROOT/lib/pkgconfig/uavs3d.pc" <<EOF
prefix=$UAVS3D_INSTALL_ROOT
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: uavs3d
Description: AVS3 decoder library
Version: 1.1.41
Libs: -L\${libdir} -luavs3d
Cflags: -I\${includedir}
EOF
fi

if [[ "$LICENSE_FLAVOR" == "gpl" ]]; then
  ENABLE_LIBDAVS2=true

  git init "$DAVS2_SOURCE_DIR" >/dev/null
  git -C "$DAVS2_SOURCE_DIR" remote add origin "$DAVS2_GIT_URL"
  git -C "$DAVS2_SOURCE_DIR" fetch --depth 1 origin "$DAVS2_GIT_REF"
  git -C "$DAVS2_SOURCE_DIR" checkout --detach FETCH_HEAD

  # Apple Silicon NEON primitives; Intel x64 retains the x86 patch set without
  # NEON patches or Apple M1 compiler flags.
  DAVS2_PATCHES=("$DAVS2_PATCH_PATH" "$DAVS2_COMPAT_PATCH_PATH")
  if [[ "$TARGET_ARCH" == "osx-arm64" ]]; then
    for davs2_arm_patch in "$REPO_ROOT"/patches/davs2-10bit/aarch64/*.patch; do
      DAVS2_PATCHES+=("$davs2_arm_patch")
    done
  fi
  DAVS2_PATCHES+=("$DAVS2_COLOR_PATCH_PATH")
  DAVS2_PATCHES+=("$DAVS2_EOF_PATCH_PATH")
  for davs2_patch_path in "${DAVS2_PATCHES[@]}"; do
    if [[ ! -f "$davs2_patch_path" ]]; then
      echo "Missing davs2 patch file: $davs2_patch_path" >&2
      exit 1
    fi

    if ! git -C "$DAVS2_SOURCE_DIR" apply --check "$davs2_patch_path" 2>/dev/null; then
      if ! git -C "$DAVS2_SOURCE_DIR" apply --check --recount --ignore-space-change --ignore-whitespace "$davs2_patch_path" 2>/dev/null; then
        patch -d "$DAVS2_SOURCE_DIR" -p1 --dry-run -l <"$davs2_patch_path" >/dev/null
      fi
    fi

    if ! git -C "$DAVS2_SOURCE_DIR" apply "$davs2_patch_path" 2>/dev/null; then
      if ! git -C "$DAVS2_SOURCE_DIR" apply --recount --ignore-space-change --ignore-whitespace "$davs2_patch_path" 2>/dev/null; then
        patch -d "$DAVS2_SOURCE_DIR" -p1 --forward -l <"$davs2_patch_path"
      fi
    fi
  done

  DAVS2_CONFIGURE_DIR=""
  while IFS= read -r configure_path; do
    DAVS2_CONFIGURE_DIR="$(dirname "$configure_path")"
    break
  done < <(find "$DAVS2_BUILD_DIR" -maxdepth 2 -type f -name configure | sort)

  if [[ -z "$DAVS2_CONFIGURE_DIR" ]]; then
    echo "Could not locate davs2 configure script under $DAVS2_BUILD_DIR" >&2
    exit 1
  fi

  pushd "$DAVS2_CONFIGURE_DIR" >/dev/null
  # 上游 configure 在 Darwin 分支强制 asm="no"；x64 与 arm64 同样走 C 实现，
  # arm64 的 NEON 来自 intrinsics 补丁。Intel 构建不附加 NEON/M1 参数。
  DAVS2_HOST="x86_64-apple-darwin"
  DAVS2_EXTRA_CFLAGS=""
  if [[ "$TARGET_ARCH" == "osx-arm64" ]]; then
    DAVS2_HOST="aarch64-apple-darwin"
    DAVS2_EXTRA_CFLAGS="-mcpu=apple-m1 -fvectorize -fslp-vectorize"
  fi
  if ! CC=clang CXX=clang++ ./configure \
    --host="$DAVS2_HOST" \
    --prefix="$DAVS2_INSTALL_ROOT" \
    --disable-cli \
    --enable-pic \
    --bit-depth=10 \
    --extra-cflags="$DAVS2_EXTRA_CFLAGS"; then
    if [[ -f config.log ]]; then
      echo "===== davs2 config.log (tail 400) =====" >&2
      tail -n 400 config.log >&2
    fi
    exit 1
  fi
  make -j"$CPU_COUNT"
  make install-lib-static
  popd >/dev/null

  DAVS2_PKG_CONFIG_FILE="$DAVS2_INSTALL_ROOT/lib/pkgconfig/davs2.pc"
  mkdir -p "$(dirname "$DAVS2_PKG_CONFIG_FILE")"
  cat >"$DAVS2_PKG_CONFIG_FILE" <<EOF
prefix=$DAVS2_INSTALL_ROOT
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: davs2
Description: AVS2 (IEEE 1857.4) decoder library
Version: 1.6.0
Libs: -L\${libdir} -ldavs2 -lc++ -lpthread
Cflags: -I\${includedir}
EOF

  DAVS2_PKG_VERSION="$(PKG_CONFIG_PATH="$DAVS2_INSTALL_ROOT/lib/pkgconfig" "$PKG_CONFIG_BIN" --modversion davs2 || true)"
  echo "Detected davs2 pkg-config version: ${DAVS2_PKG_VERSION:-unknown}"
  if ! PKG_CONFIG_PATH="$DAVS2_INSTALL_ROOT/lib/pkgconfig" "$PKG_CONFIG_BIN" --exists 'davs2 >= 1.6.0'; then
    echo "davs2 pkg-config version requirement (>= 1.6.0) is not satisfied" >&2
    exit 1
  fi

  if [[ ! -f "$DAVS2_INSTALL_ROOT/lib/libdavs2.a" ]]; then
    echo "Static libdavs2 archive was not produced" >&2
    exit 1
  fi

  if find "$DAVS2_INSTALL_ROOT/lib" -maxdepth 1 -name 'libdavs2*.dylib' | grep -q .; then
    echo "Dynamic libdavs2 artifacts were produced unexpectedly" >&2
    exit 1
  fi
fi

# 将 libass 及字体、排版依赖静态合入 avfilter，并导出字幕公开接口。
PKG_CONFIG_BIN="$PKG_CONFIG_BIN" bash "$SCRIPT_DIR/build_subtitle_runtime.sh" macos "$WORK_ROOT" "$CPU_COUNT"
bash "$SCRIPT_DIR/embed_libass.sh" "$SOURCE_DIR" "$SUBTITLE_INSTALL_ROOT"
PKG_CONFIG_BIN="$PKG_CONFIG_BIN" bash "$SCRIPT_DIR/build_disc_runtime.sh" macos "$LICENSE_FLAVOR" "$WORK_ROOT" "$CPU_COUNT"
bash "$SCRIPT_DIR/embed_discs.sh" "$SOURCE_DIR" "$DISC_INSTALL_ROOT" "$LICENSE_FLAVOR"

PKG_CONFIG_BIN="$PKG_CONFIG_BIN" bash "$SCRIPT_DIR/build_encoder_runtime.sh" macos "$LICENSE_FLAVOR" "$WORK_ROOT" "$CPU_COUNT" "$TARGET_ARCH"
source "$ENCODER_INSTALL_ROOT/ffmpeg-options.sh"
bash "$SCRIPT_DIR/build_hwaccel_runtime.sh" macos "$WORK_ROOT" "$CPU_COUNT" "$TARGET_ARCH"
source "$HWACCEL_INSTALL_ROOT/ffmpeg-options.sh"

PKG_CONFIG_PATH_ENTRIES=("$ENCODER_INSTALL_ROOT/lib/pkgconfig" "$HWACCEL_INSTALL_ROOT/lib/pkgconfig" "$UAVS3D_INSTALL_ROOT/lib/pkgconfig" "$SUBTITLE_INSTALL_ROOT/lib/pkgconfig" "$DISC_INSTALL_ROOT/lib/pkgconfig")
CPPFLAGS_ENTRIES=("-I$ENCODER_INSTALL_ROOT/include" "-I$UAVS3D_INSTALL_ROOT/include")

if [[ "$ENABLE_LIBDAVS2" == true ]]; then
  PKG_CONFIG_PATH_ENTRIES+=("$DAVS2_INSTALL_ROOT/lib/pkgconfig")
  CPPFLAGS_ENTRIES+=("-I$DAVS2_INSTALL_ROOT/include")
fi

export PKG_CONFIG_PATH="$(IFS=:; echo "${PKG_CONFIG_PATH_ENTRIES[*]}")${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export LDFLAGS="-L$ENCODER_INSTALL_ROOT/lib -L$UAVS3D_INSTALL_ROOT/lib${LDFLAGS:+ $LDFLAGS}"
export CPPFLAGS="${CPPFLAGS_ENTRIES[*]}${CPPFLAGS:+ $CPPFLAGS}"

pushd "$SOURCE_DIR" >/dev/null

CONFIGURE_FLAGS=(
  --prefix="$INSTALL_ROOT"
  --arch="$([[ "$TARGET_ARCH" == "osx-arm64" ]] && echo arm64 || echo x86_64)"
  --target-os=darwin
  --cc=clang
  --pkg-config="$PKG_CONFIG_BIN"
  --pkg-config-flags=--static
  --enable-shared
  --enable-pthreads
  --enable-static
  --disable-programs
  --disable-doc
  --disable-debug
  --enable-pic
  --disable-autodetect
  --enable-libass
  --enable-libbluray
  --extra-libs=-lc++
  --enable-filter=ass,subtitles
  --disable-ffplay
  --disable-network
  --disable-indevs
  --disable-outdevs
  --disable-devices
  --enable-videotoolbox
  --enable-audiotoolbox
)
if [[ "$TARGET_ARCH" == "osx-arm64" ]]; then
  CONFIGURE_FLAGS+=(--enable-neon)
fi

if [[ "$LICENSE_FLAVOR" == "gpl" ]]; then
  CONFIGURE_FLAGS+=(--enable-gpl --enable-version3 --enable-libdvdread --enable-libdvdnav)
fi

CONFIGURE_FLAGS+=("${SOFTWARE_ENCODER_FLAGS[@]}" "${HARDWARE_FLAGS[@]}")
CONFIGURE_FLAGS+=(--enable-libuavs3d)
if [[ "$ENABLE_LIBDAVS2" == true ]]; then
  CONFIGURE_FLAGS+=(--enable-libdavs2)
fi

if ! ./configure "${CONFIGURE_FLAGS[@]}"; then
  if [[ -f ffbuild/config.log ]]; then
    echo "===== ffbuild/config.log (tail 400) =====" >&2
    tail -n 400 ffbuild/config.log >&2
  else
    echo "ffbuild/config.log was not generated" >&2
  fi
  exit 1
fi
bash "$SCRIPT_DIR/verify_encoder_config.sh" config_components.h "$SOFTWARE_ENCODERS${HARDWARE_ENCODERS:+,$HARDWARE_ENCODERS}" "$HARDWARE_CONFIG"
make -j"$CPU_COUNT"
make install

popd >/dev/null

for library_name in "${LIBRARY_NAMES[@]}"; do
  source_path="$INSTALL_ROOT/lib/$library_name"
  if [[ ! -f "$source_path" ]]; then
    echo "Missing expected FFmpeg runtime library: $library_name" >&2
    exit 1
  fi

  cp -L "$source_path" "$RUNTIME_ROOT/$library_name"
  chmod u+w "$RUNTIME_ROOT/$library_name"
done

for dylib in "$RUNTIME_ROOT"/*.dylib; do
  dylib_name="$(basename "$dylib")"
  install_name_tool -id "@loader_path/$dylib_name" "$dylib"
done

for dylib in "$RUNTIME_ROOT"/*.dylib; do
  while IFS= read -r dependency; do
    dependency_name="$(basename "$dependency")"
    dependency_local="$RUNTIME_ROOT/$dependency_name"
    if [[ -f "$dependency_local" ]]; then
      install_name_tool -change "$dependency" "@loader_path/$dependency_name" "$dylib"
    fi
  done < <(otool -L "$dylib" | tail -n +2 | awk '{print $1}')
done

# install_name_tool invalidates the compiler's ad-hoc signature on arm64.
for dylib in "$RUNTIME_ROOT"/*.dylib; do
  codesign --force --sign - "$dylib"
done

{
  echo "FFmpeg version: $FFMPEG_VERSION"
  echo "License flavor: $LICENSE_FLAVOR"
  echo "Target architecture: $TARGET_ARCH"
  echo "Blu-ray dependencies (static): libbluray 1.5.0, libudfread 1.2.0"
  if [[ "$LICENSE_FLAVOR" == gpl ]]; then
    echo "DVD dependencies (static): libdvdread 7.1.1, libdvdnav 7.0.0, libdvdcss 1.6.0"
  fi
  echo "Enable libuavs3d: true"
  echo "libuavs3d linkage: static"
  echo "libuavs3d revision: $UAVS3D_GIT_REF"
  if [[ "$TARGET_ARCH" == "osx-arm64" ]]; then
    echo "libuavs3d SIMD: AArch64 NEON"
  fi
  echo "Enable libdavs2: $ENABLE_LIBDAVS2"
  if [[ "$ENABLE_LIBDAVS2" == true ]]; then
    echo "libdavs2 linkage: static"
    echo "libdavs2 revision: $DAVS2_GIT_REF"
    echo "libdavs2 bit depth: 10"
    if [[ "$TARGET_ARCH" == "osx-arm64" ]]; then
      echo "libdavs2 SIMD: AArch64 NEON (Apple M1 baseline)"
    else
      echo "libdavs2 SIMD: none (upstream configure disables assembly on Darwin)"
    fi
    echo "libdavs2 reference management: upstream DPB lifetime rules"
  fi
  cat "$SUBTITLE_INSTALL_ROOT/versions.txt"
  cat "$ENCODER_INSTALL_ROOT/versions.txt" "$HWACCEL_INSTALL_ROOT/versions.txt"
  echo "Built on: $(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  echo
  echo "Configure flags:"
  printf '  %s\n' "${CONFIGURE_FLAGS[@]}"
  echo
  echo "Bundled dylibs:"
  find "$RUNTIME_ROOT" -maxdepth 1 -type f -name '*.dylib' -print | sort
  echo
  echo "Dependency report:"
  for dylib in "$RUNTIME_ROOT"/*.dylib; do
    echo "## $(basename "$dylib")"
    otool -L "$dylib"
    echo
  done
} >"$ARTIFACT_ROOT/$PACKAGE_NAME.manifest.txt"

for dylib in "$RUNTIME_ROOT"/*.dylib; do
  while IFS= read -r dependency; do
    dependency_name="$(basename "$dependency")"
    case "$dependency" in
      @loader_path/*|/usr/lib/*|/System/Library/*)
        ;;
      *)
        echo "Unexpected external dependency in $(basename "$dylib"): $dependency" >&2
        exit 1
        ;;
    esac

    if [[ "$dependency" == @loader_path/* && ! -f "$RUNTIME_ROOT/$dependency_name" ]]; then
      echo "Missing bundled dependency for $(basename "$dylib"): $dependency_name" >&2
      exit 1
    fi
  done < <(otool -L "$dylib" | tail -n +2 | awk '{print $1}')
done

rm -f -- "$ARTIFACT_PATH"
(
  cd "$PACKAGE_ROOT"
  zip -qj "$ARTIFACT_PATH" ./*.dylib
)
echo "Created artifact: $ARTIFACT_PATH"

bash "$SCRIPT_DIR/package_ffmpeg_static.sh" macos "$FFMPEG_VERSION" "$LICENSE_FLAVOR" \
  "$WORK_ROOT" "$INSTALL_ROOT" "$SOURCE_DIR/ffbuild/config.mak" \
  "$ARTIFACT_ROOT/${PACKAGE_NAME/-shared-/-static-}.zip"
