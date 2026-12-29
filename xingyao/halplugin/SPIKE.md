# XingyaoAudio HAL plug-in — spike report (S1/S4 probes, Tahoe 26.7.6 x86_64)

Machine: MacBookPro16,2 (H 255/780M), macOS 26.7.6 (25G5511c), SDK MacOSX26.5,
clang 21 (Command Line Tools, no Xcode). Speaker: "Speaker (Analog)" via
VoodooHDA, UID `VoodooHDAEngine:pci1022,15e3:0`, 48 kHz.

## Verdicts

| Probe | Verdict | Evidence (short) |
|---|---|---|
| S1 tap/aggregate/IOProc from plug-in | **PASS** | Detached thread in helper process: CreateProcessTap err=0 (tap 122), CreateAggregateDevice err=0 (agg 123), IOProc started, frames advanced 0→239104 during a 6 s 440 Hz playback (see below). Init returned immediately; no deadlock. |
| S2 TCC for private tap in coreaudiod helper | **PASS** | Tap creation by the DriverHelper-service process (`_coreaudiod`, pid of helper) succeeded with no interactive authorization prompt in the session, and audio flowed through it. |
| S3 non-48k tap behaviour | **NOT live-tested** | Code paths present (speaker-rate pre-check and tap-format check → teardown + `route=bypass-format`). Changing the VoodooHDA device rate live was judged too risky for this spike; see §S3 note. |
| S4 Box + control device enumeration + custom props | **PASS with fallback** | Box (buid `local.xingyao.hal-speaker.box`, Acquired=1, settable) + device "Xingyao Audio Control" enumerated in `system_profiler` and HAL; `xyMo/xyPr/xySt/xyEn` all read/write OK. Shipped **with one virtual stereo output stream** (never default, CanBeDefault=0, silence sink) per design §3.1 fallback — the zero-stream variant was not separately probed. |

## Build

```sh
cd ~/Desktop/780mmetal/XYAudio/halplugin
./build.sh        # clang++ -arch x86_64 -bundle, SDK MacOSX26.5, links
                  # CoreAudio/CoreFoundation/Foundation/IOKit/Accelerate,
                  # ad-hoc codesign, assembles build/XingyaoAudio.driver,
                  # also builds build/probe (client test tool)
```

Actual build output (final):

```
SDK: /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
build/XingyaoAudio.driver/Contents/MacOS/XingyaoAudio: Mach-O 64-bit bundle x86_64
00000000000009d0 T _XingyaoAudioFactory
BUILD OK: build/XingyaoAudio.driver
```

Bundle: `CFBundleIdentifier = local.xingyao.hal-speaker`, executable
`XingyaoAudio`, factory UUID `5859A001-2026-41A1-8011-5859A11CE001` →
`XingyaoAudioFactory`, plug-in type `443ABAB8-E7B3-491A-B985-BEB9187030DB`
(kAudioServerPlugInTypeUUID). Loading condition: IOPlatformExpertDevice
(matches Apple Parrot sample).

Files: `XingyaoAudio.mm` (plug-in), `engine.hpp/.cpp` (stub passthrough
Engine, same API as shared dsp-engine drop-in), `probe.mm` (client probe:
`probe status|settest`), `harness.mm`/`harness2.mm` (local CFPlugIn COM
reproduction harnesses used to debug the first-load crash, not shipped in
the bundle), `build.sh`, this file.

## Architecture as shipped

- PlugIn object (id 1) → Box (101) → control AudioDevice (102) →
  virtual output stream (103). IDs are plug-in-local.
- Device: name "Xingyao Audio Control", UID
  `local.xingyao.hal-speaker.control`, model UID
  `local.xingyao.hal-speaker.model`, TransportType Virtual, 48 kHz only,
  `CanBeDefaultDevice=0`, `CanBeDefaultSystemDevice=0`, not hidden.
  Its output stream is a silence sink (WriteMix claimed, data discarded,
  own GetZeroTimeStamp clock). The stream exists only so the device
  enumerates reliably (S4 fallback); it is never made default.
