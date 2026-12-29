# Xingyao additions — macOS HAL audio stack

Reverse-engineered Nahimic-equivalent audio processing for the Xingyao 14
(Radeon 780M) internal speaker, implemented as a macOS HAL AudioServer
plugin instead of a kernel extension, so a faulty build can only break
`coreaudiod`, never the boot path.

## Layout

| Path | Contents |
|---|---|
| `dsp-engine/` | Verified DSP engine (`engine.cpp`, `params.hpp`, `factory_params.hpp`), FIR test vectors, `gen_factory.py` |
| `halplugin/` | `XingyaoAudio.driver` HAL plugin sources (`XingyaoAudio.mm`, engine glue), FIR coefficient file `xy-fir.bin`, build script |
| `halscripts/` | `install-hal.sh` / `uninstall-hal.sh` (backup, marker-disable, auto-rollback drills), `drills.sh`, control CLI source |
| `HAL-AudioServer-Design.md` | Full design notes and landing record |

The matching control center app lives in the separate
`Xingyao14-ControlCenter` repository; the plugin talks to it through the
`~/Desktop/780mmetal`-relative shared control files described in the design doc.

## Notes on paths and artifacts

- Runtime files under `/Users/Shared/gpu/...` (control directory, FIR file,
  disable marker) are functional shared paths of the stack, not local
  machine specifics.
- Home-directory absolute paths from the development machine were
  generalized to `~` / `$HOME` / relative candidates before committing;
  adjust them to your own layout when building.
- Build outputs (`.driver` bundles, test binaries, dSYM) are excluded from
  this repository; rebuild them with `halplugin/build.sh` and
  `dsp-engine/Makefile`. Installing the HAL plugin requires administrator
  rights (`halscripts/install-hal.sh` handles backup and rollback).
