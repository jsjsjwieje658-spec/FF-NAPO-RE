#import "FFMemory.h"
#include <mach/mach.h>
#include <dlfcn.h>
#include <string.h>
#include <stdio.h>
#include <sys/types.h>
#include <sys/sysctl.h>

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
