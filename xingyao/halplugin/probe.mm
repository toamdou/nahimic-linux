// Tiny client probe for the Xingyao Audio Control device.
// Usage: probe [status|settest]   (default: status)
//  status  : enumerate devices, find control device, read xyMo/xyEn/xySts
//  settest : additionally set xyMo=0, xyPrm(minimal plist), xyEn=1, read back,
//            then restore xyEn=0. All steps print OSStatus and values.

#import <Foundation/Foundation.h>
#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioHardwareBase.h>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#define XY_FOURCC(c1,c2,c3,c4) ((AudioObjectPropertySelector)(((UInt32)(c1)<<24)|((UInt32)(c2)<<16)|((UInt32)(c3)<<8)|(UInt32)(c4)))
static const AudioObjectPropertySelector kXYMode   = XY_FOURCC('x','y','M','o');
static const AudioObjectPropertySelector kXYParams = XY_FOURCC('x','y','P','r'); // 'xyPrm' truncated to 4 bytes (see plug-in)
static const AudioObjectPropertySelector kXYStatus = XY_FOURCC('x','y','S','t'); // 'xySts' truncated to 4 bytes (see plug-in)
static const AudioObjectPropertySelector kXYEnable = XY_FOURCC('x','y','E','n');
static const char* kControlUID = "local.xingyao.hal-speaker.control";

