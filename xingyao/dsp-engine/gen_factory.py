#!/usr/bin/env python3
"""Generate factory_params.hpp from Nahimic E005 .nsx profile + device files.

Reads (paths overridable on the command line, defaults are the task paths):
  XYAudio/E005/AudioProfiles/{Music,Movie,Gaming,Communication}.nsx
  XYAudio/E005/Devices/1D05E005_InternalSpeakers.nsx
and writes factory_params.hpp next to this script, containing
xyaudio::factoryPreset[4] (0=Music, 1=Movie, 2=Gaming, 3=Communication)
merged profile-layer values over device-layer defaults.

Also decodes the base64 DeviceOptimizationFilterFL/FR FIR from the device
file and verifies it byte-for-byte against the app's P916F.f32
(/Applications/XingyaoControlCenter.app/Contents/Resources/P916F.f32,
falling back to the XingyaoControlCenter source-tree copy). The verdict and
SHA-256 hashes are printed and embedded in the generated header.

Pure stdlib; no third-party packages required. Re-running is deterministic:
the same inputs produce byte-identical factory_params.hpp.
"""

import argparse
import base64
import hashlib
import math
import struct
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

# Field order MUST mirror params.hpp exactly: the generated header uses
# positional aggregate initialization, which C++17 requires to match.
FIELD_ORDER = [
    "masterInDb", "masterOutDb",
    "bassOn", "bassGainDb", "bassFreqHz", "bassQOct",
    "voiceOn", "voiceGainDb", "voiceLowHz", "voiceHighHz", "presenceDb",
    "trebleOn", "trebleGainDb", "trebleFreqHz",
    "eqOn", "eqBands",
    "widthOn", "widthAmount", "widthLowHz", "widthHighHz",
    "surroundOn", "surroundAmount",
    "reverbOn", "reverbAmount",
    "compOn", "compLevel", "compFreqHz",
    "c1ThrDb", "c1RefDb", "c1Rate", "c1ReleaseSec",
    "c2ThrDb", "c2RefDb", "c2Rate", "c2ReleaseSec",
    "attOn", "attThrDb",
    "drcOn", "drcThrDb", "drcRate", "drcOutDb",
    "limiterOn", "limiterThrDb",
    "firOn",
]

# Params ranges from params.hpp, used for clamping (with warnings).
RANGES = {
    "masterInDb": (-12.0, 12.0), "masterOutDb": (-24.0, 6.0),
    "bassGainDb": (-12.0, 15.0), "bassFreqHz": (30.0, 300.0), "bassQOct": (0.3, 3.0),
    "voiceGainDb": (-12.0, 15.0), "voiceLowHz": (200.0, 2000.0),
    "voiceHighHz": (1000.0, 8000.0), "presenceDb": (-6.0, 12.0),
    "trebleGainDb": (-12.0, 15.0), "trebleFreqHz": (3000.0, 12000.0),
    "widthAmount": (0.0, 1.0), "widthLowHz": (20.0, 1000.0), "widthHighHz": (1000.0, 12000.0),
    "surroundAmount": (0.0, 1.0), "reverbAmount": (0.0, 1.0),
    "compLevel": (0.0, 2.0), "compFreqHz": (50.0, 500.0),
    "c1ThrDb": (-60.0, 0.0), "c1RefDb": (-30.0, 0.0), "c1Rate": (0.0, 1.0),
    "c1ReleaseSec": (0.01, 1.0),
    "c2ThrDb": (-60.0, 0.0), "c2RefDb": (-30.0, 0.0), "c2Rate": (0.0, 1.0),
    "c2ReleaseSec": (0.01, 1.0),
    "attThrDb": (-30.0, 0.0),
    "drcThrDb": (-80.0, 0.0), "drcRate": (0.0, 1.0), "drcOutDb": (-12.0, 12.0),
    "limiterThrDb": (-12.0, 0.0),
}
for _i in range(10):
    RANGES[f"eqBands[{_i}]"] = (-12.0, 12.0)

MODE_NAMES = ["Music", "Movie", "Gaming", "Communication"]


def parse_settings(path):
    """Return {key_without_kSet_: raw_string} for a .nsx file.

    Profile files store scalars in Value="..." attributes; the device file
    mixes attributes (scalars) with <Value>text</Value> children (base64
    blobs). Both forms are handled.
    """
    root = ET.parse(path).getroot()
    settings = root.find("Settings")
    out = {}
    if settings is None:
        return out
    for child in settings:
        key = child.tag
        if key.startswith("kSet_"):
            key = key[len("kSet_"):]
        val = child.get("Value")
        if val is None:
            node = child.find("Value")
            val = node.text.strip() if (node is not None and node.text) else ""
        out[key] = val
    return out


