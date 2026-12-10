#import "FFMemory.h"
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <dlfcn.h>
#include <string.h>
#include <stdio.h>

@implementation FFMemory

+ (instancetype)shared {
    static FFMemory *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

// ============================================================
// BASE ADDRESSES
// ============================================================

+ (uint64_t)gameAssemblyBase {
    static uint64_t base = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        void *sym = dlsym(RTLD_DEFAULT, "il2cpp_init");
        if (sym && dladdr(sym, &info) && info.dli_fbase) {
            base = (uint64_t)info.dli_fbase;
        }
    });
    return base;
}

+ (uint64_t)unityFrameworkBase {
    static uint64_t base = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        void *sym = dlsym(RTLD_DEFAULT, "UnityGetAppDelegate");
        if (sym && dladdr(sym, &info) && info.dli_fbase) {
            base = (uint64_t)info.dli_fbase;
        }
    });
    return base;
}

+ (uint64_t)mainBinaryBase {
    static uint64_t base = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        void *sym = dlsym(RTLD_DEFAULT, "main");
        if (sym && dladdr(sym, &info) && info.dli_fbase) {
            base = (uint64_t)info.dli_fbase;
        }
    });
    return base;
}

// ============================================================
// READ PRIMITIVES (in-process memcpy — không cần mach_vm_read)
// ============================================================

+ (BOOL)read:(uint64_t)addr to:(void *)buf size:(size_t)size {
    if (addr == 0 || buf == 0 || size == 0) return NO;
    @try {
        memcpy(buf, (void *)addr, size);
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

+ (BOOL)readU64:(uint64_t)addr to:(uint64_t *)val {
    return [self read:addr to:val size:8];
}

+ (BOOL)readU32:(uint64_t)addr to:(uint32_t *)val {
    return [self read:addr to:val size:4];
}

+ (BOOL)readU16:(uint64_t)addr to:(uint16_t *)val {
    return [self read:addr to:val size:2];
}

+ (BOOL)readU8:(uint64_t)addr to:(uint8_t *)val {
    return [self read:addr to:val size:1];
}

+ (BOOL)readFloat:(uint64_t)addr to:(float *)val {
    return [self read:addr to:val size:4];
}

+ (BOOL)readDouble:(uint64_t)addr to:(double *)val {
    return [self read:addr to:val size:8];
}

+ (BOOL)readPtr:(uint64_t)addr to:(uint64_t *)val {
    return [self readU64:addr to:val];
}

// ============================================================
// STRING READERS
// ============================================================

+ (NSString *)readIL2CPPString:(uint64_t)addr {
    if (addr == 0) return nil;
    
    uint32_t len = 0;
    if (![self readU32:addr + 0x10 to:&len] || len == 0 || len > 4096) return nil;
    
    char *buf = (char *)malloc(len + 1);
    if (!buf) return nil;
    
    if (![self read:addr + 0x14 to:buf size:len]) {
        free(buf);
        return nil;
    }
    buf[len] = 0;
    
    NSString *str = [NSString stringWithUTF8String:buf];
    free(buf);
    return str;
}

+ (NSString *)readUnityString:(uint64_t)addr maxLen:(int)maxLen {
    if (addr == 0) return nil;
    
    // Unity String: length@0x10 (int32), chars@0x14 (UTF-16)
    int32_t len = 0;
    if (![self read:addr + 0x10 to:&len size:4] || len <= 0 || len > maxLen) return nil;
    
    unichar *buf = (unichar *)malloc((len + 1) * sizeof(unichar));
    if (!buf) return nil;
    
    if (![self read:addr + 0x14 to:buf size:len * 2]) {
        free(buf);
        return nil;
    }
    buf[len] = 0;
    
    NSString *str = [NSString stringWithCharacters:buf length:len];
    free(buf);
    return str;
}

// ============================================================
// WRITE PRIMITIVES
// ============================================================

+ (BOOL)write:(uint64_t)addr from:(const void *)buf size:(size_t)size {
    if (addr == 0 || buf == 0 || size == 0) return NO;
    @try {
        memcpy((void *)addr, buf, size);
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

+ (BOOL)writeU64:(uint64_t)addr val:(uint64_t)val {
    return [self write:addr from:&val size:8];
}

+ (BOOL)writeU32:(uint64_t)addr val:(uint32_t)val {
    return [self write:addr from:&val size:4];
}

+ (BOOL)writeFloat:(uint64_t)addr val:(float)val {
    return [self write:addr from:&val size:4];
}

// ============================================================
// POINTER CHAIN WALK
// ============================================================

+ (uint64_t)resolveChain:(uint64_t)base offsets:(const uint64_t *)offsets count:(int)count {
    uint64_t addr = base;
    for (int i = 0; i < count; i++) {
        if (addr == 0) return 0;
        uint64_t next = 0;
        if (![self readU64:addr + offsets[i] to:&next]) return 0;
        addr = next;
    }
    return addr;
}

// ============================================================
// PATTERN SCAN
// ============================================================

+ (uint64_t)findPattern:(const uint8_t *)pattern
                  mask:(const char *)mask
                 start:(uint64_t)start
                 size:(size_t)size {
    if (start == 0 || size == 0) return 0;
    
    size_t patLen = strlen(mask);
    for (size_t i = 0; i + patLen <= size; i++) {
        BOOL match = YES;
        for (size_t j = 0; j < patLen; j++) {
            if (mask[j] == '?') continue;
            uint8_t byte = 0;
            if (![self readU8:start + i + j to:&byte]) {
                match = NO;
                break;
            }
            if (byte != pattern[j]) {
                match = NO;
                break;
            }
        }
        if (match) return start + i;
    }
    return 0;
}

@end
