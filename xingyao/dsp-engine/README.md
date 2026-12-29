# xyaudio DSP engine (Nahimic-style HAL chain, E005 / ALC256)

Standalone C++17 DSP engine for the HAL AudioServer plug-in described in
`../HAL-AudioServer-Design.md` (§2, §4, §5, §9). No third-party DSP libraries,
no CoreAudio dependency in the engine itself. 48 kHz stereo.

## Files

| File | Purpose |
|---|---|
| `params.hpp` | `xyaudio::Params` — the exact parameter snapshot (ranges in comments). Default = passthrough. |
| `engine.hpp` / `engine.cpp` | `xyaudio::Engine`: `Load`, `SetParams`, `Process`, `Frames`. |
| `gen_factory.py` | Parses the four `.nsx` profiles + `1D05E005_InternalSpeakers.nsx`, verifies the base64 FIR against `P916F.f32`, emits `factory_params.hpp`. |
| `factory_params.hpp` | **Generated** `factoryPreset[4]` (0=Music, 1=Movie, 2=Gaming, 3=Communication). Do not hand-edit. |
| `reference_fir.py` | Independent pure-stdlib Python FIR convolution reference (numpy not needed/available). |
| `test_engine.cpp` + `Makefile` | Offline harness T0–T3 (see below). |

## API contract

```cpp
bool     Load(const char* firPath);   // float32[2][2048]; size + finite/|v|<=2 checks (as XYDSP)
void     SetParams(const Params&);    // control thread; clamps, precomputes coeffs, atomic snapshot swap
void     Process(float* l, float* r, int n); // RT thread; planar in-place buffers; n<=4096 by contract (larger is chunked internally)
uint64_t Frames() const;
```

Threading: `Process` runs on a single real-time thread and performs **no
allocation and no locking** — it reads a double-buffered snapshot published
by `SetParams` (atomic index + reader-count handshake; `SetParams` is the
control thread and may briefly wait for an in-flight block using the slot it
reuses). `Load` must not run concurrently with `Process`. Coefficient
computation happens only in `SetParams`.

Smoothing: every gain/coefficient target is ramped linearly over **20 ms**
(960 samples @ 48 kHz) inside `Process` — scalar gains via ramp state,
biquad coefficients by interpolating between the cached old/new coefficient
sets (no per-sample coefficient recomputation). Envelope-driven gains
(compressor/DRC/attenuator/limiter) use their own ballistics on top.

A snapshot whose blocks are all off and whose master gains are 0 dB takes a
no-op fast path (buffers are in-place), which is the bit-exact passthrough.
Non-finite input samples are replaced with 0 in the normal processing path
(same policy as existing XYDSP); finite passthrough is bit-exact.

## Chain order

```
MasterInputGain (ramped)
 ↓
DeviceOptimizationFIR   2×2048-tap direct convolution, double accumulator,
                        h[0] multiplies the current sample (causal; matches
                        XYDSP's vDSP_conv layout — verified against the
                        Accelerate header formula C[n]=Σ A[n+p]·F[p])
 ↓
BassBoost               RBJ low shelf @ bassFreqHz, Q=bassQOct, gain bassGainDb
 ↓
VoiceBoost              low shelf @ voiceLowHz with gain −voiceGainDb
                        + presence peaking @ √(voiceLow·voiceHigh), Q=0.7,
                        gain = voiceGainDb + presenceDb
 ↓
TrebleBoost             RBJ high shelf @ trebleFreqHz, Q=0.707 (fixed)
 ↓
EQ                      10 RBJ peaking biquads @ 31…16000 Hz, Q=1.0 (fixed)
 ↓
StereoWidening          LR4-style freq split via subtraction (exact rebuild
                        at amount 0): low band side ×(1−amount) (mono-izes),
                        mid/presence band side ×(1+amount), high band unity
 ↓
SpkVirtualSurround      approximation: out = in − 0.6·amount·opposite delayed
                        by 24 samples (0.5 ms crosstalk-cancellation style)
 ↓
Reverb                  Schroeder/Freeverb-style network (4 damped combs +
                        2 allpasses per channel), wet = amount·0.5;
                        fully bypassed at amount 0. Approximation — the
                        .nsx FilterId table lives in the Nahimic DLL.
 ↓
Two-band compressor     Linkwitz-Riley 4th-order crossover @ compFreqHz
                        (butterworth² LP/HP), linked stereo envelopes per
                        band, attack ~5 ms fixed, release per band,
                        ratio = 1+rate·15, amount = compLevel/2 scaling
                        both GR and makeup (see assumptions)
 ↓
Attenuator              linked envelope > attThrDb ⇒ gain = thr/env
                        (fast attack, 50 ms release)
 ↓
DRC                     broadband downward compressor, ratio = 1+rate·15
                        (assumed mapping), attack 5 ms / release 100 ms
                        (guessed), then ×10^(drcOutDb/20) when on
 ↓
Limiter                 lookahead-free peak: gain computed from the current
                        sample caps that sample at limiterThrDb, instant
                        attack, 50 ms release smoothing (guessed)
 ↓
MasterOutputGain (ramped; after the limiter by design, so it can push
past the limiter ceiling if set positive)
```

