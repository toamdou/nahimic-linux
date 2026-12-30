// XingyaoAudio HAL AudioServerPlugIn (spike S1/S4)
// Publishes a Box containing one control AudioDevice ("Xingyao Audio Control")
// carrying custom properties xyMo/xyPrm/xySts/xyEn. A detached thread attempts
// (probe S1) to create a private CATap on "Speaker (Analog)" + AggregateDevice
// and run a passthrough IOProc, without ever blocking plug-in initialization.
// See SPIKE.md for probe results and the zero-stream vs virtual-stream choice.

#import <Foundation/Foundation.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioHardwareBase.h>
#include <CoreAudio/AudioHardwareTapping.h>
#include <CoreAudio/CATapDescription.h>
#include <CoreFoundation/CFPropertyList.h>
#include <mach/mach_time.h>
#include <os/log.h>
#include <atomic>
#include <cstdarg>
#include <cstddef>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <unistd.h>
#include "engine.hpp"
#include "factory_params.hpp"

// ---------- constants ----------
#define XY_FOURCC(c1,c2,c3,c4) ((AudioObjectPropertySelector)(((UInt32)(c1)<<24)|((UInt32)(c2)<<16)|((UInt32)(c3)<<8)|(UInt32)(c4)))
static const AudioObjectPropertySelector kXYMode      = XY_FOURCC('x','y','M','o'); // Int32 -1..3, None datatype
// NOTE: the design/task names 'xyPrm' and 'xySts' are 5 characters and cannot
// be 4-byte FourCC selectors; truncated to first 4 bytes: 'xyPr' and 'xySt'.
// Integrator to confirm (control-center client must use the same values).
static const AudioObjectPropertySelector kXYParams    = XY_FOURCC('x','y','P','r'); // CFData(binary plist dict), CFPropertyList datatype
static const AudioObjectPropertySelector kXYStatus    = XY_FOURCC('x','y','S','t'); // read-only CFData(binary plist dict)
static const AudioObjectPropertySelector kXYEnable    = XY_FOURCC('x','y','E','n'); // UInt32 0/1

static const AudioObjectID kBoxID     = 101;
static const AudioObjectID kDeviceID  = 102;
static const AudioObjectID kStreamID  = 103;

static const char* kDeviceUIDStr = "local.xingyao.hal-speaker.control";
static const char* kBoxUIDStr    = "local.xingyao.hal-speaker.box";
static const char* kModelUIDStr  = "local.xingyao.hal-speaker.model";
static const char* kBundleIDStr  = "local.xingyao.hal-speaker";
static const char* kVersionStr   = "1.1";
static const char* kMarkerPath   = "/Users/Shared/gpu/audio-hal-off";

static const OSStatus kXYNotSupported = 'what';
static const OSStatus kXYBadObject    = 'zonk';

// Fallback choice (S4): publish one virtual stereo output stream instead of a
// zero-stream device, because a device with no streams may not enumerate in
// the HAL device list. The stream is never made default (CanBeDefault = 0),
// and IO on it is a silence sink. See SPIKE.md.
static const bool kPublishVirtualStream = true;

// ---------- state ----------
struct State {
    AudioServerPlugInHostRef host = nullptr;
    os_log_t log = nullptr;

    std::atomic<int32_t> mode{-1};
    std::atomic<uint32_t> enabled{0};      // design section 7: default passthrough
    std::atomic<uint64_t> ioFrames{0};     // incremented in tap IOProc
    std::atomic<uint64_t> statusPolls{0};  // incremented per xySt read (watchdog liveness)
    std::atomic<bool> deviceRunning{false};
    std::atomic<uint64_t> clockSeed{1};
    std::atomic<uint64_t> ioStartHostTicks{0};
    std::atomic<bool> tapBadFormat{false};
    std::atomic<bool> boxAcquired{true};
    std::atomic<int> propLogBudget{0};  // production: query logging disabled (integrator)

    std::mutex mutex;
    std::string route{"init"};
    std::string reason{"starting"};
    int32_t lastError = 0;
    double sampleRate = 48000.0;
    std::string speakerUID;
    std::string speakerName;
    std::string tapFormatDesc{"none"};
    xyaudio::Params params;
    CFDataRef lastParamsData = nullptr;    // retained, binary plist bytes

    // tap path (owned by tap thread)
    AudioObjectID tapID = 0;
    AudioObjectID aggID = 0;
    AudioDeviceIOProcID ioProc = nullptr;
    bool tapActive = false;
    float* scratchL = nullptr;
    float* scratchR = nullptr;
    static constexpr int kMaxScratch = 65536;

    xyaudio::Engine engine;
};
static State g;

static void XYLog(const char* fmt, ...) {
    char buf[1024];
    va_list ap; va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (g.log) os_log(g.log, "%{public}s", buf);
    else fprintf(stderr, "[XingyaoAudio] %s\n", buf);
}

static void SetStatus(const char* route, const std::string& reason, OSStatus err = 0) {
    std::lock_guard<std::mutex> lk(g.mutex);
    if (route) g.route = route;
    g.reason = reason;
    if (err) g.lastError = (int32_t)err;
}
static void SetStatusErr(const char* route, const char* what, OSStatus err) {
    char buf[512];
    snprintf(buf, sizeof(buf), "%s err=%d (0x%08x)", what, (int)err, (unsigned)err);
    SetStatus(route, buf, err);
    XYLog("[tap] FAILED route=%s %s", route, buf);
}

static bool MarkerPresent() {
    int r = ::access(kMarkerPath, F_OK);
    if (r == 0) return true;
    XYLog("[init] marker check %s -> access failed errno=%d (sandbox may hide it)", kMarkerPath, errno);
    return false;
}

// ---------- small helpers ----------
static bool IsCustomSelector(AudioObjectPropertySelector s) {
    return s == kXYMode || s == kXYParams || s == kXYStatus || s == kXYEnable;
}
static bool ClassQualMatches(AudioClassID objClass, AudioClassID qual) {
    return qual == kAudioObjectClassIDWildcard || qual == objClass || qual == kAudioObjectClassID;
}
static AudioClassID ClassOf(AudioObjectID obj) {
    if (obj == kAudioObjectPlugInObject) return kAudioPlugInClassID;
    if (obj == kBoxID) return kAudioBoxClassID;
    if (obj == kDeviceID) return kAudioDeviceClassID;
    if (obj == kStreamID) return kAudioStreamClassID;
    return 0;
}
static AudioObjectID OwnerOf(AudioObjectID obj) {
    if (obj == kAudioObjectPlugInObject) return kAudioObjectUnknown;
    if (obj == kBoxID) return kAudioObjectPlugInObject;
    if (obj == kDeviceID) return kBoxID;
    if (obj == kStreamID) return kDeviceID;
    return kAudioObjectUnknown;
}
static std::vector<AudioObjectID> OwnedCandidates(AudioObjectID obj) {
    if (obj == kAudioObjectPlugInObject) {
        std::vector<AudioObjectID> v{kBoxID, kDeviceID};
        return v;
    }
    if (obj == kBoxID) return {kDeviceID};
    if (obj == kDeviceID) return kPublishVirtualStream ? std::vector<AudioObjectID>{kStreamID} : std::vector<AudioObjectID>{};
    return {};
}
static std::vector<AudioObjectID> FilterOwned(AudioObjectID obj, const void* qualData, UInt32 qualSize) {
    auto cand = OwnedCandidates(obj);
    if (!qualData || qualSize == 0) return cand;
    std::vector<AudioClassID> quals;
    UInt32 n = qualSize / (UInt32)sizeof(AudioClassID);
    const AudioClassID* p = (const AudioClassID*)qualData;
    for (UInt32 i = 0; i < n; ++i) quals.push_back(p[i]);
    std::vector<AudioObjectID> out;
    for (auto id : cand) {
        for (auto q : quals) {
            if (ClassQualMatches(ClassOf(id), q)) { out.push_back(id); break; }
        }
    }
    return out;
}
static AudioStreamBasicDescription MakeASBD() {
    AudioStreamBasicDescription asbd{};
    asbd.mSampleRate = 48000.0;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = 4 * 2;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = 4 * 2;
    asbd.mChannelsPerFrame = 2;
    asbd.mBitsPerChannel = 32;
    asbd.mReserved = 0;
    return asbd;
}
static bool WriteCFString(void* outData, UInt32 inDataSize, UInt32* outDataSize, const char* utf8) {
    if (inDataSize < (UInt32)sizeof(CFStringRef)) return false;
    CFStringRef s = CFStringCreateWithCString(kCFAllocatorDefault, utf8, kCFStringEncodingUTF8);
    if (!s) return false;
    *(CFStringRef*)outData = s; // ownership transferred to host/caller
    *outDataSize = (UInt32)sizeof(CFStringRef);
    return true;
}
template <typename T>
static bool WriteScalar(void* outData, UInt32 inDataSize, UInt32* outDataSize, T v) {
    if (inDataSize < (UInt32)sizeof(T)) return false;
    *(T*)outData = v;
    *outDataSize = (UInt32)sizeof(T);
    return true;
}
static bool WriteArray(void* outData, UInt32 inDataSize, UInt32* outDataSize, const void* src, UInt32 bytes) {
    if (inDataSize < bytes) return false;
    if (bytes) memcpy(outData, src, bytes);
    *outDataSize = bytes;
    return true;
}

