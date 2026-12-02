# syntax=docker/dockerfile:1
#
# HandBrake with NVIDIA NVENC/NVDEC on top of jlesage/baseimage-gui (Ubuntu).
#
# Based on the work of jlesage (https://github.com/jlesage/docker-handbrake)
# and zocker-160 (https://github.com/zocker-160/handbrake-nvenc-docker).
#
# All versions are build args. The version defaults below mirror versions.env
# and are updated together with it by the CI workflow.

ARG UBUNTU_VERSION=26.04
ARG BASEIMAGE_VERSION=4.15.1
ARG HANDBRAKE_VERSION=1.11.2
ARG DOCKER_HANDBRAKE_VERSION=v26.11.2
ARG CPU_FEATURES_VERSION=0.11.0
ARG HANDBRAKE_DEBUG_MODE=none
ARG ENABLE_DVDCSS=false
ARG ENABLE_FDK_AAC=false

# ---------------------------------------------------------------------------
# Upstream files (rootfs with the start scripts + patches) from jlesage.
# ---------------------------------------------------------------------------
FROM ubuntu:${UBUNTU_VERSION} AS upstream
ARG DOCKER_HANDBRAKE_VERSION
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*
RUN mkdir /upstream \
 && curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors "https://codeload.github.com/jlesage/docker-handbrake/tar.gz/refs/tags/${DOCKER_HANDBRAKE_VERSION}" \
    | tar xz --strip-components=1 -C /upstream \
 && test -d /upstream/rootfs \
 && test -f /upstream/src/handbrake/maximized-window.patch

