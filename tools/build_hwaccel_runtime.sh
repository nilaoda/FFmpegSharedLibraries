#!/usr/bin/env bash
set -euo pipefail

# 准备硬件解码与编码需要的头文件和静态归档，并生成 FFmpeg 的配置参数。
# 显卡驱动和系统媒体库都在运行时加载，成品不增加必须存在的外部依赖。

usage="usage: build_hwaccel_runtime.sh <linux|windows|macos> <work-root> <jobs> <arch>"
HW_PLATFORM="${1:?$usage}"
HW_WORK="${2:?$usage}"
HW_JOBS="${3:?$usage}"
HW_ARCH="${4:?$usage}"
case "$HW_PLATFORM:$HW_ARCH" in
  linux:linux-x64|linux:linux-arm64|windows:win64|windows:win-arm64|macos:osx-arm64|macos:osx-x64) ;;
  *) echo "Unsupported hardware codec target: $HW_PLATFORM:$HW_ARCH" >&2; exit 1 ;;
esac

mkdir -p "$HW_WORK"
HW_WORK="$(cd "$HW_WORK" && pwd)"
HW_SOURCE="$HW_WORK/hwaccel-src"
HW_BUILD="$HW_WORK/hwaccel-build"
HW_PREFIX="$HW_WORK/hwaccel-install"
rm -rf "$HW_BUILD" "$HW_PREFIX"
mkdir -p "$HW_SOURCE" "$HW_BUILD" "$HW_PREFIX/include" "$HW_PREFIX/lib/pkgconfig"

# 固定源码和校验值；验证成功后才写入可复用的归档。
hw_source() {
  local name="$1" url="$2" digest="$3" archive="$HW_SOURCE/$1"
  if [[ ! -f "$archive" ]]; then
    curl -fL --retry 3 "$url" -o "$archive.part"
    printf '%s  %s\n' "$digest" "$archive.part" | sha256sum -c -
    mv "$archive.part" "$archive"
  else
    printf '%s  %s\n' "$digest" "$archive" | sha256sum -c -
  fi
  tar -xf "$archive" -C "$HW_BUILD"
}

HARDWARE_FLAGS=("--extra-cflags=-I$HW_PREFIX/include")
HARDWARE_ENCODERS=""
HARDWARE_CONFIG=""
HARDWARE_VERSIONS=()

# 12.1 版接口要求 531.61（Windows）或 530.41.03（Linux）以上的驱动，更新的版本会抬高要求。
add_nvidia() {
  hw_source nv-codec-headers-12.1.14.1.tar.gz \
    https://codeload.github.com/FFmpeg/nv-codec-headers/tar.gz/refs/tags/n12.1.14.1 \
    f40c8a27417eb2688412da32985e382e811196311c4d103d1fcaafad2876cfc1
  make -C "$HW_BUILD/nv-codec-headers-n12.1.14.1" PREFIX="$HW_PREFIX" install
  HARDWARE_FLAGS+=(--enable-ffnvcodec --enable-nvdec --enable-nvenc)
  HARDWARE_ENCODERS+=",h264_nvenc,hevc_nvenc,av1_nvenc"
  HARDWARE_CONFIG+=",NVENC,NVDEC,H264_NVDEC_HWACCEL,HEVC_NVDEC_HWACCEL,MPEG2_NVDEC_HWACCEL,VC1_NVDEC_HWACCEL,AV1_NVDEC_HWACCEL"
  HARDWARE_VERSIONS+=("NVIDIA codec headers: 12.1.14.1 (driver loaded at runtime)")
}

add_amf() {
  hw_source AMF-headers-1.5.3.tar.gz \
    https://github.com/GPUOpen-LibrariesAndSDKs/AMF/releases/download/v1.5.3/AMF-headers-v1.5.3.tar.gz \
    0f521ad98041f8001147cded4a660127f18b1c27a801a5cd691bda1fa48381be
  cp -R "$HW_BUILD/amf-headers-v1.5.3/AMF" "$HW_PREFIX/include/"
  # 解码统一走 D3D11VA，不注册按名称才能选中的厂商解码器。
  HARDWARE_FLAGS+=(--enable-amf "--disable-decoder=*_amf")
  HARDWARE_ENCODERS+=",h264_amf,hevc_amf,av1_amf"
  HARDWARE_CONFIG+=",AMF"
  HARDWARE_VERSIONS+=("AMD AMF headers: 1.5.3 (driver loaded at runtime)")
}

add_qsv() {
  hw_source libvpl-2.18.0.tar.gz https://codeload.github.com/intel/libvpl/tar.gz/refs/tags/v2.18.0 \
    94c7cec85c81564f5d3c2f0226dfd74c72cdcc35ab881a4b143d27ec6c2028be
  cmake -S "$HW_BUILD/libvpl-2.18.0" -B "$HW_BUILD/vpl" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$HW_PREFIX" -DCMAKE_INSTALL_LIBDIR=lib -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTS=OFF -DBUILD_EXAMPLES=OFF -DINSTALL_EXAMPLES=OFF
  cmake --build "$HW_BUILD/vpl" -j "$HW_JOBS"
  cmake --install "$HW_BUILD/vpl"
  HARDWARE_FLAGS+=(--enable-libvpl "--disable-decoder=*_qsv")
  HARDWARE_ENCODERS+=",h264_qsv,hevc_qsv,av1_qsv"
  HARDWARE_CONFIG+=",LIBVPL"
  HARDWARE_VERSIONS+=("Intel libvpl: 2.18.0 (static dispatcher, driver loaded at runtime)")
}