// ---------- params parsing ----------
static bool DictGetDouble(CFDictionaryRef d, const char* key, double& out) {
    CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    const void* v = CFDictionaryGetValue(d, k);
    CFRelease(k);
    if (!v) return false;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) { out = CFBooleanGetValue((CFBooleanRef)v) ? 1.0 : 0.0; return true; }
    if (CFGetTypeID(v) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &out);
}
static bool DictGetBool(CFDictionaryRef d, const char* key, bool& out) {
    double v; if (!DictGetDouble(d, key, v)) return false;
    out = v != 0.0; return true;
}
static void ParseParams(CFDictionaryRef d, xyaudio::Params& p) {
    p = xyaudio::Params();
    double v;
    int iv;
    // "version" key accepted and ignored (real Params has no version field).
    if (DictGetDouble(d, "masterInDb", v)) p.masterInDb = v;
    if (DictGetDouble(d, "masterOutDb", v)) p.masterOutDb = v;
    if (DictGetBool(d, "bassOn", p.bassOn)) {}
    if (DictGetDouble(d, "bassGainDb", v)) p.bassGainDb = v;
    if (DictGetDouble(d, "bassFreqHz", v)) p.bassFreqHz = v;
    if (DictGetDouble(d, "bassQOct", v)) p.bassQOct = v;
    if (DictGetBool(d, "voiceOn", p.voiceOn)) {}
    if (DictGetDouble(d, "voiceGainDb", v)) p.voiceGainDb = v;
    if (DictGetDouble(d, "voiceLowHz", v)) p.voiceLowHz = v;
    if (DictGetDouble(d, "voiceHighHz", v)) p.voiceHighHz = v;
    if (DictGetDouble(d, "presenceDb", v)) p.presenceDb = v;
    if (DictGetBool(d, "trebleOn", p.trebleOn)) {}
    if (DictGetDouble(d, "trebleGainDb", v)) p.trebleGainDb = v;
    if (DictGetDouble(d, "trebleFreqHz", v)) p.trebleFreqHz = v;
    if (DictGetBool(d, "eqOn", p.eqOn)) {}
    if (DictGetBool(d, "widthOn", p.widthOn)) {}
    if (DictGetDouble(d, "widthAmount", v)) p.widthAmount = v;
    if (DictGetDouble(d, "widthLowHz", v)) p.widthLowHz = v;
    if (DictGetDouble(d, "widthHighHz", v)) p.widthHighHz = v;
    if (DictGetBool(d, "surroundOn", p.surroundOn)) {}
    if (DictGetDouble(d, "surroundAmount", v)) p.surroundAmount = v;
    if (DictGetBool(d, "reverbOn", p.reverbOn)) {}
    if (DictGetDouble(d, "reverbAmount", v)) p.reverbAmount = v;
    if (DictGetBool(d, "compOn", p.compOn)) {}
    if (DictGetDouble(d, "compLevel", v)) p.compLevel = v;
    if (DictGetDouble(d, "compFreqHz", v)) p.compFreqHz = v;
    if (DictGetDouble(d, "c1ThrDb", v)) p.c1ThrDb = v;
    if (DictGetDouble(d, "c1RefDb", v)) p.c1RefDb = v;
    if (DictGetDouble(d, "c1Rate", v)) p.c1Rate = v;
    if (DictGetDouble(d, "c1ReleaseSec", v)) p.c1ReleaseSec = v;
    if (DictGetDouble(d, "c2ThrDb", v)) p.c2ThrDb = v;
    if (DictGetDouble(d, "c2RefDb", v)) p.c2RefDb = v;
    if (DictGetDouble(d, "c2Rate", v)) p.c2Rate = v;
    if (DictGetDouble(d, "c2ReleaseSec", v)) p.c2ReleaseSec = v;
    if (DictGetBool(d, "attOn", p.attOn)) {}
    if (DictGetDouble(d, "attThrDb", v)) p.attThrDb = v;
    if (DictGetBool(d, "drcOn", p.drcOn)) {}
    if (DictGetDouble(d, "drcThrDb", v)) p.drcThrDb = v;
    if (DictGetDouble(d, "drcRate", v)) p.drcRate = v;
    if (DictGetDouble(d, "drcOutDb", v)) p.drcOutDb = v;
    if (DictGetBool(d, "limiterOn", p.limiterOn)) {}
    if (DictGetDouble(d, "limiterThrDb", v)) p.limiterThrDb = v;
    if (DictGetBool(d, "firOn", p.firOn)) {}
    // eqBands: [10] floats
    {
        CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, "eqBands", kCFStringEncodingUTF8);
        CFArrayRef arr = (CFArrayRef)CFDictionaryGetValue(d, k);
        CFRelease(k);
        if (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) {
            CFIndex n = CFArrayGetCount(arr);
            if (n > 10) n = 10;
            for (CFIndex i = 0; i < n; ++i) {
                const void* e = CFArrayGetValueAtIndex(arr, i);
                if (e && CFGetTypeID(e) == CFNumberGetTypeID()) {
                    double dv = 0;
                    if (CFNumberGetValue((CFNumberRef)e, kCFNumberDoubleType, &dv)) p.eqBands[i] = (float)dv;
                }
            }
        }
    }
    (void)iv;
}

// Unwrap a property-list object that may be a dict, or CFData(binary plist),
// possibly nested one level (plist-of-data). Returns retained dict or null.
static CFDictionaryRef UnwrapParamsDict(CFTypeRef obj, int depth) {
    if (!obj || depth > 3) return nullptr;
    CFTypeID t = CFGetTypeID(obj);
    if (t == CFDictionaryGetTypeID()) { CFRetain(obj); return (CFDictionaryRef)obj; }
    if (t == CFDataGetTypeID()) {
        CFErrorRef err = nullptr;
        CFPropertyListRef parsed = CFPropertyListCreateWithData(kCFAllocatorDefault, (CFDataRef)obj,
            kCFPropertyListBinaryFormat_v1_0, 0, &err);
        if (err) { CFRelease(err); return nullptr; }
        if (!parsed) return nullptr;
        CFDictionaryRef d = UnwrapParamsDict(parsed, depth + 1);
        CFRelease(parsed);
        return d;
    }
    return nullptr;
}

// ---------- status plist ----------
static CFDataRef BuildStatusData() {
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    auto setStr = [&](const char* key, const std::string& val) {
        CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
        CFStringRef v = CFStringCreateWithCString(kCFAllocatorDefault, val.c_str(), kCFStringEncodingUTF8);
        if (k && v) CFDictionarySetValue(dict, k, v);
        if (k) CFRelease(k); if (v) CFRelease(v);
    };
    auto setInt = [&](const char* key, int64_t val) {
        CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
        CFNumberRef v = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &val);
        if (k && v) CFDictionarySetValue(dict, k, v);
        if (k) CFRelease(k); if (v) CFRelease(v);
    };
    auto setUInt = [&](const char* key, uint64_t val) {
        CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
        CFNumberRef v = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &val);
        if (k && v) CFDictionarySetValue(dict, k, v);
        if (k) CFRelease(k); if (v) CFRelease(v);
    };
    auto setDbl = [&](const char* key, double val) {
        CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
        CFNumberRef v = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &val);
        if (k && v) CFDictionarySetValue(dict, k, v);
        if (k) CFRelease(k); if (v) CFRelease(v);
    };
    {
        std::lock_guard<std::mutex> lk(g.mutex);
        setStr("route", g.route);
        setStr("reason", g.reason);
        setInt("lastError", g.lastError);
        setDbl("sampleRate", g.sampleRate);
        setStr("speakerUID", g.speakerUID);
        setStr("speakerName", g.speakerName);
        setStr("tapFormat", g.tapFormatDesc);
    }
    setUInt("polls", g.statusPolls.fetch_add(1, std::memory_order_relaxed) + 1);
    setUInt("frames", g.ioFrames.load(std::memory_order_relaxed));
    setUInt("engineFrames", g.engine.Frames());
    setStr("version", kVersionStr);
    setStr("bundleID", kBundleIDStr);
    setStr("deviceUID", kDeviceUIDStr);
    setInt("mode", g.mode.load());
    setInt("enabled", (int64_t)g.enabled.load());
    setInt("badFormat", g.tapBadFormat.load() ? 1 : 0);
    setInt("tapActive", g.tapActive ? 1 : 0);
    CFErrorRef err = nullptr;
    CFDataRef data = CFPropertyListCreateData(kCFAllocatorDefault, dict, kCFPropertyListBinaryFormat_v1_0, 0, &err);
    if (err) CFRelease(err);
    CFRelease(dict);
    return data;
}

