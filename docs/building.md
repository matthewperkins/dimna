# Building dimna from source, and making a release

[Back to the README](../README.md)

Nobody needs this to use dimna: [install.md](install.md) has the downloads. On every
system it is Zig 0.17.1 (the version `build.zig.zon` pins) and:

    zig build --release=safe                 # zig-out/bin/dimna and dimna-headless
    zig build test                           # the tests: none needs a display or the board
    zig build -Dgui=false --release=safe     # dimna-headless only: no GUI libraries
    zig-out/bin/dimna --sim 32,16            # simulated headstages, in a window

## Windows

Nothing but Zig: the Windows build needs no SDK and no other library (FTDI's is in
`vendor/ftd3xx`). `zig build -Dtarget=x86_64-windows` builds it from Linux or a Mac too.

## macOS

1. **Zig 0.17.1**: `zig-aarch64-macos-0.17.1.tar.xz` from https://ziglang.org/download/,
   checked and unpacked anywhere, as on Linux (no root needed). The build also needs Apple's
   Command Line Tools (`xcode-select --install`) for the system's headers and frameworks.
2. **Nothing else to install.** Text is Core Text's (fonts, joining and right-to-left
   layout for Persian, Chinese from the system's own fonts), sound Core Audio's:
   `otool -L zig-out/bin/dimna` lists only what macOS has. No FreeType, HarfBuzz, FriBidi,
   fontconfig, Wayland, Vulkan, xkbcommon or ALSA, and nothing from Homebrew.
3. Build and test:

       zig build -Dgui=false --release=safe     # zig-out/bin/dimna-headless only
       zig build test -Dgui=false               # the core's tests
       zig build --release=safe                 # also zig-out/bin/dimna
       zig build test                           # the core's tests and the GUI's
       zig-out/bin/dimna-headless --sim 32,16 --seconds 60 --record /tmp/dimna-test

   The GUI's tests open no window and play nothing; the drawing tests draw offscreen with
   Metal and read the pixels back. Opt-in tests: `DIMNA_TEST_AUDIO=1` (the default output
   pulls silence for half a second), `DIMNA_TEST_WINDOW=1` (windows open for a second or so
   each), with `DIMNA_TEST_PRESENT=1` as well a 20 s measurement of how long frames take
   to reach the screen (the screen must be on and unlocked), and `DIMNA_GPU_SPEED=1` (how
   long frames like the rig's take).

   The shaders are Metal Shading Language source compiled when dimna starts, so no Xcode
   is needed. Where Xcode's `metal` compiler is installed, the build also compiles them
   into a library dimna loads instead (the log says "shaders loaded (compiled with
   dimna)"); `-Dmetal-shaders=false` leaves that out. `packaging/make-macos-app.sh` makes
   `dimna.app`. `zig build shaders` and `zig build release` are Linux's.

## Linux

1. **Zig 0.17.1**, the version `build.zig.zon` pins. Most distributions do not package it;
   ziglang.org's build is self-contained and needs no root: download
   `zig-x86_64-linux-0.17.1.tar.xz` from https://ziglang.org/download/, check it (sha256 from
   that page, or its minisign signature), unpack it anywhere and put the folder on `PATH`.
   Several versions can sit side by side. `packaging/get-zig.sh` does this: it reads the
   version from `build.zig.zon`, downloads it, checks the minisign signature against Zig's
   public key (in the script) and unpacks it into `~/.local/opt/` (needs `minisign`).
2. **The development files** of the six libraries, and pkg-config:

   | distribution | packages |
   |---|---|
   | Debian 12/13, Ubuntu 22.04/24.04 | `libwayland-dev libvulkan-dev libfreetype-dev libfontconfig-dev libxkbcommon-dev libasound2-dev pkg-config` |
   | Fedora, Rocky/Alma/RHEL 9 | `wayland-devel vulkan-loader-devel freetype-devel fontconfig-devel libxkbcommon-devel alsa-lib-devel pkgconf-pkg-config` (all in AppStream on Rocky 9; CRB is not needed) |
   | openSUSE Tumbleweed | `wayland-devel vulkan-devel freetype2-devel fontconfig-devel libxkbcommon-devel alsa-devel pkgconf-pkg-config` |
   | Void | `wayland-devel vulkan-loader-devel freetype-devel fontconfig-devel libxkbcommon-devel alsa-lib-devel pkg-config` |
   | Arch | `wayland vulkan-icd-loader freetype2 fontconfig libxkbcommon alsa-lib pkgconf` |
   | Gentoo | `dev-libs/wayland media-libs/vulkan-loader media-libs/freetype media-libs/fontconfig x11-libs/libxkbcommon media-libs/alsa-lib dev-util/pkgconf` |

   The names were looked up in each distribution's package index (2026-11-14); only the
   Rocky 9 build is exercised, by the release workflow. openSUSE Leap was not checked.
