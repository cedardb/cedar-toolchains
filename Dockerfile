# syntax=docker/dockerfile:1.7
# A hermetic GCC toolchain for CedarDB's Bazel build: GCC, binutils, and mold built on Debian 12, packed with a
# Debian 12 (glibc 2.36) sysroot into a reproducible, relocatable archive.
#
#   docker build --output type=local,dest=out .
#
# out/ then holds the toolchain archive, SHA256SUMS, and sources/ with the source of everything in the archive.

# The linux/amd64 image, as the toolchain targets x86-64
ARG DEBIAN_IMAGE=debian:12@sha256:bcaa875e17c4f1b71b5713e1ae5ae9ae71d1c4613ddd356fce7a6f5c27b6a82e
ARG DEBIAN_SNAPSHOT=20261125T023159Z

#---------------------------------------------------------------------------
# Debian 12 with apt pinned to a snapshot

FROM ${DEBIAN_IMAGE} AS debian
ARG DEBIAN_SNAPSHOT
RUN rm -f /etc/apt/sources.list.d/debian.sources \
    && printf '%s\n' \
        "Types: deb deb-src" \
        "URIs: http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT}" \
        "Suites: bookworm bookworm-updates" \
        "Components: main" \
        "Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg" \
        "Check-Valid-Until: no" \
        "" \
        "Types: deb deb-src" \
        "URIs: http://snapshot.debian.org/archive/debian-security/${DEBIAN_SNAPSHOT}" \
        "Suites: bookworm-security" \
        "Components: main" \
        "Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg" \
        "Check-Valid-Until: no" \
        > /etc/apt/sources.list.d/snapshot.sources

#---------------------------------------------------------------------------
# Upstream sources, verified by hash

FROM debian AS downloads
RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends bzip2 ca-certificates wget xz-utils \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
WORKDIR /sources

ARG BINUTILS_VERSION=2.40
ARG BINUTILS_HASH="0f8a4c272d7f17f369ded10a4aca28b8e304828e95526da482b0ccc4dfc9d8e1"
RUN wget -q "https://ftp.gnu.org/gnu/binutils/binutils-$BINUTILS_VERSION.tar.xz" && \
    echo "$BINUTILS_HASH  binutils-$BINUTILS_VERSION.tar.xz" | sha256sum -c

