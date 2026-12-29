// xy-audiocontrol.swift — command-line control for the Xingyao HAL AudioServer
// plugin's control device ("Xingyao Audio Control", bundle
// local.xingyao.hal-speaker).
//
// Shared ABI (design doc §5, integrator spec):
//   xyMo  Int32   mode: -1 bypass(original), 0 music, 1 movie, 2 gaming, 3 communication
//   xyPrm CFData  binary plist, keys = ParamKeys below (versioned by "version")
//   xySts CFData  readback plist: route, reason, frames, sampleRate, version (+extras)
//   xyEn  UInt32  enable: 0 = passthrough, 1 = processing on
// Marker file: /Users/Shared/gpu/audio-hal-off ; FIR file: /Users/Shared/gpu/ctl/xy-fir.bin
// (marker/FIR are plugin-side concerns; this tool never touches them.)
//
// Build: ./build.sh   (swiftc -O, system frameworks only: CoreAudio, Foundation)
// Exit codes: 0 ok | 1 CoreAudio/OSStatus error | 2 plugin absent |
//             3 invalid input/validation | 64 usage
//
// Factory presets: values EMBEDDED below, extracted 2026-12-29 from
//   XYAudio/E005/AudioProfiles/{Music,Movie,Gaming,Communication}.nsx  (mode layer)
//   XYAudio/E005/Devices/1D05E005_InternalSpeakers.nsx                  (device layer)
// See factoryDict(mode:) for the per-key source mapping and documented
// assumptions where the .nsx files carry state only (no amount) or where the
// scalar ABI cannot represent a frequency table.

import Foundation
import CoreAudio

// MARK: - Constants

let controlDeviceName = "Xingyao Audio Control"
let selMode   = fourCC("xyMo")
let selParams = fourCC("xyPr")
let selStatus = fourCC("xySt")
let selEnable = fourCC("xyEn")

func fourCC(_ s: String) -> AudioObjectPropertySelector {
    let b = Array(s.utf8)
    precondition(b.count == 4, "fourCC needs exactly 4 chars: \(s)")
    return AudioObjectPropertySelector(b[0]) << 24
        | AudioObjectPropertySelector(b[1]) << 16
        | AudioObjectPropertySelector(b[2]) << 8
        | AudioObjectPropertySelector(b[3])
}

func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector,
                               mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

let exitOK: Int32 = 0
let exitCoreAudio: Int32 = 1
let exitAbsent: Int32 = 2
let exitInvalid: Int32 = 3
let exitUsage: Int32 = 64

func die(_ code: Int32, _ message: String) -> Never {
    FileHandle.standardError.write(Data("xy-audiocontrol: \(message)\n".utf8))
    exit(code)
}

// MARK: - Device discovery

func stringProperty(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    // Verified on Tahoe 26.7.6: kAudioDevicePropertyDeviceName/UID return the
    // string as raw UTF-8 bytes including a trailing NUL (size 17 for
    // "Speaker (Analog)"), NOT a CFStringRef pointer. (The classic
    // `var cf: CFString; &cf` pattern crashes here — HAL writes string bytes
    // into the buffer.) Decode the byte buffer; drop trailing NULs.
    var addr = propertyAddress(selector)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(objectID, &addr, 0, nil, &size) == noErr, size > 0 else {
        return nil
    }
    var buf = [UInt8](repeating: 0, count: Int(size))
    let status = buf.withUnsafeMutableBufferPointer { bp in
        AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, UnsafeMutableRawPointer(bp.baseAddress!))
    }
    guard status == noErr else { return nil }
    while let last = buf.last, last == 0 { buf.removeLast() }
    if let s = String(bytes: buf, encoding: .utf8) { return s }
    if let s = String(bytes: buf, encoding: .utf16) { return s }
    return nil
}

func findControlDevice() -> AudioObjectID? {
    var addr = propertyAddress(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
        return nil
    }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: 0, count: count)
    var filled = UInt32(ids.count * MemoryLayout<AudioObjectID>.size)
    let status = ids.withUnsafeMutableBufferPointer { buf in
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &filled,
                                   UnsafeMutableRawPointer(buf.baseAddress!))
    }
    guard status == noErr else { return nil }
    for id in ids where id != 0 {
        if let name = stringProperty(id, kAudioDevicePropertyDeviceName), name == controlDeviceName {
            return id
        }
        // Fallback: UID containing "xingyao" (name is the specified ABI, UID is a net).
        if let uid = stringProperty(id, kAudioDevicePropertyDeviceUID),
           uid.lowercased().contains("xingyao") {
            return id
        }
    }
    return nil
}