- `Initialize` only registers state and spawns a **detached** thread
  (returns immediately; coreaudiod init never blocks on the tap path).
  The tap thread: checks marker `/Users/Shared/gpu/audio-hal-off` →
  find speaker by name/UID/manufacturer (retries 15×1 s) → require
  48 kHz → translate own pid → `CATapDescription
  initExcludingProcesses:[ownPidObject] andDeviceUID:withStream:0`,
  `privateTap=YES`, `muteBehavior=CATapMutedWhenTapped` →
  `AudioHardwareCreateProcessTap` → verify tap format
  (48 kHz/float32/2ch, else teardown + `bypass-format`) →
  AggregateDevice (subdevices=[speaker], taps=[tap], tapautostart=YES,
  private=YES, master=speaker UID) → IOProc (stub Engine passthrough:
  tap buffers → engine → out buffers; scratch preallocated on the spawn
  thread, no allocation in render) → `AudioDeviceStart`.
  Any failure logs route+reason into `xySts` and leaves the device
  enumerated in passthrough/no-tap state.
- Frames counter (atomic) increments in the tap IOProc and is exposed
  via `xySts.frames`. It only advances while the aggregate runs IO
  (i.e. while audio plays; silent idle = no cycles, observed).
- Stub Engine (`engine.hpp`): `Process(float* L, float* R, int n)` is
  in-place planar passthrough (unity gain). Drop-in replacement point
  for the shared dsp-engine.

### Custom property wire format (important, spike-proven)

Selectors (scope global, element main, on the control device):

- `xyMo` — mode Int32 −1..3 (default −1)
- `xyPr` — params: CFData containing a binary plist dict (see key list below)
- `xySt` — status read-only: CFData containing a binary plist dict
  (`route, reason, frames, sampleRate, version` + extras: mode, enabled,
  lastError, speakerUID, speakerName, tapFormat, tapActive, badFormat,
  engineFrames, bundleID, deviceUID)
- `xyEn` — UInt32 0/1 (default 0 = passthrough, design §7)

**Deviation 1 — selector truncation:** the spec names `xyPrm`/`xySts` are
5 characters and cannot be 4-byte FourCC selectors. Shipped selectors are
the first 4 bytes: **`xyPr`** and **`xySt`**. (`xyMo`/`xyEn` are 4 bytes
and unchanged.) The control-center client must use `xyPr`/`xySt`.

**Deviation 2 — CFPropertyList slot format:** all four are declared
`kAudioServerPlugInCustomPropertyDataTypeCFPropertyList` in the
CustomPropertyInfoList, and values travel as CFObjects in a
`CFTypeRef` slot: `CFNumber` for xyMo/xyEn, `CFData` (binary-plist
bytes) for xyPr/xySt. Rationale: datatype `None` means "no data" in
this API; with None declarations the host never registered the
selectors and clients got `kAudioHardwareUnknownPropertyError`
('who?', 0x77686f3f) without the plug-in ever seeing the call.
Set-side additionally accepts a raw 4-byte scalar / raw plist bytes
fallback. **Integrator note:** `halscripts/xy-audiocontrol.swift`
currently uses 5-char selectors `fourCC("xyPrm")`/`fourCC("xySts")`
(its precondition `b.count == 4` will trap) and raw-byte
getData/setInt32 access; it must be aligned to `xyPr`/`xySt` +
CFNumber/CFData slot access.

`xyPr` dict keys parsed (unknown keys ignored): version, masterInDb,
masterOutDb, bassOn, bassGainDb, bassFreqHz, bassQOct, voiceOn,
voiceGainDb, voiceLowHz, voiceHighHz, presenceDb, trebleOn,
trebleGainDb, trebleFreqHz, eqOn, eqBands ([10] floats), widthOn,
widthAmount, widthLowHz, widthHighHz, surroundOn, surroundAmount,
reverbOn, reverbAmount, compOn, compLevel, compFreqHz, c1ThrDb,
c1RefDb, c1Rate, c1ReleaseSec, c2ThrDb, c2RefDb, c2Rate,
c2ReleaseSec, attOn, attThrDb, drcOn, drcThrDb, drcRate, drcOutDb,
limiterOn, limiterThrDb, firOn. → stub `xyaudio::Params` → `Engine::SetParams`.

### Device-name reading on Tahoe 26.7.6 (all name/UID lookups)