ARG GCC_VERSION=16.2.0
ARG GCC_HASH="c51c30ca7422d0cbecf504b2e0f33c3aca31e0f90a76b65217f465163fa6fa17b3f5de39e145c47e5bab90ac0ce7fff3b03c8d553ae36e01faaea5a50f8648d1"
# download_prerequisites checks GMP, MPFR, MPC, isl, and gettext against the hashes GCC ships
RUN wget -q "https://ftp.fu-berlin.de/unix/languages/gcc/releases/gcc-$GCC_VERSION/gcc-$GCC_VERSION.tar.xz" && \
    echo "$GCC_HASH  gcc-$GCC_VERSION.tar.xz" | sha512sum -c && \
    tar -xf "gcc-$GCC_VERSION.tar.xz" && \
    cd "gcc-$GCC_VERSION" && ./contrib/download_prerequisites && \
    mkdir /sources/prerequisites && mv ./*.tar.* /sources/prerequisites/ && \
    cd .. && rm -rf "gcc-$GCC_VERSION"

ARG MOLD_VERSION=2.42.1
ARG MOLD_SOURCE_HASH="0580221bfdad7148ceeafd0ad3c1c7b3ca9e66b45950405230cc3f81a205c816"
RUN wget -q -O "mold-$MOLD_VERSION.tar.gz" "https://github.com/rui314/mold/archive/refs/tags/v$MOLD_VERSION.tar.gz" && \
    echo "$MOLD_SOURCE_HASH  mold-$MOLD_VERSION.tar.gz" | sha256sum -c

#---------------------------------------------------------------------------
# GCC and binutils

FROM debian AS compiler
RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends \
        bison bzip2 cmake file flex g++ make perl texinfo xz-utils zstd \
    && apt-get clean && rm -rf /var/lib/apt/lists/*
ARG PREFIX=/opt/toolchain
ENV PATH="${PREFIX}/bin:${PATH}"
ARG BINUTILS_VERSION=2.40
ARG GCC_VERSION=16.2.0
ARG MOLD_VERSION=2.42.1

# binutils first, so GCC's configure picks it up from the prefix; libbfd is linked in statically. Deterministic
# archives keep build times out of every .a GCC makes, including the libbackend.a that cc1's checksum covers.
RUN --mount=type=bind,from=downloads,source=/sources,target=/sources \
    tar -xf "/sources/binutils-$BINUTILS_VERSION.tar.xz" && \
    mkdir binutils-build && cd binutils-build && \
    "../binutils-$BINUTILS_VERSION/configure" --prefix="$PREFIX" --disable-shared --disable-nls --disable-werror \
        --disable-gprofng --disable-gdb --disable-sim --enable-plugins --enable-gold=no \
        --enable-deterministic-archives && \
    make -j "$(nproc)" && \
    make install-strip && \
    cd .. && rm -rf "binutils-$BINUTILS_VERSION" binutils-build

RUN --mount=type=bind,from=downloads,source=/sources,target=/sources \
    tar -xf "/sources/gcc-$GCC_VERSION.tar.xz" && \
    cd "gcc-$GCC_VERSION" && cp /sources/prerequisites/* . && \
    ./contrib/download_prerequisites && cd .. && \
    mkdir gcc-build && cd gcc-build && \
    "../gcc-$GCC_VERSION/configure" --prefix="$PREFIX" --disable-multilib --disable-documentation --disable-nls \
        --enable-languages=c,c++,lto && \
    make -j "$(nproc)" && \
    make install-strip && \
    cd .. && rm -rf "gcc-$GCC_VERSION" gcc-build

# mold from source with the new GCC, so it loads only glibc from the host (upstream's binary also needs libatomic and
# libgcc_s). Not fully static, as mold dlopens GCC's LTO plugin. The bundled mimalloc links libatomic whenever it
# exists, so point it at the archive. gcc finds ld.mold in its tooldir.
RUN --mount=type=bind,from=downloads,source=/sources,target=/sources \
    tar -xzf "/sources/mold-$MOLD_VERSION.tar.gz" && \
    cmake -S "mold-$MOLD_VERSION" -B mold-build -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=gcc \
        -DCMAKE_CXX_COMPILER=g++ -DCMAKE_EXE_LINKER_FLAGS=-static-libgcc -DMOLD_MOSTLY_STATIC=ON \
        -Dmi_has_libatomic=OFF -DMI_LIBPATH_atomic="$PREFIX/lib64/libatomic.a" && \
    cmake --build mold-build -j "$(nproc)" && \
    install -m 755 -s mold-build/mold "$PREFIX/bin/mold" && \
    ln -s ../../bin/mold "$PREFIX/$(gcc -dumpmachine)/bin/ld.mold" && \
    if readelf -d "$PREFIX/bin/mold" | grep NEEDED | grep -v -E '\[(libc|libm|ld-linux-x86-64)\.so'; then \
        echo "mold needs more than glibc" >&2; exit 1; \
    fi && \
    rm -rf "mold-$MOLD_VERSION" mold-build

# binutils' own libraries were archived before its deterministic ar existed; rewriting keeps the members unchanged
RUN find "$PREFIX" -name '*.a' -exec objcopy --enable-deterministic-archives {} \;

#---------------------------------------------------------------------------
# The Debian 12 sysroot: glibc 2.36 and Linux 6.1 UAPI headers

# Debian 12 merges /usr: copy files by their resolved directory, recreate the lib symlinks, and make absolute
# symlinks (such as ld-linux) relative so nothing points back into the host. The libc.so and libm.so linker scripts
# name libraries by absolute path, which mold resolves on the host unless the script is under a literal --sysroot
# prefix; bare names are found through the sysroot's search path instead.
FROM debian AS sysroot
ARG SYSROOT_PACKAGES="libc6 libc6-dev libcrypt1 libcrypt-dev linux-libc-dev"
RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends libc6-dev linux-libc-dev \
    && mkdir -p /sysroot/usr/lib /sysroot/usr/lib64 \
    && ln -s usr/lib /sysroot/lib && ln -s usr/lib64 /sysroot/lib64 \
    && for p in $SYSROOT_PACKAGES; do dpkg -L "$p"; done \
       | while read -r f; do \
            if [ -f "$f" ] || [ -L "$f" ]; then echo "$(readlink -f "$(dirname "$f")")/$(basename "$f")"; fi; \
         done \
       | sort -u | tar -cf - -T - | tar -xf - -C /sysroot \
    && find /sysroot -type l | while read -r l; do \
          t="$(readlink "$l")"; \
          case "$t" in /*) ln -sfn "$(realpath -m --relative-to="$(dirname "$l")" "/sysroot$t")" "$l";; esac; \
       done \
    && grep -l 'GNU ld script' /sysroot/usr/lib/x86_64-linux-gnu/*.so \
       | xargs sed -i -E 's@/(usr/)?lib(64)?/(x86_64-linux-gnu/)?@@g' \
    && dpkg-query -W $SYSROOT_PACKAGES > /sysroot/PACKAGES

#---------------------------------------------------------------------------
# The Debian source packages of the sysroot

FROM debian AS debian-sources
RUN apt-get update -qq \
    && mkdir /debian-sources && cd /debian-sources \
    && apt-get source --download-only glibc libxcrypt linux \
    && rm -rf /var/lib/apt/lists/*

#---------------------------------------------------------------------------
# A reproducible archive of the toolchain and sysroot

FROM compiler AS archive
COPY --from=sysroot /sysroot /opt/toolchain/sysroot
RUN mkdir /out && \
    tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C /opt -cf - toolchain \
        | zstd -19 -T0 > "/out/cedar-gcc-$(gcc -dumpversion)-debian12-x86_64.tar.zst" && \
    cd /out && sha256sum *.tar.zst > SHA256SUMS

FROM scratch
COPY --from=archive /out/ /
COPY --from=downloads /sources/ /sources/
COPY --from=debian-sources /debian-sources/ /sources/debian/
