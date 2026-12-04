# Installing dimna, reaching the board, and the headless program

[Back to the README](../README.md)

Pick your system: **[Windows](#windows)** (a zip) · **[macOS](#macos)** (an app) ·
**[Linux](#linux)** (a `.deb`, an `.rpm` or a tarball). Every one of them can be tried
without a board, on simulated headstages. Downloads are on the repository's
[release page](https://github.com/matthewperkins/dimna/releases/latest). Building from
source is in [building.md](building.md); what to do after installing, in
[getting-started.md](getting-started.md).

## Windows

Windows 10 or 11, x86_64.

1. **Download the installer:**
   [dimna-windows-x86_64-setup.exe](https://github.com/matthewperkins/dimna/releases/latest/download/dimna-windows-x86_64-setup.exe).
2. **Run it.** It is not signed, so Windows shows "Windows protected your PC" the first
   time: "More info", then "Run anyway". Choose "Install for me only" (no administrator
   rights are asked for) or for everyone.
3. **Start dimna from the Start menu:** "dimna (simulator, no board)" to try it on
   simulated headstages, "dimna" with the board.

For the board, install the Open Ephys GUI (1.1.0 or newer) and let its installer set up
the "FTDI D3XX driver": that is all dimna needs, and dimna's installer brings no driver
of its own. The two programs can be used on one machine, one at a time.

What to know afterwards:

- **Starting.** dimna shows its icon and version at once, while the graphics and the
  board come up. With no board answering it says so in a dialog and offers the simulator.
- **The log.** There is no console window. The log is
  `%LOCALAPPDATA%\dimna\dimna.log`, and "Show log" in the control window opens it.
- **Config and recordings.** The config file is `%APPDATA%\dimna\config.toml` (dimna
  writes one with every setting commented out the first time), and recordings go to
  `dimna-recordings` in your user folder unless it says otherwise.
- **Graphics.** It needs a graphics driver with Vulkan (NVIDIA's, AMD's and Intel's have
  it).
- **Frames.** By default one frame a refresh is queued and the traces scroll evenly, a
  refresh or two behind the signal (not measured). `--tearing`, or `tearing = true` in
  the config, shows each frame at once: the quickest, and it may tear.
- **Updating and removing.** A newer installer installs over an older one. "Installed
  apps" in Settings removes dimna; the config, the notes, the log and the recordings stay.
- **The board's driver.** Device Manager lists the board as "Open Ephys FT600 USB board".
  A machine still on the older driver from GUI 0.6 works too
  ("[Reaching the board](#reaching-the-board)").
- **Checking the download.** `SHA256SUMS` on the release page has the installer's checksum.

### Without the installer: the zip

The same files in a folder of your own choosing, with nothing added to the Start menu:
`dimna-windows-x86_64.zip` on the release page. Keep the folder's files together
(`WINDOWS.txt` in it says what each is). From a terminal:

    .\dimna.exe --sim 32,16      # simulated headstages: no board needed
    .\dimna.exe                  # the board
    .\dimna-headless.exe ...     # acquisition and recording without windows

Started from a terminal, dimna writes its log there, and the prompt comes back at once
(a shell does not wait for a windowed program; `.\dimna.exe | Out-Host` waits).
Fetched with `curl.exe -L -O <the zip's address>` and not a browser, Windows does not
mark the programs as downloaded and ask before each start.

How far Windows has been tried, and the record of the port, are in
[plans/windows-port.md](plans/windows-port.md).

## macOS

Apple silicon. Nothing has to be installed besides the app: no driver for the board, no
fonts, no libraries. Tried on macOS 27 (the owner's Mac) and 26 (the release workflow's
runner).

Each release has `dimna-macos-arm64.zip`: `dimna.app`, made and checked by
`packaging/make-macos-app.sh` in the release workflow. In a terminal:

    cd ~/Downloads && curl -L -O https://github.com/matthewperkins/dimna/releases/latest/download/dimna-macos-arm64.zip \
      && unzip -o dimna-macos-arm64.zip && mv dimna.app /Applications/

- **Why `curl`.** The app is signed ad hoc (no Apple Developer ID is paid for, so it is
  not notarized). What `curl` downloads is not marked as quarantined, so it opens at once.
  A copy downloaded with a browser is held back by Gatekeeper ("cannot be opened because
  the developer cannot be verified"): then either System Settings, Privacy & Security,
  "Open Anyway" once, or `xattr -dr com.apple.quarantine /Applications/dimna.app`.
- **Which macOS.** The app needs the macOS of the machine it was built on, or newer (the
  release's notes say which; `LSMinimumSystemVersion` in its Info.plist). It has not been
  built for, or tried on, anything older.
- **Starting it.** From Launchpad, Spotlight or the Dock it opens the board, as
  `dimna` without options does. If no board answers, a dialog says so and offers the
  simulator (two simulated headstages), so that the app can be tried without a board.
  `open -a dimna --args --sim 32,16` gives it options (here the simulator at once).
  `~/.config/dimna/config.toml` is read as always. An app started this way has no `LANG`,
  so it shows English unless the config has `language`.
- **The log** of an app started that way is `~/Library/Logs/dimna/dimna.log` (it starts
  afresh past 5 MB, keeping the last as `dimna.log.1`).
- **From a terminal**, the programs are inside the app, and log to the terminal:

      /Applications/dimna.app/Contents/MacOS/dimna --sim 32,16
      /Applications/dimna.app/Contents/MacOS/dimna-headless --seconds 600 --record ~/somewhere

  or, to have them on the `PATH`:
  `sudo ln -sf /Applications/dimna.app/Contents/MacOS/dimna /usr/local/bin/dimna` (and
  the same for `dimna-headless`). `tools/dimna_read.py` and the licences are in
  `dimna.app/Contents/Resources/`.

What a Mac does differently:

- **Frames.** By default they wait for the refresh: an even scroll, about 20 ms from
  sample to screen on a 60 Hz MacBook Air. `--tearing` shows them at once: fullscreen
  (`--monitor "Built-in Retina Display"`, or another screen's name as macOS shows it;
  a name that is not there lists those that are), about 7 ms as macOS reports it with
  little else running, 16 ms with many applications open. In a window it is as quick only
  while it is in front and nothing else on the screen is redrawing. Not tried: two
  screens, a 120 Hz screen.
- **Fullscreen** is a borderless window above the menu bar, with the menu bar and the
  Dock hidden while dimna is in front (not a Space of its own). On one screen it covers
  dimna's other windows; with a second screen they go there.
- **Keys.** Command combinations are the system's (Cmd-Q closes dimna's windows as their
  close buttons do; Cmd-Tab, Cmd-H and Cmd-M work). There is no input method and no
  press-and-hold accent menu in notes. Scrolling follows the system's "natural scrolling"
  setting; a trackpad's glide after the fingers lift is ignored.
- **Fonts.** `font` in the config is a family name; `sans-serif` is the system's
  interface font, `monospace` Menlo. A family that is not installed is replaced by
  `sans-serif` and is never downloaded.
- **Sound.** The system's default output device, at its own rate (on a MacBook Air's
  speakers the device adds 31.6 ms, most of it the speakers' own).
- **Staying awake.** While acquisition runs dimna holds a power assertion ("dimna is
  acquiring" in `pmset -g assertions`), so the Mac does not sleep for being idle. It does
  **not** keep a Mac awake whose lid is closed without an external display, nor one put
  to sleep from the menu: close the lid and acquisition stops.
- **Syncing.** Once a second the recorder makes its files durable with `F_FULLFSYNC`,
  which makes the drive write its own cache: about 17 ms a second for a 48-channel
  recording on the internal disk.
- **Priority and memory.** The acquisition thread asks for a Mach time-constraint policy
  (nothing to set up, no group); no memory is locked (macOS has no `mlockall`).

## Linux

x86_64, with a Wayland session for the windows (`dimna-headless` needs none). In short,
for a `.deb` or an `.rpm`:

    sudo apt install ./dimna_<version>-1_amd64.deb     # or: sudo dnf install ./dimna-<version>-1.x86_64.rpm
    sudo usermod -aG dimna,realtime $USER              # then log out and in
    dimna --sim 32,16                                  # simulated headstages: no board needed

The rest of this section has which file is for which distribution, what the packages
set up, and the tarballs.


### Which file

The Linux files on the repository's GitHub release page are a `.deb`, an `.rpm`, two
tarballs and `SHA256SUMS`, made by the release workflow ([building.md](building.md)),
never by hand. All are x86_64 only.

| file | for |
|---|---|
| `dimna_<version>-1_amd64.deb` | Debian 12 and 13, Ubuntu 22.04 and 24.04, and newer |
| `dimna-<version>-1.x86_64.rpm` | Rocky, Alma and RHEL 9, Fedora |
| `dimna-<version>-x86_64-linux-gnu.tar.gz` | any other glibc distribution (glibc 2.34 or newer) |
| `dimna-<version>-x86_64-linux-musl.tar.gz` | Void musl (see "musl" below) |

Check a download with `sha256sum -c --ignore-missing SHA256SUMS`.

### The .deb or .rpm

apt or dnf installs the libraries dimna needs from the distribution's own repositories (the
Wayland client library, the Vulkan loader, FreeType, fontconfig, xkbcommon, ALSA). The
package installs:

| where | what |
|---|---|
| `/usr/bin/dimna`, `/usr/bin/dimna-headless` | the programs |
| `/usr/lib/udev/rules.d/60-dimna-ft60x.rules` | the board's udev rule (below) |
| `/etc/security/limits.d/99-dimna-realtime.conf` | real-time priority 95 and unlimited locked memory for the `realtime` group |
| `/usr/share/applications/dimna.desktop`, `/usr/share/icons/hicolor/*/apps/dimna.*` | the menu entry (with a "simulated board" action) and the icon |
| `/usr/libexec/dimna/dimna-desktop-launch` | what the menu entry runs: `/usr/bin/dimna`, its output appended to `~/.local/state/dimna/dimna.log` |
| `/usr/share/dimna/` | the simulator action's config; `tools/dimna_read.py`, the reference reader |
| `/usr/share/doc/dimna/` | README, licences, the build's `BUILD-INFO`, `COMMIT` and `CHECK` |

After installing, it creates the system groups `dimna` and `realtime` if they are missing,
reloads udev's rules and re-applies them to USB devices of vendor 0403 (FTDI) only. It
**never adds anyone to a group**. Who may open the board, per the udev rule:

- whoever has the **active local session** (logged in at the machine), while it is active,
  including programs they start over SSH or a VNC that shares that desktop (udev's
  `uaccess`);
- members of the **`dimna` group**, at any time, also with nobody logged in at the machine
  (e.g. remotely after a reboot). The device node is root's, mode 0660; nobody else.

To record with real-time priority you must be in `realtime`; to reach the board without a
local session, in `dimna`. Add yourself to both, then **log out and in** (group membership
and limits are read at login):

    sudo usermod -aG dimna,realtime $USER

Then check, after logging in again: `ulimit -r` prints 95, `ulimit -l` prints `unlimited`.

An installation from before 0.3 may still have `rtprio 80` in that file: change the line
to `@realtime - rtprio 95` and log out and in, or the acquisition thread runs level with
PipeWire's audio thread instead of above it (the log says so; "Run" below has why).
An older rule for the same board (an Open Ephys install's `/etc/udev/rules.d/*ft600*.rules`
with `MODE="0666"`) still applies alongside; remove it if only the `dimna` group should reach
the board.

Removing the package (`sudo apt purge dimna` or `sudo dnf remove dimna`) removes every file
above. The groups stay, with their members: other programs may use them.

### A tarball

Unpack it anywhere (no root) and run `bin/dimna` or `bin/dimna-headless`. The machine needs
the same libraries as above (not their development files). Then:

    dimna-<version>-x86_64-linux-gnu/packaging/install-user.sh

installs the menu entry and icon for you (`~/.local/share/applications/dimna.desktop`,
`~/.local/share/icons/hicolor`), pointing at this unpacked folder (move it and run the script
again). It does not use root: it **prints** the root steps for you to read and run (the two
groups, the udev rule into `/etc/udev/rules.d/`, the limits file into
`/etc/security/limits.d/`, `usermod`). It ends with checks, which
`install-user.sh --check` runs alone (exit status 1 if something needs doing):

- the board's device node is readable and writable by you, if the board is plugged in (found
  through `/sys/bus/usb/devices`, vendor 0403; the node is never opened);
- `ulimit -r` at least 95 (the acquisition thread asks for 90, above PipeWire's audio thread
  inside dimna, which asks for 88 and gets what the limit allows) and `ulimit -l` unlimited;
- the optional fonts: Noto Sans CJK SC, only for Chinese; Noto Sans Arabic or Vazirmatn,
  and HarfBuzz and FriBidi, only for Persian;
- a Wayland session (the windows need one; `dimna-headless` does not).

## Reaching the board

On every system dimna reaches the board's USB chip with its own code, and nothing of
FTDI's runs in the program. What each system needs for that:

| | needs | set up by |
|---|---|---|
| Windows | FTDI's D3XX driver, 1.4 or newer | the Open Ephys GUI's installer, from GUI 1.1.0 |
| macOS | nothing | |
| Linux | a udev rule | the `.deb` or `.rpm`; a tarball's `install-user.sh` prints it |

FTDI's own library is the fallback (`--driver d3xx`): on Windows dimna takes it by
itself for a board still on FTDI's older driver, and on Linux it can be asked for.
[hardware.md](hardware.md) has the whole of it: what is open and what is not, both
Windows drivers, the fallback, and what was measured.

## Run: the headless program

    dimna-headless --seconds 600 --16ch A1 --aux --adc --record ~/oez-test

`--16ch A1` is needed on the rig (16-channel headstage on an RHD2132). Prints one status line
per second and `CLEAN` at the end if nothing was lost (exit status 0). Record to disk, not
`/tmp`.

The acquisition thread runs SCHED_FIFO (needs rtprio, e.g. the `realtime` group) and locks
memory. It asks for priority 90: above PipeWire's audio thread inside dimna (`data-loop.0`,
which asks for 88 and gets what the limit allows), so sound can never hold acquisition up.
If 90 is refused it takes the most the limit (`ulimit -r`) allows and logs a warning saying
so and that the limit should be 95 (`packaging/99-dimna-realtime.conf`); if that is refused
too, it runs at normal priority, also with a warning. (That is Linux; macOS and Windows
have their own ways of asking, with nothing to set up.) It never waits on readers: the
recorder and other readers take blocks from a preallocated ring (30 s when recording).
