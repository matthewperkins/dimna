# FTDI's D3XX library for Windows (x86_64), version 1.3.0.10

These three files are FTDI's (Future Technology Devices International Limited), not dimna's,
and are here unchanged, byte for byte, from `FTD3XXLibrary_1.3.0.10.zip` as the owner downloaded it from FTDI's site
(ftdichip.com, the D3XX drivers page) on 2026-11-30:

| file | what it is | sha256 |
|---|---|---|
| `FTD3XX.h` | the library's header | `3786edb7124d710392feb2c4f47bf275ff0811c1da4e0c663dba2d7a67a9cd00` |
| `x64/DLL/FTD3XX.lib` | the import library for the DLL | `b981523711b0477622ed6c71e3f1cfee431ee186763e2a75d4aca1c72f0d64ad` |
| `x64/DLL/FTD3XX.dll` | the library | `3c0fc158fd4aa604c526d58ed8274ae830d53e69e01210cc5b5fa54ec5a9b7c0` |

(The zip: `0fa41cbc47e0bc407ce0ae536ef7dafb7a2a1df9fdb022417140ae4b1c4b900f`. Its 32-bit
and static libraries and its release notes are not here: nothing uses them.)

They are laid out as the zip unpacks, so `-Dftd3xx=<another folder>` can name a different
version's in their place (`build.zig`, `addFt600Driver`).

## Their licence

Not dimna's licence: these files are not under the GPL. FTDI's terms are in the notice at
the top of `FTD3XX.h`, which must stay as it is. It says, among the disclaimers:

> FTDI DRIVERS MAY BE USED ONLY IN CONJUNCTION WITH PRODUCTS BASED ON FTDI PARTS.
>
> FTDI DRIVERS MAY BE DISTRIBUTED IN ANY FORM AS LONG AS LICENSE INFORMATION IS NOT MODIFIED.

The acquisition board's USB chip is FTDI's FT600. A Windows release of dimna carries
`FTD3XX.dll` beside `libonidriver_ft600.dll`, with this notice (`licenses/FTDI-D3XX.txt`).

## What uses them

Only the Windows build of liboni's FT600 driver (`vendor/liboni/drivers/ft600`), which
becomes `libonidriver_ft600.dll` and is linked against `FTD3XX.dll`. dimna's own code
includes nothing from here. The driver imports FTDI's functions by number, as FTDI's
import library has them, so the DLL and the import library go together: replace both or
neither.

The header declares the call that writes the chip's configuration. Nothing of dimna's or
liboni's calls it; a test in `src/ft600.zig` fails if a file under `src/` or
`vendor/liboni/` names it (see `docs/hardware.md`).

The kernel driver (FTDI's `FTDIBUS3.SYS`, 1.3.0.10 or newer) is a separate package that
Windows installs; it is not here.