static AudioObjectPropertyAddress Addr(AudioObjectPropertySelector s) {
    return AudioObjectPropertyAddress{s, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
}
// Tahoe 26.7.6: string properties return raw UTF-8 bytes + NUL (size query
// first), NOT a CFStringRef slot; the slot pattern crashes (observed/exit 134
// by the parallel scripts agent). Decode bytes manually; slot fallback only
// when the byte form is not a sane printable string and size==8.
static bool ValidPrintableUTF8(const unsigned char* p, size_t n) {
    size_t i = 0;
    if (n == 0) return false;
    while (i < n) {
        unsigned char c = p[i];
        if (c < 0x80) { if (c < 0x20 || c == 0x7f) return false; i += 1; }
        else if (c >= 0xc2 && c <= 0xdf) { if (i + 1 >= n || (p[i+1] & 0xc0) != 0x80) return false; i += 2; }
        else if (c >= 0xe0 && c <= 0xef) { if (i + 2 >= n || (p[i+1] & 0xc0) != 0x80 || (p[i+2] & 0xc0) != 0x80) return false; i += 3; }
        else if (c >= 0xf0 && c <= 0xf4) { if (i + 3 >= n || (p[i+1] & 0xc0) != 0x80 || (p[i+2] & 0xc0) != 0x80 || (p[i+3] & 0xc0) != 0x80) return false; i += 4; }
        else return false;
    }
    return true;
}
// Tahoe string props: raw UTF-8 bytes+NUL normally; slot fallback if the
// byte form is invalid UTF-8 and the buffer tail beyond 8 bytes is all zero.
static bool ReadString(AudioObjectID obj, AudioObjectPropertySelector sel, std::string& out) {
    auto a = Addr(sel);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(obj, &a, 0, nullptr, &size) != noErr || size == 0 || size > 65536) return false;
    std::vector<unsigned char> buf(size);
    UInt32 got = size;
    if (AudioObjectGetPropertyData(obj, &a, 0, nullptr, &got, buf.data()) != noErr) return false;
    buf.resize(got);
    std::vector<unsigned char> trimmed = buf;
    while (!trimmed.empty() && trimmed.back() == 0) trimmed.pop_back();
    if (ValidPrintableUTF8(trimmed.data(), trimmed.size())) {
        out.assign((const char*)trimmed.data(), trimmed.size());
        return !out.empty();
    }
    if (got >= sizeof(CFStringRef)) {
        bool tailZero = true;
        for (size_t i = sizeof(CFStringRef); i < buf.size(); ++i) if (buf[i] != 0) { tailZero = false; break; }
        if (tailZero) {
            CFStringRef s = nullptr; memcpy(&s, buf.data(), sizeof(s));
            if (s && CFGetTypeID(s) == CFStringGetTypeID()) {
                char tmp[1024];
                if (CFStringGetCString(s, tmp, sizeof(tmp), kCFStringEncodingUTF8)) { out = tmp; return !out.empty(); }
            }
        }
    }
    return false;
}
static CFDataRef ReadCFDataProp(AudioObjectID dev, AudioObjectPropertySelector sel, OSStatus& errOut) {
    auto a = Addr(sel);
    UInt32 sz = 0;
    errOut = AudioObjectGetPropertyDataSize(dev, &a, 0, nullptr, &sz);
    printf("  GetPropertyDataSize sel='%.4s' -> err=%d size=%u\n", (const char*)&sel, (int)errOut, (unsigned)sz);
    if (errOut) return nullptr;
    if (sz == sizeof(CFTypeRef)) {
        CFTypeRef obj = nullptr; UInt32 sz2 = sizeof(obj);
        errOut = AudioObjectGetPropertyData(dev, &a, 0, nullptr, &sz2, &obj);
        printf("  GetPropertyData(sel='%.4s', CFTypeRef slot) -> err=%d outSize=%u obj=%p type=%lu\n",
               (const char*)&sel, (int)errOut, (unsigned)sz2, obj, obj ? (unsigned long)CFGetTypeID(obj) : 0);
        if (errOut || !obj) return nullptr;
        if (CFGetTypeID(obj) == CFDataGetTypeID()) return (CFDataRef)obj;
        // Unexpected object type: serialize it and print description
        printf("  (unexpected non-CFData object: type=%lu)\n", (unsigned long)CFGetTypeID(obj));
        CFRelease(obj);
        return nullptr;
    }
    // Raw bytes path
    std::vector<unsigned char> buf(sz);
    UInt32 sz2 = sz;
    errOut = AudioObjectGetPropertyData(dev, &a, 0, nullptr, &sz2, buf.data());
    printf("  GetPropertyData(sel='%.4s', raw %u bytes) -> err=%d outSize=%u\n", (const char*)&sel, (unsigned)sz, (int)errOut, (unsigned)sz2);
    if (errOut) return nullptr;
    buf.resize(sz2);
    return CFDataCreate(kCFAllocatorDefault, buf.data(), buf.size());
}
static void PrintStatusPlist(CFDataRef data) {
    if (!data) { printf("  xySts: (no data)\n"); return; }
    CFErrorRef err = nullptr;
    CFPropertyListRef pl = CFPropertyListCreateWithData(kCFAllocatorDefault, data, kCFPropertyListBinaryFormat_v1_0, 0, &err);
    if (err) { printf("  xySts plist parse error\n"); CFRelease(err); return; }
    if (!pl) { printf("  xySts: (null plist)\n"); return; }
    if (CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
        CFDictionaryRef d = (CFDictionaryRef)pl;
        printf("  xySts dict:\n");
        // Print via description for completeness
        CFStringRef desc = CFCopyDescription(d);
        char buf[4096];
        if (CFStringGetCString(desc, buf, sizeof(buf), kCFStringEncodingUTF8)) printf("%s\n", buf);
        CFRelease(desc);
        const char* want[] = {"route","reason","frames","sampleRate","version","mode","enabled","tapFormat","lastError"};
        for (auto kname : want) {
            CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, kname, kCFStringEncodingUTF8);
            const void* v = CFDictionaryGetValue(d, k);
            if (k) CFRelease(k);
            if (!v) { printf("    %-12s (missing)\n", kname); continue; }
            if (CFGetTypeID(v) == CFStringGetTypeID()) {
                char b2[512]; CFStringGetCString((CFStringRef)v, b2, sizeof(b2), kCFStringEncodingUTF8);
                printf("    %-12s = %s\n", kname, b2);
            } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
                double dv = 0; long long iv = 0;
                CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &dv);
                CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &iv);
                printf("    %-12s = %lld (double %.1f)\n", kname, iv, dv);
            } else {
                printf("    %-12s = <type %lu>\n", kname, (unsigned long)CFGetTypeID(v));
            }
        }
    } else {
        printf("  xySts: plist root is not a dictionary (type %lu)\n", (unsigned long)CFGetTypeID(pl));
        CFStringRef desc = CFCopyDescription(pl);
        char buf[2048];
        if (desc && CFStringGetCString(desc, buf, sizeof(buf), kCFStringEncodingUTF8)) printf("%s\n", buf);
        if (desc) CFRelease(desc);
    }
    CFRelease(pl);
}
// Custom props are CFPropertyList-typed: values travel as CFObjects in a slot.
static OSStatus GetIntProp(AudioObjectID dev, AudioObjectPropertySelector sel, int32_t& out) {
    auto a = Addr(sel);
    UInt32 qsz = 0;
    OSStatus e = AudioObjectGetPropertyDataSize(dev, &a, 0, nullptr, &qsz);
    if (e) return e;
    if (qsz == sizeof(CFTypeRef)) {
        CFTypeRef o = nullptr; UInt32 sz = sizeof(o);
        e = AudioObjectGetPropertyData(dev, &a, 0, nullptr, &sz, &o);
        if (e || !o) return e ? e : paramErr;
        int64_t v = 0;
        bool ok = CFGetTypeID(o) == CFNumberGetTypeID() && CFNumberGetValue((CFNumberRef)o, kCFNumberSInt64Type, &v);
        CFRelease(o);
        if (!ok) return paramErr;
        out = (int32_t)v;
        return noErr;
    }
    UInt32 sz = sizeof(out);
    return AudioObjectGetPropertyData(dev, &a, 0, nullptr, &sz, &out);
}
static OSStatus SetIntProp(AudioObjectID dev, AudioObjectPropertySelector sel, int32_t v) {
    auto a = Addr(sel);
    int64_t vv = v;
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &vv);
    CFTypeRef slot = n;
    OSStatus e = AudioObjectSetPropertyData(dev, &a, 0, nullptr, (UInt32)sizeof(slot), &slot);
    if (n) CFRelease(n);
    return e;
}

