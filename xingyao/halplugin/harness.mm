// Local COM plumbing test: dlopen bundle, call factory, QueryInterface.
// Does NOT call Initialize (avoids tap thread side effects).
#import <Foundation/Foundation.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <dlfcn.h>
#include <cstdio>

typedef void* (*FactoryFn)(CFAllocatorRef, CFUUIDRef);

int main(int argc, char** argv) {
    const char* path = argc > 1 ? argv[1] : "build/XingyaoAudio.driver/Contents/MacOS/XingyaoAudio";
    printf("dlopen %s\n", path);
    void* h = dlopen(path, RTLD_NOW);
    if (!h) { printf("dlopen failed: %s\n", dlerror()); return 1; }
    printf("dlopen ok %p\n", h);
    FactoryFn fac = (FactoryFn)dlsym(h, "XingyaoAudioFactory");
    printf("factory sym %p err=%s\n", (void*)fac, dlerror() ? dlerror() : "(none)");
    if (!fac) return 1;
    CFUUIDRef typeUUID = CFUUIDCreateFromString(kCFAllocatorDefault, CFSTR("443ABAB8-E7B3-491A-B985-BEB9187030DB"));
    printf("calling factory...\n"); fflush(stdout);
    void* inst = fac(kCFAllocatorDefault, typeUUID);
    printf("factory returned %p\n", inst); fflush(stdout);
    if (!inst) return 1;
    auto* iface = (AudioServerPlugInDriverInterface*)inst;
    printf("iface fields: reserved=%p QueryInterface=%p AddRef=%p Release=%p Initialize=%p\n",
           iface->_reserved, (void*)iface->QueryInterface, (void*)iface->AddRef, (void*)iface->Release, (void*)iface->Initialize);
    CFUUIDBytes driverBytes = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    printf("driver UUID bytes: %02x %02x %02x %02x ...\n", driverBytes.byte0, driverBytes.byte1, driverBytes.byte2, driverBytes.byte3);
    void* out = nullptr;
    printf("calling QueryInterface(driverUUID)...\n"); fflush(stdout);
    HRESULT hr = iface->QueryInterface(inst, driverBytes, &out);
    printf("QueryInterface -> hr=%d (0x%08x) out=%p\n", (int)hr, (unsigned)hr, out);
    // IUnknown (all zero)
    CFUUIDBytes zero{}; memset(&zero, 0, sizeof(zero));
    out = nullptr;
    hr = iface->QueryInterface(inst, zero, &out);
    printf("QueryInterface(IUnknown) -> hr=%d out=%p\n", (int)hr, out);
    // bogus UUID
    CFUUIDBytes bogus{}; memset(&bogus, 0xAB, sizeof(bogus));
    out = nullptr;
    hr = iface->QueryInterface(inst, bogus, &out);
    printf("QueryInterface(bogus) -> hr=%d out=%p\n", (int)hr, out);
    printf("AddRef=%lu Release=%lu\n", (unsigned long)iface->AddRef(inst), (unsigned long)iface->Release(inst));
    printf("HARNESS DONE\n");
    return 0;
}
