#pragma once
#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

// ============================================================
// MEMORY — in-process read/write (dylib injection)
// Không cần task_for_pid vì cùng process
// ============================================================

@interface FFMemory : NSObject

+ (instancetype)shared;

// Base addresses
+ (uint64_t)gameAssemblyBase;
+ (uint64_t)unityFrameworkBase;
+ (uint64_t)mainBinaryBase;

// Read primitives
+ (BOOL)read:(uint64_t)addr to:(void *)buf size:(size_t)size;
+ (BOOL)readU64:(uint64_t)addr to:(uint64_t *)val;
+ (BOOL)readU32:(uint64_t)addr to:(uint32_t *)val;
+ (BOOL)readU16:(uint64_t)addr to:(uint16_t *)val;
+ (BOOL)readU8:(uint64_t)addr to:(uint8_t *)val;
+ (BOOL)readFloat:(uint64_t)addr to:(float *)val;
+ (BOOL)readDouble:(uint64_t)addr to:(double *)val;
+ (BOOL)readPtr:(uint64_t)addr to:(uint64_t *)val;

// Read string (IL2CPP: len@0x10, chars@0x14)
+ (NSString *)readIL2CPPString:(uint64_t)addr;

// Read Unity string (UTF-16)
+ (NSString *)readUnityString:(uint64_t)addr maxLen:(int)maxLen;

// Write primitives
+ (BOOL)write:(uint64_t)addr from:(const void *)buf size:(size_t)size;
+ (BOOL)writeU64:(uint64_t)addr val:(uint64_t)val;
+ (BOOL)writeU32:(uint64_t)addr val:(uint32_t)val;
+ (BOOL)writeFloat:(uint64_t)addr val:(float)val;

// Pointer chain walk: base + [offset1] + offset2 ...
+ (uint64_t)resolveChain:(uint64_t)base offsets:(const uint64_t *)offsets count:(int)count;

// Pattern scan (for finding static addresses)
+ (uint64_t)findPattern:(const uint8_t *)pattern
                  mask:(const char *)mask
                 start:(uint64_t)start
                 size:(size_t)size;

@end