// ---------- tap path (runs ONLY on detached thread; HAL client API) ----------
template <typename T>
static bool ClientReadProp(AudioObjectID obj, AudioObjectPropertySelector sel, T& out) {
    AudioObjectPropertyAddress addr{sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = (UInt32)sizeof(T);
    return AudioObjectGetPropertyData(obj, &addr, 0, nullptr, &sz, &out) == noErr;
}
// Tahoe 26.7.6 client-side string properties (name/UID/manufacturer) return
// raw UTF-8 bytes + trailing NUL, NOT a CFStringRef slot (verified by the
// parallel scripts agent; the CFString* pattern crashes there). Read bytes
// via a size query and decode manually. BUT inside the plug-in helper process
// the host sometimes delivers an 8-byte CFStringRef slot instead (observed:
// pointer bytes read as garbage strings). So: strictly validate UTF-8; only
// accept the byte form if it is valid printable UTF-8, else fall back to the
// slot interpretation when the buffer tail beyond 8 bytes is all zero.
static bool IsValidPrintableUTF8(const unsigned char* p, size_t n) {
    size_t i = 0;
    if (n == 0) return false;
    while (i < n) {
        unsigned char c = p[i];
        if (c < 0x80) {
            if (c < 0x20 || c == 0x7f) return false;
            i += 1;
        } else if (c >= 0xc2 && c <= 0xdf) {
            if (i + 1 >= n || (p[i+1] & 0xc0) != 0x80) return false;
            i += 2;
        } else if (c >= 0xe0 && c <= 0xef) {
            if (i + 2 >= n || (p[i+1] & 0xc0) != 0x80 || (p[i+2] & 0xc0) != 0x80) return false;
            i += 3;
        } else if (c >= 0xf0 && c <= 0xf4) {
            if (i + 3 >= n || (p[i+1] & 0xc0) != 0x80 || (p[i+2] & 0xc0) != 0x80 || (p[i+3] & 0xc0) != 0x80) return false;
            i += 4;
        } else return false;
    }
    return true;
}
static bool ClientReadString(AudioObjectID obj, AudioObjectPropertySelector sel, std::string& out) {
    AudioObjectPropertyAddress addr{sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(obj, &addr, 0, nullptr, &size) != noErr || size == 0 || size > 65536) return false;
    std::vector<unsigned char> buf(size);
    UInt32 got = size;
    OSStatus e = AudioObjectGetPropertyData(obj, &addr, 0, nullptr, &got, buf.data());
    if (e != noErr) return false;
    buf.resize(got);
    std::vector<unsigned char> trimmed = buf;
    while (!trimmed.empty() && trimmed.back() == 0) trimmed.pop_back();
    if (IsValidPrintableUTF8(trimmed.data(), trimmed.size())) {
        out.assign((const char*)trimmed.data(), trimmed.size());
        return !out.empty();
    }
    // Slot fallback: first 8 bytes are a CFStringRef and the rest is padding.
    if (got >= sizeof(CFStringRef)) {
        bool tailZero = true;
        for (size_t i = sizeof(CFStringRef); i < buf.size(); ++i) if (buf[i] != 0) { tailZero = false; break; }
        if (tailZero) {
            CFStringRef s = nullptr;
            memcpy(&s, buf.data(), sizeof(s));
            if (s && CFGetTypeID(s) == CFStringGetTypeID()) {
                char tmp[1024];
                if (CFStringGetCString(s, tmp, sizeof(tmp), kCFStringEncodingUTF8)) { out = tmp; return !out.empty(); }
            }
        }
    }
    if (!trimmed.empty() && IsValidPrintableUTF8(trimmed.data(), trimmed.size())) {
        out.assign((const char*)trimmed.data(), trimmed.size());
        return !out.empty();
    }
    return false;
}
// Device name: try deprecated bytes selector 'name' first, then 'lnam'.
static bool ClientReadDeviceName(AudioObjectID obj, std::string& out) {
    if (ClientReadString(obj, (AudioObjectPropertySelector)0x6E616D65 /*'name'*/, out)) return true;
    return ClientReadString(obj, kAudioObjectPropertyName, out);
}

struct PlaneInfo {
    float* p[2] = {nullptr, nullptr};
    int chStride[2] = {0, 0};   // samples per frame stride for plane 0/1 data pointer semantics
    bool planar = false;        // 2 buffers of 1ch
    bool interleaved = false;   // 1 buffer of 2ch
    int frames = 0;
    bool valid = false;
};
static PlaneInfo AnalyzeBuffers(const AudioBufferList* bl) {
    PlaneInfo pi;
    if (!bl || bl->mNumberBuffers == 0) return pi;
    if (bl->mNumberBuffers == 1 && bl->mBuffers[0].mNumberChannels == 2 && bl->mBuffers[0].mData) {
        pi.interleaved = true;
        pi.p[0] = (float*)bl->mBuffers[0].mData;
        pi.p[1] = pi.p[0] + 1;
        pi.chStride[0] = 2; pi.chStride[1] = 2;
        pi.frames = (int)(bl->mBuffers[0].mDataByteSize / (4 * 2));
        pi.valid = true;
    } else if (bl->mNumberBuffers == 2 && bl->mBuffers[0].mNumberChannels == 1 && bl->mBuffers[1].mNumberChannels == 1
               && bl->mBuffers[0].mData && bl->mBuffers[1].mData) {
        pi.planar = true;
        pi.p[0] = (float*)bl->mBuffers[0].mData;
        pi.p[1] = (float*)bl->mBuffers[1].mData;
        pi.chStride[0] = 1; pi.chStride[1] = 1;
        int f0 = (int)(bl->mBuffers[0].mDataByteSize / 4);
        int f1 = (int)(bl->mBuffers[1].mDataByteSize / 4);
        pi.frames = f0 < f1 ? f0 : f1;
        pi.valid = true;
    }
    return pi;
}
static inline float SafeSample(float x) { return std::isfinite(x) ? x : 0.0f; }

static OSStatus TapRender(AudioObjectID, const AudioTimeStamp*, const AudioBufferList* inBuf,
                          const AudioTimeStamp*, AudioBufferList* outBuf, const AudioTimeStamp*, void*) {
    PlaneInfo in = AnalyzeBuffers(inBuf);
    PlaneInfo out = AnalyzeBuffers(outBuf);
    if (!in.valid || !out.valid) {
        g.tapBadFormat.store(true);
        return 0;
    }
    int n = in.frames < out.frames ? in.frames : out.frames;
    if (n <= 0) return 0;
    if (n > State::kMaxScratch) n = State::kMaxScratch;

    if (g.enabled.load(std::memory_order_relaxed) && g.scratchL && g.scratchR) {
        for (int i = 0; i < n; ++i) {
            g.scratchL[i] = SafeSample(in.p[0][i * in.chStride[0]]);
            g.scratchR[i] = SafeSample(in.p[1][i * in.chStride[1]]);
        }
        g.engine.Process(g.scratchL, g.scratchR, n);
        for (int i = 0; i < n; ++i) {
            out.p[0][i * out.chStride[0]] = g.scratchL[i];
            out.p[1][i * out.chStride[1]] = g.scratchR[i];
        }
    } else {
        // Passthrough (xyEn=0): bit-exact copy, non-finite sanitized.
        for (int i = 0; i < n; ++i) {
            out.p[0][i * out.chStride[0]] = SafeSample(in.p[0][i * in.chStride[0]]);
            out.p[1][i * out.chStride[1]] = SafeSample(in.p[1][i * in.chStride[1]]);
        }
    }
    g.ioFrames.fetch_add((uint64_t)n, std::memory_order_relaxed);
    return 0;
}

static void TeardownTapPath() {
    if (g.ioProc && g.aggID) { AudioDeviceStop(g.aggID, g.ioProc); AudioDeviceDestroyIOProcID(g.aggID, g.ioProc); }
    g.ioProc = nullptr;
    if (g.aggID) { AudioHardwareDestroyAggregateDevice(g.aggID); g.aggID = 0; }
    if (g.tapID) { AudioHardwareDestroyProcessTap(g.tapID); g.tapID = 0; }
    g.tapActive = false;
}

static void TapThreadMain() {
    @autoreleasepool {
        uint64_t t0 = mach_absolute_time();
        auto elapsedMs = [&]() -> uint64_t {
            mach_timebase_info_data_t tb; mach_timebase_info(&tb);
            uint64_t ticks = mach_absolute_time() - t0;
            return (uint64_t)((double)ticks * (double)tb.numer / (double)tb.denom / 1e6);
        };
        XYLog("[tap] thread start pid=%d", (int)getpid());
        SetStatus("tap-starting", "probe thread started");

        if (MarkerPresent()) {
            SetStatus("disabled-by-marker", "marker file /Users/Shared/gpu/audio-hal-off present at init; tap not created");
            XYLog("[tap] disabled-by-marker");
            return;
        }

        // 1) Find speaker device (retry: plug-in may load before VoodooHDA enumerates)
        AudioObjectID speakerDev = 0;
        std::string speakerUID, speakerName;
        for (int attempt = 0; attempt < 15 && !speakerDev; ++attempt) {
            AudioObjectPropertyAddress addr{kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
            UInt32 size = 0;
            OSStatus e = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, nullptr, &size);
            if (e) {
                SetStatusErr("bypass-no-tap", "enumerate-devices-size", e);
                XYLog("[tap] attempt %d enumerate size err=%d", attempt, (int)e);
            } else if (size >= sizeof(AudioObjectID)) {
                std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
                UInt32 sz2 = size;
                e = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, &sz2, ids.data());
                if (!e) {
                    int bestScore = -1;
                    for (auto did : ids) {
                        std::string name, uid, maker;
                        ClientReadDeviceName(did, name);
                        ClientReadString(did, kAudioDevicePropertyDeviceUID, uid);
                        ClientReadString(did, kAudioObjectPropertyManufacturer, maker);
                        int score = 0;
                        if (name == "Speaker (Analog)") score = 3;
                        else if (name.find("Speaker") != std::string::npos && maker.find("Voodoo") != std::string::npos) score = 2;
                        else if (uid.find("Speaker") != std::string::npos) score = 1;
                        XYLog("[tap] dev id=%u name='%s' uid='%s' maker='%s' score=%d", (unsigned)did, name.c_str(), uid.c_str(), maker.c_str(), score);
                        if (score > bestScore && score > 0) { bestScore = score; speakerDev = did; speakerUID = uid; speakerName = name; }
                    }
                } else {
                    XYLog("[tap] attempt %d enumerate data err=%d", attempt, (int)e);
                }
            }
            if (!speakerDev) {
                XYLog("[tap] speaker not found yet attempt=%d elapsed=%llums; retry in 1s", attempt, (unsigned long long)elapsedMs());
                std::this_thread::sleep_for(std::chrono::seconds(1));
            }
        }
        if (!speakerDev) {
            SetStatus("bypass-no-tap", "speaker device not found after retries");
            XYLog("[tap] FAILED speaker-not-found elapsed=%llums", (unsigned long long)elapsedMs());
            return;
        }
        {
            std::lock_guard<std::mutex> lk(g.mutex);
            g.speakerUID = speakerUID; g.speakerName = speakerName;
        }
        XYLog("[tap] speaker id=%u uid='%s' name='%s' elapsed=%llums", (unsigned)speakerDev, speakerUID.c_str(), speakerName.c_str(), (unsigned long long)elapsedMs());

        // 2) Sample rate must be 48k
        Float64 rate = 0;
        if (!ClientReadProp(speakerDev, kAudioDevicePropertyNominalSampleRate, rate)) {
            SetStatusErr("bypass-no-tap", "speaker-rate-read", kXYNotSupported);
            return;
        }
        {
            std::lock_guard<std::mutex> lk(g.mutex); g.sampleRate = rate;
        }
        if (rate != 48000.0) {
            char buf[256]; snprintf(buf, sizeof(buf), "speaker nominal rate %.0f != 48000", rate);
            SetStatus("bypass-format", buf);
            XYLog("[tap] bypass-format %s", buf);
            return;
        }

        // 3) Translate own pid -> process object
        pid_t selfPid = getpid();
        AudioObjectID processObj = 0;
        {
            UInt32 sz = sizeof(processObj);
            AudioObjectPropertyAddress addr{kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
            OSStatus e = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, sizeof(selfPid), &selfPid, &sz, &processObj);
            if (e || !processObj) {
                SetStatusErr("bypass-no-tap", "pid-translate", e ? e : 'what');
                return;
            }
        }
        XYLog("[tap] pid=%d processObj=%u elapsed=%llums", (int)selfPid, (unsigned)processObj, (unsigned long long)elapsedMs());

        // 4) Create private CATap excluding own process
        NSString* uidStr = [NSString stringWithUTF8String:speakerUID.c_str()];
        CATapDescription* desc = [[CATapDescription alloc] initExcludingProcesses:@[@(processObj)] andDeviceUID:uidStr withStream:0];
        desc.privateTap = YES;
        desc.muteBehavior = CATapMutedWhenTapped;
        desc.name = @"Xingyao Audio Tap (HAL spike)";
        NSString* tapUUID = [[desc UUID] UUIDString];
        OSStatus e = AudioHardwareCreateProcessTap(desc, &g.tapID);
        XYLog("[tap] CreateProcessTap result=%d tapID=%u elapsed=%llums", (int)e, (unsigned)g.tapID, (unsigned long long)elapsedMs());
        if (e) {
            SetStatusErr("bypass-no-tap", "tap-create", e);
            g.tapID = 0;
            return;
        }
        SetStatus("tap-starting", "tap created; checking format");

        // 5) Tap format must be 48k / float32 / 2ch
        AudioStreamBasicDescription tfmt{};
        if (!ClientReadProp(g.tapID, kAudioTapPropertyFormat, tfmt)) {
            SetStatusErr("bypass-format", "tap-format-read", kXYNotSupported);
            TeardownTapPath();
            return;
        }
        {
            char buf[256];
            snprintf(buf, sizeof(buf), "%.0fHz ch=%u bits=%u flags=0x%x fmt='%.4s'", tfmt.mSampleRate,
                     (unsigned)tfmt.mChannelsPerFrame, (unsigned)tfmt.mBitsPerChannel, (unsigned)tfmt.mFormatFlags,
                     (const char*)&tfmt.mFormatID);
            std::lock_guard<std::mutex> lk(g.mutex); g.tapFormatDesc = buf;
            XYLog("[tap] tap format %s", buf);
        }
        bool fmtOK = tfmt.mSampleRate == 48000.0 && tfmt.mChannelsPerFrame == 2 && (tfmt.mFormatFlags & kAudioFormatFlagIsFloat) && tfmt.mBitsPerChannel == 32;
        if (!fmtOK) {
            SetStatus("bypass-format", "tap format not 48k/float32/2ch; tap path torn down");
            TeardownTapPath();
            return;
        }

        // 6) Aggregate device
        NSDictionary* cfg = @{
            @"name": @"Xingyao Audio DSP",
            @"uid": @"local.xingyao.hal-speaker.agg",
            @"private": @YES,
            @"master": uidStr,
            @"subdevices": @[@{@"uid": uidStr}],
            @"taps": @[ @{@"uid": tapUUID} ],
            @"tapautostart": @YES,
        };
        e = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)cfg, &g.aggID);
        XYLog("[tap] CreateAggregateDevice result=%d aggID=%u elapsed=%llums", (int)e, (unsigned)g.aggID, (unsigned long long)elapsedMs());
        if (e) {
            SetStatusErr("bypass-no-tap", "aggregate-create", e);
            TeardownTapPath();
            return;
        }

        // 7) IOProc + start (scratch preallocated here, never in render)
        g.scratchL = new float[State::kMaxScratch]();
        g.scratchR = new float[State::kMaxScratch]();
        e = AudioDeviceCreateIOProcID(g.aggID, TapRender, nullptr, &g.ioProc);
        XYLog("[tap] CreateIOProcID result=%d elapsed=%llums", (int)e, (unsigned long long)elapsedMs());
        if (e) {
            SetStatusErr("bypass-no-tap", "ioproc-create", e);
            TeardownTapPath();
            return;
        }
        // Only our own speaker tap opts in to idle sleep. Playback clients keep their assertions.
        AudioObjectPropertyAddress sleepKey{kAudioHardwarePropertySleepingIsAllowed,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
        UInt32 allowed=1,actual=0,size=sizeof(actual);
        auto rc=AudioObjectSetPropertyData(kAudioObjectSystemObject,&sleepKey,0,nullptr,sizeof(allowed),&allowed);
        if(!rc)rc=AudioObjectGetPropertyData(kAudioObjectSystemObject,&sleepKey,0,nullptr,&size,&actual);
        XYLog("[tap] idle sleep rc=%d allowed=%u",(int)rc,(unsigned)actual);
        e = AudioDeviceStart(g.aggID, g.ioProc);
        XYLog("[tap] AudioDeviceStart result=%d elapsed=%llums", (int)e, (unsigned long long)elapsedMs());
        if (e) {
            SetStatusErr("bypass-no-tap", "device-start", e);
            TeardownTapPath();
            return;
        }
        g.tapActive = true;
        const char* route = g.enabled.load() ? "processing" : "tap-passthrough";
        SetStatus(route, "tap+aggregate IO running");
        XYLog("[tap] SUCCESS route=%s elapsed=%llums", route, (unsigned long long)elapsedMs());
    }
}