# ---------------------------------------------------------------------------
# cpu_features (used by the upstream scripts for CPU detection).
# ---------------------------------------------------------------------------
FROM ubuntu:${UBUNTU_VERSION} AS cpu_features
ARG CPU_FEATURES_VERSION
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl cmake make g++ \
 && rm -rf /var/lib/apt/lists/*
RUN mkdir /src \
 && curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors "https://github.com/google/cpu_features/archive/refs/tags/v${CPU_FEATURES_VERSION}.tar.gz" \
    | tar xz --strip-components=1 -C /src \
 && cmake -S /src -B /src/build \
      -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF \
      -DBUILD_SHARED_LIBS=OFF -DBUILD_EXECUTABLE=ON \
 && cmake --build /src/build -j"$(nproc)" \
 && install -D /src/build/list_cpu_features /out/bin/list_cpu_features

# ---------------------------------------------------------------------------
# HandBrake build (GUI + CLI) with NVENC/NVDEC.
# ---------------------------------------------------------------------------
FROM ubuntu:${UBUNTU_VERSION} AS builder
ARG HANDBRAKE_VERSION
ARG HANDBRAKE_DEBUG_MODE
ARG ENABLE_FDK_AAC
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    appstream autoconf automake autopoint build-essential bzip2 ca-certificates \
    cargo cargo-c clang cmake curl desktop-file-utils diffutils file gettext git \
    intltool libass-dev libbz2-dev libdbus-glib-1-dev libdrm-dev \
    libfontconfig-dev libfreetype-dev libfribidi-dev libglib2.0-dev \
    libgstreamer-plugins-base1.0-dev libgtk-4-dev libgudev-1.0-dev \
    libharfbuzz-dev libjansson-dev liblzma-dev libmp3lame-dev libnotify-dev \
    libnuma-dev libogg-dev libopus-dev libpciaccess-dev libsamplerate0-dev \
    libspeex-dev libssl-dev libtheora-dev libtool libtool-bin libturbojpeg0-dev \
    libva-dev libvorbis-dev libvpx-dev libx264-dev libxml2-dev m4 make meson \
    nasm ninja-build patch pkg-config python3 rustc tar xz-utils yasm zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*

COPY --from=upstream /upstream/src/handbrake/maximized-window.patch /tmp/maximized-window.patch

# The source tarball is taken from ./sources if present (CI pre-downloads it
# via the GitHub API), otherwise it is downloaded from the release page.
RUN --mount=type=bind,source=sources,target=/sources \
    set -eu; mkdir /tmp/handbrake; \
    f="/sources/HandBrake-${HANDBRAKE_VERSION}-source.tar.bz2"; \
    if [ ! -s "$f" ]; then \
      f=/tmp/hb.tar.bz2; \
      curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors -o "$f" \
        "https://github.com/HandBrake/HandBrake/releases/download/${HANDBRAKE_VERSION}/HandBrake-${HANDBRAKE_VERSION}-source.tar.bz2"; \
    fi; \
    tar xjf "$f" --strip-components=1 -C /tmp/handbrake; \
    rm -f /tmp/hb.tar.bz2; \
    if [ -d /sources/download ]; then \
      mkdir -p /tmp/handbrake/download; \
      cp /sources/download/* /tmp/handbrake/download/ 2>/dev/null || true; \
    fi; \
    patch -d /tmp/handbrake -p1 < /tmp/maximized-window.patch

# NVENC/NVDEC use the headers bundled in HandBrake's contrib; the NVIDIA
# driver libraries are injected at runtime by the NVIDIA container toolkit.
# QSV/VCE are disabled on purpose (this image targets NVIDIA GPUs).
# FDK-AAC is off by default: its license is incompatible with HandBrake's
# GPLv2, so binaries that include it must not be redistributed.
RUN cd /tmp/handbrake \
 && if [ "${ENABLE_FDK_AAC}" = "true" ]; then fdk=--enable-fdk-aac; else fdk=--disable-fdk-aac; fi \
 && ./configure \
      --verbose \
      --prefix=/usr \
      --build=build \
      --debug="${HANDBRAKE_DEBUG_MODE}" \
      "$fdk" \
      --enable-x265 \
      --enable-libdovi \
      --enable-numa \
      --enable-nvenc \
      --enable-nvdec \
      --disable-qsv \
      --disable-vce

RUN make -C /tmp/handbrake/build -j"$(nproc)"
RUN make DESTDIR=/install -C /tmp/handbrake/build -j1 install \
 && rm -rf /install/usr/include /install/usr/lib/pkgconfig \
           /install/usr/share/metainfo /install/usr/share/applications \
 && rm -f /install/usr/lib/*.la

# Work out which Ubuntu packages provide the shared libraries the binaries
# link against, so the runtime stage installs exactly those (no hardcoded
# soname/package names that break on every Ubuntu release).
RUN set -eu; \
    ldd /install/usr/bin/ghb /install/usr/bin/HandBrakeCLI > /tmp/ldd.txt; \
    if grep -q "not found" /tmp/ldd.txt; then cat /tmp/ldd.txt; echo "Unresolved libraries"; exit 1; fi; \
    awk '/=> \// {print $3}' /tmp/ldd.txt | sort -u | while read -r f; do \
        dpkg-query -S "$(readlink -f "$f")" 2>/dev/null | head -n1 | sed 's/[:,].*//' || true; \
    done | sort -u > /runtime-pkgs.txt; \
    echo "Runtime packages:"; cat /runtime-pkgs.txt; \
    test -s /runtime-pkgs.txt

# ---------------------------------------------------------------------------
# Final image.
# ---------------------------------------------------------------------------
FROM jlesage/baseimage-gui:ubuntu-${UBUNTU_VERSION}-v${BASEIMAGE_VERSION}
ARG HANDBRAKE_VERSION
ARG ENABLE_DVDCSS
ARG DOCKER_IMAGE_VERSION=
ENV DEBIAN_FRONTEND=noninteractive

WORKDIR /tmp

COPY --from=builder /runtime-pkgs.txt /tmp/runtime-pkgs.txt

# Packages are installed with the base image's add-pkg, not plain apt-get: in
# this image /var/log -> /config/log and /etc/passwd -> /tmp/.passwd are
# dangling symlinks at build time, which makes the postinst scripts of
# systemd, fontconfig & co. fail. add-pkg creates them for the duration of
# the install and cleans up (apt lists, logs) afterwards.
# Only the libraries the base image does not already have are installed
# (upgrading base packages such as libsystemd0/libudev1 would drag in
# systemd), and systemd itself is never installed.
# bsdextrautils (rev) and psmisc (killall) replace busybox applets that the
# jlesage scripts, written for Alpine, rely on.
RUN missing=$(while read -r p; do dpkg -s "$p" >/dev/null 2>&1 || echo "$p"; done < /tmp/runtime-pkgs.txt) \
 && echo "Installing:" $missing \
 && add-pkg $missing \
      adwaita-icon-theme bash ca-certificates coreutils expect findutils \
      fonts-cantarell gstreamer1.0-libav gstreamer1.0-plugins-base \
      gstreamer1.0-plugins-good librsvg2-common lsscsi pciutils x11-utils \
      bsdextrautils psmisc \
      systemd- \
 && rm -f /tmp/runtime-pkgs.txt

