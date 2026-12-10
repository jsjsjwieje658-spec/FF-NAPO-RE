#pragma once
#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
#include <sys/sysctl.h>

@interface FFMemory : NSObject

+ (instancetype)shared;
+ (pid_t)findFreeFirePID;
+ (NSArray<NSDictionary *> *)listAllProcesses;

// Pattern scanning
- (uint64_t)findPattern:(const uint8_t *)pattern mask:(const char *)mask length:(size_t)len;
- (uint64_t)findPatternInModule:(const char *)moduleName pattern:(const uint8_t *)pattern mask:(const char *)mask length:(size_t)len;
- (uint64_t)findString:(const char *)str;
- (uint64_t)findStringRef:(const char *)str;

- (BOOL)attachToPID:(pid_t)pid;
- (void)detach;
@property (nonatomic, readonly) task_t targetTask;
@property (nonatomic, readonly) pid_t targetPID;
@property (nonatomic, readonly) BOOL attached;

- (BOOL)read:(uint64_t)addr to:(void *)buf size:(size_t)size;
- (BOOL)readU64:(uint64_t)addr to:(uint64_t *)val;
- (BOOL)readU32:(uint64_t)addr to:(uint32_t *)val;
- (BOOL)readU8:(uint64_t)addr to:(uint8_t *)val;
- (BOOL)readFloat:(uint64_t)addr to:(float *)val;
- (BOOL)readPtr:(uint64_t)addr to:(uint64_t *)val;

- (BOOL)write:(uint64_t)addr from:(const void *)buf size:(size_t)size;
- (BOOL)writeU64:(uint64_t)addr val:(uint64_t)val;
- (BOOL)writeFloat:(uint64_t)addr val:(float)val;

- (NSString *)readIL2CPPString:(uint64_t)addr;
- (uint64_t)resolveChain:(uint64_t)base offsets:(const uint64_t *)offsets count:(int)count;

@end