// ---------- property dispatch ----------
static void LogPropQuery(const char* fn, AudioObjectID obj, const AudioObjectPropertyAddress* a) {
    if (g.propLogBudget.load(std::memory_order_relaxed) <= 0) return;
    if (g.propLogBudget.fetch_sub(1) <= 0) return;
    char sel[8];
    UInt32 s = (UInt32)a->mSelector;
    sel[0] = (char)((s >> 24) & 0xff); sel[1] = (char)((s >> 16) & 0xff);
    sel[2] = (char)((s >> 8) & 0xff); sel[3] = (char)(s & 0xff); sel[4] = 0;
    for (int i = 0; i < 4; ++i) if (sel[i] < 0x20 || sel[i] > 0x7e) sel[i] = '?';
    XYLog("[propq] %s obj=%u sel='%s'(0x%08x) scope=0x%08x elem=%u", fn, (unsigned)obj, sel, (unsigned)s,
          (unsigned)a->mScope, (unsigned)a->mElement);
}
static bool ObjectKnown(AudioObjectID obj) {
    return obj == kAudioObjectPlugInObject || obj == kBoxID || obj == kDeviceID || obj == kStreamID;
}
static bool IsElementNameSelector(AudioObjectPropertySelector s) {
    return s == kAudioObjectPropertyElementName || s == kAudioObjectPropertyElementCategoryName
        || s == kAudioObjectPropertyElementNumberName;
}
static bool ScopeOK(AudioObjectID obj, const AudioObjectPropertyAddress* a) {
    (void)obj;
    if (a->mElement != kAudioObjectPropertyElementMain && !IsElementNameSelector(a->mSelector)) return false;
    return true;
}

static Boolean HasProp(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a) {
    LogPropQuery("Has", obj, a);
    if (!ObjectKnown(obj) || !ScopeOK(obj, a)) return false;
    AudioObjectPropertySelector s = a->mSelector;
    if (obj == kAudioObjectPlugInObject) {
        return s == kAudioObjectPropertyClass || s == kAudioObjectPropertyBaseClass || s == kAudioObjectPropertyOwner
            || s == kAudioObjectPropertyName || s == kAudioObjectPropertyModelName || s == kAudioObjectPropertyManufacturer
            || s == kAudioObjectPropertySerialNumber || s == kAudioObjectPropertyFirmwareVersion || s == kAudioObjectPropertyIdentify
            || s == kAudioObjectPropertyOwnedObjects || s == kAudioPlugInPropertyBundleID || s == kAudioPlugInPropertyDeviceList
            || s == kAudioPlugInPropertyBoxList || s == kAudioPlugInPropertyClockDeviceList
            || s == kAudioPlugInPropertyTranslateUIDToDevice || s == kAudioPlugInPropertyTranslateUIDToBox
            || s == kAudioPlugInPropertyTranslateUIDToClockDevice;
    }
    if (obj == kBoxID) {
        return s == kAudioObjectPropertyClass || s == kAudioObjectPropertyBaseClass || s == kAudioObjectPropertyOwner
            || s == kAudioObjectPropertyName || s == kAudioObjectPropertyModelName || s == kAudioObjectPropertyManufacturer
            || s == kAudioObjectPropertySerialNumber || s == kAudioObjectPropertyFirmwareVersion || s == kAudioObjectPropertyIdentify
            || s == kAudioObjectPropertyOwnedObjects || s == kAudioBoxPropertyBoxUID || s == kAudioBoxPropertyTransportType
            || s == kAudioBoxPropertyHasAudio || s == kAudioBoxPropertyHasVideo || s == kAudioBoxPropertyHasMIDI
            || s == kAudioBoxPropertyIsProtected || s == kAudioBoxPropertyAcquired || s == kAudioBoxPropertyAcquisitionFailed
            || s == kAudioBoxPropertyDeviceList || s == kAudioBoxPropertyClockDeviceList;
    }
    if (obj == kDeviceID) {
        if (IsElementNameSelector(s)) return true;
        if (s == kAudioObjectPropertySerialNumber || s == kAudioObjectPropertyFirmwareVersion || s == kAudioObjectPropertyIdentify)
            return a->mScope == kAudioObjectPropertyScopeGlobal;
        if (IsCustomSelector(s)) return a->mScope == kAudioObjectPropertyScopeGlobal;
        if (s == kAudioObjectPropertyCustomPropertyInfoList) return a->mScope == kAudioObjectPropertyScopeGlobal;
        if (s == kAudioObjectPropertyClass || s == kAudioObjectPropertyBaseClass || s == kAudioObjectPropertyOwner
            || s == kAudioObjectPropertyName || s == kAudioObjectPropertyModelName || s == kAudioObjectPropertyManufacturer
            || s == kAudioObjectPropertyOwnedObjects || s == kAudioObjectPropertyControlList
            || s == kAudioDevicePropertyDeviceUID || s == kAudioDevicePropertyModelUID || s == kAudioDevicePropertyTransportType
            || s == kAudioDevicePropertyRelatedDevices || s == kAudioDevicePropertyClockDomain
            || s == kAudioDevicePropertyDeviceIsAlive || s == kAudioDevicePropertyDeviceIsRunning
            || s == kAudioDevicePropertyDeviceCanBeDefaultDevice || s == kAudioDevicePropertyDeviceCanBeDefaultSystemDevice
            || s == kAudioDevicePropertyLatency || s == kAudioDevicePropertyStreams || s == kAudioDevicePropertySafetyOffset
            || s == kAudioDevicePropertyNominalSampleRate || s == kAudioDevicePropertyAvailableNominalSampleRates
            || s == kAudioDevicePropertyIsHidden || s == kAudioDevicePropertyPreferredChannelsForStereo
            || s == kAudioDevicePropertyPreferredChannelLayout || s == kAudioDevicePropertyConfigurationApplication
            || s == kAudioDevicePropertyStreamConfiguration || s == kAudioDevicePropertyBufferFrameSize
            || s == kAudioDevicePropertyBufferFrameSizeRange || s == kAudioDevicePropertyPlugIn
            || s == kAudioDevicePropertyDeviceHasChanged || s == kAudioDevicePropertyDeviceIsRunningSomewhere
            || s == kAudioDevicePropertyIOStoppedAbnormally || s == kAudioDevicePropertyHogMode
            || s == kAudioDevicePropertyActualSampleRate || s == kAudioDevicePropertyClockDevice
            || s == kAudioDevicePropertyZeroTimeStampPeriod || s == kAudioDevicePropertyClockAlgorithm
            || s == kAudioDevicePropertyClockIsStable) {
            // stream configuration is answered for every scope (global = output config)
            if (s != kAudioDevicePropertyStreamConfiguration && s != kAudioDevicePropertyPreferredChannelsForStereo
                && s != kAudioDevicePropertyLatency && s != kAudioDevicePropertyStreams && s != kAudioDevicePropertySafetyOffset)
                return a->mScope == kAudioObjectPropertyScopeGlobal;
            return true;
        }
        return false;
    }
    if (obj == kStreamID) {
        if (IsElementNameSelector(s)) return true;
        return s == kAudioObjectPropertyClass || s == kAudioObjectPropertyBaseClass || s == kAudioObjectPropertyOwner
            || s == kAudioObjectPropertyName || s == kAudioObjectPropertyModelName || s == kAudioObjectPropertyManufacturer
            || s == kAudioObjectPropertySerialNumber || s == kAudioObjectPropertyFirmwareVersion || s == kAudioObjectPropertyIdentify
            || s == kAudioObjectPropertyOwnedObjects || s == kAudioStreamPropertyIsActive || s == kAudioStreamPropertyDirection
            || s == kAudioStreamPropertyTerminalType || s == kAudioStreamPropertyStartingChannel || s == kAudioStreamPropertyLatency
            || s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyAvailableVirtualFormats
            || s == kAudioStreamPropertyPhysicalFormat || s == kAudioStreamPropertyAvailablePhysicalFormats;
    }
    return false;
}

