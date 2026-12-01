#!/bin/sh
# What the release workflow's Windows job runs (.github/workflows/release.yml), on an
# x86_64 Windows runner under Git's bash; it can be run by hand in Git Bash too:
#
#   ZIG_VERSION=... ZIG_WINDOWS_SHA256=... packaging/ci-windows.sh test
#   ZIG_VERSION=... ZIG_WINDOWS_SHA256=... packaging/ci-windows.sh build [OUT_DIR]
#
# Both download Zig and check it against the sha256 given. `test`: `zig build test` (the
# core's tests and the GUI's; no window is opened and nothing is played). `build`: a
# ReleaseSafe build for the baseline x86-64 CPU, `dimna --help`, and `dimna-headless --sim`
# recording for 5 s; with OUT_DIR, dimna-windows-x86_64.zip is then made there.
# No board is touched: there is none.
#
# The zip has no driver for the board: libonidriver_ft600.dll is built against FTDI's D3XX
# library, which is FTDI's to give out and is not in this repository (`-Dftd3xx`, see
# docs/hardware.md). What is in it runs the simulator and reads recordings.
set -eu

: "${ZIG_VERSION:?}" "${ZIG_WINDOWS_SHA256:?}"

fail() {
    echo "ci-windows: $*" >&2
    exit 1
}

case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*) ;;
*) fail "this is for Windows (Git's bash)" ;;
esac
mode=${1:-}
case "$mode" in
test | build) shift ;;
*) fail "say what to do: test, or build [OUT_DIR]" ;;
esac

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/dimna-ci-windows-XXXXXX")
cleanup() {
    case "$work" in
    */dimna-ci-windows-*) rm -rf "$work" ;;
    esac
}
trap cleanup EXIT

zig_zip=zig-x86_64-windows-$ZIG_VERSION.zip
# ziglang.org first, then community mirrors, each try with a time limit (see ci-macos.sh).
# Whatever serves the file, it is checked against the sha256 the workflow gives.
got=
for base in "https://ziglang.org/download/$ZIG_VERSION" "https://pkg.machengine.org/zig" "https://zigmirror.hryx.net/zig" "https://zig.linus.dev/zig"; do
    echo "ci-windows: fetching $base/$zig_zip"
    if curl -fsSL --connect-timeout 20 --max-time 300 -o "$work/$zig_zip" "$base/$zig_zip" &&
        (cd "$work" && echo "$ZIG_WINDOWS_SHA256  $zig_zip" | sha256sum -c -); then
        got=1
        break
    fi
    rm -f "$work/$zig_zip"
done
[ -n "$got" ] || fail "could not download $zig_zip with the right checksum from ziglang.org or a mirror"
(cd "$work" && unzip -q "$zig_zip")
PATH=$work/zig-x86_64-windows-$ZIG_VERSION:$PATH
zig version

cd "$root"
# The target is named both times: Zig's own C library and headers (the gnu ABI), whatever
# compilers the machine has, and the baseline x86-64 CPU, as the Linux release is.
if [ "$mode" = test ]; then
    zig fmt --check src build.zig
    zig build test --summary all -Dtarget=x86_64-windows-gnu
    echo "PASS: Windows tests"
    exit 0
fi
zig build --release=safe -Dtarget=x86_64-windows-gnu

zig-out/bin/dimna.exe --help >/dev/null 2>&1 || fail "dimna --help failed"

rec=$work/rec
mkdir "$rec"
DIMNA_TEST_DISK_RESERVE_GB=1 zig-out/bin/dimna-headless.exe --sim 32,16 --seconds 5 --record "$rec" >"$work/headless.log" 2>&1 || {
    cat "$work/headless.log"
    fail "dimna-headless --sim failed"
}
grep -E '^summary|^CLEAN' "$work/headless.log"
grep -q '^CLEAN' "$work/headless.log" || fail "the simulator run was not CLEAN"
grep -q 'dropped=0 gaps=0 bad=0' "$work/headless.log" || fail "the simulator run lost samples"

# The reference reader checks every chunk, where there is a Python that can run it.
session=$(find "$rec" -mindepth 1 -maxdepth 1 -type d | head -n 1)
[ -n "$session" ] || fail "no recording was written"
if python -c 'import sys, numpy; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
    python tools/dimna_read.py "$session" | tail -n 3
else
    echo "ci-windows: no Python 3.11+ with numpy; the recording was not read back"
fi
echo "PASS: Windows build"

# With an output folder: the zip there, for the release. No version in its name, so that
# releases/latest/download/dimna-windows-x86_64.zip is always the newest.
if [ "$#" -ge 1 ]; then
    version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)",[[:space:]]*$/\1/p' build.zig.zon)
    stage=$work/dimna-windows-x86_64
    mkdir -p "$stage/licenses" "$stage/tools"
    cp zig-out/bin/dimna.exe zig-out/bin/dimna-headless.exe "$stage/"
    cp tools/dimna_read.py "$stage/tools/"
    cp README.md "$stage/"
    cp LICENSE "$stage/licenses/dimna.LICENSE"
    cp vendor/liboni/LICENSE "$stage/licenses/liboni.LICENSE"
    cp vendor/stb/LICENSE "$stage/licenses/stb.LICENSE"
    vk_licence=$(find zig-pkg -maxdepth 2 -name LICENSE -path '*vulkan*' | head -n 1)
    [ -n "$vk_licence" ] || fail "vulkan-zig's LICENSE was not found under zig-pkg/"
    cp "$vk_licence" "$stage/licenses/vulkan-zig.LICENSE"
    cat >"$stage/WINDOWS.txt" <<TXT
dimna $version for Windows (x86_64, baseline CPU, ReleaseSafe), commit $(git describe --always --dirty --abbrev=12 2>/dev/null || echo unknown)

dimna.exe            the display, the control window and the tiles (needs a Vulkan driver)
dimna-headless.exe   acquisition and recording without windows
tools/dimna_read.py  the reference reader for recordings (Python 3.11+, numpy)

Try it without a board:   dimna.exe --sim 32,16

The board is not usable with these files alone. Its driver, libonidriver_ft600.dll, is
built against FTDI's D3XX library, which is not dimna's to give out: get FTDI's D3XX
library and driver (1.3.0.10 or newer) from ftdichip.com and build dimna from source
with -Dftd3xx=<the folder the library unpacks to>. docs/hardware.md has the details.

Licences of the code in these programs are in licenses/.
TXT
    mkdir -p "$1"
    out=$(cd "$1" && pwd)
    rm -f "$out/dimna-windows-x86_64.zip"
    (cd "$work" && 7z a -tzip -bso0 "$out/dimna-windows-x86_64.zip" dimna-windows-x86_64)
    ls -l "$out/dimna-windows-x86_64.zip"
fi
