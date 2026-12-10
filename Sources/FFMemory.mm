#import "FFMemory.h"
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <dlfcn.h>
#include <string.h>
#include <stdio.h>
#include <sys/types.h>
#include <sys/sysctl.h>

@implementation FFMemory {
    task_t _task;
    pid_t _pid;
    BOOL _attached;
    uint64_t _gaBase, _ufBase, _mainBase;
}

+ (instancetype)shared {
    static FFMemory *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

// ============================================================
// FIND FREE FIRE PROCESS
// ============================================================

+ (pid_t)findFreeFirePID {
    // Enumerate all processes
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0) < 0) return -1;
    
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(len);
    if (!procs) return -1;
    
    if (sysctl(mib, 4, procs, &len, NULL, 0) < 0) {
        free(procs);
        return -1;
    }
    
    int count = len / sizeof(struct kinfo_proc);
    pid_t found = -1;
    
    for (int i = 0; i < count; i++) {
        char *name = procs[i].kp_proc.p_comm;
        // Check for Free Fire process names
        if (strstr(name, "FreeFire") || strstr(name, "freefire") ||
            strstr(name, "com.dts.freefireth") || strstr(name, "QBL-ESP-FF")) {
            found = procs[i].kp_proc.p_pid;
            NSLog(@"[Memory] Found FF process: %s (pid=%d)", name, found);
            break;
        }
    }
    
    free(procs);
    return found;
}

// ============================================================
// ATTACH (task_for_pid — cần entitlement hoặc jailbreak)
// ============================================================

- (BOOL)attachToPID:(pid_t)pid {
    if (_attached && _pid == pid) return YES;
    
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &_task);
    if (kr != KERN_SUCCESS) {
        NSLog(@"[Memory] task_for_pid failed: %d (need entitlement/jailbreak)", kr);
        // Fallback: try mach_vm_read directly (same-process only)
        return NO;
    }
    
    _pid = pid;
    _attached = YES;
    NSLog(@"[Memory] Attached to pid %d, task=0x%x", pid, _task);
    
    // Cache base addresses
    _gaBase = [self findImageBase:@"GameAssembly"];
    _ufBase = [self findImageBase:@"UnityFramework"];
    _mainBase = [self findImageBase:nil]; // main binary
    
    NSLog(@"[Memory] GameAssembly=0x%llx UnityFramework=0x%llx main=0x%llx",
          _gaBase, _ufBase, _mainBase);
    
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

// ============================================================
// FIND IMAGE BASE (via dyld info in target)
// ============================================================

- (uint64_t)findImageBase:(const char *)name {
    if (!_attached) return 0;
    
    // Use mach_vm_region to find mappings
    // Or parse dyld all_image_infos
    // Simplified: scan for Mach-O header
    
    mach_vm_address_t addr = 0;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object_name = MACH_PORT_NULL;
    
    // Scan from typical load address
    for (addr = 0x100000000; addr < 0x200000000; addr += 0x1000) {
        kern_return_t kr = mach_vm_region(_task, &addr, &size,
            VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count, &object_name);
        if (kr != KERN_SUCCESS) break;
        
        // Check if Mach-O
        uint32_t magic = 0;
        if ([self read:addr to:&magic size:4]) {
            if (magic == 0xfeedfacf) { // MH_MAGIC_64
                if (name) {
                    // Check filename
                    char buf[256] = {0};
                    [self read:addr to:buf size:256];
                    if (strstr(buf, name)) return addr;
                } else {
                    return addr; // first Mach-O = main binary
                }
            }
        }
        addr += size;
    }
    return 0;
}

// ============================================================
// READ PRIMITIVES (external — mach_vm_read_overwrite)
// ============================================================

- (BOOL)read:(uint64_t)addr to:(void *)buf size:(size_t)size {
    if (!_attached || addr == 0 || buf == 0 || size == 0) return NO;
    
    // mach_vm_read_overwrite — đọc từ target process
    mach_vm_size_t outSize = 0;
    kern_return_t kr = mach_vm_read_overwrite(_task,
        (mach_vm_address_t)addr,
        (mach_vm_size_t)size,
        (mach_vm_address_t)buf,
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
// WRITE PRIMITIVES (external — mach_vm_write)
// ============================================================

- (BOOL)write:(uint64_t)addr from:(const void *)buf size:(size_t)size {
    if (!_attached || addr == 0 || buf == 0 || size == 0) return NO;
    
    kern_return_t kr = mach_vm_write(_task,
        (mach_vm_address_t)addr,
        (vm_offset_t)buf,
        (mach_msg_type_number_t)size);
    
    return (kr == KERN_SUCCESS);
}

- (BOOL)writeU64:(uint64_t)addr val:(uint64_t)val {
    return [self write:addr from:&val size:8];
}

- (BOOL)writeFloat:(uint64_t)addr val:(float)val {
    return [self write:addr from:&val size:4];
}

// ============================================================
// STRING READERS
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

- (NSString *)readUnityString:(uint64_t)addr maxLen:(int)maxLen {
    if (addr == 0) return nil;
    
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
// POINTER CHAIN
// ============================================================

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

// ============================================================
// PATTERN SCAN
// ============================================================

- (uint64_t)findPattern:(const uint8_t *)pattern mask:(const char *)mask start:(uint64_t)start size:(size_t)size {
    if (!_attached || start == 0 || size == 0) return 0;
    
    size_t patLen = strlen(mask);
    uint8_t *buf = (uint8_t *)malloc(size);
    if (!buf) return 0;
    
    if (![self read:start to:buf size:size]) {
        free(buf);
        return 0;
    }
    
    uint64_t result = 0;
    for (size_t i = 0; i + patLen <= size; i++) {
        BOOL match = YES;
        for (size_t j = 0; j < patLen; j++) {
            if (mask[j] == '?') continue;
            if (buf[i + j] != pattern[j]) {
                match = NO;
                break;
            }
        }
        if (match) {
            result = start + i;
            break;
        }
    }
    
    free(buf);
    return result;
}

@end
