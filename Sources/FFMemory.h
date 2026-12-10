#pragma once
#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

// ============================================================
// MEMORY — EXTERNAL read/write qua task_for_pid
// (giống NAPO-ESP-FF: đọc RAM Free Fire từ process ngoài)
// ============================================================

@interface FFMemory : NSObject

+ (instancetype)shared;

// Find Free Fire process
+ (pid_t)findFreeFirePID;

// Attach to process (task_for_pid)
- (BOOL)attachToPID:(pid_t)pid;
- (void)detach;
@property (nonatomic, readonly) task_t targetTask;
@property (nonatomic, readonly) pid_t targetPID;

// Base addresses
- (uint64_t)gameAssemblyBase;
- (uint64_t)unityFrameworkBase;
- (uint64_t)mainBinaryBase;

// Read primitives (external — mach_vm_read_overwrite)
- (BOOL)read:(uint64_t)addr to:(void *)buf size:(size_t)size;
- (BOOL)readU64:(uint64_t)addr to:(uint64_t *)val;
- (BOOL)readU32:(uint64_t)addr to:(uint32_t *)val;
- (BOOL)readU8:(uint64_t)addr to:(uint8_t *)val;
- (BOOL)readFloat:(uint64_t)addr to:(float *)val;
- (BOOL)readPtr:(uint64_t)addr to:(uint64_t *)val;

// Write primitives
- (BOOL)write:(uint64_t)addr from:(const void *)buf size:(size_t)size;
- (BOOL)writeU64:(uint64_t)addr val:(uint64_t)val;
- (BOOL)writeFloat:(uint64_t)addr val:(float)val;

// String readers
- (NSString *)readIL2CPPString:(uint64_t)addr;
- (NSString *)readUnityString:(uint64_t)addr maxLen:(int)maxLen;

// Pointer chain
- (uint64_t)resolveChain:(uint64_t)base offsets:(const uint64_t *)offsets count:(int)count;

// Pattern scan
- (uint64_t)findPattern:(const uint8_t *)pattern mask:(const char *)mask start:(uint64_t)start size:(size_t)size;

@end