static OSStatus IsSettable(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a, Boolean* out) {
    LogPropQuery("IsSettable", obj, a);
    if (!ObjectKnown(obj)) return kXYBadObject;
    *out = false;
    if (obj == kBoxID && a->mSelector == kAudioBoxPropertyAcquired) { *out = true; return noErr; }
    if (obj == kDeviceID) {
        if (a->mSelector == kXYMode || a->mSelector == kXYParams || a->mSelector == kXYEnable) { *out = true; return noErr; }
        if (a->mSelector == kAudioDevicePropertyNominalSampleRate) { *out = true; return noErr; }
    }
    return noErr;
}

// Data size for a selector without writing (also used to size arrays).
static OSStatus PropDataSize(AudioObjectID obj, const AudioObjectPropertyAddress* a,
                             UInt32 qualSize, const void* qualData, UInt32* outSize) {
    AudioObjectPropertySelector s = a->mSelector;
    auto sz = [&](UInt32 n) { *outSize = n; return noErr; };
    if (s == kAudioObjectPropertyClass || s == kAudioObjectPropertyBaseClass) return sz(sizeof(AudioClassID));
    if (s == kAudioObjectPropertyOwner) return sz(sizeof(AudioObjectID));
    if (IsElementNameSelector(s)) return sz((UInt32)sizeof(CFStringRef));
    if (s == kAudioObjectPropertyName || s == kAudioObjectPropertyModelName || s == kAudioObjectPropertyManufacturer
        || s == kAudioObjectPropertySerialNumber || s == kAudioObjectPropertyFirmwareVersion
        || s == kAudioPlugInPropertyBundleID || s == kAudioBoxPropertyBoxUID
        || s == kAudioDevicePropertyDeviceUID || s == kAudioDevicePropertyModelUID
        || s == kAudioDevicePropertyConfigurationApplication || s == kAudioDevicePropertyClockDevice)
        return sz((UInt32)sizeof(CFStringRef));
    if (s == kAudioObjectPropertyIdentify) return sz(sizeof(UInt32));
    if (s == kAudioObjectPropertyOwnedObjects) {
        auto v = FilterOwned(obj, qualData, qualSize);
        return sz((UInt32)v.size() * (UInt32)sizeof(AudioObjectID));
    }
    if (obj == kAudioObjectPlugInObject) {
        if (s == kAudioPlugInPropertyDeviceList || s == kAudioPlugInPropertyBoxList) return sz(sizeof(AudioObjectID));
        if (s == kAudioPlugInPropertyClockDeviceList) return sz(0);
        if (s == kAudioPlugInPropertyTranslateUIDToDevice || s == kAudioPlugInPropertyTranslateUIDToBox
            || s == kAudioPlugInPropertyTranslateUIDToClockDevice) return sz(sizeof(AudioObjectID));
    }
    if (obj == kBoxID) {
        if (s == kAudioBoxPropertyTransportType || s == kAudioBoxPropertyHasAudio || s == kAudioBoxPropertyHasVideo
            || s == kAudioBoxPropertyHasMIDI || s == kAudioBoxPropertyIsProtected || s == kAudioBoxPropertyAcquired)
            return sz(sizeof(UInt32));
        if (s == kAudioBoxPropertyAcquisitionFailed) return sz(sizeof(OSStatus));
        if (s == kAudioBoxPropertyDeviceList) return sz(sizeof(AudioObjectID));
        if (s == kAudioBoxPropertyClockDeviceList) return sz(0);
    }
    if (obj == kDeviceID) {
        if (s == kAudioObjectPropertyCustomPropertyInfoList) return sz(4 * (UInt32)sizeof(AudioServerPlugInCustomPropertyInfo));
        // All custom props declared CFPropertyList (spike-proven: datatype None
        // = "no data" and the host does not register such selectors, clients
        // then get kAudioHardwareUnknownPropertyError 'who?'). Values travel
        // as CFObjects in an 8-byte slot: CFNumber for xyMo/xyEn, CFData
        // (binary plist bytes) for kXYParams/kXYStatus.
        if (s == kXYMode || s == kXYEnable || s == kXYParams || s == kXYStatus)
            return sz((UInt32)sizeof(CFTypeRef));
        if (s == kAudioDevicePropertyTransportType || s == kAudioDevicePropertyClockDomain || s == kAudioDevicePropertyDeviceIsAlive
            || s == kAudioDevicePropertyDeviceIsRunning || s == kAudioDevicePropertyDeviceCanBeDefaultDevice
            || s == kAudioDevicePropertyDeviceCanBeDefaultSystemDevice || s == kAudioDevicePropertyLatency
            || s == kAudioDevicePropertySafetyOffset || s == kAudioDevicePropertyIsHidden
            || s == kAudioDevicePropertyBufferFrameSize || s == kAudioDevicePropertyDeviceHasChanged
            || s == kAudioDevicePropertyDeviceIsRunningSomewhere || s == kAudioDevicePropertyIOStoppedAbnormally
            || s == kAudioDevicePropertyZeroTimeStampPeriod || s == kAudioDevicePropertyClockAlgorithm
            || s == kAudioDevicePropertyClockIsStable
            || s == kAudioDevicePropertyHogMode || s == kAudioDevicePropertyPlugIn)
            return sz(sizeof(UInt32) == 4 && s == kAudioDevicePropertyPlugIn ? sizeof(AudioObjectID) : sizeof(UInt32));
        if (s == kAudioDevicePropertyNominalSampleRate) return sz(sizeof(Float64));
        if (s == kAudioDevicePropertyAvailableNominalSampleRates) return sz((UInt32)sizeof(AudioValueRange));
        if (s == kAudioDevicePropertyStreams) {
            if (a->mScope == kAudioObjectPropertyScopeInput) return sz(0);
            return sz(kPublishVirtualStream ? sizeof(AudioObjectID) : 0);
        }
        if (s == kAudioDevicePropertyActualSampleRate) return sz(sizeof(Float64));
        if (s == kAudioDevicePropertyRelatedDevices || s == kAudioObjectPropertyControlList) return sz(0);
        if (s == kAudioDevicePropertyPreferredChannelsForStereo) return sz(2 * sizeof(UInt32));
        if (s == kAudioDevicePropertyPreferredChannelLayout) return sz((UInt32)(sizeof(AudioChannelLayout)));
        if (s == kAudioDevicePropertyBufferFrameSizeRange) return sz((UInt32)sizeof(AudioValueRange));
        if (s == kAudioDevicePropertyStreamConfiguration) {
            UInt32 nbuf = ((a->mScope == kAudioObjectPropertyScopeOutput || a->mScope == kAudioObjectPropertyScopeGlobal) && kPublishVirtualStream) ? 1 : 0;
            return sz((UInt32)offsetof(AudioBufferList, mBuffers) + nbuf * (UInt32)sizeof(AudioBuffer));
        }
    }
    if (obj == kStreamID) {
        if (s == kAudioStreamPropertyIsActive || s == kAudioStreamPropertyDirection || s == kAudioStreamPropertyTerminalType
            || s == kAudioStreamPropertyStartingChannel || s == kAudioStreamPropertyLatency)
            return sz(sizeof(UInt32));
        if (s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyPhysicalFormat)
            return sz((UInt32)sizeof(AudioStreamBasicDescription));
        if (s == kAudioStreamPropertyAvailableVirtualFormats || s == kAudioStreamPropertyAvailablePhysicalFormats)
            return sz((UInt32)sizeof(AudioStreamRangedDescription));
    }
    return kXYNotSupported;
}

static OSStatus GetSize(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a,
                        UInt32 qualSize, const void* qualData, UInt32* outSize) {
    LogPropQuery("GetSize", obj, a);
    if (!ObjectKnown(obj)) return kXYBadObject;
    return PropDataSize(obj, a, qualSize, qualData, outSize);
}