# Optional libdvdcss (built from source by libdvd-pkg). dpkg-reconfigure runs
# outside add-pkg, so set up/clean up the same environment it uses.
RUN if [ "${ENABLE_DVDCSS}" = "true" ]; then \
      add-pkg libdvd-pkg \
      && . /opt/base/bin/cmn-pkg \
      && init_env \
      && apt-get -q update \
      && dpkg-reconfigure -f noninteractive libdvd-pkg \
      && cleanup_env; \
    fi

# Generate and install favicons (install_app_icon.sh uses add-pkg/del-pkg).
RUN install_app_icon.sh "https://raw.githubusercontent.com/jlesage/docker-templates/master/jlesage/images/handbrake-icon.png" \
 && rm -rf /tmp/*

COPY --from=upstream /upstream/rootfs/ /
COPY --from=builder /install/ /
COPY --from=cpu_features /out/bin/list_cpu_features /usr/bin/list_cpu_features

RUN set-cont-env APP_NAME "HandBrake" \
 && set-cont-env APP_VERSION "${HANDBRAKE_VERSION}" \
 && set-cont-env DOCKER_IMAGE_VERSION "${DOCKER_IMAGE_VERSION}" \
 && set-cont-env DISABLE_GLX 1

# NVIDIA container toolkit: expose the GPU and the video encode/decode libs.
ENV NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=all

# Public environment variables (same defaults as jlesage/docker-handbrake).
ENV \
    HANDBRAKE_DEBUG=0 \
    HANDBRAKE_GUI=1 \
    HANDBRAKE_GUI_QUEUE_STARTUP_ACTION=NONE \
    AUTOMATED_CONVERSION=1 \
    AUTOMATED_CONVERSION_PRESET="General/Very Fast 1080p30" \
    AUTOMATED_CONVERSION_FORMAT=mp4 \
    AUTOMATED_CONVERSION_SOURCE_STABLE_TIME=5 \
    AUTOMATED_CONVERSION_SOURCE_MIN_DURATION=10 \
    AUTOMATED_CONVERSION_SOURCE_MAIN_TITLE_DETECTION=0 \
    AUTOMATED_CONVERSION_KEEP_SOURCE=1 \
    AUTOMATED_CONVERSION_WATCH_DIR=AUTO \
    AUTOMATED_CONVERSION_OUTPUT_DIR=/output \
    AUTOMATED_CONVERSION_OUTPUT_SUBDIR= \
    AUTOMATED_CONVERSION_OVERWRITE_OUTPUT=0 \
    AUTOMATED_CONVERSION_VIDEO_FILE_EXTENSIONS= \
    AUTOMATED_CONVERSION_NON_VIDEO_FILE_ACTION=ignore \
    AUTOMATED_CONVERSION_NON_VIDEO_FILE_EXTENSIONS="jpg jpeg bmp png gif txt nfo" \
    AUTOMATED_CONVERSION_MAX_WATCH_FOLDERS=5 \
    AUTOMATED_CONVERSION_CHECK_INTERVAL=5 \
    AUTOMATED_CONVERSION_HANDBRAKE_CUSTOM_ARGS= \
    AUTOMATED_CONVERSION_NO_GUI_PROGRESS=0 \
    AUTOMATED_CONVERSION_USE_TRASH=0 \
    AUTOMATED_CONVERSION_TRASH_DIR=/trash

VOLUME ["/config"]
VOLUME ["/storage"]
VOLUME ["/output"]
VOLUME ["/watch"]
VOLUME ["/trash"]

LABEL \
      org.opencontainers.image.title="handbrake-nvenc" \
      org.opencontainers.image.description="HandBrake GUI/CLI with NVIDIA NVENC, on jlesage/baseimage-gui" \
      org.opencontainers.image.version="${HANDBRAKE_VERSION}"
