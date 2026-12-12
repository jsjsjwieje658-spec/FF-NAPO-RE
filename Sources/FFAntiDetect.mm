#import "FFAntiDetect.h"
#include <unistd.h>
#include <sys/sysctl.h>
#include <dlfcn.h>
#include <string.h>
#include <stdlib.h>

@implementation FFAntiDetect {
    NSTimer *_parentTimer;
    pid_t _originalParent;
    BOOL _monitoring;
}

+ (instancetype)shared {
    static FFAntiDetect *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

// ============================================================
// PARENT MONITOR (giống NAPO-ESP-FF: getppid check)
// ============================================================

- (void)startParentMonitor {
    if (_monitoring) return;
    _monitoring = YES;
    _originalParent = getppid();
    
    NSLog(@"[AntiDetect] Monitoring parent PID: %d", _originalParent);
    
    _parentTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
        target:self selector:@selector(checkParent) userInfo:nil repeats:YES];
}

- (void)stopParentMonitor {
    _monitoring = NO;
    [_parentTimer invalidate];
}

- (void)checkParent {
    pid_t current = getppid();
    // Standalone iOS app: ppid is always 1 (launchd) — the old `== 1 →
    // exit(0)` here would self-kill the app. Log only, never exit.
    if (current != _originalParent) {
        NSLog(@"[AntiDetect] Parent changed (%d → %d) — standalone app, ignoring",
              _originalParent, current);
    }
}

// ============================================================
// DEBUGGER DETECTION
// ============================================================

+ (BOOL)isDebuggerAttached {
    int name[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc info;
    size_t size = sizeof(info);
    
    if (sysctl(name, 4, &info, &size, NULL, 0) < 0) return NO;
    
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

// ============================================================
// SANDBOX CHECK
// ============================================================

+ (BOOL)isSandboxed {
    // Check if we can write outside sandbox
    const char *testPath = "/var/mobile/.test_write";
    FILE *f = fopen(testPath, "w");
    if (f) {
        fclose(f);
        unlink(testPath);
        return NO; // Not sandboxed (jailbroken)
    }
    return YES; // Sandboxed
}

// ============================================================
// RANDOM DELAY
// ============================================================

+ (void)randomDelayMin:(int)minMs max:(int)maxMs {
    int range = maxMs - minMs;
    if (range <= 0) return;
    int delay = minMs + (rand() % range);
    usleep(delay * 1000);
}

// ============================================================
// STRING OBFUSCATION
// ============================================================

+ (NSString *)deobfuscate:(const char *)encoded key:(char)key {
    if (!encoded) return nil;
    
    size_t len = strlen(encoded);
    char *decoded = (char *)malloc(len + 1);
    if (!decoded) return nil;
    
    for (size_t i = 0; i < len; i++) {
        decoded[i] = encoded[i] ^ key;
    }
    decoded[len] = 0;
    
    NSString *str = [NSString stringWithUTF8String:decoded];
    free(decoded);
    return str;
}

@end