3. Build (Zig fetches zig-wayland and vulkan-zig, named in `build.zig.zon`, on the first
   build):

       zig build --release=safe     # zig-out/bin/dimna and dimna-headless (safety checks stay on)
       zig build test               # unit tests: the core (src/root.zig) and the GUI (src/gui/tests.zig)

   `-Dgui=false` builds the core and `dimna-headless` alone: it needs none of the libraries in
   2, nor pkg-config, and zig-wayland and vulkan-zig are not fetched (they are lazy
   dependencies; `zig build --fetch=all` fetches them ahead of an offline build, plain
   `--fetch` does not). `zig build test -Dgui=false` runs the core's tests only; `gui`,
   `shaders` and `release` fail with a message that they need the GUI.

4. The machine setup as for a tarball ([install.md](install.md), "A tarball"): the udev
   rule, the limits file, the two groups, `usermod`, log out and in.
   `packaging/install-user.sh` prints the exact commands, and
   `packaging/install-desktop.sh` makes a menu entry for `zig-out/bin`.

## Build details

The GUI's tests cover its pure logic only (typed notes, the tile grid, the widget layout, the
control window's queue and snapshot, the audio output's `render`); none opens a window,
connects to Wayland, creates a Vulkan instance or opens a sound device, so they pass without
a display. A GUI file's tests run only if the file is listed in `src/gui/tests.zig`.

The display also needs the development files of the Wayland client library, the Vulkan
loader, FreeType, fontconfig, xkbcommon and ALSA. It needs no wayland-protocols,
wayland-scanner or vulkan-headers package (the protocol XMLs and `vk.xml` are in `vendor/`;
`-Dvk-registry=<path>` substitutes another `vk.xml`), and no `glslc`: the compiled shaders
are checked in as `src/gui/shaders/*.spv`. Only someone who changes a shader needs `glslc`
(shaderc): when it is installed, a shader whose source is newer than its `.spv` is compiled
during the build and that result is embedded; `zig build shaders` rewrites the checked-in
`.spv` files, and `zig build test` fails while one differs from what glslc makes of its
source (skipped when glslc is absent). Commit the `.spv` with the source.

liboni is vendored (`vendor/liboni`, MIT) and built in. Two patches are carried in
`onidriverloader.c`: a driver search directory (from oers) and a driver compiled into the
program (`oni_register_builtin_driver`).

## Release build

    zig build release

