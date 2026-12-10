#import "FFCheat.h"
#import "FFCore.h"
#import "FFGame.h"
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
    
    // Resolve IL2CPP pointers
    if (![[FFGame shared] resolve]) {
        NSLog(@"[FFCheat] Failed to resolve game pointers!");
        return;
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
        [[FFGame shared] update];
        
        if (_espEnabled) {
            [[FFOverlay shared] drawPlayers:[FFGame shared].players];
        }
    }
}

// ============================================================
// AIM TICK: tìm target, tính angle, inject touch
// ============================================================
- (void)aimTick {
    if (!_running || !_aimEnabled) return;
    
    @autoreleasepool {
        FFGame *game = [FFGame shared];
        NSArray<FFPlayer *> *players = game.players;
        
        CGPoint screenCenter = CGPointMake(
            [UIScreen mainScreen].bounds.size.width / 2,
            [UIScreen mainScreen].bounds.size.height / 2);
        
        FFPlayer *best = nil;
        float bestDist = _aimFov * 10; // convert FOV deg → rough px
        
        for (FFPlayer *p in players) {
            if (!p.alive) continue;
            if (_aimTeamCheck && p.team == game.localTeam && game.localTeam >= 0) continue;
            if (p.distance > ESP_MAX_DISTANCE) continue;
            
            float dx = p.headScreen.x - screenCenter.x;
            float dy = p.headScreen.y - screenCenter.y;
            float dist = sqrtf(dx*dx + dy*dy);
            
            // FOV check (approximate:1 deg ≈ screen_height/90 px)
            float fovPx = _aimFov * screenCenter.y / 90.0f;
            if (dist > fovPx) continue;
            
            if (dist < bestDist) {
                bestDist = dist;
                best = p;
            }
        }
        
        if (best) {
            // Smooth aim toward target head
            float dx = (best.headScreen.x - screenCenter.x) / _aimSmooth;
            float dy = (best.headScreen.y - screenCenter.y) / _aimSmooth;
            
            CGPoint target = CGPointMake(screenCenter.x + dx, screenCenter.y + dy);
            [[FFTouch shared] moveTo:target];
        }
    }
}

@end