func requireDevice() -> AudioObjectID {
    if let id = findControlDevice() { return id }
    die(exitAbsent, "plugin control device '\(controlDeviceName)' not found — plugin absent or not loaded (check /Library/Audio/Plug-Ins/HAL and coreaudiod)")
}

// MARK: - Property data I/O

// CFPropertyList slot pattern (spike-proven on Tahoe): properties are declared
// CFPropertyList by the plugin, so values travel as CFObjects inside an 8-byte
// CFTypeRef slot (CFData for xyPr/xySt, CFNumber for xyMo/xyEn).
func getData(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Data? {
    var addr = propertyAddress(selector)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(objectID, &addr, 0, nil, &size) == noErr else { return nil }
    if size == 0 { return Data() }
    if size == UInt32(MemoryLayout<CFTypeRef>.size) {
        let buf = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<CFTypeRef>.size, alignment: MemoryLayout<CFTypeRef>.alignment)
        defer { buf.deallocate() }
        var sz = size
        let st = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &sz, buf)
        guard st == noErr else { return nil }
        let slot: CFTypeRef = buf.load(as: CFTypeRef.self)
        guard slot != nil else { return nil }
        // (CFRelease unavailable in this Swift SDK; one-shot CLI leaks are fine.)
        if CFGetTypeID(slot) == CFDataGetTypeID() {
            let d = slot as! CFData
            return Data(bytes: CFDataGetBytePtr(d), count: CFDataGetLength(d))
        }
        return nil
    }
    var buf = [UInt8](repeating: 0, count: Int(size))
    let status = buf.withUnsafeMutableBufferPointer { bp in
        AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, UnsafeMutableRawPointer(bp.baseAddress!))
    }
    guard status == noErr else { return nil }
    return Data(buf.prefix(Int(size)))
}

@discardableResult
func setData(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector, _ data: Data) -> OSStatus {
    var addr = propertyAddress(selector)
    let cfData = data.withUnsafeBytes { CFDataCreate(kCFAllocatorDefault, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), data.count)! }
    var slot: CFTypeRef = cfData
    let st = withUnsafeBytes(of: &slot) { raw in
        AudioObjectSetPropertyData(objectID, &addr, 0, nil, UInt32(MemoryLayout<CFTypeRef>.size), raw.baseAddress!)
    }
    return st
}

@discardableResult
func setInt32(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: Int32) -> OSStatus {
    var vv = Int64(value)
    let n = CFNumberCreate(kCFAllocatorDefault, CFNumberType.sInt64Type, &vv)!
    var slot: CFTypeRef = n
    let st = withUnsafeBytes(of: &slot) { raw in
        var addr = propertyAddress(selector)
        return AudioObjectSetPropertyData(objectID, &addr, 0, nil, UInt32(MemoryLayout<CFTypeRef>.size), raw.baseAddress!)
    }
    return st
}

@discardableResult
func setUInt32(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: UInt32) -> OSStatus {
    return setInt32(objectID, selector, Int32(value))
}

func statusDict(_ deviceID: AudioObjectID) -> [String: Any]? {
    guard let data = getData(deviceID, selStatus) else { return nil }
    guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
          let dict = obj as? [String: Any] else { return nil }
    return dict
}

func requireStatusDict(_ deviceID: AudioObjectID) -> [String: Any] {
    guard let data = getData(deviceID, selStatus) else {
        die(exitCoreAudio, "device found but xySts property unreadable (AudioObjectGetPropertyData failed)")
    }
    guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
          let dict = obj as? [String: Any] else {
        die(exitCoreAudio, "xySts is \(data.count) bytes but not a parseable plist dictionary")
    }
    return dict
}

// MARK: - Parameter schema

struct NumericRange { let lo: Double; let hi: Double }

let boolKeys: Set<String> = [
    "bassOn", "voiceOn", "trebleOn", "eqOn", "widthOn", "surroundOn",
    "reverbOn", "compOn", "attOn", "drcOn", "limiterOn", "firOn",
]