Confirmed independently by the scripts agent and here: client-side
string properties return **raw UTF-8 bytes + NUL** (size-query first),
not a CFStringRef slot; the classic slot pattern reads garbage/crashes.
Both the plug-in's speaker lookup and `probe` therefore read strings
into a byte buffer (size query → allocate → decode UTF-8 manually →
trim trailing NULs), trying selector `'name'` then `'lnam'` for device
names. Additional finding: **inside the plug-in helper process** the
host intermittently delivered an 8-byte CFStringRef slot instead of
bytes for `lnam`/`uid ` early after load (pointer bytes decoded as
garbage strings; manufacturer `lmak` was always bytes). Fix shipped:
strict printable-UTF-8 validation of the byte form; slot interpretation
only when the byte form is invalid UTF-8 and the buffer tail beyond
8 bytes is all zero. The probe tool (normal client process) read
"Speaker (Analog)" correctly via the byte path both pre-install
(baseline, control device correctly reported absent) and post-install;
it therefore did not crash, but its warmer slot-fallback path was
hardened to the same strict rule.

### Two load-time pitfalls found and fixed (evidence trails kept)

1. **First load crashed the helper process only** (coreaudiod stayed
   up): `com.apple.audio.Core-Audio-Driver-Service-…125339.ips`,
   `EXC_BAD_ACCESS at 0x8` in host `get_asp_interface`, right after
   `CFPlugInInstanceCreate`. Reproduced locally with harness2:
   `CFPlugInInstanceCreate` returns the factory interface verbatim and
   the host dereferences its first word as the interface pointer.
   Our `_reserved` was NULL → `*(NULL+8)` crash. Fix: `_reserved`
   points at the iface struct itself; also answer the real IUnknown
   UUID (`…-C000-…-46`, not all-zero) and the CFPlugIn interface ID
   (`F8BB1C28-BAE8-11D6-9C31-00039315CD46`) with an embedded
   CFPlugIn interface struct. After the fix the plug-in loaded
   cleanly ("Creating remote driver service … pid: 13216").
2. **"Caught exception trying to add device"**: host queried
   `kAudioDevicePropertyZeroTimeStampPeriod` (`'ring'`) during device
   add; our `'what'` reply was fatal to that add. Fix: implement
   `'ring'` (=16384), `'clok'`, `'cstb'`. Query logging (capped,
   `[propq]` lines in subsystem `local.xingyao.hal-speaker`) traced
   the exact sequence: `… Get nsrt → Get ring → ObjectGetPropertyData
   failed 'what' → Caught exception trying to add device`. Box
   `Acquired` is also settable and honoured. Note: the `[propq]`
   logging (4000-call budget) is still in the shipped spike code —
   consider removing/lowering for production.

## Install / test / uninstall commands actually used

Install (each version iteration; osascript returned exit 0, no
password prompt was observed in-session — authorization appears cached):

```sh
osascript -e 'do shell script "cp -R ~/Desktop/780mmetal/XYAudio/halplugin/build/XingyaoAudio.driver /Library/Audio/Plug-Ins/HAL/ && killall coreaudiod || true" with administrator privileges'
```

Observation commands:

```sh
system_profiler SPAudioDataType
pgrep -x coreaudiod                      # sampled twice, 10 s apart
/usr/bin/log show --predicate 'process == "coreaudiod"' --last 2m | tail
/usr/bin/log show --predicate 'subsystem == "local.xingyao.hal-speaker"' --last 4m
./build/probe status                     # enumerate + xyMo/xyEn/xySts
./build/probe settest                    # + set xyMo/xyPr/xyEn, read back
afplay build/test440.wav                 # generated 6 s 440 Hz stereo tone
```

Marker test: `touch /Users/Shared/gpu/audio-hal-off` (admin, dir is
root:wheel) + restart coreaudiod → `xySts.route = "disabled-by-marker"`,
`tapActive = 0`. Marker removed during uninstall (below).

Uninstall (final, after all tests):

```sh
osascript -e 'do shell script "rm -f /Users/Shared/gpu/audio-hal-off && rm -rf /Library/Audio/Plug-Ins/HAL/XingyaoAudio.driver && killall coreaudiod || true" with administrator privileges'
```

## Evidence snippets

Enumeration after final install (probe):

