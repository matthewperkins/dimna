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
# recording for 5 s; with OUT_DIR, dimna-windows-x86_64.zip is then made there, and the
# installer dimna-windows-x86_64-setup.exe, which is tried (installed, run, uninstalled).
# No board is touched: there is none.
#
# The zip has the board's driver: libonidriver_ft600.dll (liboni's, built here) and FTDI's
# FTD3XX.dll that it needs (vendor/ftd3xx, FTDI's and under FTDI's licence, which goes
# into the zip with it). That the driver loads is checked; no board answers on a runner.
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

# dimna.exe is a windowed program: its output is read through a pipe here.
zig-out/bin/dimna.exe --help 2>&1 | grep -q -- '--sim' || fail "dimna --help failed"

rec=$work/rec
mkdir "$rec"
DIMNA_TEST_DISK_RESERVE_GB=1 zig-out/bin/dimna-headless.exe --sim 32,16 --seconds 5 --record "$rec" >"$work/headless.log" 2>&1 || {
    cat "$work/headless.log"
    fail "dimna-headless --sim failed"
}
grep -E '^summary|^CLEAN' "$work/headless.log"
grep -q '^CLEAN' "$work/headless.log" || fail "the simulator run was not CLEAN"
grep -q 'dropped=0 gaps=0 bad=0' "$work/headless.log" || fail "the simulator run lost samples"

# The board's driver must load (it needs FTD3XX.dll beside it). There is no board here, so
# opening it fails, but not for want of the driver.
[ -f zig-out/bin/libonidriver_ft600.dll ] || fail "libonidriver_ft600.dll was not built"
[ -f zig-out/bin/FTD3XX.dll ] || fail "FTD3XX.dll is not beside the programs"
timeout 120 zig-out/bin/dimna-headless.exe --seconds 1 >"$work/board.log" 2>&1 && fail "dimna-headless opened a board on a machine that has none"
cat "$work/board.log"
grep -q 'using libonidriver_ft600.dll from' "$work/board.log" || fail "the driver was not found beside the program"
grep -q 'could not open the board' "$work/board.log" || fail "dimna-headless failed some other way than at opening the board"
if grep -q 'DriverNotFound' "$work/board.log"; then fail "the driver did not load"; fi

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
    cp zig-out/bin/dimna.exe zig-out/bin/dimna-headless.exe zig-out/bin/libonidriver_ft600.dll zig-out/bin/FTD3XX.dll "$stage/"
    cmp -s vendor/ftd3xx/x64/DLL/FTD3XX.dll "$stage/FTD3XX.dll" || fail "FTD3XX.dll is not the one in vendor/ftd3xx"
    cp tools/dimna_read.py "$stage/tools/"
    cp README.md "$stage/"
    cp LICENSE "$stage/licenses/dimna.LICENSE"
    cp vendor/liboni/LICENSE "$stage/licenses/liboni.LICENSE"
    cp vendor/stb/LICENSE "$stage/licenses/stb.LICENSE"
    cp vendor/master8/LICENSE "$stage/licenses/master8.LICENSE"
    vk_licence=$(find zig-pkg -maxdepth 2 -name LICENSE -path '*vulkan*' | head -n 1)
    [ -n "$vk_licence" ] || fail "vulkan-zig's LICENSE was not found under zig-pkg/"
    cp "$vk_licence" "$stage/licenses/vulkan-zig.LICENSE"
    # FTDI's terms for FTD3XX.dll: the notice at the top of their header, as it is (up to
    # the end of that comment), after two lines saying what it is about.
    {
        printf 'FTD3XX.dll is FTDI'"'"'s D3XX library (version 1.3.0.10), unchanged, and is not under\r\n'
        printf 'dimna'"'"'s licence. FTDI'"'"'s notice, from the top of their FTD3XX.h:\r\n\r\n'
        sed '/^--\*\//q' vendor/ftd3xx/FTD3XX.h
    } >"$stage/licenses/FTDI-D3XX.txt"
    grep -q 'MAY BE DISTRIBUTED IN ANY FORM' "$stage/licenses/FTDI-D3XX.txt" || fail "FTDI's notice was not found in their header"
    cat >"$stage/WINDOWS.txt" <<TXT
dimna $version for Windows (x86_64, baseline CPU, ReleaseSafe), commit $(git describe --always --dirty --abbrev=12 2>/dev/null || echo unknown)

dimna.exe               the display, the control window and the tiles (needs a Vulkan driver)
dimna-headless.exe      acquisition and recording without windows
libonidriver_ft600.dll  the fallback for a board on FTDI's older driver (see below):
                        liboni's FT600 driver, which the programs then load
