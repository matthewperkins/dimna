# master8

The library part of master8, a program that drives an A.M.P.I. Master-8 pulse
generator over its serial line, by the same author as dimna (MIT, see `LICENSE`).

Source: https://github.com/matthewperkins/master8, commit
`f58e587dbbd45cfdfe628d9bc9c54d3dbb7cb547` (2026-12-10), copied unmodified:

| file | sha256 |
|---|---|
| `src/root.zig` | `9bb98b627b7f697d592a6f12ffd30b8b9640601fedb33f282f14186be58a8ea9` |
| `src/protocol.zig` | `65bd90fecb9fd5b2090797bed72b5d38bd9da9100dc0d59c2236474e234fcb07` |
| `src/readback.zig` | `559ebe7e2624f35c6d3429b9cacd5682cd96d0016ad079e3675d102110f68f13` |
| `src/sim.zig` | `57ac2020a75940fccc14fc9883c9a742695e46045f2adb8c10b27561760876ca` |
| `src/serial.zig` | `c92a1e0e3635dcd7c54e86452975e45f00918e5ddba5d832f3c2a8bc9bb817d2` |
| `src/serial_posix.zig` | `f31c9e04540382bfa209142ae05286139cfd31d62bfafe99dc1be4cff99949fa` |
| `src/serial_windows.zig` | `8e8e25e3889af3276d3a1d408b8749ba86bd8e244f32f381d795f9ea41520ac6` |
| `src/ports.zig` | `4e6f30c4dfcb5f7571092af924ea7f6bab0d76afe4c659191aba707fc6fae95d` |
| `src/device.zig` | `c8ab576c509a73c936bf2cb82ad4e8b67adbac3dbb19dd5ad7881600d8ac8b6c` |

`testdata/` holds the four replies of the real box that the library's own tests are
checked against (master8's `testdata/probe-2026-12-04-8N1/`, files 01 to 04).
`zig build test` runs those tests too.

What dimna uses: `protocol` (the keystrokes and the manual's limits), `readback` (the
parser of the box's CHECK replies), `sim` (a fake box, under dimna's
`DIMNA_TEST_MASTER8=fake`) and `serial` (the port). It does not use `device` or
`ports`: dimna sends to the box through its own allowed list (`src/master8.zig`), and
the port is named in the config. They are here so that `root.zig` stays as master8 has
it.

Why a copy and not a Zig package: master8's `build.zig.zon` does not list `LICENSE`
among its paths, so a fetched package would come without the licence it is under, and
the core of dimna builds with no download.
