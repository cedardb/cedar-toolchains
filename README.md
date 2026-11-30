# cedar-toolchains

Hermetic GCC toolchains for [CedarDB](https://cedardb.com) Bazel builds.

Each release holds one relocatable archive with GCC, binutils, mold, and a Debian 12 (glibc 2.36) sysroot.
GCC is built against that glibc, so libgcc's unwinder uses `_dl_find_object` for fast exception handling.

## Building

```shell
docker build --output type=local,dest=out .
```

`out/` holds the archive, `SHA256SUMS`, and `sources/`. Releases are made by the *Release toolchain* workflow.

## Using it from Bazel

The archive contains a `toolchain/` directory with `bin/`, the GCC installation, and `sysroot/`.
A `toolchain.BUILD` defines the `cc_toolchain` for it:

```starlark
http_archive(
    name = "cedar_gcc",
    build_file = "//bazel/toolchain:toolchain.BUILD",
    sha256 = "...",
    strip_prefix = "toolchain",
    urls = ["https://github.com/cedardb/cedar-toolchains/releases/download/<tag>/cedar-gcc-<version>-debian12-x86_64.tar.zst"],
)
```

## Licenses

The scripts in this repository are MIT licensed. The archives contain GCC, binutils (GPL-3.0-or-later with the GCC
runtime library exception), mold (MIT), and Debian's glibc, libxcrypt, and Linux UAPI headers (LGPL-2.1-or-later,
GPL-2.0 with the syscall note). Each release attaches their complete sources.