int main(int argc, char** argv) {
    @autoreleasepool {
        std::string mode = argc > 1 ? argv[1] : "status";
        auto sysAddr = Addr(kAudioHardwarePropertyDevices);
        UInt32 size = 0;
        OSStatus e = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &sysAddr, 0, nullptr, &size);
        printf("enumerate devices: GetSize err=%d size=%u\n", (int)e, (unsigned)size);
        if (e || size < sizeof(AudioObjectID)) { printf("cannot enumerate\n"); return 1; }
        std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
        UInt32 sz2 = size;
        e = AudioObjectGetPropertyData(kAudioObjectSystemObject, &sysAddr, 0, nullptr, &sz2, ids.data());
        printf("enumerate devices: GetData err=%d count=%zu\n", (int)e, ids.size());
        AudioObjectID control = 0;
        for (auto did : ids) {
            std::string name, uid;
            ReadString(did, kAudioObjectPropertyName, name);
            ReadString(did, kAudioDevicePropertyDeviceUID, uid);
            printf("  device id=%u name='%s' uid='%s'\n", (unsigned)did, name.c_str(), uid.c_str());
            if (uid == kControlUID || name == "Xingyao Audio Control") control = did;
        }
        if (!control) { printf("RESULT: control device NOT found\n"); return 2; }
        printf("RESULT: control device id=%u FOUND\n", (unsigned)control);

        int32_t modeVal = -999; uint32_t enVal = 999;
        // xyEn is UInt32; read via int32 slot (same width)
        int32_t en32 = -999;
        e = GetIntProp(control, kXYMode, modeVal);
        printf("xyMo get err=%d value=%d\n", (int)e, (int)modeVal);
        e = GetIntProp(control, kXYEnable, en32);
        printf("xyEn get err=%d value=%d\n", (int)e, (int)en32);

        OSStatus se;
        CFDataRef sts = ReadCFDataProp(control, kXYStatus, se);
        printf("xySts read err=%d\n", (int)se);
        PrintStatusPlist(sts);
        if (sts) CFRelease(sts);

        if (mode == "settest") {
            printf("-- settest --\n");
            e = SetIntProp(control, kXYMode, 0);
            printf("xyMo set 0 -> err=%d\n", (int)e);
            e = GetIntProp(control, kXYMode, modeVal);
            printf("xyMo getback err=%d value=%d\n", (int)e, (int)modeVal);

            // minimal xyPrm: binary plist dict
            CFMutableDictionaryRef d = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            auto setNum = [&](const char* k, double v) {
                CFStringRef kk = CFStringCreateWithCString(kCFAllocatorDefault, k, kCFStringEncodingUTF8);
                CFNumberRef vv = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &v);
                CFDictionarySetValue(d, kk, vv); CFRelease(kk); CFRelease(vv);
            };
            auto setBool = [&](const char* k, bool v) {
                CFStringRef kk = CFStringCreateWithCString(kCFAllocatorDefault, k, kCFStringEncodingUTF8);
                CFDictionarySetValue(d, kk, v ? kCFBooleanTrue : kCFBooleanFalse); CFRelease(kk);
            };
            setNum("version", 1); setNum("masterInDb", 0); setNum("masterOutDb", 0);
            setBool("bassOn", true); setNum("bassGainDb", 3);
            setNum("unknownKeyShouldBeIgnored", 42);
            CFMutableArrayRef bands = CFArrayCreateMutable(kCFAllocatorDefault, 10, &kCFTypeArrayCallBacks);
            for (int i = 0; i < 10; ++i) { double v = i * 0.5; CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &v); CFArrayAppendValue(bands, n); CFRelease(n); }
            { CFStringRef k = CFStringCreateWithCString(kCFAllocatorDefault, "eqBands", kCFStringEncodingUTF8); CFDictionarySetValue(d, k, bands); CFRelease(k); CFRelease(bands); }
            CFErrorRef perr = nullptr;
            CFDataRef pdata = CFPropertyListCreateData(kCFAllocatorDefault, d, kCFPropertyListBinaryFormat_v1_0, 0, &perr);
            if (perr) CFRelease(perr);
            CFRelease(d);
            printf("xyPrm built binary plist %zu bytes\n", pdata ? (size_t)CFDataGetLength(pdata) : 0);
            if (pdata) {
                // CFData in a CFTypeRef slot (CFPropertyList-typed prop).
                auto a = Addr(kXYParams);
                CFTypeRef slot = pdata;
                e = AudioObjectSetPropertyData(control, &a, 0, nullptr, (UInt32)sizeof(slot), &slot);
                printf("xyPrm set (CFData slot, %zu bytes) err=%d\n", (size_t)CFDataGetLength(pdata), (int)e);
                CFRelease(pdata);
            }
            e = SetIntProp(control, kXYEnable, 1);
            printf("xyEn set 1 -> err=%d\n", (int)e);
            e = GetIntProp(control, kXYEnable, en32);
            printf("xyEn getback err=%d value=%d\n", (int)e, (int)en32);

            sts = ReadCFDataProp(control, kXYStatus, se);
            printf("xySts after settest err=%d\n", (int)se);
            PrintStatusPlist(sts);
            if (sts) CFRelease(sts);

            e = SetIntProp(control, kXYEnable, 0);
            printf("xyEn restore 0 -> err=%d\n", (int)e);
        }
        return 0;
    }
}