## Factory presets (`gen_factory.py` → `factory_params.hpp`)

Profile values come from `../E005/AudioProfiles/*.nsx`; frequencies/Q/gates
come from `../E005/Devices/1D05E005_InternalSpeakers.nsx`. The generated
header carries the full assumption list; essentials:

- **FIR verified**: base64 `DeviceOptimizationFilterFL/FR` decode to
  identical 8192-byte channels, and FL‖FR equals
  `/Applications/XingyaoControlCenter.app/Contents/Resources/P916F.f32`
  byte-for-byte. SHA-256 (FL‖FR = file): `9240ff22c6b1a8b2bc971df49798a4010837f87ad2e4363832ded71678c21c2d`.
- EQ: profiles contain only `EQState` → `eqOn=true`, all bands 0 (flat).
- Compressor band values copied faithfully even when `CompressorState=0`.
- Attenuator table (18 floats/ch, FL==FR): first 12 are band thresholds,
  mean −12.666667 dB → single `attThrDb` (guess). `FactorBiasPercent` and
  the device-response tables have no Params field → ignored.
- Presence: `presenceDb = 20·log10(1+PresenceGainFactor)` = 0 dB (factor 0).
- Reverb amount = linear gain of `ReverbGainDB` (−10 dB → 0.316228) (guess);
  `ReverbFilterId` ignored. Width/surround amounts (0.5), width freqs
  (200/4000), treble freq (8000), limiter threshold (−1 dB) have **no .nsx
  source** — guessed defaults, flagged in the generated header.
- `HpVirtualSurroundState`/`UpmixState` ignored (speaker stereo chain).

### ⚠ Known semantic mismatch: factory DRC threshold

The device file's `DRCThresholdDB = −70` is **below the Params range**
(−40..0), so the generator clamps it to **−40 dB** (warning printed and
recorded in the header). With downward-compression semantics at ratio
1+0.97·15 ≈ 15.6, that threshold engages on virtually all program material,
and the factory presets measure ≈ −40 dBFS RMS in T3 (peak still capped by
the attenuator/limiter path; see test output). This is almost certainly not
what the Windows APO does with −70 (its internal level reference presumably
differs). **Decision needed by the integrator**: widen the `drcThrDb` range,
or adopt different DRC semantics. Nothing is hidden here — the clamp is
logged by `gen_factory.py`, recorded in `factory_params.hpp`, and visible
in the T3 RMS numbers.

## Guessed Nahimic semantics (summary; details in code comments)

1. Compressor `ReferenceDB` → makeup base `clamp(−ref, 0, 12)` dB, scaled by
   `compLevel/2` together with GR. Attack fixed 5 ms (no .nsx field).
2. Compressor/DRC `Rate` → ratio `1+rate·15` (comp specified; DRC assumed same).
3. VoiceBoost presence gain = `voiceGainDb + presenceDb`; low cut = `−voiceGainDb`
   (device `DeboostFactor`=0 ignored; a literal 0 multiplier would nullify the cut).
4. Shelf `alpha = sin(ω)/(2Q)` RBJ variant; EQ Q=1.0; presence Q=0.7; treble Q=0.707.
5. StereoWidening amounts/freqs, surround delay/gain, reverb tuning/wet level,
   attenuator 50 ms release, DRC 5 ms/100 ms ballistics, limiter 50 ms release,
   master-gain merge (Master+Stream), reverb-amount mapping — all guesses above.

## Build & test

```sh
make test            # builds with clang++ -O2 -std=c++17 and runs the harness
make factory         # regenerate factory_params.hpp from the .nsx files
make clean
```

Harness (`test_engine.cpp`, run from this directory):

- **T0** factory spot-check against known .nsx values.
- **T1** passthrough (all off, 0 dB) must be bit-exact (`memcmp`, incl. −0.0/1e-30).
- **T2** FIR-only vs `reference_fir.py` on a deterministic 512-frame signal
  (impulse included, two 256-frame blocks): max abs diff — measured **0**
  (double accumulation in identical tap order) vs 1e-6 threshold.
- **T3** each factory preset, 1 s log sweep 20 Hz–10 kHz + noise @ ≲0.6 FS:
  asserts finite and |out| ≤ 1.0, prints RMS.

FIR lookup order in the harness: `$1` argv, then the app bundle path, then
the XingyaoControlCenter source-tree path, then `./P916F.f32`.
