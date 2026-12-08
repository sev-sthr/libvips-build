ARG DEBIAN_IMAGE=debian:13-slim

FROM ${DEBIAN_IMAGE} AS builder

# LD_LIBRARY_PATH ensures auditwheel's lddtree (which ignores /etc/ld.so.cache)
# prefers /usr/local/lib (e.g., zlib-ng) over /lib/x86_64-linux-gnu.
ENV PKG_CONFIG_PATH=/usr/local/lib/pkgconfig \
    LD_LIBRARY_PATH=/usr/local/lib \
    CMAKE_GENERATOR=Ninja \
    CMAKE_PREFIX_PATH=/usr/local

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    rm -f /etc/apt/apt.conf.d/docker-clean \
    && echo 'Binary::apt::APT::Keep-Downloaded-Packages "true";' > /etc/apt/apt.conf.d/keep-cache \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y \
      ca-certificates \
      clang \
      cmake \
      curl \
      git \
      libaom-dev \
      libdav1d-dev \
      libexif-dev \
      libexpat1-dev \
      libglib2.0-dev \
      libhwy-dev \
      liblcms2-dev \
      libspng-dev \
      libwebp-dev \
      lld \
      llvm \
      meson \
      ninja-build \
      pkg-config

RUN printf '%s\n' \
  'set(CMAKE_BUILD_TYPE Release CACHE STRING "")' \
  'set(CMAKE_INSTALL_PREFIX /usr/local CACHE PATH "")' \
  'set(CMAKE_INSTALL_LIBDIR lib CACHE STRING "")' \
  'set(CMAKE_C_COMPILER /usr/bin/clang)' \
  'set(CMAKE_CXX_COMPILER /usr/bin/clang++)' \
  'set(CMAKE_AR /usr/bin/llvm-ar)' \
  'set(CMAKE_NM /usr/bin/llvm-nm)' \
  'set(CMAKE_RANLIB /usr/bin/llvm-ranlib)' \
  'set(CMAKE_C_FLAGS_INIT "-march=x86-64-v3 -O3 -flto=thin -ffunction-sections -fdata-sections")' \
  'set(CMAKE_CXX_FLAGS_INIT "-march=x86-64-v3 -O3 -flto=thin -ffunction-sections -fdata-sections")' \
  'set(CMAKE_EXE_LINKER_FLAGS_INIT "-flto=thin -fuse-ld=lld -Wl,--as-needed -Wl,--gc-sections")' \
  'set(CMAKE_SHARED_LINKER_FLAGS_INIT "-flto=thin -fuse-ld=lld -Wl,--as-needed -Wl,--gc-sections")' \
  > /tmp/toolchain.cmake

WORKDIR /tmp

ARG ZLIB_NG_VERSION=2.3.3

# Drop-in zlib-compatible build (libz.so.1) with AVX2/AVX-512 SIMD for faster
# PNG (libspng) and compressed metadata processing.
RUN mkdir -p /tmp/zlib-ng \
  && curl -fsSL --retry 3 --retry-max-time 30 \
    "https://github.com/zlib-ng/zlib-ng/archive/refs/tags/${ZLIB_NG_VERSION}.tar.gz" \
    | tar -xz --strip-components=1 -C /tmp/zlib-ng \
  && cmake -S /tmp/zlib-ng -B /tmp/zlib-ng/build --toolchain /tmp/toolchain.cmake \
    -DBUILD_SHARED_LIBS=ON \
    -DBUILD_TESTING=OFF \
    -DZLIB_COMPAT=ON \
  && cmake --build /tmp/zlib-ng/build -j "$(nproc)" \
  && cmake --install /tmp/zlib-ng/build --strip \
  && ldconfig /usr/local/lib \
  && rm -rf /tmp/zlib-ng

ARG LIBDE265_VERSION=1.1.3

# Built from source for 10-bit/HDR HEIC fixes (added in >=1.0.16; Debian 13
# ships 1.0.15) plus AVX2/AVX-512 HEVC decoding kernels. ENABLE_DECODER=OFF
# skips only the standalone dec265 CLI binary; libde265.so is always built.
RUN mkdir -p /tmp/libde265 \
  && curl -fsSL --retry 3 --retry-max-time 30 \
    "https://github.com/strukturag/libde265/releases/download/v${LIBDE265_VERSION}/libde265-${LIBDE265_VERSION}.tar.gz" \
    | tar -xz --strip-components=1 -C /tmp/libde265 \
  && cmake -S /tmp/libde265 -B /tmp/libde265/build --toolchain /tmp/toolchain.cmake \
    -DENABLE_DECODER=OFF \
    -DENABLE_SDL=OFF \
  && cmake --build /tmp/libde265/build -j "$(nproc)" \
  && cmake --install /tmp/libde265/build --strip \
  && ldconfig /usr/local/lib \
  && rm -rf /tmp/libde265