// Ranges: factory .nsx values sit well inside these; clamping is reported
// per-key on stdout and the clamped value is what gets written.
let numericRanges: [String: NumericRange] = [
    "masterInDb":    NumericRange(lo: -48, hi: 12),
    "masterOutDb":   NumericRange(lo: -48, hi: 12),
    "bassGainDb":    NumericRange(lo: -12, hi: 12),
    "bassFreqHz":    NumericRange(lo: 40, hi: 400),
    "bassQOct":      NumericRange(lo: 0.2, hi: 3.0),
    "voiceGainDb":   NumericRange(lo: -12, hi: 12),
    "voiceLowHz":    NumericRange(lo: 100, hi: 2000),
    "voiceHighHz":   NumericRange(lo: 1000, hi: 12000),
    "presenceDb":    NumericRange(lo: -12, hi: 12),
    "trebleGainDb":  NumericRange(lo: -12, hi: 12),
    "trebleFreqHz":  NumericRange(lo: 1000, hi: 16000),
    "widthAmount":   NumericRange(lo: 0, hi: 1),
    "widthLowHz":    NumericRange(lo: 20, hi: 1000),
    "widthHighHz":   NumericRange(lo: 1000, hi: 16000),
    "surroundAmount": NumericRange(lo: 0, hi: 1),
    "reverbAmount":  NumericRange(lo: 0, hi: 1),
    "compLevel":     NumericRange(lo: 0, hi: 2),
    "compFreqHz":    NumericRange(lo: 50, hi: 1000),
    "c1ThrDb":       NumericRange(lo: -60, hi: 0),
    "c1RefDb":       NumericRange(lo: -60, hi: 12),
    "c1Rate":        NumericRange(lo: 0, hi: 1),
    "c1ReleaseSec":  NumericRange(lo: 0.01, hi: 2),
    "c2ThrDb":       NumericRange(lo: -60, hi: 0),
    "c2RefDb":       NumericRange(lo: -60, hi: 12),
    "c2Rate":        NumericRange(lo: 0, hi: 1),
    "c2ReleaseSec":  NumericRange(lo: 0.005, hi: 2),
    "attThrDb":      NumericRange(lo: -60, hi: 0),
    "drcThrDb":      NumericRange(lo: -80, hi: 0),
    "drcRate":       NumericRange(lo: 0, hi: 1),
    "drcOutDb":      NumericRange(lo: -24, hi: 24),
    "limiterThrDb":  NumericRange(lo: -24, hi: 0),
]

let eqBandRange = NumericRange(lo: -12, hi: 12)
let eqBandCount = 10
let paramVersion = 1

let allParamKeys: Set<String> = boolKeys.union(numericRanges.keys)
    .union(["version", "eqBands"])

func clampReport(key: String, value: Double, range: NumericRange) -> Double {
    let clamped = min(range.hi, max(range.lo, value))
    if clamped != value {
        print("clamp: \(key) \(value) -> \(clamped) (range \(range.lo)...\(range.hi))")
    }
    return clamped
}

/// Validate + normalize a raw param dict. Dies (exit 3) on unknown keys or
/// type errors; clamps out-of-range numbers with a report. Returns the dict
/// to serialize (bool keys normalized to 0/1 Int, numerics to Double).
func validateParams(_ raw: [String: Any], source: String) -> [String: Any] {
    let unknown = Set(raw.keys).subtracting(allParamKeys).sorted()
    if !unknown.isEmpty {
        die(exitInvalid, "\(source): unknown key(s): \(unknown.joined(separator: ", ")) — allowed: \(allParamKeys.sorted().joined(separator: ", "))")
    }
    var out: [String: Any] = [:]
    // version: this tool speaks v1; clamp-report anything else to 1.
    if let v = raw["version"] {
        guard let n = v as? NSNumber else { die(exitInvalid, "\(source): 'version' must be a number") }
        if n.intValue != paramVersion {
            print("clamp: version \(n.intValue) -> \(paramVersion) (this tool speaks version \(paramVersion))")
        }
    }
    out["version"] = paramVersion

    for key in boolKeys {
        guard let v = raw[key] else { continue }
        guard let n = v as? NSNumber else {
            die(exitInvalid, "\(source): '\(key)' must be 0/1 (or true/false)")
        }
        out[key] = (n.boolValue || n.doubleValue != 0) ? 1 : 0
    }
    for (key, range) in numericRanges {
        guard let v = raw[key] else { continue }
        guard let n = v as? NSNumber else {
            die(exitInvalid, "\(source): '\(key)' must be a number")
        }
        if !n.doubleValue.isFinite {
            die(exitInvalid, "\(source): '\(key)' must be finite")
        }
        out[key] = clampReport(key: key, value: n.doubleValue, range: range)
    }
    if let v = raw["eqBands"] {
        guard let arr = v as? [Any] else {
            die(exitInvalid, "\(source): 'eqBands' must be an array of \(eqBandCount) numbers")
        }
        guard arr.count == eqBandCount else {
            die(exitInvalid, "\(source): 'eqBands' must have exactly \(eqBandCount) elements, got \(arr.count)")
        }
        var bands: [Double] = []
        for (i, el) in arr.enumerated() {
            guard let n = el as? NSNumber, n.doubleValue.isFinite else {
                die(exitInvalid, "\(source): eqBands[\(i)] must be a finite number")
            }
            bands.append(clampReport(key: "eqBands[\(i)]", value: n.doubleValue, range: eqBandRange))
        }
        out["eqBands"] = bands
    }
    return out
}