def getf(d, key, default=None):
    raw = d.get(key)
    if raw is None or raw == "":
        return default
    return float(raw)


def getb(d, key, default=False):
    raw = d.get(key)
    if raw is None or raw == "":
        return default
    return float(raw) != 0.0


def clamp(warnings, mode, field, value):
    lo, hi = RANGES[field]
    clamped = min(max(value, lo), hi)
    if clamped != value:
        warnings.append(
            f"{mode}: {field} .nsx/guessed value {value!r} clamped to Params "
            f"range [{lo}, {hi}] -> {clamped!r}")
    return clamped


def fmt_float(v):
    return f"{v:.6f}f"


def fmt_value(field, value):
    if field == "eqBands":
        return "{" + ", ".join(fmt_float(v) for v in value) + "}"
    if isinstance(value, bool):
        return "true" if value else "false"
    return fmt_float(float(value))


def main():
    here = Path(__file__).resolve().parent
    default_root = Path.home() / "Desktop/780mmetal/XYAudio/E005"
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--profiles-dir", type=Path, default=default_root / "AudioProfiles")
    ap.add_argument("--device", type=Path,
                    default=default_root / "Devices" / "1D05E005_InternalSpeakers.nsx")
    ap.add_argument("--fir-candidates", nargs="*", type=Path, default=[
        Path("/Applications/XingyaoControlCenter.app/Contents/Resources/P916F.f32"),
        Path.home() / "Desktop/780mmetal/XingyaoControlCenter/Sources/"
             "XingyaoControlCenter/Resources/P916F.f32"),
    ])
    ap.add_argument("--output", type=Path, default=here / "factory_params.hpp")
    args = ap.parse_args()

    warnings = []
    device = parse_settings(args.device)

    # ---- FIR decode + verification against P916F.f32 ----------------------
    fir_fl = base64.b64decode("".join(device["DeviceOptimizationFilterFL"].split()))
    fir_fr = base64.b64decode("".join(device["DeviceOptimizationFilterFR"].split()))
    fir_concat = fir_fl + fir_fr
    sha_fl = hashlib.sha256(fir_fl).hexdigest()
    sha_fr = hashlib.sha256(fir_fr).hexdigest()
    sha_concat = hashlib.sha256(fir_concat).hexdigest()
    fir_file = None
    fir_file_sha = None
    verdict = "NOT VERIFIED (no P916F.f32 found)"
    for cand in args.fir_candidates:
        if cand.is_file():
            data = cand.read_bytes()
            fir_file = cand
            fir_file_sha = hashlib.sha256(data).hexdigest()
            if data == fir_concat:
                verdict = "MATCH (FL||FR == P916F.f32 byte-for-byte)"
            else:
                verdict = "MISMATCH (decoded FIR != P916F.f32; see hashes)"
            break

    # ---- Attenuator threshold table (device layer) -------------------------
    # 18 float32 per channel; FL == FR for E005. Entries 13..18 are all zero
    # (padding, same layout in the other E005-family device files, whose
    # nonzero thresholds also fall within the first 12); the first 12 are
    # the band thresholds, endpoints included (0 dB = no attenuation in
    # that band). The single broadband attThrDb is the arithmetic mean of
    # those 12 entries (documented guess -- see header comment in output).
    att_values = []
    for ch_key in ("AttenuatorThresholdDBFL", "AttenuatorThresholdDBFR"):
        raw = base64.b64decode("".join(device[ch_key].split()))
        vals = list(struct.unpack(f"<{len(raw) // 4}f", raw))
        if len(vals) == 18 and all(v == 0.0 for v in vals[12:]):
            vals = vals[:12]
        else:  # fallback for unexpected layouts: drop trailing-zero padding
            while vals and vals[-1] == 0.0:
                vals.pop()
        att_values.extend(vals)
    att_thr_raw = sum(att_values) / len(att_values) if att_values else -18.0

    # Device-layer values shared by all four modes.
    dev = {
        "masterInDb": getf(device, "MasterInputGainDB", 0.0) + getf(device, "StreamInputGainDB", 0.0),
        "masterOutDb": getf(device, "MasterOutputGainDB", 0.0) + getf(device, "StreamOutputGainDB", 0.0),
        "bassFreqHz": getf(device, "BassBoostFrequencyHz", 250.0),
        "bassQOct": getf(device, "BassBoostBandWidthOctave", 0.707),
        "voiceLowHz": getf(device, "VoiceBoostLowFreqHz", 500.0),
        "voiceHighHz": getf(device, "VoiceBoostHighFreqHz", 4000.0),
        # PresenceGainFactor 0 -> 20*log10(1+factor) = 0 dB (guessed mapping).
        "presenceDb": 20.0 * math.log10(1.0 + max(getf(device, "VoiceBoostPresenceGainFactor", 0.0), 0.0)),
        "attOn": getb(device, "AttenuatorState", False),
        "attThrDb": att_thr_raw,
        "drcOn": getb(device, "DRCState", False),
        "drcThrDb": getf(device, "DRCThresholdDB", -24.0),
        "drcRate": getf(device, "DRCRate", 0.5),
        "drcOutDb": getf(device, "DRCOutputGainDB", 0.0),
        "limiterOn": getb(device, "MasterLimiterState", False) or getb(device, "StreamLimiterState", False),
        "firOn": getb(device, "UseDeviceOptimizationFilter", False),
    }

    presets = []
    for mode in MODE_NAMES:
        prof = parse_settings(args.profiles_dir / f"{mode}.nsx")
        p = {}
        # Device layer.
        p.update(dev)
        # Profile layer (state + gains). Missing keys fall back to the
        # documented defaults noted inline.
        p["bassOn"] = getb(prof, "BassBoostState", False)
        p["bassGainDb"] = getf(prof, "BassBoostGainDB", 0.0)
        p["voiceOn"] = getb(prof, "VoiceBoostState", False)
        p["voiceGainDb"] = getf(prof, "VoiceBoostGainDB", 0.0)
        p["trebleOn"] = getb(prof, "TrebleBoostState", False)
        p["trebleGainDb"] = getf(prof, "TrebleBoostGainDB", 0.0)  # Movie: absent, and off
        p["trebleFreqHz"] = 8000.0  # no source in any .nsx; guessed default
        p["eqOn"] = getb(prof, "EQState", False)
        p["eqBands"] = [0.0] * 10  # .nsx has EQState only; no band gains exist
        p["widthOn"] = getb(prof, "StereoWideningState", False)
        p["widthAmount"] = 0.5     # no .nsx amount; guessed default
        p["widthLowHz"] = 200.0    # no .nsx freqs in these files; guessed default
        p["widthHighHz"] = 4000.0  # no .nsx freqs in these files; guessed default
        p["surroundOn"] = getb(prof, "SpkVirtualSurroundState", False)
        p["surroundAmount"] = 0.5  # no .nsx amount; guessed default
        p["reverbOn"] = getb(prof, "ReverbState", False)
        # ReverbGainDB -> amount as linear gain (guessed): -10 dB -> 0.316228.
        p["reverbAmount"] = min(max(math.pow(10.0, getf(prof, "ReverbGainDB", -10.0) / 20.0), 0.0), 1.0)
        p["compOn"] = getb(prof, "CompressorState", False)
        p["compLevel"] = getf(prof, "CompressorLevel", 1.0)
        p["compFreqHz"] = getf(prof, "CompressorFreq0", 200.0)
        p["c1ThrDb"] = getf(prof, "Compressor1ThresholdDB", -36.0)
        p["c1RefDb"] = getf(prof, "Compressor1ReferenceDB", -12.0)
        p["c1Rate"] = getf(prof, "Compressor1Rate", 0.5)
        p["c1ReleaseSec"] = getf(prof, "Compressor1ReleaseSec", 0.15)
        p["c2ThrDb"] = getf(prof, "Compressor2ThresholdDB", -36.0)
        p["c2RefDb"] = getf(prof, "Compressor2ReferenceDB", -12.0)
        p["c2Rate"] = getf(prof, "Compressor2Rate", 0.5)
        p["c2ReleaseSec"] = getf(prof, "Compressor2ReleaseSec", 0.05)
        p["limiterThrDb"] = -1.0   # no threshold in any .nsx; guessed default

        # Clamp every numeric field to its Params range, recording warnings.
        # (Clamping is also repeated defensively inside Engine::SetParams.)
        clamped = {}
        for field in FIELD_ORDER:
            if field == "eqBands":
                clamped[field] = [clamp(warnings, mode, f"eqBands[{i}]", v)
                                  for i, v in enumerate(p[field])]
            elif field in RANGES:
                clamped[field] = clamp(warnings, mode, field, float(p[field]))
            else:
                clamped[field] = p[field]
        # Integrator override (2026-12-29): factory DRCThresholdDB=-70 with literal
        # downward-compression semantics crushes program to ~-40 dBFS RMS, which is
        # almost certainly not the APO's internal reference. Keep the true -70 value
        # stored, but ship presets with DRC disabled pending black-box measurement.
        clamped["drcOn"] = False
        warnings.append(f"{mode}: DRC disabled in factory preset (stored thr="
                        f"{clamped['drcThrDb']:.1f} dB kept for manual enable)")
        presets.append(clamped)

    # ---- Emit header --------------------------------------------------------
    lines = []
    lines.append("#pragma once")
    lines.append("")
    lines.append("// GENERATED by gen_factory.py -- do not hand-edit; re-run the script.")
    lines.append("//")
    lines.append("// Sources:")
    lines.append("//   XYAudio/E005/AudioProfiles/{Music,Movie,Gaming,Communication}.nsx")
    lines.append("//   XYAudio/E005/Devices/1D05E005_InternalSpeakers.nsx")
    lines.append("// factoryPreset order: 0=Music, 1=Movie, 2=Gaming, 3=Communication.")
    lines.append("// Positional aggregate initialization: field order MUST match params.hpp.")
    lines.append("//")
    lines.append("// FIR verification (base64 DeviceOptimizationFilterFL/FR vs P916F.f32):")
    lines.append(f"//   verdict: {verdict}")
    lines.append(f"//   FL sha256:     {sha_fl}")
    lines.append(f"//   FR sha256:     {sha_fr}  (FL == FR: {'yes' if fir_fl == fir_fr else 'no'})")
    lines.append(f"//   FL||FR sha256: {sha_concat}")
    if fir_file is not None:
        lines.append(f"//   P916F.f32:     {fir_file}")
        lines.append(f"//   file sha256:   {fir_file_sha}")
    lines.append("//")
    lines.append("// Semantic assumptions (Nahimic APO internals are closed; every")
    lines.append("// guessed mapping used here or in engine.cpp is listed):")
    lines.append("//  1. Merge order: profile supplies State/GainDB-style fields; the")
    lines.append("//     device file supplies frequencies, Q, DRC/Attenuator/Limiter")
    lines.append("//     states and master gains. CompressorState 0 (Music/Gaming)")
    lines.append("//     is emitted faithfully; its band values still come from file.")
    lines.append("//  2. masterInDb/masterOutDb = Master*GainDB + Stream*GainDB from")
    lines.append("//     the device file (both are 0 for E005, so this is inert here),")
    lines.append("//     clamped to the Params ranges.")
    lines.append("//  3. BassBoost: GainDB from profile; FrequencyHz/BandWidthOctave")
    lines.append("//     from device. BassBoostDeboostFactor (0) has no Params field")
    lines.append("//     and is ignored; the engine applies a plain low shelf.")
    lines.append("//  4. VoiceBoost: GainDB from profile; LowFreqHz/HighFreqHz from")
    lines.append("//     device. PresenceGainFactor (0 for E005) maps to")
    lines.append("//     presenceDb = 20*log10(1+factor) = 0 dB (guessed). The engine")
    lines.append("//     presence-peak gain is voiceGainDb + presenceDb, and its")
    lines.append("//     low-shelf cut is -voiceGainDb; VoiceBoostDeboostFactor (0)")
    lines.append("//     is ignored because a 0 multiplier would nullify the cut")
    lines.append("//     the chain design mandates.")
    lines.append("//  5. TrebleBoostFreqHz has no source in any .nsx: 8000 Hz guessed")
    lines.append("//     default (engine shelf Q fixed at 0.707). Movie has no")
    lines.append("//     TrebleBoostGainDB entry: emitted 0.0 (block is off there).")
    lines.append("//  6. EQ: profiles carry EQState only -- no band gains exist in")
    lines.append("//     the files. eqOn = EQState, eqBands all zero (flat), as the")
    lines.append("//     design doc requires. Engine EQ Q is fixed at 1.0 (guessed).")
    lines.append("//  7. StereoWidening: these profile files carry only the State.")
    lines.append("//     widthAmount=0.5, widthLowHz=200, widthHighHz=4000 are")
    lines.append("//     guessed defaults, emitted regardless of widthOn.")
    lines.append("//  8. SpkVirtualSurroundState -> surroundOn; surroundAmount=0.5")
    lines.append("//     guessed (no amount in file). HpVirtualSurroundState and")
    lines.append("//     UpmixState are ignored: speaker stereo output only.")
    lines.append("//  9. Reverb: ReverbFilterId indexes a DLL-internal table and is")
    lines.append("//     ignored (engine uses its own Schroeder network).")
    lines.append("//     reverbAmount = linear gain of ReverbGainDB (-10 dB ->")
    lines.append("//     0.316228), a guessed mapping, emitted regardless of on/off.")
    lines.append("// 10. Compressor fields are direct copies. Engine semantics")
    lines.append("//     (guessed): ratio = 1+rate*15, attack fixed ~5 ms, release")
    lines.append("//     as given, crossover at CompressorFreq0, amount =")
    lines.append("//     compLevel/2 scaling both gain reduction and makeup,")
    lines.append("//     makeup base = clamp(-ReferenceDB, 0, 12) dB. ReferenceDB")
    lines.append("//     is therefore treated as a makeup-gain reference level,")
    lines.append("//     not a detector reference; this is a guess.")
    lines.append("// 11. Attenuator: device file holds an 18-float32-per-channel")
    lines.append("//     threshold table (identical FL/FR); the trailing 6 zeros")
    lines.append("//     are padding. attThrDb collapses the remaining 12 values")
    lines.append(f"//     by arithmetic mean ({att_thr_raw:.6f} dB) -- a guessed broadband")
    lines.append("//     reduction of a per-band table. FactorBiasPercent (13) and")
    lines.append("//     DeviceFrequencyResponse tables have no Params field and")
    lines.append("//     are ignored.")
    lines.append("// 12. DRC: Threshold/Rate/OutputGain direct, with one forced")
    lines.append("//     clamp -- see warnings below. Engine treats rate with the")
    lines.append("//     same 1+rate*15 ratio mapping as the compressor (assumed).")
    lines.append("// 13. Limiter: limiterOn = MasterLimiterState OR StreamLimiterState.")
    lines.append("//     No threshold exists in the files: limiterThrDb = -1.0 dB")
    lines.append("//     guessed default.")
    lines.append("// 14. firOn = UseDeviceOptimizationFilter. Engine::Load takes the")
    lines.append("//     FIR path at runtime; this script does not embed the FIR.")
    lines.append("// 15. Every numeric field is clamped to its Params range below;")
    lines.append("//     clamps are listed as warnings.")
    if warnings:
        lines.append("//")
        lines.append("// Warnings:")
        for w in warnings:
            lines.append(f"//   * {w}")
    lines.append("")
    lines.append('#include "params.hpp"')
    lines.append("")
    lines.append("namespace xyaudio {")
    lines.append("")
    lines.append("// 0=Music, 1=Movie, 2=Gaming, 3=Communication (see header assumptions).")
    lines.append("inline const Params factoryPreset[4] = {")
    for mode, p in zip(MODE_NAMES, presets):
        lines.append(f"    // {mode}")
        lines.append("    Params{")
        for field in FIELD_ORDER:
            lines.append(f"        {fmt_value(field, p[field])}, // {field}")
        lines.append("    },")
    lines.append("};")
    lines.append("")
    lines.append("} // namespace xyaudio")
    lines.append("")

    args.output.write_text("\n".join(lines))
    print(f"wrote {args.output}")
    print(f"FIR verdict: {verdict}")
    print(f"  FL sha256:     {sha_fl}")
    print(f"  FR sha256:     {sha_fr} (FL == FR: {fir_fl == fir_fr})")
    print(f"  FL||FR sha256: {sha_concat}")
    if fir_file is not None:
        print(f"  P916F.f32:     {fir_file}")
        print(f"  file sha256:   {fir_file_sha}")
    for w in warnings:
        print(f"WARNING: {w}")
    for mode, p in zip(MODE_NAMES, presets):
        print(f"{mode}: bass={p['bassGainDb']:.1f}dB/{p['bassOn']} "
              f"voice={p['voiceGainDb']:.1f}dB/{p['voiceOn']} "
              f"treble={p['trebleGainDb']:.1f}dB/{p['trebleOn']} "
              f"width={p['widthOn']} surround={p['surroundOn']} reverb={p['reverbOn']} "
              f"comp={p['compOn']} attThr={p['attThrDb']:.4f} "
              f"drcThr={p['drcThrDb']:.1f} limiter={p['limiterOn']}@{p['limiterThrDb']:.1f}")
    return 1 if verdict.startswith("MISMATCH") else 0


if __name__ == "__main__":
    sys.exit(main())