FTD3XX.dll              FTDI's D3XX library, which that fallback needs: FTDI's, not
                        dimna's, and under FTDI's terms (licenses/FTDI-D3XX.txt)
tools/dimna_read.py     the reference reader for recordings (Python 3.11+, numpy)

Keep the four files of this folder together.

dimna.exe opens no console window. Started from a terminal it writes its log there;
started from the Start menu, a shortcut or Explorer, to %LOCALAPPDATA%\\dimna\\dimna.log.

Without a board:   dimna.exe --sim 32,16
With the board:    dimna.exe
The board needs the "FTDI D3XX driver" that the Open Ephys GUI's installer sets up.
With the one from GUI 1.1.0 or newer (D3XX 1.4; Device Manager shows "Open Ephys FT600
USB board") dimna reaches the board with its own code and uses neither DLL. With the
older one (1.3.0.10; "FTDI FT600 USB 3.0 Bridge Device") it uses the two DLLs. It finds
out which by itself; --driver usb or --driver d3xx asks for one.

Licences of the code in these programs are in licenses/.
TXT
    mkdir -p "$1"
    out=$(cd "$1" && pwd)
    rm -f "$out/dimna-windows-x86_64.zip"
    (cd "$work" && 7z a -tzip -bso0 "$out/dimna-windows-x86_64.zip" dimna-windows-x86_64)
    ls -l "$out/dimna-windows-x86_64.zip"

    # The installer, from the same folder (packaging/windows/dimna.iss; Inno Setup 6, which
    # GitHub's Windows runner has). Then tried: installed without a word into a folder
    # here for this user, the installed program run, and uninstalled again. It makes Start
    # menu entries for the runner's user for that long; no driver, nothing for all users.
    iscc=$(command -v ISCC.exe || command -v iscc || true)
    [ -n "$iscc" ] || iscc="/c/Program Files (x86)/Inno Setup 6/ISCC.exe"
    if [ ! -x "$iscc" ]; then
        [ -z "${GITHUB_ACTIONS:-}" ] || fail "Inno Setup (ISCC.exe) was not found: no installer"
        echo "ci-windows: no Inno Setup (ISCC.exe) here; the installer was not made"
        exit 0
    fi
    setup=$out/dimna-windows-x86_64-setup.exe
    rm -f "$setup"
    DIMNA_VERSION=$version DIMNA_STAGE=$(cygpath -w "$stage") DIMNA_OUT=$(cygpath -w "$out") \
        "$iscc" "$(cygpath -w "$root/packaging/windows/dimna.iss")" >"$work/iscc.log" 2>&1 || {
        cat "$work/iscc.log"
        fail "Inno Setup failed"
    }
    [ -f "$setup" ] || fail "the installer was not written"
    ls -l "$setup"
    dest=$work/installed
    # MSYS_NO_PATHCONV: the options begin with a slash, and are not paths.
    MSYS_NO_PATHCONV=1 "$setup" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CURRENTUSER "/DIR=$(cygpath -w "$dest")" "/LOG=$(cygpath -w "$work/setup.log")" || {
        cat "$work/setup.log" 2>/dev/null || true
        fail "the installer failed"
    }
    for f in dimna.exe dimna-headless.exe libonidriver_ft600.dll FTD3XX.dll WINDOWS.txt licenses/dimna.LICENSE tools/dimna_read.py unins000.exe; do
        [ -f "$dest/$f" ] || fail "installed, but $f is not there"
    done
    cmp -s "$stage/dimna.exe" "$dest/dimna.exe" || fail "the installed dimna.exe is not the one built"
    "$dest/dimna.exe" --help 2>&1 | grep -q -- '--sim' || fail "the installed dimna --help failed"
    "$dest/dimna-headless.exe" --sim 32,16 --seconds 2 >"$work/installed.log" 2>&1 || {
        cat "$work/installed.log"
        fail "the installed dimna-headless --sim failed"
    }
    grep -q '^CLEAN' "$work/installed.log" || fail "the installed simulator run was not CLEAN"
    MSYS_NO_PATHCONV=1 "$dest/unins000.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART || fail "the uninstaller failed"
    # The uninstaller hands over to a copy of itself and returns before that has finished.
    n=0
    while [ -e "$dest/dimna.exe" ] && [ "$n" -lt 30 ]; do
        sleep 1
        n=$((n + 1))
    done
    [ ! -e "$dest/dimna.exe" ] || fail "uninstalled, but dimna.exe is still there"
    echo "PASS: Windows installer (made, installed, run, uninstalled)"
fi