add_mediafoundation() {
  HARDWARE_FLAGS+=(--enable-mediafoundation)
  HARDWARE_ENCODERS+=",h264_mf,hevc_mf,av1_mf"
  HARDWARE_CONFIG+=",MEDIAFOUNDATION"
  HARDWARE_VERSIONS+=("Media Foundation: system headers (loaded at runtime)")
}

# 直接链接 libva 会让没有安装它的系统无法启动程序。这里用系统库的符号表生成转发归档，
# 首次调用时才加载真正的库；头文件与构建系统的库版本一致，不引用更新版本才有的函数。
add_vaapi() {
  local multiarch library name version
  hw_source implib-a3e167cf978a5b8a38ec0f710d8c4331e8dcdd9a.tar.gz \
    https://codeload.github.com/yugr/Implib.so/tar.gz/a3e167cf978a5b8a38ec0f710d8c4331e8dcdd9a \
    c4fdcae8a6a7db45eb636e5b862be3da914e666d66a803944aedbeeefe0c70aa
  multiarch="$(gcc -print-multiarch)"
  for library in "libdrm libdrm.so.2" "libva libva.so.2" "libva-drm libva-drm.so.2"; do
    read -r name library <<< "$library"
    version="$(pkg-config --modversion "$name")"
    python3 "$HW_BUILD/Implib.so-a3e167cf978a5b8a38ec0f710d8c4331e8dcdd9a/implib-gen.py" --quiet \
      --target "$multiarch" --library-load-name "$library" --outdir "$HW_BUILD" "/usr/lib/$multiarch/$library"
    gcc -O2 -fPIC -c "$HW_BUILD/$library.init.c" -o "$HW_BUILD/$name.init.o"
    gcc -O2 -fPIC -c "$HW_BUILD/$library.tramp.S" -o "$HW_BUILD/$name.tramp.o"
    ar rcs "$HW_PREFIX/lib/$name.a" "$HW_BUILD/$name.init.o" "$HW_BUILD/$name.tramp.o"
    cat > "$HW_PREFIX/lib/pkgconfig/$name.pc" <<PC
prefix=$HW_PREFIX
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: $name
Description: Runtime-loaded $name
Version: $version
Libs: -L\${libdir} -l${name#lib} -ldl
Cflags: -I\${includedir} -I\${includedir}/libdrm
PC
    HARDWARE_VERSIONS+=("$name: $version (loaded on first use)")
  done
  cp -R /usr/include/va /usr/include/libdrm /usr/include/xf86drm.h /usr/include/xf86drmMode.h "$HW_PREFIX/include/"
  HARDWARE_FLAGS+=(--enable-libdrm --enable-vaapi)
  HARDWARE_ENCODERS+=",h264_vaapi,hevc_vaapi,av1_vaapi"
  HARDWARE_CONFIG+=",VAAPI,LIBDRM,H264_VAAPI_HWACCEL,HEVC_VAAPI_HWACCEL,MPEG2_VAAPI_HWACCEL,VC1_VAAPI_HWACCEL,AV1_VAAPI_HWACCEL"
}

case "$HW_ARCH" in
  linux-*) add_nvidia; add_vaapi ;;
  win64) add_nvidia; add_amf; add_qsv; add_mediafoundation ;;
  win-arm64) add_mediafoundation ;;
  osx-*)
    HARDWARE_ENCODERS+=",h264_videotoolbox,hevc_videotoolbox,prores_videotoolbox"
    HARDWARE_VERSIONS+=("VideoToolbox: system framework")
    ;;
esac
HARDWARE_ENCODERS="${HARDWARE_ENCODERS#,}"
HARDWARE_CONFIG="${HARDWARE_CONFIG#,}"
HARDWARE_FLAGS+=("--enable-encoder=$HARDWARE_ENCODERS")

if find "$HW_PREFIX" -type f \( -name '*.dll' -o -name '*.dylib' -o -name '*.so*' \) | grep -q .; then
  echo "Unexpected shared hardware codec dependency" >&2
  exit 1
fi
{
  printf 'HARDWARE_ENCODERS=%q\n' "$HARDWARE_ENCODERS"
  printf 'HARDWARE_CONFIG=%q\n' "$HARDWARE_CONFIG"
  printf 'HARDWARE_FLAGS=('
  printf ' %q' "${HARDWARE_FLAGS[@]}"
  printf ' )\n'
} > "$HW_PREFIX/ffmpeg-options.sh"
{
  echo "Hardware encoders: $HARDWARE_ENCODERS"
  printf '%s\n' "${HARDWARE_VERSIONS[@]}"
} > "$HW_PREFIX/versions.txt"