builds both programs for two targets, whatever `-Dtarget` says, ReleaseSafe and for the
baseline x86-64 CPU (a normal build is for this machine's CPU):

| tarball | for |
|---|---|
| `zig-out/release/dimna-<version>-x86_64-linux-gnu.tar.gz` | glibc 2.34 or newer: Rocky/Alma/RHEL 9, Ubuntu 22.04, Debian 12 and everything newer |
| `zig-out/release/dimna-<version>-x86_64-linux-musl.tar.gz` | musl (Void musl); see below |

Each is also left unpacked beside it. A tarball holds `bin/dimna`, `bin/dimna-headless`,
`packaging/` (the files named in `build.zig`'s `release_packaging`: `install-user.sh`, the udev
rule, the limits file, the menu entry, its launcher and icons, the simulator config,
`nfpm.yaml` and the package scripts, `ci-test-install.sh`), `tools/dimna_read.py`,
`README.md`, `licenses/` (dimna's own, the GPL version 3, and those of liboni, stb,
zig-wayland and vulkan-zig), `BUILD-INFO`, `COMMIT` (`git describe`) and `CHECK`.
`<version>` is the one in `build.zig.zon`. Using one: [install.md](install.md), "A tarball".

**Testing one.** `packaging/ci-test-install.sh run <unpacked>/bin` (or `tarball FILE.tar.gz`)
runs `dimna --help` (and `ldd -r` on it), then `dimna-headless --sim 32,16` for 5 s recording
into a temporary folder, and checks the recording: `[final]` present, file sizes exactly as
its counts say, no gaps, 5 s of samples, and `tools/dimna_read.py` (every chunk's CRC) where
Python 3.11+ with numpy is installed. `--headless-only` skips `dimna` (for the musl tarball
on a glibc machine). It never touches the board, and sets `HOME` and the `XDG_*` folders to a
temporary folder.

### Releases: the workflow

A pushed tag `v<version>` (or a run started by hand from the Actions tab) runs
`.github/workflows/release.yml`; the steps are scripts in `packaging/`, so they can be read
without the YAML:

1. **Build** in a `rockylinux/rockylinux:9` container (`packaging/ci-build.sh`), so dimna is
   compiled against the oldest supported distribution's own headers and libraries: the
   development packages, Zig and nfpm downloaded and checked against the sha256 written in
   the workflow, `zig build test`, `zig build release`, then `packaging/make-packages.sh`
   (nfpm, `packaging/nfpm.yaml`) writes the `.deb` and `.rpm` from the glibc release folder.
   For a tag the tag must equal `v` + `build.zig.zon`'s version; an untagged run's packages are
   versioned `<version>-dev.g<commit>`.
2. **Test** in Ubuntu 22.04 and 24.04, Debian 12 and 13, Rocky 9 and Fedora containers
   (`ci-test-install.sh package`): the package installs with apt or dnf from that
   distribution's own repositories, every file is where install.md's table says and equal to the
   checkout's, the groups exist, `dimna --help` and the recording test pass, and after removal
   no file is left and the groups are kept. The musl tarball's `dimna-headless` is tested in
   `ghcr.io/void-linux/void-musl`; its `dimna --help` too, but not yet as a requirement (it has
   never been run). No GPU and no Wayland: the windows are not tested.
3. **macOS** on an Apple silicon runner (`packaging/ci-macos.sh`): the tests, drawing
   ones included, and `dimna-macos-arm64.zip` with `dimna.app`
   (`packaging/make-macos-app.sh`).
4. **Windows** on an x86_64 runner (`packaging/ci-windows.sh`, under Git's bash): the tests,
   a ReleaseSafe build
   for the baseline CPU, `dimna --help`, the simulator recording for 5 s, and
   `dimna-windows-x86_64.zip` with both programs, the reader, the board's driver
   (`libonidriver_ft600.dll`) and FTDI's `FTD3XX.dll` that it needs (`vendor/ftd3xx`,
   FTDI's and under FTDI's terms, which are in the zip). That the driver loads is checked;
   there is no board on a runner. The installer `dimna-windows-x86_64-setup.exe` is made
   from the same folder with Inno Setup (`packaging/windows/dimna.iss`) and tried:
   installed for the runner's user, the installed programs run, uninstalled.
5. **Release**, for a tag, only when everything passed: a **draft** GitHub release with the
   tarballs, packages, the Mac's zip, the Windows zip and installer and `SHA256SUMS`. The owner reads and
   publishes it; the workflow never publishes.

**What the build machine needs:** what a normal build needs, plus `tar`, `gzip`, `readelf`
and `objdump` (binutils) and GNU `sort`; `git` for `COMMIT` (it says `unknown` without).

**The check.** Before a tarball is packed, `packaging/check-release.sh` reads each binary:
`readelf -d` must list only the six libraries, libc, libm and the dynamic loader (never
HarfBuzz or FriBidi, which dimna opens at run time only for Persian), and `objdump -T` must
show no `GLIBC_` version above 2.34. Anything else fails the release, and that target gets
no tarball (the other target's may still be written; the build exits with an error). What it
printed is the tarball's `CHECK`.

**How the system libraries are found.** For any target other than the native one (and a
glibc version or musl makes it another), Zig searches none of the system's header or library
folders. `build.zig` hands the release build the folders Zig would search for a native build
(`std.zig.system.NativePaths`: `/usr/local/include`, `/usr/include/<triple>`, `/usr/include`;
`/usr/local/lib`, `/usr/lib/<triple>`, `/lib64`, `/lib`, `/usr/lib64`, `/usr/lib`,
`/lib/<triple>`, plus `C_INCLUDE_PATH` and `LIBRARY_PATH`), those that exist. Headers come
after Zig's own C library headers (`-idirafter`), so glibc 2.34's or musl's declarations are
the ones used; libraries are `-L` folders. pkg-config runs as for a normal build, whatever
the target: it gives the `-I` folders (FreeType's `freetype2`, `libpng16`) and the `-l`
names, from the system's `.pc` files (`PKG_CONFIG_PATH` works as usual).

This machine's libraries are only linked against: the target's own copies are loaded at run
time. Built against a newer glibc, they reference symbol versions the 2.34 stubs lack
(on Arch, `__isoc23_strtol@GLIBC_2.38` and `sqrtf@GLIBC_2.43`, among others, from libasound,
libvulkan and libxkbcommon), so the
glibc link allows undefined symbols in shared libraries (`--allow-shlib-undefined`); what
dimna itself needs is what the check reads. The headers are this machine's too: a function
newer than the oldest supported distribution's library would link here and fail to load
there. Nothing checks that yet; `ldd -r bin/dimna` on the target would show it.

**musl.** Both programs build. `dimna` is linked dynamically against this machine's
glibc-built libraries, only to resolve names. (It links even without
`--allow-shlib-undefined`: lld seems not to check a library's own needs when what that
library needs, here glibc's `libc.so.6`, is not in the link.) It asks for
`/lib/ld-musl-x86_64.so.1` and the same sonames, which a musl system's builds of those
libraries have. It has not been run: that needs a musl system (a Void musl root, say).
`dimna-headless` is static, so it runs on any x86_64 Linux, but a static musl program cannot
`dlopen`: `--driver d3xx` (liboni's ft600 driver on FTDI's D3XX, itself built for glibc) is
not available there; the default `--driver usb` is built in. liboni includes glibc's
`<execinfo.h>` and uses nothing from it; for musl the build supplies an empty one.

