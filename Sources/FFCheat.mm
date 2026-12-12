#import "FFCheat.h"
#import "FFCore.h"
#import "FFGame.h"
#import "FFGameReader.h"
#import "FFMemory.h"
#import "FFConfig.h"
#import "FFOffsets.h"
#include <math.h>
#include <unistd.h>

// Forward
@interface FFOverlay : NSObject
+ (instancetype)shared;
- (void)show;
- (void)hide;
- (void)drawPlayers:(NSArray *)players;
@end

@interface FFTouch : NSObject
+ (instancetype)shared;
- (void)tapAt:(CGPoint)pt;
- (void)moveTo:(CGPoint)pt;
@end

@implementation FFCheat {
    NSTimer *_tickTimer;
    NSTimer *_aimTimer;
    pid_t _parentPID;
}

+ (instancetype)shared {
    static FFCheat *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (instancetype)init {
    if (self = [super init]) {
        _espEnabled = YES;
        _aimEnabled = NO;
        _aimFov = 15.0;
        _aimSmooth = 3.0;
        _aimTeamCheck = YES;
        _parentPID = getppid();
    }
    return self;
}

- (void)start {
    if (_running) return;

    NSLog(@"[FFCheat] Starting...");

    // In-process IL2CPP resolve only works INSIDE the game process.
    // External mode (this app): FFGameReader resolves via metadata scan —
    // do NOT abort here or overlay/aim never start (6r root cause).
    if (![[FFGame shared] resolve]) {
        NSLog(@"[FFCheat] external mode: reader-driven (no in-process IL2CPP)");
    }

    _running = YES;
    
    // Show overlay
    [[FFOverlay shared] show];
    
    // Start tick timers
    _tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.033
        target:self selector:@selector(tick) userInfo:nil repeats:YES];
    _aimTimer = [NSTimer scheduledTimerWithTimeInterval:0.033
        target:self selector:@selector(aimTick) userInfo:nil repeats:YES];
    
    // Parent monitor (anti-tamper)
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        while (self->_running) {
            pid_t cur = getppid();
            if (cur != self->_parentPID || cur == 1) {
                NSLog(@"[FFCheat] Parent died, shutting down");
                [self stop];
                exit(0);
            }
            sleep(2);
        }
    });
    
    NSLog(@"[FFCheat] Started OK");
}

- (void)stop {
    _running = NO;
    [_tickTimer invalidate];
    [_aimTimer invalidate];
    [[FFOverlay shared] hide];
    NSLog(@"[FFCheat] Stopped");
}

// ============================================================
// TICK: đọc game state + draw ESP
// ============================================================
- (void)tick {
    if (!_running) return;

    @autoreleasepool {
        // Legacy in-process update (no-op when not running inside the game)
        if ([FFGame shared].matchInstance) {
            [[FFGame shared] update];
        }

        // ESP draw — players array is refreshed by FFEntry.tick (reader path)
        FFConfig *cfg = [FFConfig shared];
        if (cfg.espEnabled) {
            [[FFOverlay shared] drawPlayers:[FFGame shared].players];
        }
    }
}

// ============================================================
// AIM TICK (6r): pick target on screen, then MEMORY-WRITE the
// local player's aim quaternion (Player.m_CurrentAimRotation @0x1A8C).
// Touch injection from an external app never reaches another app
// on iOS — writing the game's own aim state is the working path.
// ============================================================
- (void)aimTick {
    if (!_running) return;
    FFConfig *cfg = [FFConfig shared];
    if (!cfg.aimEnabled) return;

    @autoreleasepool {
        FFGameReader *reader = [FFGameReader shared];
        NSArray<FFPlayer *> *players = [FFGame shared].players;
        if (players.count == 0) return;

        FFPlayer *lp = [reader localPlayer];
        if (!lp || !lp.alive) return;

        CGPoint screenCenter = CGPointMake(
            [UIScreen mainScreen].bounds.size.width / 2,
            [UIScreen mainScreen].bounds.size.height / 2);

        FFPlayer *best = nil;
        float bestDist = 1e9f;
        float fovPx = MAX(cfg.aimFov, 1.f) * screenCenter.y / 90.0f;

        for (FFPlayer *p in players) {
            if (!p.alive) continue;
            if (cfg.aimTeamCheck && p.isTeammate) continue;
            if (cfg.espMaxDistance > 0 && p.distance > cfg.espMaxDistance) continue;

            float dx = p.headScreenX - screenCenter.x;
            float dy = p.headScreenY - screenCenter.y;
            float dist = sqrtf(dx * dx + dy * dy);
            if (dist > fovPx) continue;
            if (dist < bestDist) { bestDist = dist; best = p; }
        }
        if (!best) return;

        // Aim point: head / chest / body per config
        FFVector3 tgt = best.headPos;
        if (cfg.aimBone == 1) tgt = best.chestPos;
        else if (cfg.aimBone == 2) tgt = best.worldPos;

        FFVector3 src = lp.headPos;   // eye level ≈ head
        float f[3] = {tgt.x - src.x, tgt.y - src.y, tgt.z - src.z};
        float fl = sqrtf(f[0]*f[0] + f[1]*f[1] + f[2]*f[2]);
        if (fl < 0.5f) return;
        f[0] /= fl; f[1] /= fl; f[2] /= fl;

        // Unity world direction → quaternion (qY(yaw) ⊗ qX(pitch))
        float yaw = atan2f(f[0], f[2]);
        float pitch = asinf(f[1] > 1.f ? 1.f : (f[1] < -1.f ? -1.f : f[1]));
        float cy = cosf(yaw * 0.5f), sy = sinf(yaw * 0.5f);
        float cp = cosf(pitch * 0.5f), sp = sinf(pitch * 0.5f);
        float tq[4] = { cy * sp, sy * cp, -sy * sp, cy * cp };

        // Smooth: nlerp toward target from current aim rotation
        float cur[4] = {0, 0, 0, 1};
        FFMemory *mem = [FFMemory shared];
        uint64_t aimAddr = lp.address + OFF_PLAYER_AIM_QUAT;
        [mem read:aimAddr to:cur size:16];
        float dot = cur[0]*tq[0] + cur[1]*tq[1] + cur[2]*tq[2] + cur[3]*tq[3];
        if (dot < 0) { for (int i = 0; i < 4; i++) tq[i] = -tq[i]; }
        float t = 1.0f / MAX(cfg.aimSmooth, 1.0f);
        float q[4];
        for (int i = 0; i < 4; i++) q[i] = cur[i] + (tq[i] - cur[i]) * t;
        float ql = sqrtf(q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3]);
        if (ql < 1e-6f) return;
        for (int i = 0; i < 4; i++) q[i] /= ql;

        if ([mem write:aimAddr from:q size:16]) {
            static int aimLogCounter = 0;
            if ((aimLogCounter++ % 30) == 0) {
                NSLog(@"[Aim] snapped %.0fm yaw=%.0f pitch=%.0f → 0x%llX",
                      fl, yaw * 180.f / 3.14159265f,
                      pitch * 180.f / 3.14159265f, aimAddr);
            }
        } else {
            NSLog(@"[Aim] write FAILED to 0x%llX", aimAddr);
        }
    }
}

@end