static const char* NameFor(AudioObjectID obj) {
    if (obj == kAudioObjectPlugInObject) return "XingyaoAudio";
    if (obj == kBoxID) return "Xingyao Audio Box";
    if (obj == kDeviceID) return "Xingyao Audio Control";
    if (obj == kStreamID) return "Xingyao Virtual Out";
    return "";
}
static const char* ModelFor(AudioObjectID obj) {
    if (obj == kAudioObjectPlugInObject) return "XingyaoAudioPlugIn";
    if (obj == kBoxID) return "XingyaoAudioBox";
    if (obj == kDeviceID) return "XingyaoAudioControl";
    if (obj == kStreamID) return "XingyaoVirtualOut";
    return "";
}

static OSStatus GetData(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a,
                        UInt32 qualSize, const void* qualData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    LogPropQuery("Get", obj, a);
    if (!ObjectKnown(obj)) return kXYBadObject;
    AudioObjectPropertySelector s = a->mSelector;
    if (IsElementNameSelector(s)) {
        const char* v = "";
        char numbuf[32];
        if (s == kAudioObjectPropertyElementName) {
            if (a->mElement == 1) v = "Left";
            else if (a->mElement == 2) v = "Right";
            else if (a->mElement == 0) v = NameFor(obj);
            else { snprintf(numbuf, sizeof(numbuf), "Channel %u", (unsigned)a->mElement); v = numbuf; }
        } else if (s == kAudioObjectPropertyElementCategoryName) {
            v = (a->mElement == 0) ? "Master" : "Channel";
        } else {
            if (a->mElement == 0) v = "";
            else { snprintf(numbuf, sizeof(numbuf), "%u", (unsigned)a->mElement); v = numbuf; }
        }
        return WriteCFString(outData, inDataSize, outDataSize, v) ? noErr : paramErr;
    }
    if (s == kAudioObjectPropertySerialNumber) return WriteCFString(outData, inDataSize, outDataSize, "xingyao-1") ? noErr : paramErr;
    if (s == kAudioObjectPropertyFirmwareVersion) return WriteCFString(outData, inDataSize, outDataSize, kVersionStr) ? noErr : paramErr;
    if (s == kAudioObjectPropertyIdentify) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
    if (s == kAudioObjectPropertyClass) return WriteScalar<AudioClassID>(outData, inDataSize, outDataSize, ClassOf(obj)) ? noErr : paramErr;
    if (s == kAudioObjectPropertyBaseClass) return WriteScalar<AudioClassID>(outData, inDataSize, outDataSize, kAudioObjectClassID) ? noErr : paramErr;
    if (s == kAudioObjectPropertyOwner) return WriteScalar<AudioObjectID>(outData, inDataSize, outDataSize, OwnerOf(obj)) ? noErr : paramErr;
    if (s == kAudioObjectPropertyName) return WriteCFString(outData, inDataSize, outDataSize, NameFor(obj)) ? noErr : paramErr;
    if (s == kAudioObjectPropertyModelName) return WriteCFString(outData, inDataSize, outDataSize, ModelFor(obj)) ? noErr : paramErr;
    if (s == kAudioObjectPropertyManufacturer) return WriteCFString(outData, inDataSize, outDataSize, "Xingyao") ? noErr : paramErr;
    if (s == kAudioObjectPropertyOwnedObjects) {
        auto v = FilterOwned(obj, qualData, qualSize);
        return WriteArray(outData, inDataSize, outDataSize, v.data(), (UInt32)v.size() * 4) ? noErr : paramErr;
    }

    if (obj == kAudioObjectPlugInObject) {
        if (s == kAudioPlugInPropertyBundleID) return WriteCFString(outData, inDataSize, outDataSize, kBundleIDStr) ? noErr : paramErr;
        if (s == kAudioPlugInPropertyDeviceList) { AudioObjectID v = kDeviceID; return WriteArray(outData, inDataSize, outDataSize, &v, 4) ? noErr : paramErr; }
        if (s == kAudioPlugInPropertyBoxList) { AudioObjectID v = kBoxID; return WriteArray(outData, inDataSize, outDataSize, &v, 4) ? noErr : paramErr; }
        if (s == kAudioPlugInPropertyClockDeviceList) { *outDataSize = 0; return noErr; }
        if (s == kAudioPlugInPropertyTranslateUIDToDevice || s == kAudioPlugInPropertyTranslateUIDToBox
            || s == kAudioPlugInPropertyTranslateUIDToClockDevice) {
            AudioObjectID result = kAudioObjectUnknown;
            if (qualData && qualSize >= sizeof(CFStringRef)) {
                CFStringRef q = *(CFStringRef*)qualData;
                if (q && CFGetTypeID(q) == CFStringGetTypeID()) {
                    char buf[1024];
                    if (CFStringGetCString(q, buf, sizeof(buf), kCFStringEncodingUTF8)) {
                        if (s == kAudioPlugInPropertyTranslateUIDToDevice && strcmp(buf, kDeviceUIDStr) == 0) result = kDeviceID;
                        if (s == kAudioPlugInPropertyTranslateUIDToBox && strcmp(buf, kBoxUIDStr) == 0) result = kBoxID;
                    }
                }
            }
            return WriteScalar<AudioObjectID>(outData, inDataSize, outDataSize, result) ? noErr : paramErr;
        }
        return kXYNotSupported;
    }

    if (obj == kBoxID) {
        if (s == kAudioBoxPropertyBoxUID) return WriteCFString(outData, inDataSize, outDataSize, kBoxUIDStr) ? noErr : paramErr;
        if (s == kAudioBoxPropertyTransportType) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, kAudioDeviceTransportTypeVirtual) ? noErr : paramErr;
        if (s == kAudioBoxPropertyHasAudio) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 1) ? noErr : paramErr;
        if (s == kAudioBoxPropertyHasVideo || s == kAudioBoxPropertyHasMIDI || s == kAudioBoxPropertyIsProtected)
            return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
        if (s == kAudioBoxPropertyAcquired) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, g.boxAcquired.load() ? 1 : 0) ? noErr : paramErr;
        if (s == kAudioBoxPropertyAcquisitionFailed) return WriteScalar<OSStatus>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
        if (s == kAudioBoxPropertyDeviceList) { AudioObjectID v = kDeviceID; return WriteArray(outData, inDataSize, outDataSize, &v, 4) ? noErr : paramErr; }
        if (s == kAudioBoxPropertyClockDeviceList) { *outDataSize = 0; return noErr; }
        return kXYNotSupported;
    }

    if (obj == kDeviceID) {
        if (s == kXYMode) {
            int32_t v = g.mode.load();
            CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &v);
            if (!n) return paramErr;
            if (inDataSize < (UInt32)sizeof(CFTypeRef)) { CFRelease(n); return paramErr; }
            *(CFTypeRef*)outData = n;
            *outDataSize = (UInt32)sizeof(CFTypeRef);
            return noErr;
        }
        if (s == kXYEnable) {
            uint64_t v = g.enabled.load();
            CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &v);
            if (!n) return paramErr;
            if (inDataSize < (UInt32)sizeof(CFTypeRef)) { CFRelease(n); return paramErr; }
            *(CFTypeRef*)outData = n;
            *outDataSize = (UInt32)sizeof(CFTypeRef);
            return noErr;
        }
        if (s == kXYStatus) {
            CFDataRef d = BuildStatusData();
            if (!d) return paramErr;
            if (inDataSize < (UInt32)sizeof(CFTypeRef)) { CFRelease(d); return paramErr; }
            *(CFTypeRef*)outData = d;
            *outDataSize = (UInt32)sizeof(CFTypeRef);
            return noErr;
        }
        if (s == kXYParams) {
            CFDataRef d = nullptr;
            { std::lock_guard<std::mutex> lk(g.mutex); d = g.lastParamsData; if (d) CFRetain(d); }
            if (!d) {
                CFMutableDictionaryRef empty = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
                CFErrorRef err = nullptr;
                d = CFPropertyListCreateData(kCFAllocatorDefault, empty, kCFPropertyListBinaryFormat_v1_0, 0, &err);
                if (err) CFRelease(err);
                CFRelease(empty);
            }
            if (!d) return paramErr;
            if (inDataSize < (UInt32)sizeof(CFTypeRef)) { CFRelease(d); return paramErr; }
            *(CFTypeRef*)outData = d;
            *outDataSize = (UInt32)sizeof(CFTypeRef);
            return noErr;
        }
        if (s == kAudioObjectPropertyCustomPropertyInfoList) {
            // All four declared CFPropertyList: values travel as CFObjects
            // (CFNumber / CFData) in a CFTypeRef slot. (Datatype None means
            // "no data" and the host does not register the selector.)
            AudioServerPlugInCustomPropertyInfo infos[4] = {
                {kXYMode,   kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
                {kXYParams, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
                {kXYStatus, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
                {kXYEnable, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList, kAudioServerPlugInCustomPropertyDataTypeNone},
            };
            return WriteArray(outData, inDataSize, outDataSize, infos, sizeof(infos)) ? noErr : paramErr;
        }
        if (s == kAudioDevicePropertyDeviceUID) return WriteCFString(outData, inDataSize, outDataSize, kDeviceUIDStr) ? noErr : paramErr;
        if (s == kAudioDevicePropertyModelUID) return WriteCFString(outData, inDataSize, outDataSize, kModelUIDStr) ? noErr : paramErr;
        if (s == kAudioDevicePropertyTransportType) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, kAudioDeviceTransportTypeVirtual) ? noErr : paramErr;
        if (s == kAudioDevicePropertyClockDomain) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, (UInt32)XY_FOURCC('x','y','a','u')) ? noErr : paramErr;
        if (s == kAudioDevicePropertyDeviceIsAlive) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 1) ? noErr : paramErr;
        if (s == kAudioDevicePropertyDeviceIsRunning) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, g.deviceRunning.load() ? 1 : 0) ? noErr : paramErr;
        if (s == kAudioDevicePropertyDeviceCanBeDefaultDevice) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
        if (s == kAudioDevicePropertyDeviceCanBeDefaultSystemDevice) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
        if (s == kAudioDevicePropertyLatency) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
        if (s == kAudioDevicePropertySafetyOffset) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 512) ? noErr : paramErr;
        if (s == kAudioDevicePropertyIsHidden) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
        if (s == kAudioDevicePropertyNominalSampleRate) return WriteScalar<Float64>(outData, inDataSize, outDataSize, 48000.0) ? noErr : paramErr;
        if (s == kAudioDevicePropertyAvailableNominalSampleRates) { AudioValueRange r{48000.0, 48000.0}; return WriteArray(outData, inDataSize, outDataSize, &r, sizeof(r)) ? noErr : paramErr; }
        if (s == kAudioDevicePropertyActualSampleRate) return WriteScalar<Float64>(outData, inDataSize, outDataSize, 48000.0) ? noErr : paramErr;
        if (s == kAudioDevicePropertyZeroTimeStampPeriod) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 16384) ? noErr : paramErr;
        if (s == kAudioDevicePropertyClockAlgorithm) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, (UInt32)kAudioDeviceClockAlgorithmSimpleIIR) ? noErr : paramErr;
        if (s == kAudioDevicePropertyClockIsStable) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 1) ? noErr : paramErr;
        if (s == kAudioDevicePropertyStreams) {
            if (a->mScope == kAudioObjectPropertyScopeInput || !kPublishVirtualStream) { *outDataSize = 0; return noErr; }
            AudioObjectID v = kStreamID; return WriteArray(outData, inDataSize, outDataSize, &v, 4) ? noErr : paramErr;
        }
        if (s == kAudioDevicePropertyRelatedDevices || s == kAudioObjectPropertyControlList) { *outDataSize = 0; return noErr; }
        if (s == kAudioDevicePropertyPreferredChannelsForStereo) { UInt32 v[2] = {1, 2}; return WriteArray(outData, inDataSize, outDataSize, v, sizeof(v)) ? noErr : paramErr; }
        if (s == kAudioDevicePropertyPreferredChannelLayout) {
            AudioChannelLayout layout{};
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
            layout.mChannelBitmap = 0;
            layout.mNumberChannelDescriptions = 0;
            return WriteArray(outData, inDataSize, outDataSize, &layout, (UInt32)sizeof(layout)) ? noErr : paramErr;
        }
        if (s == kAudioDevicePropertyConfigurationApplication) return WriteCFString(outData, inDataSize, outDataSize, "com.apple.audio.AudioMIDISetup") ? noErr : paramErr;
        if (s == kAudioDevicePropertyClockDevice) return WriteCFString(outData, inDataSize, outDataSize, kDeviceUIDStr) ? noErr : paramErr;
        if (s == kAudioDevicePropertyBufferFrameSize) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 512) ? noErr : paramErr;
        if (s == kAudioDevicePropertyBufferFrameSizeRange) { AudioValueRange r{64.0, 4096.0}; return WriteArray(outData, inDataSize, outDataSize, &r, sizeof(r)) ? noErr : paramErr; }
        if (s == kAudioDevicePropertyPlugIn) return WriteScalar<AudioObjectID>(outData, inDataSize, outDataSize, kAudioObjectPlugInObject) ? noErr : paramErr;
        if (s == kAudioDevicePropertyDeviceHasChanged || s == kAudioDevicePropertyIOStoppedAbnormally || s == kAudioDevicePropertyHogMode)
            return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
        if (s == kAudioDevicePropertyDeviceIsRunningSomewhere) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, g.deviceRunning.load() ? 1 : 0) ? noErr : paramErr;
        if (s == kAudioDevicePropertyStreamConfiguration) {
            if (inDataSize < (UInt32)offsetof(AudioBufferList, mBuffers)) return paramErr;
            AudioBufferList* abl = (AudioBufferList*)outData;
            if ((a->mScope == kAudioObjectPropertyScopeOutput || a->mScope == kAudioObjectPropertyScopeGlobal) && kPublishVirtualStream) {
                if (inDataSize < (UInt32)(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer))) return paramErr;
                abl->mNumberBuffers = 1;
                abl->mBuffers[0].mNumberChannels = 2;
                abl->mBuffers[0].mDataByteSize = 0;
                abl->mBuffers[0].mData = nullptr;
                *outDataSize = (UInt32)(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer));
            } else {
                abl->mNumberBuffers = 0;
                *outDataSize = (UInt32)offsetof(AudioBufferList, mBuffers);
            }
            return noErr;
        }
        return kXYNotSupported;
    }

    if (obj == kStreamID) {
        if (s == kAudioStreamPropertyIsActive) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, g.deviceRunning.load() ? 1 : 0) ? noErr : paramErr;
        if (s == kAudioStreamPropertyDirection) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr; // 0 = output
        if (s == kAudioStreamPropertyTerminalType) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, kAudioStreamTerminalTypeSpeaker) ? noErr : paramErr;
        if (s == kAudioStreamPropertyStartingChannel) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 1) ? noErr : paramErr;
        if (s == kAudioStreamPropertyLatency) return WriteScalar<UInt32>(outData, inDataSize, outDataSize, 0) ? noErr : paramErr;
        if (s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyPhysicalFormat) {
            auto asbd = MakeASBD();
            return WriteArray(outData, inDataSize, outDataSize, &asbd, (UInt32)sizeof(asbd)) ? noErr : paramErr;
        }
        if (s == kAudioStreamPropertyAvailableVirtualFormats || s == kAudioStreamPropertyAvailablePhysicalFormats) {
            AudioStreamRangedDescription r{};
            r.mFormat = MakeASBD();
            r.mSampleRateRange.mMinimum = 48000.0;
            r.mSampleRateRange.mMaximum = 48000.0;
            return WriteArray(outData, inDataSize, outDataSize, &r, (UInt32)sizeof(r)) ? noErr : paramErr;
        }
        return kXYNotSupported;
    }
    return kXYNotSupported;
}

