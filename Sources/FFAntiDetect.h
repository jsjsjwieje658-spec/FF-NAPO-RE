#pragma once
#import <Foundation/Foundation.h>
#include <unistd.h>

// ============================================================
// ANTI-DETECT — parent monitoring, timing, obfuscation
// Dựa trên anti-tamper từ NAPO-ESP-FF binary
// ============================================================

@interface FFAntiDetect : NSObject

+ (instancetype)shared;

// Start parent PID monitoring (chết nếu parent thay đổi)
- (void)startParentMonitor;
- (void)stopParentMonitor;

// Check if debugger attached
+ (BOOL)isDebuggerAttached;

// Check if running in sandbox (jailbreak detection bypass)
+ (BOOL)isSandboxed;

// Random delay để tránh pattern detection
+ (void)randomDelayMin:(int)minMs max:(int)maxMs;

// Obfuscate string (decrypt at runtime)
+ (NSString *)deobfuscate:(const char *)encoded key:(char)key;

@end