ARG JPEGLI_REVISION=c7d342c25d3587ac0110c915989ad94f414b6c8d

# Patches adapted from immich-app/base-images for JPEG compatibility:
#   jpegli-empty-dht-marker.patch  (google/jpegli#222)
#   jpegli-icc-warning.patch       (google/jpegli#48)
#   jpegli-marker-list-order.patch (google/jpegli#251)
# HWY AVX3 / AVX3_ZEN4 targets use Highway runtime CPU dispatch alongside the
# x86-64-v3 baseline. SOVERSION 62 / version 2.1.5 match libjpeg-turbo ABI.
# google/jpegli does not install jerror.h or libjpeg.pc, so we install both
# manually for downstream CMake/Meson consumers.
RUN --mount=type=bind,source=patches,target=/tmp/patches,readonly \
  mkdir -p /tmp/jpegli \
  && git -C /tmp/jpegli init \
  && git -C /tmp/jpegli remote add origin https://github.com/google/jpegli.git \
  && git -C /tmp/jpegli fetch --depth 1 origin "${JPEGLI_REVISION}" \
  && git -C /tmp/jpegli checkout --detach FETCH_HEAD \
  && git -C /tmp/jpegli submodule update --init --depth 1 --recommend-shallow third_party/libjpeg-turbo \
  && git -C /tmp/jpegli apply -3 /tmp/patches/jpegli-empty-dht-marker.patch \
  && git -C /tmp/jpegli apply -3 /tmp/patches/jpegli-icc-warning.patch \
  && git -C /tmp/jpegli apply -3 /tmp/patches/jpegli-marker-list-order.patch \
  && cmake -S /tmp/jpegli -B /tmp/jpegli/build --toolchain /tmp/toolchain.cmake \
    -DBUILD_TESTING=OFF \
    -DJPEGLI_ENABLE_DOXYGEN=OFF \
    -DJPEGLI_ENABLE_MANPAGES=OFF \
    -DJPEGLI_ENABLE_BENCHMARK=OFF \
    -DJPEGLI_ENABLE_TOOLS=OFF \
    -DJPEGLI_ENABLE_DEVTOOLS=OFF \
    -DJPEGLI_ENABLE_FUZZERS=OFF \
    -DJPEGLI_ENABLE_JNI=OFF \
    -DJPEGLI_ENABLE_OPENEXR=OFF \
    -DJPEGLI_ENABLE_SJPEG=OFF \
    -DJPEGLI_ENABLE_SKCMS=OFF \
    -DJPEGLI_FORCE_SYSTEM_HWY=ON \
    -DJPEGLI_FORCE_SYSTEM_LCMS2=ON \
    -DJPEGLI_ENABLE_JPEGLI_LIBJPEG=ON \
    -DJPEGLI_INSTALL_JPEGLI_LIBJPEG=ON \
    -DJPEGLI_ENABLE_HWY_AVX3=ON \
    -DJPEGLI_ENABLE_HWY_AVX3_ZEN4=ON \
    -DJPEGLI_LIBJPEG_LIBRARY_SOVERSION=62 \
    -DJPEGLI_LIBJPEG_LIBRARY_VERSION=62.3.0 \
    -DLIBJPEG_TURBO_VERSION_NUMBER=2001005 \
  && cmake --build /tmp/jpegli/build -j "$(nproc)" \
  && cmake --install /tmp/jpegli/build --strip \
  && rm -f /usr/local/lib/libjpegli_cms.* /usr/local/lib/libjpegli_threads.* \
  && install -m 644 /tmp/jpegli/third_party/libjpeg-turbo/jerror.h /usr/local/include/jerror.h \
  && mkdir -p /usr/local/lib/pkgconfig \
  && printf '%s\n' \
    "prefix=/usr/local" \
    "exec_prefix=\${prefix}" \
    "libdir=\${exec_prefix}/lib" \
    "includedir=\${prefix}/include" \
    "" \
    "Name: libjpeg" \
    "Description: jpegli libjpeg-62 compatible library" \
    "Version: 2.1.5" \
    "Libs: -L\${libdir} -ljpeg" \
    "Cflags: -I\${includedir}" \
    > /usr/local/lib/pkgconfig/libjpeg.pc \
  && ldconfig /usr/local/lib \
  && rm -rf /tmp/jpegli

ARG LIBHEIF_VERSION=1.23.7

