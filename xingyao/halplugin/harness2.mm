// Replicate host get_asp_interface sequence via CFPlugIn APIs:
// CFPlugInCreate -> CFPlugInFindFactoriesForPlugInTypeInPlugIn ->
// CFPlugInInstanceCreate -> inspect returned struct fields.
#import <Foundation/Foundation.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugIn.h>
#include <CoreFoundation/CFBundle.h>
#include <cstdio>

int main(int argc, char** argv) {
    @autoreleasepool {
        const char* bundlePath = argc > 1 ? argv[1] : "build/XingyaoAudio.driver";
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault, (const UInt8*)bundlePath, strlen(bundlePath), true);
        printf("url=%p\n", (void*)url);
        CFPlugInRef plugin = CFPlugInCreate(kCFAllocatorDefault, url);
        printf("CFPlugInCreate -> %p\n", (void*)plugin); fflush(stdout);
        if (!plugin) return 1;
        CFUUIDRef typeUUID = CFUUIDCreateFromString(kCFAllocatorDefault, CFSTR("443ABAB8-E7B3-491A-B985-BEB9187030DB"));
        CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(typeUUID, plugin);
        printf("factories -> %p count=%ld\n", (void*)factories, factories ? CFArrayGetCount(factories) : -1);
        if (!factories || CFArrayGetCount(factories) == 0) { printf("NO FACTORIES\n"); return 2; }
        CFUUIDRef factoryUUID = (CFUUIDRef)CFArrayGetValueAtIndex(factories, 0);
        CFStringRef fs = CFUUIDCreateString(kCFAllocatorDefault, factoryUUID);
        char buf[128]; CFStringGetCString(fs, buf, sizeof(buf), kCFStringEncodingUTF8);
        printf("factory[0]=%s\n", buf);
        printf("calling CFPlugInInstanceCreate...\n"); fflush(stdout);
        void* inst = CFPlugInInstanceCreate(kCFAllocatorDefault, factoryUUID, typeUUID);
        printf("CFPlugInInstanceCreate -> %p\n", inst); fflush(stdout);
        if (!inst) return 3;
        void** fields = (void**)inst;
        printf("inst[0]=%p inst[1]=%p inst[2]=%p inst[3]=%p\n", fields[0], fields[1], fields[2], fields[3]);
        // Host does: iface = *(void**)inst; func = ((void**)iface)[1];  (QueryInterface at +8)
        void* iface = fields[0];
        printf("*(inst) = %p ; if non-null, iface[1] (QueryInterface slot) = %p\n", iface, iface ? ((void**)iface)[1] : nullptr);
        printf("DONE\n");
        return 0;
    }
}
