# radiod container for UberSDR, built from unmodified upstream ka9q-radio.
#
# This repo is a build wrapper, not a fork.  Upstream source is fetched at build
# time at the ref in UPSTREAM_REF; the only things layered on top are our config
# files, the entrypoint, and anything dropped in patches/.

# ---------------------------------------------------------------------------
# Builder
# ---------------------------------------------------------------------------
FROM ubuntu:24.04 AS builder

ENV DEBIAN_FRONTEND=noninteractive
ARG TARGETARCH

# Build dependencies, taken from upstream's own debian/control Build-Depends.
# libfobos-dev and libhydrasdr-dev are not packaged for Ubuntu 24.04, so those
# two drivers are disabled below rather than built.
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential \
      ca-certificates \
      git \
      pkg-config \
      rsync \
      libairspy-dev \
      libairspyhf-dev \
      libbladerf-dev \
      libbsd-dev \
      libcsv-dev \
      libfftw3-dev \
      libhackrf-dev \
      libiniparser-dev \
      libncurses-dev \
      libogg-dev \
      libopus-dev \
      librtlsdr-dev \
      libsamplerate0-dev \
      libusb-1.0-0-dev \
      portaudio19-dev \
    && rm -rf /var/lib/apt/lists/*

# Which upstream to build.  Pinned by default for reproducible images; override
# with --build-arg UPSTREAM_REF=main to track the tip.  build.sh reads the
# default from the UPSTREAM_REF file at the repo root.
ARG UPSTREAM_REPO=https://github.com/ka9q/ka9q-radio.git
ARG UPSTREAM_REF=main

# Per-driver build switches, passed through to upstream's top-level Makefile.
# SDRPLAY is off upstream too (proprietary API).  FOBOS and HYDRASDR are off
# because Ubuntu 24.04 has no libfobos-dev / libhydrasdr-dev.
ARG ENABLE_AIRSPY=1
ARG ENABLE_AIRSPYHF=1
ARG ENABLE_BLADERF=1
ARG ENABLE_FOBOS=0
ARG ENABLE_FUNCUBE=1
ARG ENABLE_HACKRF=1
ARG ENABLE_HYDRASDR=0
ARG ENABLE_RTLSDR=1
ARG ENABLE_RX888=1
ARG ENABLE_SDRPLAY=0
ARG ENABLE_SIG_GEN=1

# init+fetch rather than `clone --branch`, because that only accepts a branch or
# tag name.  ka9q-radio publishes no tags -- releases are marked by commit
# message -- so UPSTREAM_REF is usually a commit SHA, and this form takes a SHA,
# branch or tag equally.
WORKDIR /build
RUN git init -q ka9q-radio \
 && git -C ka9q-radio remote add origin "${UPSTREAM_REPO}" \
 && git -C ka9q-radio fetch -q --depth 1 origin "${UPSTREAM_REF}" \
 && git -C ka9q-radio checkout -q FETCH_HEAD \
 && git -C ka9q-radio rev-parse HEAD > /build/UPSTREAM_SHA \
 && echo "Building ka9q-radio ${UPSTREAM_REF} ($(cat /build/UPSTREAM_SHA))"

# Local patches, applied in filename order.  Empty by default -- see patches/README.md.
COPY patches/ /build/patches/
RUN set -e; \
    : > /build/APPLIED_PATCHES; \
    for p in $(find /build/patches -maxdepth 1 -name '*.patch' | sort); do \
      echo "Applying $p"; \
      git -C /build/ka9q-radio apply --verbose "$p"; \
      basename "$p" >> /build/APPLIED_PATCHES; \
    done; \
    if [ ! -s /build/APPLIED_PATCHES ]; then echo "(none)" > /build/APPLIED_PATCHES; fi

# Front end drivers kept outside upstream, compiled against this same patched
# tree: a driver uses radiod's structures directly, so it has to be built with
# the radiod that loads it.  Upstream's generic "%.so: %.o" rule builds a
# single-file driver dropped into src/, so neither upstream's Makefile nor a
# patch is touched.
#
# hl2: the Hermes-Lite 2 running the kiwi-offload gateware, from hermeslite2's
# radiod/hl2.c, pinned by HL2_REF (a commit SHA, like UPSTREAM_REF).
ARG ENABLE_HL2=1
ARG HL2_REPO=https://github.com/madpsy/hermeslite2.git
ARG HL2_REF=main
# web888: the Web-888 running kiwi-offload, in its whole-band mode.  Kept in
# drivers/ rather than fetched at a pinned commit; see drivers/README.md.
ARG ENABLE_WEB888=1
COPY drivers/ /build/drivers/
RUN set -e; \
    : > /build/EXTRA_DRIVERS; \
    if [ "${ENABLE_HL2}" = 1 ]; then \
      git init -q /build/hermeslite2; \
      git -C /build/hermeslite2 remote add origin "${HL2_REPO}"; \
      git -C /build/hermeslite2 fetch -q --depth 1 origin "${HL2_REF}"; \
      git -C /build/hermeslite2 checkout -q FETCH_HEAD; \
      cp /build/hermeslite2/radiod/hl2.c /build/ka9q-radio/src/hl2.c; \
      echo "hl2.so hermeslite2 $(git -C /build/hermeslite2 rev-parse HEAD)" >> /build/EXTRA_DRIVERS; \
      echo "hl2 driver from hermeslite2 ${HL2_REF} ($(git -C /build/hermeslite2 rev-parse HEAD))"; \
    fi; \
    if [ "${ENABLE_WEB888}" = 1 ]; then \
      cp /build/drivers/web888.c /build/ka9q-radio/src/web888.c; \
      echo "web888.so kiwi-offload radiod/web888.c sha256 $(sha256sum /build/drivers/web888.c | cut -d' ' -f1)" >> /build/EXTRA_DRIVERS; \
    fi; \
    if [ ! -s /build/EXTRA_DRIVERS ]; then echo "(none)" > /build/EXTRA_DRIVERS; fi

WORKDIR /build/ka9q-radio

# DEB_BUILD_ARCH is upstream's "this is a package build, skip local-install side
# effects" switch.  Setting it skips setcap on monitor and two chown radio:radio
# steps -- all three are meaningless here (the container runs as root and has no
# radio user) and would otherwise need libcap2-bin and a created user.
ENV DEB_BUILD_ARCH=container

# NATIVE=0: upstream's src/Makefile defaults to -march=native, which would tune
# the binaries to whichever machine runs the build (or to QEMU's idea of a CPU for
# arm64) and SIGILL on the hosts that pull the image.  Instead ARCHOPTS names a
# fixed target: x86-64-v3 (AVX2, FMA) on amd64, the ARMv8-A baseline (NEON) on arm64.

RUN ARCHOPTS=$([ "${TARGETARCH}" = amd64 ] && echo -march=x86-64-v3); \
    make -C src -j"$(nproc)" ARCHOPTS="${ARCHOPTS}" \
      ENABLE_AIRSPY=${ENABLE_AIRSPY} ENABLE_AIRSPYHF=${ENABLE_AIRSPYHF} \
      ENABLE_BLADERF=${ENABLE_BLADERF} ENABLE_FOBOS=${ENABLE_FOBOS} \
      ENABLE_FUNCUBE=${ENABLE_FUNCUBE} ENABLE_HACKRF=${ENABLE_HACKRF} \
      ENABLE_HYDRASDR=${ENABLE_HYDRASDR} ENABLE_RTLSDR=${ENABLE_RTLSDR} \
      ENABLE_RX888=${ENABLE_RX888} ENABLE_SDRPLAY=${ENABLE_SDRPLAY} \
      ENABLE_SIG_GEN=${ENABLE_SIG_GEN} NATIVE=0 \
 && if [ "${ENABLE_HL2}" = 1 ]; then make -C src NATIVE=0 ARCHOPTS="${ARCHOPTS}" hl2.so; fi \
 && if [ "${ENABLE_WEB888}" = 1 ]; then make -C src NATIVE=0 ARCHOPTS="${ARCHOPTS}" web888.so; fi

# Install only what the container needs: binaries and driver plugins (src),
# presets.conf plus the rx888 FX3 firmware images (share), and upstream's
# example configs (config).  Skips service units, udev rules, man pages, cron
# jobs and the hfdl tree, none of which mean anything in a container.
# config/Makefile does not create /etc/radio, so do it first.
RUN ARCHOPTS=$([ "${TARGETARCH}" = amd64 ] && echo -march=x86-64-v3); \
    mkdir -p /etc/radio \
 && make -C src install ARCHOPTS="${ARCHOPTS}" \
      ENABLE_AIRSPY=${ENABLE_AIRSPY} ENABLE_AIRSPYHF=${ENABLE_AIRSPYHF} \
      ENABLE_BLADERF=${ENABLE_BLADERF} ENABLE_FOBOS=${ENABLE_FOBOS} \
      ENABLE_FUNCUBE=${ENABLE_FUNCUBE} ENABLE_HACKRF=${ENABLE_HACKRF} \
      ENABLE_HYDRASDR=${ENABLE_HYDRASDR} ENABLE_RTLSDR=${ENABLE_RTLSDR} \
      ENABLE_RX888=${ENABLE_RX888} ENABLE_SDRPLAY=${ENABLE_SDRPLAY} \
      ENABLE_SIG_GEN=${ENABLE_SIG_GEN} NATIVE=0 \
 && if [ "${ENABLE_HL2}" = 1 ]; then install -m 755 src/hl2.so /usr/local/lib/ka9q-radio/hl2.so; fi \
 && if [ "${ENABLE_WEB888}" = 1 ]; then install -m 755 src/web888.so /usr/local/lib/ka9q-radio/web888.so; fi \
 && make -C share install \
 && make -C config install

# ---------------------------------------------------------------------------
# Runtime
# ---------------------------------------------------------------------------
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# Runtime libraries matching the drivers built above, plus:
#   avahi-utils  radiod shells out to avahi-publish/avahi-browse for mDNS
#                (it no longer links the Avahi library)
#   iproute2     the entrypoint enables multicast on the container interfaces
#   python3      background helpers (restart watcher, thread-stats writer)
RUN apt-get update && apt-get install -y --no-install-recommends \
      avahi-utils \
      ca-certificates \
      iproute2 \
      libairspy0 \
      libairspyhf1 \
      libbladerf2 \
      libbsd0 \
      libcsv3 \
      libfftw3-single3 \
      libhackrf0 \
      libiniparser1 \
      libncurses6 \
      libogg0 \
      libopus0 \
      libportaudio2 \
      librtlsdr2 \
      libsamplerate0 \
      libusb-1.0-0 \
      python3 \
    && rm -rf /var/lib/apt/lists/*

# Copy the whole install prefix rather than naming individual binaries.  The set
# of executables upstream ships changes between releases -- `pl` was dropped and
# `ctcss`, `opussend` and `pcmsend` added -- and a per-binary COPY list turns
# each of those into a build failure.
COPY --from=builder /usr/local/ /usr/local/
COPY --from=builder /etc/radio/ /etc/radio/
COPY --from=builder /build/UPSTREAM_SHA /usr/local/share/ka9q-radio/UPSTREAM_SHA
# Which local patches this image carries, so a running container can answer that
# without anyone guessing from the tag.
COPY --from=builder /build/APPLIED_PATCHES /usr/local/share/ka9q-radio/APPLIED_PATCHES
# ...and which out-of-tree drivers, from which commit.
COPY --from=builder /build/EXTRA_DRIVERS /usr/local/share/ka9q-radio/EXTRA_DRIVERS

RUN ldconfig \
 && ln -sf /usr/local/lib/ka9q-radio/*.so /usr/local/lib/ 2>/dev/null || true

# Our presets.conf goes to /etc/radio, which radiod's dist_path() checks BEFORE
# the packaged copy in /usr/local/share/ka9q-radio -- so this overrides upstream's
# without modifying it.
#
# Deliberately baked into the image rather than exposed in the config volume:
# UberSDR hardcodes values that must agree with these presets (sample rate per
# mode in config.go GetSampleRateForMode, AGC defaults, the always-open FM
# squelch), so an operator editing them breaks audio in ways that look like
# UberSDR bugs.  Change it here, in version control, and rebuild.
COPY config/presets.conf /etc/radio/presets.conf

# The radiod config templates, one per front end.  The entrypoint seeds the
# /etc/ka9q-radio volume on first run from the one RADIOD_FRONTEND names (rx888,
# the default, hl2 or web888); it is edited there afterwards.
COPY config/radiod@ubersdr.conf /usr/local/share/ka9q-radio/ubersdr/radiod@ubersdr.conf
COPY config/radiod@ubersdr-hl2.conf /usr/local/share/ka9q-radio/ubersdr/radiod@ubersdr-hl2.conf
COPY config/radiod@ubersdr-web888.conf /usr/local/share/ka9q-radio/ubersdr/radiod@ubersdr-web888.conf

COPY entrypoint/start-radiod.sh /usr/local/bin/start-radiod.sh
COPY entrypoint/restart-watcher.py /usr/local/lib/ubersdr-radiod/restart-watcher.py
COPY entrypoint/thread-stats.py /usr/local/lib/ubersdr-radiod/thread-stats.py
RUN chmod +x /usr/local/bin/start-radiod.sh

RUN mkdir -p /etc/ka9q-radio /var/lib/ka9q-radio /var/run/restart-trigger

WORKDIR /etc/ka9q-radio

# 5004/udp RTP audio, 5006/udp RTP status+control
EXPOSE 5004/udp 5006/udp

ENV TZ=UTC

HEALTHCHECK --interval=30s --timeout=10s --start-period=10s --retries=3 \
    CMD pgrep radiod || exit 1

ENTRYPOINT ["/usr/local/bin/start-radiod.sh"]
CMD ["/etc/ka9q-radio/radiod@ubersdr.conf"]