func serializeParams(_ dict: [String: Any]) -> Data {
    do {
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    } catch {
        die(exitInvalid, "failed to serialize params as binary plist: \(error)")
    }
}

func writeParams(deviceID: AudioObjectID, dict: [String: Any]) {
    let data = serializeParams(dict)
    let st = setData(deviceID, selParams, data)
    guard st == noErr else {
        die(exitCoreAudio, "AudioObjectSetPropertyData(xyPrm) failed: OSStatus \(st)")
    }
    print("xyPrm written: \(data.count) bytes binary plist, \(dict.count) keys")
}

// MARK: - Factory presets

enum FactoryMode: String {
    case music, movie, gaming, communication
    var modeInt: Int32 {
        switch self {
        case .music: return 0
        case .movie: return 1
        case .gaming: return 2
        case .communication: return 3
        }
    }
}

/// Embedded factory dict. Sources:
///  - Mode layer: XYAudio/E005/AudioProfiles/<Mode>.nsx
///      BassBoost{State,GainDB}, TrebleBoost{State,GainDB} (Movie: no GainDB, State=0),
///      VoiceBoost{State,GainDB}, EQState, SpkVirtualSurroundState,
///      StereoWideningState, Reverb{State,GainDB=-10.0}, Compressor{State,Level,
///      Freq0,1/2{ThresholdDB,ReferenceDB,Rate,ReleaseSec}}.
///      (HpVirtualSurroundState ignored: speaker path, per design §4.)
///      EQ gains are NOT in the .nsx (EQState only, design §2) -> flat zeros.
///  - Device layer (shared by all modes):
///      XYAudio/E005/Devices/1D05E005_InternalSpeakers.nsx
///      Master/Stream{Input,Output}GainDB=0 -> masterIn/OutDb 0
///      UseDeviceOptimizationFilter=1 -> firOn 1
///      MasterLimiterState=1 (StreamLimiterState=0) -> limiterOn 1;
///        no threshold in .nsx -> limiterThrDb -1.0 (XYDSP envelope cap 0.88 ≈ -1.1 dB)
///      BassBoost{FrequencyHz=250, BandWidthOctave=0.707} -> bassFreqHz/bassQOct
///      VoiceBoost{LowFreqHz=500, HighFreqHz=4000, PresenceGainFactor=0}
///        -> voiceLow/HighHz, presenceDb 0
///      Attenuator{State=1} -> attOn 1; scalar attThrDb -12.0 is an approximation
///        (the .nsx threshold is a per-frequency FL/FR table, inexpressible in the ABI)
///      DRC{State=1, ThresholdDB=-70, Rate=0.97, OutputGainDB=1}
///  - Documented assumptions (no amount field exists in the .nsx files):
///      widthAmount/surroundAmount = 0.5 when the block State=1, else 0.0
///      reverbAmount = 10^(-10/20) ≈ 0.316 when ReverbState=1 (from ReverbGainDB -10), else 0.0
///      trebleFreqHz = 8000 (XYDSP treble stage, design §2)
///      widthLowHz/widthHighHz = 200/8000 (StereoWidening freq fields absent in E005 profiles)
func factoryDict(mode: FactoryMode) -> [String: Any] {
    // mode layer: (bassOn,bassDb, voiceOn,voiceDb, trebleOn,trebleDb, eqOn,
    //              widthOn, surroundOn, reverbOn, compOn)
    let m: (bassOn: Int, bassDb: Double, voiceDb: Double, trebleOn: Int, trebleDb: Double,
            widthOn: Int, surroundOn: Int, reverbOn: Int, compOn: Int)
    switch mode {
    case .music:         m = (1, 6, 4, 1, 4, 0, 0, 0, 0)
    case .movie:         m = (1, 4, 6, 0, 0, 1, 1, 1, 1)
    case .gaming:        m = (1, 4, 6, 1, 3, 1, 1, 1, 0)
    case .communication: m = (1, 2, 8, 1, 4, 0, 0, 0, 1)
    }
    let d: [String: Any] = [
        "version": paramVersion,
        // device layer
        "masterInDb": 0.0, "masterOutDb": 0.0,
        "bassFreqHz": 250.0, "bassQOct": 0.707,
        "voiceLowHz": 500.0, "voiceHighHz": 4000.0, "presenceDb": 0.0,
        "trebleFreqHz": 8000.0,
        "widthLowHz": 200.0, "widthHighHz": 8000.0,
        "attOn": 1, "attThrDb": -12.0,
        "drcOn": 0, "drcThrDb": -70.0, "drcRate": 0.97, "drcOutDb": 1.0,  // DRC off in factory presets pending measurement (integrator decision)
        "limiterOn": 1, "limiterThrDb": -1.0,
        "firOn": 1,
        // EQ: nsx carries EQState=1 only; gains are user/runtime values -> flat
        "eqOn": 1, "eqBands": [Double](repeating: 0.0, count: eqBandCount),
        // compressor (identical in all four profiles)
        "compLevel": 1.0, "compFreqHz": 200.0,
        "c1ThrDb": -36.0, "c1RefDb": -12.0, "c1Rate": 0.5, "c1ReleaseSec": 0.15,
        "c2ThrDb": -36.0, "c2RefDb": -12.0, "c2Rate": 0.5, "c2ReleaseSec": 0.05,
        // mode layer
        "bassOn": m.bassOn, "bassGainDb": m.bassDb,
        "voiceOn": 1, "voiceGainDb": m.voiceDb,
        "trebleOn": m.trebleOn, "trebleGainDb": m.trebleDb,
        "widthOn": m.widthOn,
        "widthAmount": m.widthOn == 1 ? 0.5 : 0.0,
        "surroundOn": m.surroundOn,
        "surroundAmount": m.surroundOn == 1 ? 0.5 : 0.0,
        "reverbOn": m.reverbOn,
        "reverbAmount": m.reverbOn == 1 ? 0.31622776601683794 : 0.0, // 10^(-10/20)
        "compOn": m.compOn,
    ]
    return d
}

