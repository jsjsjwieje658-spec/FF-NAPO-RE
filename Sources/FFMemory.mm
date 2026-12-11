#import "FFMemory.h"
#include <mach/mach.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <string.h>
#include <stdio.h>
#include <sys/types.h>
#include <sys/sysctl.h>


// Forward declarations for dyld structs (iOS SDK doesn't export them)
struct dyld_image_info_local {
    const struct mach_header *imageLoadAddress;
    const char *imageFilePath;
    uintptr_t imageFileModDate;
};

struct dyld_all_image_infos_local {
    uint32_t version;
    uint32_t infoArrayCount;
    const struct dyld_image_info_local *infoArray;
    // ... rest not needed
};

@implementation FFMemory {
    task_t _task;
    pid_t _pid;
    BOOL _attached;
}

+ (instancetype)shared {
    static FFMemory *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

+ (pid_t)findFreeFirePID {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0) < 0) return -1;
    
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(len);
    if (!procs) return -1;
    if (sysctl(mib, 4, procs, &len, NULL, 0) < 0) { free(procs); return -1; }
    
    int count = (int)(len / sizeof(struct kinfo_proc));
    pid_t found = -1;
    for (int i = 0; i < count; i++) {
        const char *name = procs[i].kp_proc.p_comm;
        if (strstr(name, "FreeFire") || strstr(name, "freefire") ||
            strstr(name, "com.dts.freefireth") || strstr(name, "QBL-ESP-FF")) {
            found = procs[i].kp_proc.p_pid;
            break;
        }
    }
    free(procs);
    return found;
}

+ (NSArray<NSDictionary *> *)listAllProcesses {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0) < 0) return @[];
    
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(len);
    if (!procs) return @[];
    if (sysctl(mib, 4, procs, &len, NULL, 0) < 0) { free(procs); return @[]; }
    
    int count = (int)(len / sizeof(struct kinfo_proc));
    NSMutableArray *result = [NSMutableArray array];
    
    for (int i = 0; i < count; i++) {
        pid_t pid = procs[i].kp_proc.p_pid;
        const char *name = procs[i].kp_proc.p_comm;
        if (pid <= 0) continue;
        
        // Skip kernel tasks
        if (name[0] == 0) continue;
        
        NSString *nameStr = [NSString stringWithUTF8String:name];
        if (!nameStr || nameStr.length == 0) continue;
        
        [result addObject:@{
            @"pid": @(pid),
            @"name": nameStr
        }];
    }
    
    free(procs);
    return result;
}

- (BOOL)attachToPID:(pid_t)pid {
    if (_attached && _pid == pid) return YES;
    
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &_task);
    if (kr != KERN_SUCCESS) return NO;
    
    _pid = pid;
    _attached = YES;
    return YES;
}

- (void)detach {
    if (_attached) {
        mach_port_deallocate(mach_task_self(), _task);
        _attached = NO;
        _pid = -1;
    }
}

- (task_t)targetTask { return _task; }
- (pid_t)targetPID { return _pid; }
- (BOOL)attached { return _attached; }

// ============================================================
// PATTERN SCANNING — external memory scan
// ============================================================

- (uint64_t)findPatternInModule:(const char *)moduleName pattern:(const uint8_t *)pattern mask:(const char *)mask length:(size_t)len {
    if (!_attached || !moduleName) return 0;
    
    // Get process info to find module
    struct kinfo_proc proc;
    size_t size = sizeof(proc);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, _pid};
    if (sysctl(mib, 4, &proc, &size, NULL, 0) < 0) return 0;
    
    // For simplicity, scan all memory - module filtering would need dyld info
    // In production, would parse dyld image list
    return [self findPattern:pattern mask:mask length:len];
}

- (uint64_t)findPattern:(const uint8_t *)pattern mask:(const char *)mask length:(size_t)len {
    if (!_attached) return 0;
    
    // TARGETED SCAN: only scan GameAssembly.dylib region
    // Get module base from dyld image list
    uint64_t gameBase = [self findGameAssemblyBase];
    if (!gameBase) {
        NSLog(@"[FFMemory] No GameAssembly base found");
        return 0;
    }
    
    // Only scan ~50MB around GameAssembly (typical size)
    uint64_t scanStart = gameBase;
    uint64_t scanEnd = gameBase + 50 * 1024 * 1024;
    
    size_t chunkSize = 64 * 1024; // 64KB chunks (smaller = less detectable)
    uint8_t *buf = (uint8_t *)malloc(chunkSize);
    if (!buf) return 0;
    
    for (uint64_t addr = scanStart; addr < scanEnd; addr += chunkSize) {
        vm_size_t outSize = 0;
        if (vm_read_overwrite(_task, addr, chunkSize, (vm_address_t)buf, &outSize) != KERN_SUCCESS) {
            continue;
        }
        
        for (size_t i = 0; i + len <= outSize; i++) {
            BOOL match = YES;
            for (size_t j = 0; j < len; j++) {
                if (mask[j] != '?' && buf[i + j] != pattern[j]) {
                    match = NO;
                    break;
                }
            }
            if (match) {
                uint64_t result = addr + i;
                free(buf);
                return result;
            }
        }
        
        // Small delay to avoid detection
        usleep(1000); // 1ms per64KB chunk
    }
    
    free(buf);
    return 0;
}