# HEIC decode-only via libde265 (LGPLv3) and AVIF via dav1d + aom (BSD);
# x265 is disabled to avoid GPLv2+.
RUN mkdir -p /tmp/libheif \
  && curl -fsSL --retry 3 --retry-max-time 30 \
    "https://github.com/strukturag/libheif/releases/download/v${LIBHEIF_VERSION}/libheif-${LIBHEIF_VERSION}.tar.gz" \
    | tar -xz --strip-components=1 -C /tmp/libheif \
  && cmake --preset=release-noplugins -S /tmp/libheif -B /tmp/libheif/build --toolchain /tmp/toolchain.cmake \
    -DWITH_DAV1D=ON \
    -DWITH_LIBDE265=ON \
    -DWITH_AOM_DECODER=OFF \
    -DWITH_AOM_ENCODER=ON \
    -DWITH_X265=OFF \
    -DWITH_EXAMPLES=OFF \
    -DENABLE_PARALLEL_TILE_DECODING=ON \
  && cmake --build /tmp/libheif/build -j "$(nproc)" \
  && cmake --install /tmp/libheif/build --strip \
  && ldconfig /usr/local/lib \
  && rm -rf /tmp/libheif

ARG LIBVIPS_VERSION=8.19.0

# Disable target_clones under Clang ThinLTO (redundant with -march=x86-64-v3):
#   github.com/libvips/libvips/issues/3874
#   github.com/llvm/llvm-project/issues/58886
# -Wl,-Bsymbolic-functions binds internal libvips calls directly without PLT overhead.
RUN mkdir -p /tmp/vips \
  && curl -fsSL --retry 3 --retry-max-time 30 \
    "https://github.com/libvips/libvips/archive/refs/tags/v${LIBVIPS_VERSION}.tar.gz" \
    | tar -xz --strip-components=1 -C /tmp/vips \
  && sed -i 's/have_target_clones and not broken_fmv/false/' /tmp/vips/meson.build \
  && CC=clang \
     CXX=clang++ \
     AR=llvm-ar \
     NM=llvm-nm \
     RANLIB=llvm-ranlib \
     CFLAGS="-march=x86-64-v3 -ffunction-sections -fdata-sections" \
     CXXFLAGS="-march=x86-64-v3 -ffunction-sections -fdata-sections" \
     LDFLAGS="-fuse-ld=lld -Wl,--as-needed -Wl,--gc-sections -Wl,-Bsymbolic-functions" \
     meson setup /tmp/vips/build /tmp/vips \
       --buildtype=release \
       --strip \
       -Dprefix=/usr/local \
       -Dlibdir=lib \
       -Dauto_features=disabled \
       -Db_lto=true \
       -Db_lto_mode=thin \
       -Dcplusplus=false \
       -Dexamples=false \
       -Dman=false \
       -Dpo=false \
       -Dtests=false \
       -Dmodules=disabled \
       -Dintrospection=disabled \
       -Dppm=false \
       -Dqoi=false \
       -Danalyze=false \
       -Dradiance=false \
       -Dhighway=enabled \
       -Djpeg=enabled \
       -Dspng=enabled \
       -Dwebp=enabled \
       -Dheif=enabled \
       -Dexif=enabled \
       -Dlcms=enabled \
       -Dzlib=enabled \
       -Dnsgif=true \
  && meson compile -C /tmp/vips/build -j "$(nproc)" \
  && meson install -C /tmp/vips/build \
  && ldconfig /usr/local/lib \
  && rm -rf /tmp/vips

FROM ${DEBIAN_IMAGE} AS runtime

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    rm -f /etc/apt/apt.conf.d/docker-clean \
    && echo 'Binary::apt::APT::Keep-Downloaded-Packages "true";' > /etc/apt/apt.conf.d/keep-cache \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y \
      libaom3 \
      libdav1d7 \
      libexif12 \
      libexpat1 \
      libglib2.0-0t64 \
      libhwy1t64 \
      liblcms2-2 \
      libmimalloc3 \
      libsharpyuv0 \
      libspng0 \
      libwebp7 \
      libwebpdemux2 \
      libwebpmux3

# Preload mimalloc to reduce glibc per-thread arena fragmentation under
# multi-threaded libvips workloads; must be set after libmimalloc3 is installed.
ENV LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libmimalloc.so.3

RUN --mount=type=bind,from=builder,source=/usr/local,target=/mnt/local \
    cp -a /mnt/local/bin/. /usr/local/bin/ \
    && cp -a /mnt/local/lib/*.so* /usr/local/lib/ \
    && ldconfig /usr/local/lib \
    && vips --version \
    && vips --vips-config \
    && ldd /usr/local/lib/libvips.so | grep -F "/usr/local/lib/libjpeg.so.62" \
    && ldd /usr/local/lib/libvips.so | grep -F "/usr/local/lib/libz.so.1" \
    && ldd /usr/local/lib/libheif.so | grep -F "/usr/local/lib/libde265.so" \
    && vips black /tmp/test.jpg 64 64 \
    && rm -f /tmp/test.jpg

COPY LICENSE THIRD-PARTY-NOTICES.md /usr/share/licenses/libvips-build/

WORKDIR /data
CMD ["bash"]