static OSStatus SetData(AudioServerPlugInDriverRef, AudioObjectID obj, pid_t, const AudioObjectPropertyAddress* a,
                        UInt32, const void*, UInt32 inDataSize, const void* inData) {
    LogPropQuery("Set", obj, a);
    if (!ObjectKnown(obj)) return kXYBadObject;
    AudioObjectPropertySelector s = a->mSelector;
    if (obj == kBoxID && s == kAudioBoxPropertyAcquired) {
        if (inDataSize < sizeof(uint32_t) || !inData) return paramErr;
        uint32_t v; memcpy(&v, inData, sizeof(v));
        g.boxAcquired.store(v != 0);
        XYLog("[box] Acquired set -> %u", (unsigned)v);
        return noErr;
    }
    if (obj != kDeviceID) return kXYNotSupported;
    if (s == kXYMode) {
        if (!inData) return paramErr;
        int64_t v = 0;
        if (inDataSize == (UInt32)sizeof(CFTypeRef)) {
            CFTypeRef o = *(CFTypeRef*)inData;
            if (!o || CFGetTypeID(o) != CFNumberGetTypeID()) return paramErr;
            if (!CFNumberGetValue((CFNumberRef)o, kCFNumberSInt64Type, &v)) return paramErr;
        } else if (inDataSize >= sizeof(int32_t)) {
            int32_t rv; memcpy(&rv, inData, sizeof(rv)); v = rv;
        } else return paramErr;
        int32_t iv = (int32_t)v;
        if (iv < -1) iv = -1; if (iv > 3) iv = 3;
        g.mode.store(iv);
        {
            // Mode change applies the factory preset (or passthrough for -1).
            // A following xyPr write overrides with user params (client order:
            // xyMo first, then xyPr) — see design doc section 5.
            xyaudio::Params fp = (iv >= 0) ? xyaudio::factoryPreset[iv] : xyaudio::Params();
            {
                std::lock_guard<std::mutex> lk(g.mutex);
                g.params = fp;
                if (g.lastParamsData) { CFRelease(g.lastParamsData); g.lastParamsData = nullptr; }
            }
            g.engine.SetParams(fp);
        }
        XYLog("[prop] xyMo set -> %d (factory preset applied)", (int)iv);
        return noErr;
    }
    if (s == kXYEnable) {
        if (!inData) return paramErr;
        int64_t v = 0;
        if (inDataSize == (UInt32)sizeof(CFTypeRef)) {
            CFTypeRef o = *(CFTypeRef*)inData;
            if (!o || CFGetTypeID(o) != CFNumberGetTypeID()) return paramErr;
            if (!CFNumberGetValue((CFNumberRef)o, kCFNumberSInt64Type, &v)) return paramErr;
        } else if (inDataSize >= sizeof(uint32_t)) {
            uint32_t rv; memcpy(&rv, inData, sizeof(rv)); v = rv;
        } else return paramErr;
        g.enabled.store(v ? 1 : 0);
        XYLog("[prop] xyEn set -> %lld", (long long)v);
        if (g.tapActive) SetStatus(v ? "processing" : "tap-passthrough", "tap IO running (engine)");
        return noErr;
    }
    if (s == kXYParams) {
        if (!inData || inDataSize == 0) return paramErr;
        CFDictionaryRef dict = nullptr;
        CFDataRef storeData = nullptr;
        if (inDataSize == (UInt32)sizeof(CFTypeRef)) {
            CFTypeRef objRef = *(CFTypeRef*)inData;
            if (!objRef) return paramErr;
            dict = UnwrapParamsDict(objRef, 0);
            if (dict && CFGetTypeID(objRef) == CFDataGetTypeID()) { storeData = (CFDataRef)objRef; CFRetain(storeData); }
        } else {
            CFDataRef tmp = CFDataCreate(kCFAllocatorDefault, (const UInt8*)inData, inDataSize);
            if (tmp) {
                dict = UnwrapParamsDict(tmp, 0);
                storeData = tmp; // owned
            }
        }
        if (!dict) {
            XYLog("[prop] xyPrm set: could not parse plist dict (inDataSize=%u)", (unsigned)inDataSize);
            if (storeData) CFRelease(storeData);
            return paramErr;
        }
        xyaudio::Params p;
        ParseParams(dict, p);
        {
            std::lock_guard<std::mutex> lk(g.mutex);
            g.params = p;
            if (storeData) {
                if (g.lastParamsData) CFRelease(g.lastParamsData);
                g.lastParamsData = storeData;
                storeData = nullptr;
            } else {
                CFErrorRef err = nullptr;
                CFDataRef ser = CFPropertyListCreateData(kCFAllocatorDefault, dict, kCFPropertyListBinaryFormat_v1_0, 0, &err);
                if (err) CFRelease(err);
                if (g.lastParamsData) CFRelease(g.lastParamsData);
                g.lastParamsData = ser;
            }
        }
        g.engine.SetParams(p);
        XYLog("[prop] xyPr set: masterIn=%.2f masterOut=%.2f bassOn=%d eq0=%.2f (params stored)", p.masterInDb, p.masterOutDb, (int)p.bassOn, (double)p.eqBands[0]);
        CFRelease(dict);
        if (storeData) CFRelease(storeData);
        return noErr;
    }
    if (s == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize < sizeof(Float64) || !inData) return paramErr;
        Float64 r; memcpy(&r, inData, sizeof(r));
        return r == 48000.0 ? noErr : kXYNotSupported;
    }
    return kXYNotSupported;
}