- (uint64_t)findGameAssemblyBase {
    // Use task_info to get dyld image info
    // This is much less detectable than scanning all memory
    
    task_dyld_info_data_t dyldInfo;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    
    kern_return_t kr = task_info(_task, TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count);
    if (kr != KERN_SUCCESS) {
        NSLog(@"[FFMemory] task_info DYLD failed: %d", kr);
        return 0;
    }
    
    // Read dyld image list
    struct dyld_all_image_infos_local *imageInfos = (struct dyld_all_image_infos_local *)malloc(sizeof(struct dyld_all_image_infos_local));
    if (!imageInfos) return 0;
    
    vm_size_t outSize = 0;
    if (vm_read_overwrite(_task, dyldInfo.all_image_info_addr, 
                          sizeof(struct dyld_all_image_infos_local), 
                          (vm_address_t)imageInfos, &outSize) != KERN_SUCCESS) {
        free(imageInfos);
        return 0;
    }
    
    uint64_t gameBase = 0;
    
    // Read image list
    uint32_t infoCount = imageInfos->infoArrayCount;
    if (infoCount > 1000) { // sanity check
        free(imageInfos);
        return 0;
    }
    
    struct dyld_image_info_local *imageArray = (struct dyld_image_info_local *)malloc(infoCount * sizeof(struct dyld_image_info_local));
    if (!imageArray) {
        free(imageInfos);
        return 0;
    }
    
    if (vm_read_overwrite(_task, (vm_address_t)imageInfos->infoArray,
                          infoCount * sizeof(struct dyld_image_info_local),
                          (vm_address_t)imageArray, &outSize) != KERN_SUCCESS) {
        free(imageArray);
        free(imageInfos);
        return 0;
    }
    
    // Find GameAssembly.dylib
    for (uint32_t i = 0; i < infoCount; i++) {
        // Read image path
        char pathBuf[256] = {0};
        vm_size_t pathSize = 0;
        if (vm_read_overwrite(_task, (vm_address_t)imageArray[i].imageFilePath,
                              255, (vm_address_t)pathBuf, &pathSize) == KERN_SUCCESS) {
            if (strstr(pathBuf, "GameAssembly")) {
                gameBase = (uint64_t)imageArray[i].imageLoadAddress;
                NSLog(@"[FFMemory] Found GameAssembly at: 0x%llX", gameBase);
                break;
            }
        }
    }
    
    free(imageArray);
    free(imageInfos);
    
    return gameBase;
}

- (uint64_t)findString:(const char *)str {
    if (!_attached || !str) return 0;
    size_t len = strlen(str);
    // Build mask of all '?'
    char *mask = (char *)malloc(len + 1);
    if (!mask) return 0;
    memset(mask, '?', len);
    mask[len] = 0;
    uint64_t result = [self findPattern:(const uint8_t *)str mask:mask length:len];
    free(mask);
    return result;
}

- (uint64_t)findStringRef:(const char *)str {
    if (!_attached || !str) return 0;
    size_t strLen = strlen(str);
    
    // First find the string itself
    uint64_t strAddr = [self findString:str];
    if (!strAddr) return 0;
    
    // Then find pointers to it (ADRP+ADD pattern or direct pointer)
    // For simplicity, search for the address as a 64-bit value
    uint8_t ptrBytes[8];
    for (int i = 0; i < 8; i++) {
        ptrBytes[i] = (strAddr >> (i * 8)) & 0xFF;
    }
    
    // Build mask - need to find the pointer in code
    // This is simplified - in reality need to handle ADRP+ADD
    return [self findPattern:ptrBytes mask:"????????" length:8];
}

// ============================================================
// READ — dùng vm_read_overwrite (không cần mach_vm)
// ============================================================

- (BOOL)read:(uint64_t)addr to:(void *)buf size:(size_t)size {
    if (!_attached || addr == 0 || buf == 0 || size == 0) return NO;
    
    vm_size_t outSize = (vm_size_t)size;
    kern_return_t kr = vm_read_overwrite(_task,
        (vm_address_t)addr,
        (vm_size_t)size,
        (vm_address_t)buf,
        &outSize);
    
    return (kr == KERN_SUCCESS && outSize == size);
}

- (BOOL)readU64:(uint64_t)addr to:(uint64_t *)val {
    return [self read:addr to:val size:8];
}

- (BOOL)readU32:(uint64_t)addr to:(uint32_t *)val {
    return [self read:addr to:val size:4];
}

- (BOOL)readU8:(uint64_t)addr to:(uint8_t *)val {
    return [self read:addr to:val size:1];
}

- (BOOL)readFloat:(uint64_t)addr to:(float *)val {
    return [self read:addr to:val size:4];
}

- (BOOL)readPtr:(uint64_t)addr to:(uint64_t *)val {
    return [self readU64:addr to:val];
}

// ============================================================
// WRITE
// ============================================================

- (BOOL)write:(uint64_t)addr from:(const void *)buf size:(size_t)size {
    if (!_attached || addr == 0 || buf == 0 || size == 0) return NO;
    
    // vm_write requires vm_offset_t which may be different
    kern_return_t kr = vm_write(_task,
        (vm_address_t)addr,
        (vm_offset_t)buf,
        (vm_size_t)size);
    
    return (kr == KERN_SUCCESS);
}

- (BOOL)writeU64:(uint64_t)addr val:(uint64_t)val {
    return [self write:addr from:&val size:8];
}

- (BOOL)writeFloat:(uint64_t)addr val:(float)val {
    return [self write:addr from:&val size:4];
}

// ============================================================
// STRING
// ============================================================

- (NSString *)readIL2CPPString:(uint64_t)addr {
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

- (uint64_t)resolveChain:(uint64_t)base offsets:(const uint64_t *)offsets count:(int)count {
    uint64_t addr = base;
    for (int i = 0; i < count; i++) {
        if (addr == 0) return 0;
        uint64_t next = 0;
        if (![self readU64:addr + offsets[i] to:&next]) return 0;
        addr = next;
    }
    return addr;
}

@end