```
enumerate devices: GetSize err=0 size=16
enumerate devices: GetData err=0 count=4
  device id=91 name='Speaker (Analog)' uid='VoodooHDAEngine:pci1022,15e3:0'
  device id=85 name='Realtek ALC256: Microphone (Digital)' uid='VoodooHDAEngine:pci1022,15e3:1'
  device id=79 name='Realtek ALC256: Microphone (Pink Right)' uid='VoodooHDAEngine:pci1022,15e3:2'
  device id=98 name='Xingyao Audio Control' uid='local.xingyao.hal-speaker.control'
RESULT: control device id=98 FOUND
```

`system_profiler` (final install):

```
        Xingyao Audio Control:
          Manufacturer: Xingyao
          Output Channels: 2
          Current SampleRate: 48000
          Transport: Virtual
          Output Source: Default
```

Tap thread (plug-in log, final install):

```
[tap] speaker id=75 uid='VoodooHDAEngine:pci1022,15e3:0' name='Speaker (Analog)' elapsed=1314ms
[tap] pid=14783 processObj=112 elapsed=1314ms
[tap] CreateProcessTap result=0 tapID=122 elapsed=1317ms
[tap] tap format 48000Hz ch=2 bits=32 flags=0x9 fmt='mcpl'   ("mcpl" = LE 'lpcm' print artifact)
[tap] CreateAggregateDevice result=0 aggID=123 elapsed=1335ms
[tap] CreateIOProcID result=0 elapsed=1339ms
[tap] AudioDeviceStart result=0 elapsed=1339ms
[tap] SUCCESS route=tap-passthrough elapsed=1339ms
```

(An earlier iteration with a garbled speaker UID logged the host's
`HALS_Tap.cpp:508 … Missing device for tap` and our
`route=bypass-format tap-format-read` fallback — failure handling
behaved as designed, device stayed enumerated in later iterations.)

xySts after install (probe status):

```
    frames = 0;   route = "tap-passthrough";
    reason = "tap+aggregate IO running (stub engine passthrough)";
    sampleRate = 48000;  tapFormat = "48000Hz ch=2 bits=32 flags=0x9 fmt='mcpl'";
    speakerUID = "VoodooHDAEngine:pci1022,15e3:0";  tapActive = 1;  version = "1.0-spike1";
```

Frames during `afplay` (probe status ×3):

```
frames = 0          (idle)
frames = 91648      (2 s into playback)
frames = 239104     (5 s into playback)
```

settest (all steps err=0):

```
xyMo set 0 -> err=0        xyMo getback err=0 value=0
xyPrm built binary plist 272 bytes
xyPrm set (CFData slot, 272 bytes) err=0
xyEn set 1 -> err=0        xyEn getback err=0 value=1
xySts after settest: route = processing, mode = 0, enabled = 1, frames = 456704
xyEn restore 0 -> err=0
```

Marker test (marker present at load):

```
route = "disabled-by-marker"
reason = "marker file /Users/Shared/gpu/audio-hal-off present at init; tap not created"
tapActive = 0;  frames = 0;
[tap] disabled-by-marker
```

coreaudiod stability: pid sampled stable across every install window
(238 baseline → 11185 → 13209 → 14293 → 14775 → 15374 → 16089 →
16324 after uninstall), each confirmed unchanged 10 s apart; the only
crash was the plug-in helper process on the very first load (§pitfalls),
never coreaudiod itself, and no reboot was performed.

## S3 note

Not live-tested: the speaker was not switched off 48 kHz. Implemented
behaviour: thread-start speaker-rate check and post-creation
tap-format check both tear down the tap path and report
`route=bypass-format` (device stays enumerated). An inadvertent
format-read failure in an early iteration exercised the teardown +
`bypass-format` reporting path. Rate-switch-back recovery is the
same thread-start logic re-run only on plug-in reload; a runtime
rate-change watcher is production work for the integrator.

## Restore verification (after uninstall)

```
HAL dir: ParrotAudioPlugin.driver            (XingyaoAudio.driver gone)
marker:  No such file or directory
system_profiler: Speaker (Analog) = Default Output + Default System Output,
                 48000 Hz (original 3 devices only)
probe:   RESULT: control device NOT found   (exit 2)
coreaudiod pid: 16324, unchanged after +10 s
```

System left clean: no bundle installed, no marker file, original
speaker path intact. EFI untouched throughout; only `coreaudiod`
was ever signalled (via the admin installs above), plus our own
probe/harness processes.