// ---------- IO for the virtual control stream (silence sink) ----------
static OSStatus StartIO(AudioServerPlugInDriverRef, AudioObjectID dev, UInt32) {
    if (dev != kDeviceID) return kXYBadObject;
    g.ioStartHostTicks.store(mach_absolute_time());
    g.clockSeed.fetch_add(1);
    g.deviceRunning.store(true);
    XYLog("[io] control device StartIO");
    return noErr;
}
static OSStatus StopIO(AudioServerPlugInDriverRef, AudioObjectID dev, UInt32) {
    if (dev != kDeviceID) return kXYBadObject;
    g.deviceRunning.store(false);
    XYLog("[io] control device StopIO");
    return noErr;
}
static OSStatus GetZeroTS(AudioServerPlugInDriverRef, AudioObjectID dev, UInt32, Float64* outSample, UInt64* outHost, UInt64* outSeed) {
    if (dev != kDeviceID) return kXYBadObject;
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    uint64_t now = mach_absolute_time();
    uint64_t start = g.ioStartHostTicks.load();
    if (start == 0) { g.ioStartHostTicks.store(now); start = now; }
    double elapsedSec = (double)(now - start) * (double)tb.numer / (double)tb.denom / 1e9;
    *outSample = elapsedSec * 48000.0;
    *outHost = now;
    *outSeed = g.clockSeed.load();
    return noErr;
}
static OSStatus WillDo(AudioServerPlugInDriverRef, AudioObjectID dev, UInt32, UInt32 op, Boolean* willDo, Boolean* inPlace) {
    if (dev != kDeviceID) return kXYBadObject;
    *willDo = false; *inPlace = true;
    if (op == kAudioServerPlugInIOOperationWriteMix) { *willDo = true; *inPlace = true; }
    return noErr;
}
static OSStatus BeginOp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*) { return noErr; }
static OSStatus EndOp(AudioServerPlugInDriverRef, AudioObjectID, UInt32, UInt32, UInt32, const AudioServerPlugInIOCycleInfo*) { return noErr; }
static OSStatus DoOp(AudioServerPlugInDriverRef, AudioObjectID dev, AudioObjectID stream, UInt32, UInt32 op, UInt32, const AudioServerPlugInIOCycleInfo*, void*, void*) {
    if (dev != kDeviceID || stream != kStreamID) return kXYBadObject;
    (void)op; // silence sink: discard mixed output
    return noErr;
}

// ---------- driver lifecycle ----------
static OSStatus DriverInitialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver;
    g.host = inHost;
    if (!g.log) g.log = os_log_create("local.xingyao.hal-speaker", "plugin");
    XYLog("[init] Initialize called host=%p pid=%d", (void*)inHost, (int)getpid());
    bool firOk = g.engine.Load("/Users/Shared/gpu/ctl/xy-fir.bin");
    XYLog("[init] FIR load %s (missing file => firOn bypassed inside engine)", firOk ? "ok" : "FAILED");
    g.engine.SetParams(xyaudio::Params());
    // Never block host init on tap creation (probe S1): detached thread only.
    std::thread([] { TapThreadMain(); }).detach();
    XYLog("[init] tap probe thread spawned (detached); init returning immediately");
    return noErr;
}
static OSStatus DriverCreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef, const AudioServerPlugInClientInfo*, AudioObjectID*) {
    return kXYNotSupported;
}
static OSStatus DriverDestroyDevice(AudioServerPlugInDriverRef, AudioObjectID dev) {
    return dev == kDeviceID ? noErr : kXYBadObject;
}
static OSStatus DriverAddClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo* info) {
    if (info) XYLog("[client] add clientID=%u pid=%d bundle=%s", (unsigned)info->mClientID, (int)info->mProcessID,
                    info->mBundleID ? CFStringGetCStringPtr(info->mBundleID, kCFStringEncodingUTF8) : "(null)");
    return noErr;
}
static OSStatus DriverRemoveClient(AudioServerPlugInDriverRef, AudioObjectID, const AudioServerPlugInClientInfo* info) {
    if (info) XYLog("[client] remove clientID=%u pid=%d", (unsigned)info->mClientID, (int)info->mProcessID);
    return noErr;
}
static OSStatus DriverPerformCfg(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void*) { return noErr; }
static OSStatus DriverAbortCfg(AudioServerPlugInDriverRef, AudioObjectID, UInt64, void*) { return noErr; }

// ---------- COM plumbing ----------
// Empirically (Tahoe 26.7.6, Core-Audio-Driver-Service get_asp_interface):
// CFPlugInInstanceCreate returns the factory result verbatim, and the host
// then dereferences its first word as the interface pointer and calls
// QueryInterface at offset +8. Our iface's first word (_reserved) must
// therefore point at the iface struct itself, not NULL (NULL crashed the
// helper process at 0x8 on first load; see SPIKE.md). We also answer the
// CFPlugIn interface ID (F8BB1C28-...) with an embedded CFPlugIn interface
// struct and the real IUnknown UUID (00000000-...-C000-...-46).
struct CFPlugInIface {
    void* _reserved;
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(void*, REFIID, LPVOID*);
    ULONG (STDMETHODCALLTYPE *AddRef)(void*);
    ULONG (STDMETHODCALLTYPE *Release)(void*);
    Boolean (STDMETHODCALLTYPE *Unload)(void*);
};
struct Instance {
    AudioServerPlugInDriverInterface iface;
    CFPlugInIface pluginIface;
    CFIndex refCount;
};
static Instance gInstance;
static bool gInstanceInited = false;

static Boolean STDMETHODCALLTYPE XYUnload(void*) { return true; }

static HRESULT STDMETHODCALLTYPE XYQueryInterface(void*, REFIID uuid, LPVOID* out) {
    if (!out) return (HRESULT)(-2147467261LL); // E_INVALIDARG
    // REFIID on macOS is CFUUIDBytes passed by value.
    CFUUIDRef uuidRef = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, uuid);
    CFUUIDRef unknownUUID = CFUUIDGetConstantUUIDWithBytes(NULL, 0,0,0,0, 0,0,0,0, 0xC0,0,0,0, 0,0,0,0x46);
    CFUUIDRef cfPlugInUUID = CFUUIDGetConstantUUIDWithBytes(NULL,
        0xF8,0xBB,0x1C,0x28, 0xBA,0xE8, 0x11,0xD6, 0x9C,0x31, 0x00,0x03,0x93,0x15,0xCD,0x46);
    bool isDriver  = uuidRef && CFEqual((CFTypeRef)uuidRef, (CFTypeRef)kAudioServerPlugInDriverInterfaceUUID);
    bool isUnknown = uuidRef && CFEqual((CFTypeRef)uuidRef, (CFTypeRef)unknownUUID);
    bool isPlugIn  = uuidRef && CFEqual((CFTypeRef)uuidRef, (CFTypeRef)cfPlugInUUID);
    if (uuidRef) CFRelease(uuidRef);
    if (isDriver || isUnknown) {
        *out = (void*)&gInstance.iface;
        ++gInstance.refCount;
        return 0; // S_OK
    }
    if (isPlugIn) {
        *out = (void*)&gInstance.pluginIface;
        ++gInstance.refCount;
        return 0; // S_OK
    }
    *out = nullptr;
    return (HRESULT)(-2147467262LL); // E_NOINTERFACE
}
static ULONG STDMETHODCALLTYPE XYAddRef(void*) { return (ULONG)(++gInstance.refCount); }
static ULONG STDMETHODCALLTYPE XYRelease(void*) {
    CFIndex r = --gInstance.refCount;
    return (ULONG)(r < 0 ? 0 : r);
}

extern "C" __attribute__((visibility("default")))
void* XingyaoAudioFactory(CFAllocatorRef /*allocator*/, CFUUIDRef /*typeID*/) {
    if (!g.log) g.log = os_log_create("local.xingyao.hal-speaker", "plugin");
    if (!gInstanceInited) {
        memset(&gInstance, 0, sizeof(gInstance));
        gInstance.refCount = 0;
        auto* iface = &gInstance.iface;
        iface->_reserved = (void*)&gInstance.iface; // host dereferences first word as iface ptr (see above)
        gInstance.pluginIface._reserved = (void*)&gInstance.iface;
        gInstance.pluginIface.QueryInterface = XYQueryInterface;
        gInstance.pluginIface.AddRef = XYAddRef;
        gInstance.pluginIface.Release = XYRelease;
        gInstance.pluginIface.Unload = XYUnload;
        iface->QueryInterface = XYQueryInterface;
        iface->AddRef = XYAddRef;
        iface->Release = XYRelease;
        iface->Initialize = DriverInitialize;
        iface->CreateDevice = DriverCreateDevice;
        iface->DestroyDevice = DriverDestroyDevice;
        iface->AddDeviceClient = DriverAddClient;
        iface->RemoveDeviceClient = DriverRemoveClient;
        iface->PerformDeviceConfigurationChange = DriverPerformCfg;
        iface->AbortDeviceConfigurationChange = DriverAbortCfg;
        iface->HasProperty = HasProp;
        iface->IsPropertySettable = IsSettable;
        iface->GetPropertyDataSize = GetSize;
        iface->GetPropertyData = GetData;
        iface->SetPropertyData = SetData;
        iface->StartIO = StartIO;
        iface->StopIO = StopIO;
        iface->GetZeroTimeStamp = GetZeroTS;
        iface->WillDoIOOperation = WillDo;
        iface->BeginIOOperation = BeginOp;
        iface->DoIOOperation = DoOp;
        iface->EndIOOperation = EndOp;
        gInstanceInited = true;
    }
    ++gInstance.refCount;
    return (void*)&gInstance.iface;
}
