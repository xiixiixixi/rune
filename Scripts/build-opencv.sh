#!/bin/zsh
# 重新生成 CaptureKit/Vendor/OpenCV.xcframework（飞书同款的长截图拼接内核）。
#
# 只编用得到的 4 个模块（core / imgproc / features2d / flann），静态库、双架构，
# 关掉所有第三方依赖和 OpenCL / TBB / 线程池，矩阵运算走系统自带的 Accelerate，
# 压缩走系统自带的 zlib，产物只依赖 Accelerate、zlib 与 libc++。日常开发不需要跑它——
# 仓库里已经带着生成好的 xcframework；只有升级 OpenCV 版本或改编译选项时才用。
#
# 用法：Scripts/build-opencv.sh            （约 3 分钟，产物写回仓库）
# 依赖：cmake、ninja、Xcode 命令行工具
set -euo pipefail

VERSION=4.14.0
# 官方发布包的 SHA-256（github.com/opencv/opencv 的 tag 归档），升级版本时同步更新。
SHA256=ee8fb9b30eb60850431b4656447080e3737b56e45719c92b67f245950609f86e
ROOT=${0:A:h:h}
WORK=${TMPDIR:-/tmp}/rune-opencv
DL=$WORK/dl
SRC=$WORK/src
mkdir -p "$DL" "$SRC"

ARCHIVE=$DL/opencv-$VERSION.tar.gz
if [[ ! -f $ARCHIVE ]]; then
  curl -fL -o "$ARCHIVE" "https://github.com/opencv/opencv/archive/refs/tags/$VERSION.tar.gz"
fi
print -r -- "$SHA256  $ARCHIVE" | shasum -a 256 -c - >/dev/null

if [[ ! -d $SRC/opencv-$VERSION ]]; then
  tar -xzf "$ARCHIVE" -C "$SRC"
fi

for ARCH in arm64 x86_64; do
  BUILD=$WORK/build/$ARCH
  INSTALL=$WORK/install/$ARCH
  cmake -S "$SRC/opencv-$VERSION" -B "$BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=$ARCH \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_INSTALL_PREFIX=$INSTALL \
    -DBUILD_LIST=core,imgproc,features2d,flann \
    -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTS=OFF -DBUILD_PERF_TESTS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_opencv_apps=OFF \
    -DBUILD_JAVA=OFF -DBUILD_OBJC=OFF -DBUILD_DOCS=OFF -DBUILD_JAVA_BINDINGS=OFF \
    -DWITH_KLEIDICV=OFF \
    -DWITH_OPENCL=OFF -DWITH_TBB=OFF -DWITH_OPENMP=OFF -DWITH_ITT=OFF -DWITH_IPP=OFF \
    -DWITH_1394=OFF -DWITH_LIBV4L=OFF -DWITH_V4L=OFF -DWITH_GSTREAMER=OFF -DWITH_FFMPEG=OFF \
    -DWITH_AVFOUNDATION=OFF -DWITH_QT=OFF -DWITH_CUDA=OFF -DWITH_EIGEN=OFF -DWITH_OPENEXR=OFF \
    -DWITH_OPENNI=OFF -DWITH_OPENNI2=OFF -DWITH_XIMEA=OFF -DWITH_UEYE=OFF -DWITH_DC1394=OFF \
    -DBUILD_ZLIB=OFF \
    -DWITH_JPEG=OFF -DWITH_PNG=OFF -DWITH_WEBP=OFF -DWITH_TIFF=OFF -DWITH_JASPER=OFF \
    -DWITH_OPENJPEG=OFF \
    -DOPENCV_ENABLE_NONFREE=OFF -DOPENCV_GENERATE_PKGCONFIG=ON > "$WORK/config-$ARCH.log" 2>&1
  ninja -C "$BUILD" > "$WORK/build-$ARCH.log" 2>&1
  cmake --install "$BUILD" > "$WORK/install-$ARCH.log" 2>&1
  # 4 个模块的静态库合成一个，链接时只写一个名字。arm64 上 imgproc 还依赖 OpenCV 自带的
  # NEON 加速库 libtegra_hal.a（carotene），必须一起合进去，否则链接时缺符号。
  EXTRA=()
  [[ -f $BUILD/3rdparty/lib/libtegra_hal.a ]] && EXTRA+=("$BUILD/3rdparty/lib/libtegra_hal.a")
  libtool -static -o "$WORK/libOpenCV-$ARCH.a" \
    "$BUILD"/lib/libopencv_core.a "$BUILD"/lib/libopencv_imgproc.a \
    "$BUILD"/lib/libopencv_features2d.a "$BUILD"/lib/libopencv_flann.a \
    "${EXTRA[@]}" 2> "$WORK/libtool-$ARCH.log"
done

UNIVERSAL=$WORK/universal
rm -rf "$UNIVERSAL"
mkdir -p "$UNIVERSAL/Headers"
lipo -create "$WORK/libOpenCV-arm64.a" "$WORK/libOpenCV-x86_64.a" -output "$UNIVERSAL/libOpenCV.a"
# 头文件直接放在 Headers/opencv2 下，使用方写 #include <opencv2/core.hpp> 即可。
cp -R "$WORK/install/arm64/include/opencv4/opencv2" "$UNIVERSAL/Headers/"

OUTPUT=$ROOT/CaptureKit/Vendor/OpenCV.xcframework
rm -rf "$OUTPUT"
xcodebuild -create-xcframework \
  -library "$UNIVERSAL/libOpenCV.a" -headers "$UNIVERSAL/Headers" \
  -output "$OUTPUT" > "$WORK/xcframework.log" 2>&1
print -r -- "OpenCV $VERSION xcframework written to $OUTPUT"