// MARK: - Formatting helpers

func formatValue(_ v: Any) -> String {
    if let s = v as? String { return s }
    if let d = v as? Data { return "<\(d.count) bytes>" }
    if let n = v as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
        let dv = n.doubleValue
        if dv == dv.rounded() && abs(dv) < 9.0e15 { return String(Int64(dv)) }
        return String(dv)
    }
    if let arr = v as? [Any] { return "[" + arr.map(formatValue).joined(separator: ", ") + "]" }
    return "\(v)"
}

func printStatus(_ dict: [String: Any]) {
    for key in dict.keys.sorted() {
        print("\(key): \(formatValue(dict[key]!))")
    }
}

func framesValue(_ dict: [String: Any]) -> String? {
    guard let v = dict["frames"] else { return nil }
    if let n = v as? NSNumber { return String(Int64(n.doubleValue)) }
    if let s = v as? String { return s }
    return "\(v)"
}

// MARK: - Usage

func usage() -> Never {
    let text = """
    xy-audiocontrol — Xingyao HAL plugin control (\(controlDeviceName))

    Usage:
      xy-audiocontrol status
          Read xySts and pretty-print it (route/reason/frames/sampleRate/version...).
      xy-audiocontrol frames
          Print xySts.frames only (for watchdog polling).
      xy-audiocontrol set-mode <int -1..3>
          Write xyMo: -1 original bypass, 0 music, 1 movie, 2 gaming, 3 communication.
      xy-audiocontrol enable <0|1>
          Write xyEn: 0 passthrough, 1 processing enabled.
      xy-audiocontrol params <plist-file> [--dry-run]
          Validate a plist (binary or XML) param dict, clamp-report ranges,
          then write xyPrm. --dry-run prints the validated plist, writes nothing.
      xy-audiocontrol factory <music|movie|gaming|communication> [--dry-run]
          Write embedded factory preset (from XYAudio/E005/*.nsx, see source
          header) then set xyMo. --dry-run prints the preset plist (XML).

    Exit codes: 0 ok | 1 CoreAudio error | 2 plugin absent | 3 invalid input | 64 usage
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(exitUsage)
}

// MARK: - Main

@main
struct XYAudioControl {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let sub = args.first else { usage() }
        let rest = Array(args.dropFirst())
        let dryRun = rest.contains("--dry-run")
        let positional = rest.filter { $0 != "--dry-run" }

        switch sub {
        case "-h", "--help", "help":
            usage()

        case "status":
            guard positional.isEmpty else { usage() }
            let device = requireDevice()
            printStatus(requireStatusDict(device))
            exit(exitOK)

        case "frames":
            guard positional.isEmpty else { usage() }
            let device = requireDevice()
            let dict = requireStatusDict(device)
            guard let frames = framesValue(dict) else {
                die(exitCoreAudio, "xySts has no 'frames' key (keys: \(dict.keys.sorted().joined(separator: ", ")))")
            }
            print(frames)
            exit(exitOK)

        case "set-mode":
            guard positional.count == 1, let v = Int32(positional[0]), (-1...3).contains(v) else {
                FileHandle.standardError.write(Data("xy-audiocontrol: set-mode needs one integer in -1...3\n".utf8))
                usage()
            }
            let device = requireDevice()
            let st = setInt32(device, selMode, v)
            guard st == noErr else { die(exitCoreAudio, "AudioObjectSetPropertyData(xyMo) failed: OSStatus \(st)") }
            print("xyMo = \(v)")
            exit(exitOK)

        case "enable":
            guard positional.count == 1, positional[0] == "0" || positional[0] == "1" else {
                FileHandle.standardError.write(Data("xy-audiocontrol: enable needs 0 or 1\n".utf8))
                usage()
            }
            let device = requireDevice()
            let st = setUInt32(device, selEnable, positional[0] == "1" ? 1 : 0)
            guard st == noErr else { die(exitCoreAudio, "AudioObjectSetPropertyData(xyEn) failed: OSStatus \(st)") }
            print("xyEn = \(positional[0])")
            exit(exitOK)

        case "params":
            guard positional.count == 1 else { usage() }
            let path = positional[0]
            let data: Data
            do { data = try Data(contentsOf: URL(fileURLWithPath: path)) }
            catch { die(exitInvalid, "cannot read params file '\(path)': \(error)") }
            let obj: Any
            do { obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) }
            catch { die(exitInvalid, "'\(path)' is not a parseable plist: \(error)") }
            guard let raw = obj as? [String: Any] else {
                die(exitInvalid, "'\(path)' top level must be a dictionary")
            }
            let validated = validateParams(raw, source: path)
            if dryRun {
                let xml = try! PropertyListSerialization.data(fromPropertyList: validated,
                                                              format: .xml, options: 0)
                print(String(decoding: xml, as: UTF8.self))
                print("[dry-run] not writing xyPrm (\(validated.count) keys validated)")
                exit(exitOK)
            }
            let device = requireDevice()
            writeParams(deviceID: device, dict: validated)
            exit(exitOK)

        case "factory":
            guard positional.count == 1, let mode = FactoryMode(rawValue: positional[0]) else {
                FileHandle.standardError.write(Data("xy-audiocontrol: factory needs one of: music movie gaming communication\n".utf8))
                usage()
            }
            let dict = factoryDict(mode: mode)
            // Factory table is authored in-range; validate anyway (no clamps expected).
            let validated = validateParams(dict, source: "factory:\(mode.rawValue)")
            if dryRun {
                let xml = try! PropertyListSerialization.data(fromPropertyList: validated,
                                                              format: .xml, options: 0)
                print(String(decoding: xml, as: UTF8.self))
                print("[dry-run] would write xyMo = \(mode.modeInt), then xyPrm (\(validated.count) keys)")
                exit(exitOK)
            }
            let device = requireDevice()
            // Mode first, params last: if the plugin applies its own factory
            // values on xyMo, our explicit full param dict must be the final write.
            let st = setInt32(device, selMode, mode.modeInt)
            guard st == noErr else { die(exitCoreAudio, "AudioObjectSetPropertyData(xyMo) failed: OSStatus \(st)") }
            writeParams(deviceID: device, dict: validated)
            print("factory preset applied: \(mode.rawValue) (xyMo = \(mode.modeInt))")
            exit(exitOK)

        default:
            FileHandle.standardError.write(Data("xy-audiocontrol: unknown subcommand '\(sub)'\n".utf8))
            usage()
        }
    }
}
