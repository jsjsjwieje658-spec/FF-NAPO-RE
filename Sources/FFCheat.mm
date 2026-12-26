#import "FFCheat.h"
#import "FFCore.h"
#import "FFGame.h"
#import "FFGameReader.h"
#import "FFMemory.h"
#import "FFConfig.h"
#import "FFAimCore.h"
#import "FFFeatures.h"
#import "FFBoneSolver.h"
#import "FFManaged.h"
#import "FFOffsets.h"
#import "FFAim.h"
#include "FFAimMath.h"
#include "FFBone.h"
#import <AVFoundation/AVFoundation.h>
#include <math.h>
#include <unistd.h>
#include <stdatomic.h>

// #164: the ESP overlay's HIP-normalised projection (FFOverlay.mm) —
// the aim-lock cone tests targets in the SAME space the FOV ring is
// drawn in (zoom-stable UI circle), so locking behaves identically at
// hip and scope instead of inflating every offset by the magnification
// while scoped. Boxes use the separate TRUE-position FFESPProject.
extern CGPoint FFESPHipProject(FFGameReader *reader, FFVector3 w,
                               CGFloat VW, CGFloat VH);
#ifndef MIN
#define MIN(a,b) ((a)<(b)?(a):(b))
#endif
#ifndef MAX
#define MAX(a,b) ((a)>(b)?(a):(b))
#endif
// #129 shared serial ESP/aim queue (defined in FFOverlay.mm)
dispatch_queue_t FFESPQueue(void);
dispatch_queue_t FFESPBoneQueue(void);
dispatch_queue_t FFAimQueue(void);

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
    NSTimer *_aimTimer;      // #272: no longer scheduled (kept for ABI)
    dispatch_source_t _aimPump;   // #272 — 60 Hz GCD clock ON FFAimQueue
    AVAudioPlayer *_keepAudio;   // silent loop = background keep-alive (no dialog)
}

// ============================================================
// Silent-audio keep-alive: iOS suspends us the moment the app
// backgrounds UNLESS a background mode is active — location is
// aimbot-only by design (#61, no dialog for ESP-only users), so a
// silent looping WAV with the `audio` background mode keeps the
// process (and the SBS-hosted overlay) committing frames over Free
// Fire. MixWithOthers → game audio untouched.
// ============================================================
static NSData *FFSilentWAVData(void) {
    uint32_t sr = 44100, dataLen = 44100, v;
    uint16_t u;
    NSMutableData *d = [NSMutableData dataWithCapacity:44 + dataLen];
    [d appendBytes:"RIFF" length:4];
    v = 36 + dataLen; [d appendBytes:&v length:4];
    [d appendBytes:"WAVEfmt " length:8];
    v = 16;  [d appendBytes:&v length:4];
    u = 1;   [d appendBytes:&u length:2];     // PCM
    u = 1;   [d appendBytes:&u length:2];     // mono
    v = sr;  [d appendBytes:&v length:4];     // 44100 Hz
    v = sr * 2; [d appendBytes:&v length:4];  // byte rate
    u = 2;   [d appendBytes:&u length:2];     // block align
    u = 16;  [d appendBytes:&u length:2];     // bits/sample
    [d appendBytes:"data" length:4];
    v = dataLen; [d appendBytes:&v length:4];
    [d increaseLengthBy:dataLen];             // 0.5 s of silence (zeros)
    return d;
}

- (void)startKeepAlive {
    NSError *err = nil;
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    [sess setCategory:AVAudioSessionCategoryPlayback
          withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&err];
    [sess setActive:YES error:&err];
    if (!_keepAudio) {
        _keepAudio = [[AVAudioPlayer alloc] initWithData:FFSilentWAVData() error:&err];
        _keepAudio.numberOfLoops = -1;
    }
    [_keepAudio play];
    void (^h)(NSString *) = [FFGameReader shared].logHandler;
    if (h) h(@"Silent audio keep-alive ON — overlay stays alive over Free Fire");
}

- (void)stopKeepAlive {
    [_keepAudio stop];
    _keepAudio = nil;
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

    // Background keep-alive FIRST — without it iOS suspends the app the
    // moment it backgrounds and the overlay freezes invisible over FF.
    [self startKeepAlive];

    // Show overlay
    [[FFOverlay shared] show];
    
    // Start tick timers
    _tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.033
        target:self selector:@selector(tick) userInfo:nil repeats:YES];
    // #136: aim at 60 Hz (was 30 Hz) — a 33 ms write interval is
    // half the frame budget and reads as "aim giật"; the tick is cheap
    // (1-3 reads + 1 write) and runs on its own queue.
    // #272 — the aim clock is now a GCD timer on FFAimQueue ITSELF (was
    // an NSTimer on the MAIN run loop): the main thread is busy painting
    // the ESP (drawRect) and the old timer's fire times jittered with
    // it. Same 60 Hz cadence, same per-tick aim math — but the tick is
    // paced like the display instead of like UIKit, and FFAimQueue is
    // serial so ticks can never overlap (the old single-flight guard
    // in aimTick is now structural).
    _aimPump = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                      FFAimQueue());
    dispatch_source_set_timer(_aimPump, dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 60, NSEC_PER_SEC / 1000);
    __weak FFCheat *wHeat = self;
    dispatch_source_set_event_handler(_aimPump, ^{
        FFCheat *s = wHeat;
        if (!s) return;
        @autoreleasepool { [s aimPumpFired]; }
    });
    dispatch_resume(_aimPump);

    // NOTE: parent-death monitor REMOVED — standalone iOS apps always have
    // ppid == 1 (launchd), so the old `cur == 1 → exit(0)` self-killed the
    // app ~2s after pressing Start (6s-r crash report).
    NSLog(@"[FFCheat] Started OK");
}

// #220 — last tick the aimbot actually STEERED (assist yielded). The
// watchdog on the ESP tick reads this: no steer for 0.4 s and the
// game's own catch is handed straight back (AllOn, Ban=0).
static CFAbsoluteTime sSteerAt = 0;
// #287 — the last tick an enemy was actually INSIDE the FOV ring while
// the aim was engaged. The assist watchdog reads it so a TARGET SWITCH
// (lock A dies, lock B appears next tick) is not treated as "lock
// lost" — restoring the game's catch there re-engages its body pull
// for a few hundred ms every switch, and the AllOn↔AllOff flip-flop
// was itself a visible shake ("dật dật khi aim hoạt động").
static CFAbsoluteTime sAimCandAt287 = 0;

- (void)stop {
    _running = NO;
    [_tickTimer invalidate];
    [_aimTimer invalidate];
    if (_aimPump) { dispatch_source_cancel(_aimPump); _aimPump = nil; }   // #272
    [self stopKeepAlive];
    // #220 — never leave the assist yielded across a stop: if the last
    // state was the steer (3), restore the game's catch before teardown.
    if (FFAimCoreAssistState() == 3) {
        FFPlayer *lpS = [[FFGameReader shared] localPlayer];
        if (lpS) FFAimCoreAssistOn([FFGame shared].matchInstance, lpS.address);
    }
    FFFeaturesRestoreAll();   // #288 — every misc original back before teardown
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

        // ============================================================
        // 2026-12-19 — MISC FEATURES (FFFeatures.h)
        // ============================================================
        // speed x2 / fast fire / fast medkit / fast revive, written into
        // the live PlayerAttributes + GameModeSetting of THIS match.
        // Runs on the ESP tick (10 Hz internally) because these are
        // config values, not per-frame state.
        // #288 — misc diagnostics state (status logging below)
        static BOOL sFeatWasAny = NO;
        static BOOL sFeatProbeLogged = NO;
        static CFAbsoluteTime sFeatLogAt = 0;
        uint64_t matchNow = [[FFGameReader shared] currentMatchInstance];   // #289 reader is authoritative — FFGame.matchInstance stays 0 in reader mode (misc gms=0 root cause)
        if (!matchNow) matchNow = [FFGame shared].matchInstance;
        static uint64_t sMatchSeen = 0;
        if (matchNow != sMatchSeen) {
            sMatchSeen = matchNow;
            sFeatWasAny = NO;
            sFeatProbeLogged = NO;
            FFFeaturesReset();
            FFAimCoreBeginMatch();
            FFBoneInvalidateAll();
            FFMgrInit();
        }
        {
            FFFeaturesCfg fc;
            fc.speedX2     = cfg.speedHack;
            fc.speedMult   = cfg.speedMultiplier;
            fc.fastFire    = cfg.fastFire;
            fc.fastMedkit  = cfg.fastMedkit;
            fc.fastRevive  = cfg.fastRevive;
            fc.fastFall    = cfg.fastFall;      // #293
            fc.noRecoil    = cfg.noRecoil;          // #288 (was never read — dead toggle)
            FFPlayer *lpF = [[FFGameReader shared] localPlayer];
            FFFeaturesTick(lpF.address, matchNow, &fc);

            // #288 — misc diagnostics into the log panel. Before this
            // the engine status was never logged anywhere, so a dead
            // offset (attr=0) looked exactly like a working feature.
            // The status line carries orig->want values per feature;
            // the probe line carries the resolved field offsets and
            // the runtime-discovered Recoil/Scatter field list.
            {
                BOOL anyFeat = fc.speedX2 || fc.fastFire || fc.fastMedkit ||
                               fc.fastRevive || fc.noRecoil;
                CFAbsoluteTime nowF = CFAbsoluteTimeGetCurrent();
                void (^hFeat)(NSString *) = [[FFGameReader shared] logHandler];
                if (hFeat && anyFeat &&
                    (!sFeatWasAny || nowF - sFeatLogAt > 5.0)) {
                    sFeatLogAt = nowF;
                    hFeat(FFFeaturesStatus());
                    if (!sFeatProbeLogged) {
                        hFeat(FFFeaturesRecoilProbe());
                        sFeatProbeLogged = YES;
                    }
                }
                if (hFeat && !anyFeat && sFeatWasAny)
                    hFeat(@"feat294: all misc features off — snapshot originals restored");
                sFeatWasAny = anyFeat;
            }

            // ============================================================
            // #220 — ASSIST WATCHDOG (runs even when aimTick is gated:
            // trigger released, aim disabled, lock lost). The steer state
            // is set per-tick by the deep block; if no steer happened for
            // 0.4 s, hand the game's own catch straight back (AllOn,
            // Ban=0). Rate-limited to ~3 Hz and only ever fires while
            // the state is actually 3, so an untouched assist is never
            // written to (the #219 default: game keeps its catch).
            // ============================================================
            static CFAbsoluteTime sAssistWatch = 0;
            CFAbsoluteTime tAw = CFAbsoluteTimeGetCurrent();
            if (tAw - sAssistWatch > 0.30) {
                sAssistWatch = tAw;
                if (FFAimCoreAssistState() == 3 &&
                    tAw - sSteerAt > 0.40 && lpF && lpF.address) {
                    // #230 — HYSTERESIS. While a target is LOCKED the
                    // steer pauses (measurement gaps, trigger lifts)
                    // and restoring on every gap flipped the assist
                    // on/off constantly — the flip itself shakes the
                    // view ("cảm ứng can thiệp làm aim rung"). Restore
                    // only when there is NO lock: one yield per lock,
                    // one restore per release, not per gap.
                    static CFAbsoluteTime sLockGone284 = 0;   // #284
                    if ([[FFGameReader shared] ffAimLockAddr] != 0) {
                        sLockGone284 = 0;   // lock live — re-arm the release timer
                        static CFAbsoluteTime sHeldAw = 0;
                        if (tAw - sHeldAw > 4.0) {
                            sHeldAw = tAw;
                            void (^hAw2)(NSString *) =
                                [[FFGameReader shared] logHandler];
                            if (hAw2) hAw2(@"aim(245): assist held yielded "
                                           @"(lock active, steer paused) — "
                                           @"no flip, no shake");
                        }
                    } else {
                        // #284 — RESTORE ONLY ON A REAL RELEASE. The 16:53
                        // log flipped the game's assist AllOn→AllOff→AllOn
                        // every ~1 s because the lock blipped in and out
                        // (the wrong eye never converged) and each flip is
                        // a game write + the game's own catch engaging —
                        // felt as lag/shake ("khá lag khi dùng"). The lock
                        // must now be gone for 0.5 s before the catch is
                        // handed back: one yield per lock, one restore per
                        // real release.
                        // #287 — A TARGET SWITCH IS NOT A RELEASE EITHER.
                        // The 18:19 log restored the catch at 18:19:44 and
                        // re-yielded at :45, :48, :49, :53 … — every enemy
                        // dying/leaving the ring while another enemy stood
                        // in it flipped the game's catch on and off, and
                        // each flip is the game's body pull engaging for a
                        // moment ("dật dật khi aim hoạt động"). The
                        // restore now requires BOTH no lock AND no enemy
                        // inside the ring for 0.6 s — a fight in progress
                        // (candidates keep the clock fresh) stays yielded
                        // continuously; a genuine release / empty frame
                        // still restores promptly (sAimCandAt287 is
                        // zeroed the moment the trigger+scope release, so
                        // the release path is as fast as before).
                        BOOL noCand287 = (tAw - sAimCandAt287 > 0.6);
                        if (!noCand287) {
                            sLockGone284 = 0;   // switch in progress — stay yielded
                        } else if (sLockGone284 == 0) {
                            sLockGone284 = tAw;   // first sample without lock
                        } else if (tAw - sLockGone284 > 0.5) {
                            sLockGone284 = 0;
                            FFAimCoreAssistOn(matchNow, lpF.address);
                            void (^hAw)(NSString *) =
                                [[FFGameReader shared] logHandler];
                            if (hAw) hAw(@"aim(245): assist restored (lock lost → "
                                         @"AllOn, ban=0) — game's own catch is back");
                        }
                    }
                }
            }
        }
    }
}

// #284 — which point the aim steered FROM this tick (log honesty):
// 0 = projection eye, 1 = camera eye, 2 = live-body pivot (last resort).
static int sAimEyeSrc284 = 1;

// ============================================================
// AIM TICK — chọn mục tiêu trên màn hình rồi GHI bộ nhớ trạng thái
// aim của local player. Touch injection từ app ngoài không tới được
// process khác trên iOS, nên đường ghi state của chính game là đường
// duy nhất (đây là lý do aim "không ăn" với kiểu inject cấy).
//
// #136 — 5 thay đổi cốt lõi:
//  1) tick 60 Hz trên queue RIÊNG (trước đây 30 Hz và xếp sau frame
//     ESP trên cùng queue → write tới trễ, aim giật/lệch)
//  2) mặc định aim luôn chạy khi bật, không phụ thuộc hoàn toàn vào
//     probe fire/ADS (probe dựa vào classScan, hay hỏng → aim câm)
//  3) slerp có giới hạn tốc độ + deadband snap: không quay vòng quanh
//     đích, không overshoot khi đến gần
//  4) ghi 3 kênh: quaternion (chính), rotate-direction (dự phòng khi
//     game ghi đè), counter (bắt engine nhận rotation mới)
//  5) đọc ngược ngay sau khi ghi để biết giá trị có "dính" không
// ============================================================
// #272 — fired by the 60 Hz GCD pump ON FFAimQueue (serial queue ⇒
// ticks never overlap; aimTick's single-flight guard is now structural).
// Runs the exact same gates as the old NSTimer path, then the work
// DIRECTLY (the old path re-dispatched onto the same queue we are on).
- (void)aimPumpFired {
    if (!_running) return;
    if (![FFConfig shared].aimEnabled) {
        static CFAbsoluteTime sOffLog = 0;
        CFAbsoluteTime tOff = CFAbsoluteTimeGetCurrent();
        if (tOff - sOffLog > 3.0) {
            sOffLog = tOff;
            void (^hOff)(NSString *) = [FFGameReader shared].logHandler;
            if (hOff) hOff(@"aim(254): aim toggle OFF — aimTick gated");
        }
        return;
    }
    [self aimTickWork];
}

- (void)aimTick {
    if (!_running) return;
    FFConfig *cfg = [FFConfig shared];
    if (!cfg.aimEnabled) {
        // #254 — say WHY the aim is silent (was: silent return; the 04:31
        // log could not tell "toggle off" from "aim dead").
        static CFAbsoluteTime sOffLog = 0;
        CFAbsoluteTime tOff = CFAbsoluteTimeGetCurrent();
        if (tOff - sOffLog > 3.0) {
            sOffLog = tOff;
            void (^hOff)(NSString *) = [FFGameReader shared].logHandler;
            if (hOff) hOff(@"aim(254): aim toggle OFF — aimTick gated");
        }
        return;
    }
    // #130: single-flight guard — drop the tick if the previous one is
    // still running instead of queueing a backlog.
    static atomic_int sAimBusy;
    if (atomic_exchange(&sAimBusy, 1)) return;
    dispatch_async(FFAimQueue(), ^{
        [self aimTickWork];
        atomic_store(&sAimBusy, 0);
    });
}

// ============================================================
// #223 — A MEASURED HEAD HEIGHT MUST STAY IN ITS POSE'S FAMILY.
// The build-222 log shows the loose pose rung answering a CROUCHING
// enemy with `chainY off=(0.00,1.99,0.00)` — 0.85 m above the pose's
// own ~1.10 m — and the aim locked that phantom (`hOK=1 hH=1.98`)
// while the strict rung's 1.34 table is the user's original
// complaint. 1.28–1.44 stand / ~1.10 crouch / ~0.78 prone is the
// measured spread of each family (#205/#209/#221), so a chain height
// farther than 0.35 m from the pose's expected head is not this
// body's head — the ladder then falls to the bone chain, the seeded
// offset, or the (pose-aware) table, all of which are better than a
// phantom. Mirrors the F-D latch gate, but slightly wider because
// this rung exists for lagged / off-column reads.
// ============================================================
static BOOL FFHeadHeightInFamily(float dy, FFPlayer *p) {
    int pose = (p.pose >= 0) ? p.pose
                             : (p.knocked ? POSE_KNOCKDOWN : POSE_STANDING);
    float expH = FFBoneHeadHeightForPose(pose);
    if (expH <= 0.2f) return YES;          // unknown family: keep it
    return fabsf(dy - expH) <= 0.35f;
}

// ============================================================
// #250 — PER-ENTITY LAST MEASURED HEAD *COORDINATE*.
// "tôi muốn aim đưa tâm tới toạ độ đầu chứ ko phải đo độ lệch xong
// tuỳ chỉnh head point cho aim": the cache keeps the COORDINATE the
// game reported — the crosshair is steered AT that point, never at a
// point rebuilt from an offset re-anchored on fresh feet. `feet` is
// kept only to detect that the body has moved since the measurement
// (the stored coordinate then falls off the body's column and the
// aim holds instead of serving a point that no longer belongs to it).
// ============================================================
typedef struct {
    uint64_t ent;
    FFVector3 head;       // the measured head coordinate, exactly as read
    FFVector3 feet;       // feet at the measurement time (drift check)
    CFAbsoluteTime at;
} FFMeasSlot;

#define FFMEAS_SLOTS 24   // #259: 8 slots evicted the lock's own entry
                          // under 14–16 entity churn (hold[none] 651)
static FFMeasSlot sMeasCache[FFMEAS_SLOTS];
// #251 — rung-8 hold diagnostics: WHY the measured coordinate was
// refused (age/column/dy) or whether there was none at all.
static int sRjNone8 = 0, sRjAge8 = 0, sRjCol8 = 0, sRjDy8 = 0;
// #252 — TORN PIVOT: the camera position moved > 5 m in one tick
// (teleport / spectate switch / read tear). The solve must not WRITE
// from a pivot in transition — 03:47:29 device log: a 43 m `cam moved`
// produced viewErr=155° / dView=182°, a quat pointing nowhere. The
// flag is set in the eye guard and consumed at the write gate.
static BOOL sPivotTorn = NO;

static void sMeasStore(uint64_t ent, FFVector3 head, FFVector3 feet,
                       CFAbsoluteTime at) {
    int slot = -1, oldest = 0;
    for (int i = 0; i < FFMEAS_SLOTS; i++) {
        if (sMeasCache[i].ent == ent) { slot = i; break; }
        if (sMeasCache[i].at < sMeasCache[oldest].at) oldest = i;
    }
    if (slot < 0) slot = oldest;
    sMeasCache[slot].ent  = ent;
    sMeasCache[slot].head = head;
    sMeasCache[slot].feet = feet;
    sMeasCache[slot].at   = at;
}

static FFMeasSlot *sMeasFind(uint64_t ent) {
    for (int i = 0; i < FFMEAS_SLOTS; i++)
        if (sMeasCache[i].ent == ent && sMeasCache[i].at > 0)
            return &sMeasCache[i];
    return NULL;
}

- (void)aimTickWork {
    FFConfig *cfg = [FFConfig shared];
    @autoreleasepool {
        FFGameReader *reader = [FFGameReader shared];
        NSArray<FFPlayer *> *players = [FFGame shared].players;
        // #204 — the 60 Hz head tracker's output for THIS tick (declared at
        // method scope so the lead block below can use the measured feet
        // velocity instead of an EMA over the jumping aim point).
        float sTrkVel[3] = {0.f, 0.f, 0.f};
        BOOL  sTrkHave = NO;
        float sTrkLag = 0.f;
        // #289 — real-bone (src=9) velocity from consecutive measured head
        // samples of the SAME body. The old path zeroed the tracker every
        // tick, so moving heads never led/glided (user: "aim chậm, không
        // bắt kịp đầu địch"). EMA + deadband keep bone noise out.
        static FFVector3 sBonePrevPt = {0.f, 0.f, 0.f};
        static CFAbsoluteTime sBonePrevAt = 0;
        static uint64_t sBonePrevAddr = 0;
        static float sBoneVel[3] = {0.f, 0.f, 0.f};
        // #214 — declared HERE (not at the lead block) because the
        // `aimHead:` line, which sits above it, now prints the lead.
        static float sLeadLastA[3] = {0.f, 0.f, 0.f};
        static uint64_t sPrimeAddr = 0;   // #204: body whose head ring stays warm
        static int sTrkSrc = 0;           // #230: 1 tracker, 2 refreshHeadFor (pose/dict/nodes/hitbox), 5 chain, 6 chainY, 8 held, 9 REAL BONE (BoneOffsets.md, Player+0xA98 bone_Head) — reset to 0 at every refresh; 0 = no measured head = aim holds (no table, no seed)
        // #230 — the aim's OWN last measured head. refreshFrame rewrites
        // p.headPos with the stance TABLE on every failed scan cycle, so
        // the grace window must hold THIS cache, not the object's field.
        // #249 — the single-slot sAm cache is GONE: every measurement goes
        // to the per-entity sMeasCache (FFMeasSlot / sMeasStore above), and
        // the hold rung + jump guard read it back per body. Nothing here
        // can serve a body that was never measured.
        static int sVpMoved = 0, sVpStill = 0, sVpTurnN = 0;
        static float sVpTurnSum = 0.f;
        // #209 — closed-loop VIEW gain: how much of the commanded quaternion
        // step the game's camera actually applies. Measured per tick by the
        // view sampler, used to scale the next step by its reciprocal.
        static float sPrevStepDeg = 0.f;
        static float sViewK = 1.f;
        if (players.count == 0) return;

        FFPlayer *lp = [reader localPlayer];
        if (!lp || !lp.alive) return;
        // #213 — HP 0 while `alive` is still YES (the corpse latch takes a
        // moment). Aiming from a dead body is 10-25 m off and looks exactly
        // like "the aim flies at a fixed spot".
        if (lp.hp <= 0) {
            static CFAbsoluteTime sDeadLog = 0;
            CFAbsoluteTime td = CFAbsoluteTimeGetCurrent();
            if (td - sDeadLog > 3.0) {
                sDeadLog = td;
                void (^hd)(NSString *) = reader.logHandler;
                if (hd) hd([NSString stringWithFormat:
                    @"aim(245): local hp=%d — dead, aim gated", lp.hp]);
            }
            return;
        }

        CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
        // #161: keep resolving / driving the camera yaw+pitch — the channel
        // the game itself reads when it builds a shot.
        [reader camRotTick];

        // #204 — keep the 60 Hz head ring WARM for the body we aimed at
        // last, even between bursts. The tracker needs ~1.6 s of that
        // body's feet before it can resolve a lagging head chain (a
        // read that answers where the enemy stood a second ago is only
        // usable if we still have that second of feet). Without this the
        // first burst after every pause would run on an empty ring and
        // fall back to the pose table — exactly the hOK=0 lines in the
        // 21:06 log.
        if (sPrimeAddr) {
            for (FFPlayer *pp in players) {
                if (pp.address != sPrimeAddr) continue;
                FFVector3 ph = {0.f, 0.f, 0.f}, pv = {0.f, 0.f, 0.f};
                float pl = 0.f;
                [reader ffHeadTrackTick:pp outHead:&ph outVel:&pv outLagS:&pl];
                break;
            }
        }

        // ---- engagement ------------------------------------------------
        // #143: aimbot engages ONLY while SHOOTING — the fire signal
        // (m_FireController.IsButtonDown + m_CrossHairCtrl.m_IsFiring),
        // never the ADS/scope flag (scoping alone must not aim), never
        // always-on. A short firing-hold window rides through a single
        // recoil/telemetry flap so a burst is never cut off mid-way —
        // #152 shortens it to 0.30 s so the bot steers right up to the
        // #155: aim must STOP IMMEDIATELY when the shot ends — the
        // trigger is read EVERY tick and the bot steers ONLY while the
        // trigger is live. No firing-window, no recoil hold, no decay:
        // the moment the release is observed the next tick returns and
        // the crosshair is left to the game. The old 0.30 s window +
        // 0.40 s recoil hold was exactly the "aim stuck after firing"
        // the user kept reporting.
        int trigAim = 0;
        BOOL trigFire = [reader readFireState:&trigAim];
        static BOOL  sSawTrigger = NO;
        static CFAbsoluteTime sAimIdleLog = 0;
        // #179 — ENGAGEMENT. `m_FireController.IsButtonDown` is 1 only on the
        // frames the game holds the trigger; on a semi-auto weapon that is
        // one frame per shot, so the old hard gate gave the aim a single
        // tick per bullet and the crosshair never had time to climb to the
        // head ("bắn xong là aim thôi lên đầu"). Two additions, both
        // conservative:
        //   * aimHoldSecs — keep the gate open ~0.15 s after the last seen
        //     fire sample, which bridges a semi-auto burst without dragging
        //     the aim past the end of the shooting (the 12:02/12:15 reports
        //     show fire=1 only ~1 sample in 5).
        //   * aimOnAds — engaging while the scope/ADS is up is what the
        //     player expects, and the shot direction is the same channel.
        static CFAbsoluteTime sLastFireAt = 0;
        static BOOL sSilentSaved293 = NO;            // #293 silent-aim saved quat
        static float sSilentQ293[4] = {0.f, 0.f, 0.f, 1.f};
        if (trigFire) { sSawTrigger = YES; sLastFireAt = nowT; }
        float holdS = cfg.aimHoldSecs > 0.f ? cfg.aimHoldSecs : 0.15f;
        BOOL holdFire = (sLastFireAt > 0.0 &&
                         (nowT - sLastFireAt) <= (CFAbsoluteTime)holdS);
        // #274 — AIM ONLY WHILE FIRING OR SCOPED (user order: "Sửa aim
        // aim chỉ bắn hoặc mở scope thì mới aim"). Build-273's engage-
        // on-FOV-presence steered the crosshair all the time while
        // running around (22:13 log: `f=0 a=0 wrote=1` on every lock
        // line) — rejected. The trigger source is healthy again (273's
        // self-heal: fireDiag reads fb/cb=1 whenever the user actually
        // shoots, adsEdge ads=1 when the scope opens), so the gate is
        // simply:
        //   firing (incl. the 0.15 s semi-auto burst hold) → AIM
        //   scope / ADS open (trigAim)                     → AIM
        //   neither → NO lock, NO steering, and the game's own aim
        //   catch is handed straight back (the watchdog sees the
        //   released lock and restores it within 0.4 s).
        // Scope engages UNCONDITIONALLY (not behind aimOnAds) — the
        // user's order makes "mở scope thì aim" a hard rule.
        // #276 — SCOPE ENGAGES EVEN WHEN THE TRIGGER READER IS DEAD. The
        // 07:21 session scoped 4× (`scope zoom on: Z=2.16` — the VP matrix
        // OBSERVES it) while fireDiag was stuck at `sf=0x0 bad … fire/ADS
        // undetectable` → trigAim stayed 0 → the aim never engaged once.
        // The user's order is unconditional ("mở scope thì mới aim") and the
        // observed matrix zoom is a real, measured signal — scopedViewActive
        // (focal > 1.02) cannot disagree with what is on screen.
        BOOL scopeByZoom = [reader scopedViewActive];
        BOOL engageTrig = trigFire || holdFire || (trigAim != 0) || scopeByZoom;
        if (!engageTrig) {
            [reader ffSetAimLock:0];   // release the lock → game's catch returns
            sAimCandAt287 = 0;         // #287 — real release: restore promptly
            if (sSilentSaved293) {     // #293 silent: hand the aim quat back untouched
                uint64_t qa293 = lp.address + OFF_PLAYER_AIM_QUAT;
                [[FFMemory shared] write:qa293 from:sSilentQ293 size:16];
                [[FFMemory shared] write:qa293 from:sSilentQ293 size:16];
                sSilentSaved293 = NO;
            }
            if (nowT - sAimIdleLog > 4.0) {
                sAimIdleLog = nowT;
                void (^h)(NSString *) = reader.logHandler;
                if (h) h([NSString stringWithFormat:
                    @"aim(254) idle: fire=%d ads=%d hold=%d z=%.2f — aim runs "
                    @"only while firing or scoped",
                    trigFire, trigAim, holdFire ? 1 : 0,
                    (double)[reader effectiveZoom]]);
            }
            return;
        }

        // ---- screen geometry ------------------------------------------
        // #99: landscape-locked app → centre is (MAX/2, MIN/2). The old
        // portrait centre (207,368) put every target outside the cone.
        CGRect sb = [UIScreen mainScreen].bounds;
        CGFloat W = MAX(sb.size.width, sb.size.height);
        CGFloat H = MIN(sb.size.width, sb.size.height);
        CGPoint screenCenter = CGPointMake(W / 2, H / 2);
        [reader setScreenW:(float)W h:(float)H];
        // beginFrameVP re-reads the whole 16-float VP matrix; the ESP
        // pump already refreshes it at 60 Hz, so sample it at 30 Hz here
        // (the scoped zoom is eased, 30 Hz is imperceptible).
        static int sVpTick = 0;
        if ((sVpTick++ & 1) == 0) [reader beginFrameVP];

        // ---- #136 quaternion convention calibration -------------------
        // Unity stores pitch positive = looking DOWN, so a target above
        // the crosshair needs a NEGATIVE pitch. Some builds (or a
        // re-purposed field) use the opposite sign. Rather than guess,
        // compare the quaternion the game currently holds with the look
        // direction taken from the validated VP matrix (fallback:
        // m_CurrentRotateDirection) and pick the sign that reproduces it.
        // Runs once per session.
        static int sPitchSign = 0;
        static BOOL sPitchCalibTried = NO;
        // Chỉ dò khi không ngắm: khi scope mở, quaternion aim có thể
        // lệch khỏi hướng nhìn (ADS offset) → so sánh sẽ sai dấu.
        if (sPitchSign == 0 && !sPitchCalibTried && cfg.aimPitchSign == 0 &&
            ![reader adsActive]) {
            sPitchCalibTried = YES;
            float vf[3] = {0.f, 0.f, 0.f};
            BOOL haveV = [reader viewForward:vf];
            if (!haveV) {
                FFMemory *cm = [FFMemory shared];
                float rd[3] = {0.f, 0.f, 0.f};
                if ([cm read:lp.address + OFF_PLAYER_ROTATE_DIR to:rd size:12] &&
                    isfinite(rd[0]) && isfinite(rd[1]) && isfinite(rd[2])) {
                    float rl = sqrtf(rd[0]*rd[0] + rd[1]*rd[1] + rd[2]*rd[2]);
                    if (rl > 1e-3f) {
                        vf[0] = rd[0]/rl; vf[1] = rd[1]/rl; vf[2] = rd[2]/rl;
                        haveV = YES;
                    }
                }
            }
            if (haveV) {
                float qc[4] = {0.f, 0.f, 0.f, 1.f};
                if ([[FFMemory shared] read:lp.address + OFF_PLAYER_AIM_QUAT
                                        to:qc size:16]) {
                    float ql = sqrtf(qc[0]*qc[0] + qc[1]*qc[1] + qc[2]*qc[2] + qc[3]*qc[3]);
                    if (ql > 0.5f && ql < 2.f) {
                        for (int i = 0; i < 4; i++) qc[i] /= ql;
                        FFAimVec3 u = [FFAim forwardFromQuat:qc];
                        // forwardFromQuat là nghịch đảo của
                        // quatFromDir(..., -1). Nếu nó trả về đúng hướng
                        // nhìn hiện tại (u.y cùng dấu vf.y) thì quaternion
                        // của game dùng convention Unity (pitch dương =
                        // nhìn xuống) → pitchSign = -1. Ngược dấu → đảo.
                        if (fabsf(vf[1]) > 0.05f)
                            sPitchSign = (u.y * vf[1] > 0.f) ? -1 : 1;
                    }
                }
            }
            if (sPitchSign == 0) sPitchSign = -1;
            void (^hCal)(NSString *) = reader.logHandler;
            if (hCal)
                hCal([NSString stringWithFormat:@"aim: quaternion pitchSign=%d (auto)", sPitchSign]);
        }
        int pitchSign = (cfg.aimPitchSign != 0) ? cfg.aimPitchSign : sPitchSign;
        // #135: while scoped the same ANGLE covers zs× more pixels, so the
        // lock radius and the circle drawn by FFOverlay must both scale.
        float fovPx = [reader aimRadiusPxForFov:cfg.aimFov
                                         width:(float)W
                                        height:(float)H];

        // #155: only enemies are ever locked — mates are SKIPPED even in
        // FFA/training (where the game shares a TeamColorStr): the user
        // wants the aimbot to hit enemies and skip teammates unconditionally.
        FFPlayer *best = nil;
        float bestDist = 1e9f;
        float bestWorld = 1e9f;
        // #132 sticky near-first lock (applied after the loop)
        static uint64_t sAimLockAd = 0;
        // #229 — CONE-GRACE clock: the last time the CURRENT lock was
        // inside the 93 px ring. While it is younger than 0.75 s the
        // lock survives an out-of-ring tick (see the grace branch in
        // the loop) instead of being handed to whichever neighbour is
        // on screen mid-slew.
        static CFAbsoluteTime sLockInConeAt = 0;
        FFPlayer *lockP = nil;
        float lockDist = 1e9f, lockWorld = 1e9f;

        // #150: per-gate rejection counters — the aimbot's "where is the
        // aim steered" answer lives in these. Logged ~1 Hz.
        int rAlive = 0, rSelf = 0, rMate = 0, rFar = 0, rOff = 0, rCone = 0, rOK = 0;
        int rNoMeas = 0;   // #230: head older than 0.8 s — not lockable
        // #238 — nearest-reject diagnostics for the !best line: which
        // body came CLOSEST on screen, rejected by which gate, and how
        // stale its last measurement is. Build-237 printed only
        // "inFov=0" (the gates counter line lives inside the lock
        // block, so a never-locking session printed NO counts at all).
        NSString *nearMeasName = nil, *nearConeName = nil;
        float nearMeasDist = 1e9f, nearMeasAge = 0.f, nearConeDist = 1e9f;

        // #275 — IN-FRONT GUARD (required now that the cone is gone): a
        // point BEHIND the camera can still produce finite w2sX coordinates
        // (the VP mirror image), and steering onto a mirrored projection
        // would turn the view the WRONG way — a wrong serve is worse than
        // no serve. The head must lie in front of the live view direction.
        float vf275[3] = {0.f, 0.f, 0.f};
        BOOL haveVF275 = [reader viewForward:vf275];
        float eye275[3] = {0.f, 0.f, 0.f};
        BOOL haveEye275 = [reader projEye:eye275 ageS:NULL];
        float eyeX275 = haveEye275 ? eye275[0] : lp.headPos.x;
        float eyeY275 = haveEye275 ? eye275[1] : lp.headPos.y;
        float eyeZ275 = haveEye275 ? eye275[2] : lp.headPos.z;

        for (FFPlayer *p in players) {
            if (!p.alive) { rAlive++; continue; }
            if (p.address == lp.address) { rSelf++; continue; }   // never lock SELF
            if (p.isTeammate) { rMate++; continue; }   // #155: never a teammate
            // Eye→target distance recomputed from live positions (the
            // cached p.distance is only refreshed by the 2 Hz scan; a
            // stale value could pick the wrong of two close enemies).
            float wdx = p.worldPos.x - lp.headPos.x;
            float wdy = p.worldPos.y - lp.headPos.y;
            float wdz = p.worldPos.z - lp.headPos.z;
            float pDist = sqrtf(wdx * wdx + wdy * wdy + wdz * wdz);
            if (cfg.espMaxDistance > 0 && pDist > cfg.espMaxDistance) { rFar++; continue; }
            // ============================================================
            // #230 — MEASURED-ONLY CANDIDATES. The stance table and the
            // stale seeded offset are gone: a candidate is only lockable
            // while it has a TRUE head measurement (headMeasAt, stamped
            // by the measured rungs in refreshHeadFor / the tracker)
            // younger than 0.8 s. No measurement ⇒ no lock ⇒ no aim —
            // the user's explicit rule ("lấy được toạ độ thì aim, không
            // được thì thôi"), never a fixed-height guess.
            // ============================================================
            // #251 — pick reach 0.8 s → 5.0 s: the pump measures each
            // body every ~2–4 s (device log 22:47), so the old 0.8 s
            // window made the lock impossible ~70 % of the time
            // ("aim lúc được lúc không") even though rung 8 can serve
            // the measured coordinate for 5 s. The ladder's column
            // check still refuses a coordinate that no longer sits on
            // the body — the reach window only decides WHO can be
            // locked, never WHERE the aim points.
            if (!(p.headMeasAt > 0) || (nowT - p.headMeasAt) > 5.0) {
                rNoMeas++;
                // #238: remember the closest meas-rejected body (its
                // headPos may still be the scan-time table value — the
                // distance is diagnostic, the AGE is the verdict).
                if (p.headPos.x != 0.f || p.headPos.y != 0.f || p.headPos.z != 0.f) {
                    CGPoint hsN = FFESPHipProject(reader, p.headPos,
                                                  [reader screenW], [reader screenH]);
                    if (isfinite(hsN.x) && isfinite(hsN.y) && hsN.x > -9990.f) {
                        float ndx = (float)hsN.x - (float)screenCenter.x;
                        float ndy = (float)hsN.y - (float)screenCenter.y;
                        float nd = sqrtf(ndx * ndx + ndy * ndy);
                        if (nd < nearMeasDist) {
                            nearMeasDist = nd;
                            nearMeasName = p.name;
                            nearMeasAge = (p.headMeasAt > 0)
                                ? (float)(nowT - p.headMeasAt) : 999.f;
                        }
                    }
                }
                [reader ffHeadMissDiag:p dist:pDist];   // #232/#233: inventory / 10 s
                continue;
            }
            // #155: project the REAL head target — knocked-aware (0.55 m
            // prone / 1.6 m standing) — so the cone gate, the quat and the
            // ESP box all agree on the same point. #152's 0.8 m box-center
            // hack made the cone reject prone enemies whenever the offset
            // drifted, while the aim itself flew at a different point.
            // 2026-12-18: the cone gate, the sticky-lock test and the aim
            // point are the SAME point — the live head bone (headPos).
            // Using worldPos + a constant here was the reason a crouching
            // or knocked enemy never entered the cone at head height.
            // #164: gate in HIP space (FFESPHipProject) — the same space
            // the FOV ring is drawn in — NOT raw w2sX: while scoped the
            // raw projection inflates every offset by the magnification,
            // the ring (hip px) stayed put and almost everything was
            // cone-rejected ("aim/ESP lệch khi mở scope"). Boxes are a
            // separate TRUE projection (FFESPProject). Steering further
            // below still uses the true w2sX residual.
            // #275 — IN-FRONT TEST (see the guard above): behind the
            // camera the projection is a mirror image — never lock it.
            if (haveVF275) {
                float fdot = (p.headPos.x - eyeX275) * vf275[0] +
                             (p.headPos.y - eyeY275) * vf275[1] +
                             (p.headPos.z - eyeZ275) * vf275[2];
                if (fdot < 0.05f) { rOff++; continue; }
            }
            CGPoint hs = FFESPHipProject(reader, p.headPos,
                                         [reader screenW], [reader screenH]);
            if (!isfinite(hs.x) || !isfinite(hs.y) || hs.x < -9990.f) { rOff++; continue; }
            float dx = (float)hs.x - (float)screenCenter.x;
            float dy = (float)hs.y - (float)screenCenter.y;
            float dist = sqrtf(dx * dx + dy * dy);
            // #277 — HEAD-IN-FOV-RING ONLY (user order: "sửa aim bot để
            // aim chỉ aim với các địch có head ở trong vòng fov"). Build-275
            // removed the deviation limit entirely, and the 10:01 log shows
            // exactly what that produced: the lock steered at heads 100–
            // 6600 px OUTSIDE the 92 px ring (`scr=(6653,64) err=44.9deg`,
            // `scr=(66,247) err=40.6deg`, `scr=(-135,208)`) — long slow
            // slews onto off-ring heads that also starved the catch speed.
            // The order is explicit and newest, so the ring is a HARD GATE
            // again: a candidate is lockable ONLY while its MEASURED head
            // projects inside the same circle the overlay draws (the ring
            // radius and this test come from the one function
            // aimRadiusPxForFov — "the drawn ring and the lock cone can
            // never disagree"; the ring is hip-space, so the gate is the
            // same ANGLE scoped or hip-fire).
            // The user's aimFov setting still drives the ring size (and
            // therefore this gate) — that is the user-controlled knob.
            // Anti-flicker: the CURRENT lock survives up to 15 % outside
            // the ring so a head sitting exactly on the edge does not
            // drop/re-lock every tick; a NEW lock must be strictly inside.
            // Engage is unchanged (fire/scope only) — this gate decides
            // WHO is lockable, never WHEN the aim runs.
            BOOL inRing277  = (dist <= fovPx);
            BOOL keepBand277 = (p.address == sAimLockAd) &&
                               (dist <= fovPx * 1.15f);
            if (!inRing277 && !keepBand277) {
                rCone++;   // #277 — real rejection: head outside the ring
                if (dist < nearConeDist) {
                    nearConeDist = dist;
                    nearConeName = p.name;
                }
                continue;   // not lockable this tick
            }
            rOK++;
            if (p.address == sAimLockAd) {
                lockP = p; lockDist = dist; lockWorld = pDist;
                sLockInConeAt = nowT;     // still-on-screen bookkeeping
            }
            // #132 NEAR-FIRST (world distance decides; screen distance
            // only breaks ties) — screen-nearest flickered between close
            // enemies under recoil.
            // #141: compare LIVE eye→target distance, not the 0.5 s-stale
            // cached p.distance (that is what picked the wrong target and
            // dragged the aim off-center against a moving enemy).
            if (!best || pDist < bestWorld ||
                (pDist == bestWorld && dist < bestDist)) {
                best = p; bestWorld = pDist; bestDist = dist;
            }
        }
        // #287 — feed the assist watchdog: an enemy is lockable RIGHT
        // NOW (in-ring, gates passed). The catch must stay yielded
        // across target switches while this keeps updating.
        if (rOK > 0) sAimCandAt287 = nowT;
        // #258 — TELEPORT/RECYCLE UNSTICK. A target whose position jumps
        // > 25 m in one tick is not the body we locked (entity recycle,
        // respawn, death cam) — the 11:45 log sat ~3 s on a 94 m-jumped
        // lock while hold[none] climbed ("aim lúc được lúc không"). The
        // jump guard below stamps this clock; for the next 0.5 s neither
        // the anti-flicker sticky nor the dwell may resurrect the old
        // lock — a measured enemy in the cone takes over immediately.
        static CFAbsoluteTime sTgtRecycleAt = 0;
        BOOL tgtRecycled = (nowT - sTgtRecycleAt) < 0.5;
        // #132 sticky: keep the previous target while it stays within
        // 15% of the nearest candidate (anti-flicker); a clearly closer
        // enemy takes over.
        // #138: while scoped the same world distance fits into much
        // fewer pixels — tighten the anti-flicker allowance so the
        // lock does NOT drift to a second enemy under the zoom.
        BOOL scoped = [reader scopedViewActive]; // #144: YES while scoped
        float stickyPct = scoped ? 1.04f : 1.15f;
        if (lockP && best && lockP != best && !tgtRecycled &&
            lockWorld <= bestWorld * stickyPct) {
            best = lockP; bestDist = lockDist; bestWorld = lockWorld;
        }
        // #185 — MINIMUM DWELL. The 12:45 log shows the aim converging
        // perfectly whenever a target survives 2–3 ticks
        //   scr=(369,207) err=0.2 / scr=(368,207) err=0.0 / scr=(365,198) err=1.3
        // and then immediately being handed to another enemy
        //   Bảokhánh → giabaookpl → ah.tệ.vl™ → Cớpnèhjhj → meok7R4_ …
        // The 15% near-first stickiness cannot stop this: the enlarged
        // cone (the camera is being pulled onto a target, so its
        // neighbours enter the 93 px ring) contains four enemies whose
        // world distances differ by far more than 15%. Every switch costs
        // one full re-solve, so the crosshair reads as "never locks".
        // Hold the current target for DWELL seconds unless it disappears
        // (dead / out of cone / teammate) — near-first still decides who
        // wins once the dwell expires.
        {
            static uint64_t sDwellAd = 0;
            static CFAbsoluteTime sDwellAt = 0;
            // #207 — THE DWELL WAS TOO SHORT. #185 chose 0.55 s, and the
            // 21:34 log shows the aim still handing the lock over about
            // once a second, end to end:
            //   lock VUA.khung (dist=5m) → luv iu iem (33m) → ⚡cẹ⚡bản⚂
            //   (2m) → hilehuy (16m) → ✘✔1 (15m) … one per second, while
            //   the targets stand 2–33 m apart.
            // Every hand-over re-solves from a new head and resets the
            // lead + tracker (trk=0), which is exactly the "aim nhảy loạn,
            // không dính đầu" the user reports. 2.0 s is long enough for
            // the loop to converge and land shots, and it still yields to
            // an enemy that walks right in front of us (the 0.4× rule).
            const CFAbsoluteTime DWELL = 2.0;
            BOOL muchCloser = lockP && best && lockP != best &&
                              bestWorld < lockWorld * 0.40f;
            if (lockP && sDwellAd == lockP.address &&
                (nowT - sDwellAt) < DWELL && !muchCloser && !tgtRecycled) {
                best = lockP; bestDist = lockDist; bestWorld = lockWorld;
            }
            if (!best || best.address != sDwellAd) {
                sDwellAd = best ? best.address : 0;
                sDwellAt = nowT;
            }
        }
        {
            uint64_t prevLock = sAimLockAd;
            sAimLockAd = best ? best.address : 0;
            // #229 — bookkeeping for the cone-grace clock: a NEW lock
            // was picked inside the ring this very tick (start its
            // clock now); losing the lock resets it so the next pick
            // cannot inherit a stale grace window.
            if (!sAimLockAd) sLockInConeAt = 0;
            else if (sAimLockAd != prevLock) sLockInConeAt = nowT;
        }
        // #274 — the engage decision already happened BEFORE the scan
        // (trigger-only: firing or scoped). Reaching this line means the
        // aim is engaged; an empty candidate list falls into the existing
        // hold[none] handling below.
        // #155: head-position refresh — the aim tick re-reads the CHOSEN
        // target's world position at ~30 Hz on the aim queue (the same
        // queue the aim write rides), decoupled from the ESP pump's 30 Hz
        // pos phase. A running/strafing enemy is tracked at up to 30 Hz by
        // aim regardless of how stale the ESP scan is; the ESP fps loop
        // is left completely alone (one read per ~33 ms, not 60).
        static CFAbsoluteTime sHeadRefreshAt = 0;
        static CFAbsoluteTime sHeadLogAt = 0;
        // #156 (log 16:04): 30 Hz target refresh is half the aim rate, so
        // half of the 60 Hz ticks steered toward a position that was up to
        // 33 ms old — a running enemy outran the loop ("aim bắt không
        // kịp"). The chosen target is now re-read on EVERY aim tick.
        // #205 — publish the lock so the ESP overlay draws ITS dot from the
        // same measured head the aim uses (one number, one source).
        [reader ffSetAimLock:(best ? best.address : 0)];

        // ============================================================
        // #211 — SEED EVERY CANDIDATE'S HEAD, NOT JUST THE LOCKED ONE.
        // 22:42 log on build 210: `headTrk(204): fresh=0% carried=0` on
        // EVERY line and `hSrc=table` on every lock, while the same log
        // shows the rig path returning a real remote head
        // (`posePos: TrìnhqanwHai +0x710 head=(6.58,13.60,82.96) dy=1.34
        //   dx=0.00 dz=0.00` — dx/dz 0.00 = the point is on that body's own
        // column). The tracker only ever polled the LOCKED body, and the
        // lock changes target every 1–2 s, so a fresh lock always started
        // with no history and fell back to the stance table.
        // One candidate per tick, round-robin: a full sweep of 14 bodies
        // takes ~0.23 s at 60 Hz for ~16 reads each — free.
        // ============================================================
        {
            static NSUInteger sSeedI = 0;
            NSUInteger pc2 = players.count;
            for (NSUInteger k = 0; k < pc2; k++) {
                NSUInteger idx = (sSeedI + k) % pc2;
                FFPlayer *q = players[idx];
                if (!q || !q.alive) continue;
                if (q.address == lp.address || q.isTeammate) continue;
                if (best && q.address == best.address) continue;  // already polled
                FFVector3 h2 = {0.f, 0.f, 0.f}, v2 = {0.f, 0.f, 0.f};
                float lg2 = 0.f;
                BOOL tk2 = [reader ffHeadTrackTick:q outHead:&h2 outVel:&v2 outLagS:&lg2];
                if (tk2) {
                    // #230: a real measurement — publish it on the object
                    // too, so the pick's cone projects THIS head instead
                    // of the scan-time table value that may still sit in
                    // headPos when refreshHeadFor missed this cycle.
                    q.headMeasAt = nowT;
                    q.headPos    = h2;
                    q.headHeight = h2.y - q.worldPos.y;
                    q.headBoneOK = YES;
                }
                sSeedI = idx + 1;
                break;
            }
        }
        if (best && nowT - sHeadRefreshAt >= 1.0f / 60.f) {
            sHeadRefreshAt = nowT;
            FFPlayer *t = best;
            FFPosCache pc = t.posCache;
            FFVector3 wp = [reader readWorldPosC:t.address cache:&pc];
            t.posCache = pc;
            if (isfinite(wp.x) && isfinite(wp.y) && isfinite(wp.z) &&
                !(wp.x == 0 && wp.y == 0 && wp.z == 0) && fabsf(wp.x) <= 2000.f && fabsf(wp.z) <= 2000.f) {
                // ============================================================
                // #202 — THE AIM POINT JUMPED BECAUSE THE FEET JUMPED.
                // This is the "vị trí bị di chuyển theo esp, không gắn vào
                // đầu" complaint. The locked target's own position, one
                // second apart, in the 20:46 log:
                //     tgt = [-16.1,8.4,78.0]  →  [-13.2,8.5,82.3]   = 5.2 m
                //     tgt = [ -7.1,12.3,85.9] →  [ -7.3,11.7,87.7]   = 2.1 m
                // while the enemy was walking at ~1 m/s, and the same log
                // records `posePos: MISS … lat=6.10 / 7.23 / 21.5 / 40.2`
                // — the graph pairs returning a point metres away from the
                // feet, i.e. the FEET read itself is the unstable one.
                // A body moving at 6 m/s covers 0.10 m per 60 Hz tick, so
                // anything over 2 m between two ticks is a bad read, not
                // motion. Hold the last good position for that tick (the
                // jump guard expires after 0.25 s so a real respawn still
                // re-latches), and the aim point stops teleporting.
                static uint64_t sTgtGEnt = 0;
                static FFVector3 sTgtGP = {0.f, 0.f, 0.f};
                static CFAbsoluteTime sTgtGAt = 0;
                static int sTgtGRej = 0, sTgtGRejMax = 0;
                static CFAbsoluteTime sTgtGLog = 0;
                float gdt = (float)(nowT - sTgtGAt);
                BOOL sameE = (t.address == sTgtGEnt);
                float gjx = wp.x - sTgtGP.x, gjy = wp.y - sTgtGP.y,
                      gjz = wp.z - sTgtGP.z;
                float gj = sqrtf(gjx * gjx + gjy * gjy + gjz * gjz);
                if (sameE && gdt < 0.25f && gj > 2.0f) {
                    sTgtGRej++;
                    if (gj > 25.0f) sTgtRecycleAt = nowT;   // #258 unstick
                    if (sTgtGRej > sTgtGRejMax) sTgtGRejMax = sTgtGRej;
                    wp = sTgtGP;                 // keep the last good feet
                    if (nowT - sTgtGLog > 5.0) {
                        sTgtGLog = nowT;
                        void (^hg)(NSString *) = reader.logHandler;
                        if (hg) hg([NSString stringWithFormat:
                            @"aim: target position jump %.1fm rejected "
                            @"(kept %.1f,%.1f,%.1f, %d in a row, max %d)",
                            gj, wp.x, wp.y, wp.z, sTgtGRej, sTgtGRejMax]);
                    }
                } else {
                    sTgtGRej = 0;
                    sTgtGP = wp; sTgtGAt = nowT; sTgtGEnt = t.address;
                }
                t.worldPos = wp;
                // ============================================================
                // #204 — HEAD POSITION CHECKED AT 60 Hz, ON ITS OWN PATH.
                // ============================================================
                // The tracker (FFGameReader ffHeadTrackTick:) keeps this
                // body's last 1.6 s of FEET plus the measured
                // head-minus-feet offset. It reads the same proven chains,
                // but instead of rejecting a point that is metres from the
                // current feet it asks WHICH FEET SAMPLE the point belongs
                // to — the 21:07 log showed the rejected +0x710 answer was
                // exactly where `k14chandimn` had been one second earlier
                // (dy=1.34, lat=8.27 → feet at 21:07:25 were (13.2,9.2,26.2)).
                // A late read of the RIGHT head now yields a usable offset
                // instead of another tick of `feet + 1.34`.
                //
                // `aim(150) lock … hOK=0` on 61 % of aim ticks is what the
                // user experiences as "aim không gắn vào đầu". This makes
                // hOK=1 the normal case, at aim rate.
                {
                    FFVector3 th = {0.f, 0.f, 0.f}, tv = {0.f, 0.f, 0.f};
                    float tlag = 0.f;
                    FFVector3 chainHead = {0.f, 0.f, 0.f}; // #215
                    FFVector3 looseHead = {0.f, 0.f, 0.f}; // #216
                    float looseLat = 0.f;
                    // #230 — LADDER REWRITE: measured sources only.
                    // The stance table (rung 3), the stale seeded offset
                    // (rung 4) and the off-column loose synthesis are
                    // DELETED — they are the "aim cố định vào đâu đó"
                    // the user banned. Default every tick to "no head":
                    // if no rung answers, the gate below holds the aim.
                    // #246 — rung 0 (real bone, src=9) is tried FIRST;
                    // the rungs below only run when the bone fields are
                    // momentarily unreadable (spawn / avatar swap).
                    // prevHead: refreshHeadFor's entry write puts the
                    // TABLE into headPos before its own rungs run, so a
                    // failed ladder must restore the last measured point
                    // instead of leaking that table into the aim.
                    FFVector3 prevHead = t.headPos, prevChest = t.chestPos;
                    BOOL prevOK = t.headBoneOK;
                    CFAbsoluteTime measBefore = t.headMeasAt;   // #230: rung-2 fresh-stamp test (double — a float cannot hold an absolute time)
                    sTrkSrc = 0;
                    // ============================================================
                    // #246 — RUNG 0: THE REAL HEAD BONE (BoneOffsets.md
                    // 2026-12-22, symbol-verified — "KHÔNG ĐOÁN").
                    //   Player+0xA98 AEBHJNEMBIC = get_HeadBoneTransform()
                    //                   → rig "bone_Head"
                    //   Player+0x720 HMLALBOMDAL = GetHeadTF() (alias)
                    // node+0x10 → managed Transform → world via the bone's
                    // OWN native matrix entry (root-anchored layout latch).
                    // This is the skull the game registers hits on. Every
                    // rung below is a proxy that can lag (pose buffers),
                    // alias a neighbour (graph pairs) or synthesise a
                    // height (tables) — the classic "aim về một chỗ khác
                    // hoàn toàn với vị trí đầu thật". Real bone wins;
                    // src=9.
                    // ============================================================
                    FFVector3 rbh = {0.f, 0.f, 0.f}, rbc = {0.f, 0.f, 0.f};
                    BOOL realBone = [reader ffRealBoneFor:t head:&rbh chest:&rbc];
                    if (realBone) {
                        t.headPos    = rbh;
                        t.headHeight = rbh.y - wp.y;
                        t.headBoneOK = YES;         // measured bone, not a table row
                        t.stanceDown = (t.headHeight < 1.15f) ? YES : NO;
                        if (rbc.x != 0.f || rbc.y != 0.f || rbc.z != 0.f) {
                            t.chestPos = rbc;       // the real chest node too
                        } else {
                            t.chestPos = (FFVector3){
                                wp.x + (rbh.x - wp.x) * 0.72f,
                                wp.y + (rbh.y - wp.y) * 0.72f,
                                wp.z + (rbh.z - wp.z) * 0.72f };
                        }
                        // #289 — velocity from consecutive measured samples
                        // of this body (was: zeroed every tick → src=9 heads
                        // never led or glided). Same-tick read: lag = dt/2.
                        if (t.address == sBonePrevAddr && sBonePrevAt > 0) {
                            float dtB = (float)(nowT - sBonePrevAt);
                            if (dtB > 0.008f && dtB < 0.10f) {
                                float vxB = (rbh.x - sBonePrevPt.x) / dtB;
                                float vyB = (rbh.y - sBonePrevPt.y) / dtB;
                                float vzB = (rbh.z - sBonePrevPt.z) / dtB;
                                float spB = sqrtf(vxB*vxB + vyB*vyB + vzB*vzB);
                                if (spB < 12.f) {
                                    sBoneVel[0] += (vxB - sBoneVel[0]) * 0.35f;
                                    sBoneVel[1] += (vyB - sBoneVel[1]) * 0.35f;
                                    sBoneVel[2] += (vzB - sBoneVel[2]) * 0.35f;
                                    float spE = sqrtf(sBoneVel[0]*sBoneVel[0] +
                                                      sBoneVel[1]*sBoneVel[1] +
                                                      sBoneVel[2]*sBoneVel[2]);
                                    if (spE < 0.20f) {
                                        sBoneVel[0] = sBoneVel[1] = sBoneVel[2] = 0.f;   // static head: stay pinned, no noise-chase
                                    } else {
                                        sTrkVel[0] = sBoneVel[0];
                                        sTrkVel[1] = sBoneVel[1];
                                        sTrkVel[2] = sBoneVel[2];
                                        sTrkHave = YES;
                                        sTrkLag = dtB * 0.5f;
                                    }
                                } else {
                                    sBoneVel[0] = sBoneVel[1] = sBoneVel[2] = 0.f;   // teleport/respawn snap: drop the estimate
                                }
                            }
                        }
                        if (t.address != sBonePrevAddr) sBoneVel[0] = sBoneVel[1] = sBoneVel[2] = 0.f;
                        sBonePrevPt = rbh; sBonePrevAt = nowT; sBonePrevAddr = t.address;
                        sTrkSrc = 9;
                        t.headMeasAt = nowT;
                        sMeasStore(t.address, rbh, wp, nowT);   // #250
                        sPrimeAddr = t.address;
                    } else if ([reader ffHeadTrackTick:t outHead:&th outVel:&tv outLagS:&tlag]) {
                        t.headPos    = th;
                        t.headHeight = th.y - wp.y;
                        t.headBoneOK = YES;         // measured, not a table row
                        t.stanceDown = (t.headHeight < 1.15f) ? YES : NO;
                        t.chestPos   = (FFVector3){
                            wp.x + (th.x - wp.x) * 0.72f,
                            wp.y + (th.y - wp.y) * 0.72f,
                            wp.z + (th.z - wp.z) * 0.72f };
                        sTrkVel[0] = tv.x; sTrkVel[1] = tv.y; sTrkVel[2] = tv.z;
                        sTrkHave = YES; sTrkLag = tlag;
                        sTrkSrc = 1;
                        t.headMeasAt = nowT;   // #230
                        sMeasStore(t.address, th, wp, nowT);   // #250
                        sPrimeAddr = t.address;
                    } else if ([reader ffPosePos:t.address feet:wp
                                              out:&chainHead] &&
                               // #223 — a pose-chain height outside the
                               // pose's own family (e.g. dy=1.71 while
                               // standing) is a phantom: fall through
                               // instead of aiming above the head.
                               FFHeadHeightInFamily(chainHead.y - wp.y, t)) {
                        // ============================================================
                        // #215 — LEVEL 2 IS THE +0x710 POSE CHAIN, NOT THE BONE DICT.
                        // The 23:42 log proves which read answers:
                        //   posePos: ALP Meper￿ +0x710 head=(12.81,9.69,85.92)
                        //            dy=1.34 dx=-0.08 dz=0.05 stand     ← 36 % of ticks
                        //   bones: … all floats 0 / k2=[…] h2=0x…           ← the dict
                        //          is EMPTY on this build (`bone=0`), so
                        //          `refreshHeadFor:` returns nothing and
                        //          every lock fell through to `hSrc=table`
                        //          with `off=(0.00,1.34,0.00)`.
                        // `dx=-0.08 dz=0.05` in that line is the lateral
                        // component the user asked about: small, but it is a
                        // MEASUREMENT, and it moves.
                        // ============================================================
                        t.headPos    = chainHead;
                        t.headHeight = chainHead.y - wp.y;
                        t.headBoneOK = YES;
                        t.stanceDown = (t.headHeight < 1.15f) ? YES : NO;
                        t.chestPos   = (FFVector3){
                            wp.x + (chainHead.x - wp.x) * 0.72f,
                            wp.y + (chainHead.y - wp.y) * 0.72f,
                            wp.z + (chainHead.z - wp.z) * 0.72f };
                        sTrkSrc = 5;
                        t.headMeasAt = nowT;   // #230
                        sMeasStore(t.address, chainHead, wp, nowT);   // #250
                    } else if ([reader ffPoseHeadLoose:t.address feet:wp
                                                    out:&looseHead lat:&looseLat] &&
                               // #223 — the phantom family: a loose dy of
                               // 1.99 on a crouch (expected ~1.10) aimed
                               // 0.9 m over the head. Reject → ladder
                               // continues to the bone chain / table.
                               FFHeadHeightInFamily(looseHead.y - wp.y, t) &&
                               // #230 — ON-COLUMN ONLY: lat <= 0.45 m is
                               // a real 3-D head over its own feet. The
                               // old off-column branch SYNTHESISED x/z
                               // from the feet column (a semi-fixed aim
                               // point) — deleted; off-column now falls
                               // through to the bone chain, and if that
                               // answers too, to NO AIM.
                               looseLat <= 0.45f) {
                        // ============================================================
                        // #216 — A LAGGED POSE STILL GIVES THE STANCE.
                        // 00:06 log, the locked body while it runs:
                        //   posePos: trùm quận 12 +0x710 head=(1.82,9.73,78.15) dy=1.34
                        //   aim(150) lock: trùm quận 12 … wp=(1.9,8.4,78.9)
                        // The body had moved 0.73 m since the pose buffer was
                        // written, so the strict read rejected the point as "a
                        // neighbour's head" (lat > 0.45) and the aim fell back
                        // to the 1.34 m table — ON EVERY MOVING ENEMY. That is
                        // the whole of "địch di chuyển là không trúng đầu":
                        // standing still the table is right by luck, moving it
                        // is the previous stance/height.
                        // Off-column we keep x/z on the body's own column
                        // (the head is always above the feet) and take only
                        // the HEIGHT from the chain — 1.10 prone / 1.28
                        // crouch / 1.34 stand are all measured values, and
                        // this is the only source of them for a running body.
                        // ============================================================
                        float dyL = looseHead.y - wp.y;
                        if (dyL < 0.25f) dyL = 0.25f;
                        if (dyL > 2.30f) dyL = 2.30f;
                        // #230 — on-column only (gated above): a real
                        // head point; the feet-column synthesis is gone.
                        t.headPos = looseHead;
                        t.headHeight = dyL;
                        t.headBoneOK = YES;
                        t.headMeasAt = nowT;   // #230
                        t.stanceDown = (dyL < 1.15f) ? YES : NO;
                        t.chestPos   = (FFVector3){wp.x, wp.y + dyL * 0.72f, wp.z};
                        sTrkSrc = 6;
                        sMeasStore(t.address, looseHead, wp, nowT);   // #250
                    } else if ([reader refreshHeadFor:t] && t.headBoneOK &&
                               // #230 — FRESHNESS: a TRUE rung must have
                               // stamped headMeasAt DURING this call.
                               // refreshHeadFor's #192 CARRY also returns
                               // YES but never stamps, so an old bone-cache
                               // point cannot pass as a measurement.
                               t.headMeasAt > measBefore + 0.001) {
                        // ============================================================
                        // #206 — LEVEL 2: THE BODY'S OWN POSE CHAIN.
                        // `posePos` succeeds on ~35 % of ticks with
                        // `dy=1.34 dx=0.00 dz=0.00 stand` — a real measured
                        // head — and #205 threw that away by only keeping
                        // the tracker. Whenever the 60 Hz tracker misses
                        // (its ring has no column match this tick) this is
                        // still a MEASURED point, not a table row.
                        // ============================================================
                        sTrkSrc = 2;
                        sMeasStore(t.address, t.headPos, wp, nowT);   // #250
                    } else {
                        // #253 — UNCONDITIONAL rung 8 (was `else if (sMeasFind(...))`).
                        // The 04:13 log proved the branch condition was the
                        // coverage bug: whenever the aim's own 8-slot cache
                        // had NO entry for the target (most bodies — the
                        // cache fills only for the one you just fought),
                        // the pump consult below never ran and the outer
                        // `else` silently held. "Chỉ có địch nào giết mình
                        // hồi sinh lại thì thằng địch đấy aim lại ăn lại" —
                        // exactly the just-cached enemy. The body now ALWAYS
                        // runs: it consults the tracker/pump source
                        // (ffAimLockHead) even with no cache entry, and its
                        // internal else counts every hold
                        // (hold[none/age/col/dy] was frozen at 0/0/0/0).
                        // #230 — HELD: no rung answered this tick.
                        // #250 — SERVE THE LAST MEASURED HEAD COORDINATE
                        // AS-IS ("aim đưa tâm tới toạ độ đầu"): two sources,
                        // the aim's own per-entity cache (sMeasCache — tracker
                        // and rung measurements) and the ESP pump's published
                        // lastHead (ffHeadObserve: every measured path in the
                        // reader funnels through it). The freshest one wins
                        // and is used EXACTLY as the game produced it — no
                        // offset re-anchor, no synthesized point. Validity is
                        // the body's own geometry: the coordinate must still
                        // sit on the live column (|lat| < 0.75 m — a moved
                        // body drops its own old coordinate), in the dy band
                        // 0.28–2.35 and in the pose family. Window 5.0 s for
                        // a body that has not drifted; the column check is
                        // the drift detector. NEVER a fixed height.
                        {
                            FFMeasSlot *ms8 = sMeasFind(t.address);
                            FFVector3 lh8; float lg8 = 0.f;
                            BOOL hasL = [reader ffAimLockHead:&lh8
                                                        ageS:&lg8];
                            // freshest MEASURED coordinate for this body:
                            // the aim's own cache first, else the ESP
                            // pump's published lastHead (every measured
                            // path — posePos #P/#R, hitbox PATH A, the
                            // rungs — funnels through ffHeadObserve).
                            FFVector3 hh8; CFAbsoluteTime at8 = 0;
                            BOOL has8 = NO;
                            BOOL fromMs8 = NO;   // #278
                            if (ms8 && ms8->at > at8) {
                                hh8 = ms8->head; at8 = ms8->at; has8 = YES;
                                fromMs8 = YES;
                            }
                            if (hasL) {
                                CFAbsoluteTime la8 = nowT - (CFAbsoluteTime)lg8;
                                if (la8 > at8) { hh8 = lh8; at8 = la8; has8 = YES; fromMs8 = NO; }
                            }
                            // #279 — THE PUMP'S PER-ENTITY HEAD IS A FIRST-
                            // CLASS SOURCE HERE. The 11:12 log held the aim
                            // for 22+ s (`NO measured head … hold[age]=59,
                            // cacheAge=22.56 trkAge=-1.00`) on static-rig
                            // bodies: rung 0's bone read fails ("UMA rig
                            // static"), the tracker ring has no entry, the
                            // pose chain is lat-rejected — while the ESP
                            // pump measured that very body on most ticks
                            // (`posePos: … fresh=8406/9863`) and ffLastHead-
                            // For serves it (the overlay's dot is drawn from
                            // it). The old rung 8 only consulted the single
                            // lock slot + the aim's own cache, so the pump's
                            // fresh measured coordinate never reached the
                            // aim. Same measured-only standard, same dy/
                            // column gates below.
                            {
                                FFVector3 lhP = {0.f, 0.f, 0.f};
                                float lgP = 0.f;
                                BOOL hasP = [reader ffLastHeadFor:t.address
                                                            head:&lhP ageS:&lgP];
                                if (hasP) {
                                    CFAbsoluteTime laP = nowT - (CFAbsoluteTime)lgP;
                                    if (laP > at8) {
                                        hh8 = lhP; at8 = laP; has8 = YES; fromMs8 = NO;
                                    }
                                }
                            }
                            float age8 = has8 ? (float)(nowT - at8) : 99.f;
                            float d8 = hh8.y - wp.y;
                            float l8 = sqrtf((hh8.x - wp.x) * (hh8.x - wp.x) +
                                             (hh8.z - wp.z) * (hh8.z - wp.z));
                            // #278 — RIGID-BODY TRANSLATION (user: "lấy toạ
                            // độ đầu chuẩn hơn chính xác hơn ngay cả khi địch
                            // nằm hay ngồi hay chạy, nhảy"). The cache entry
                            // is a MEASURED (head, feet) pair. If the body
                            // has moved since that measurement, the head has
                            // moved by the SAME displacement — head_now =
                            // head_meas + (feet_now − feet_meas) is exact
                            // rigid-body geometry composed from real measured
                            // entries (no prediction into the future, no
                            // synthesized point — #250 stands). This is what
                            // kept the aim TRAILING a running enemy: the old
                            // path served the coordinate only while it still
                            // sat on the body's unmoved column, so any real
                            // movement froze the aim (hSrc=held) — "địch
                            // chạy là không bám đầu". Bounded so a recycled
                            // or teleported entity can never inherit the
                            // point: fresh measurement (<3 s) and a
                            // displacement a body can really have made
                            // (≤ 12 m/s × age + 0.5 m, hard cap 6 m). The
                            // translated point sits exactly on the live
                            // column by construction and dy keeps the
                            // MEASURED head-over-feet height, so jump /
                            // stand-up / prone-down are covered too. A
                            // failed bound falls back to the old as-is +
                            // column-gate behaviour (wrong serve is worse
                            // than no serve).
                            if (has8 && fromMs8 && age8 < 10.0f) {   // #279: 3→10 s (bound scales with age)
                                float fdx = wp.x - ms8->feet.x;
                                float fdy = wp.y - ms8->feet.y;
                                float fdz = wp.z - ms8->feet.z;
                                float fd = sqrtf(fdx * fdx + fdy * fdy + fdz * fdz);
                                float fdMax = 12.f * age8 + 0.5f;
                                if (fdMax > 6.f) fdMax = 6.f;
                                if (fd > 0.05f && fd <= fdMax) {
                                    hh8.x += fdx; hh8.y += fdy; hh8.z += fdz;
                                    d8 = hh8.y - wp.y;
                                    l8 = sqrtf((hh8.x - wp.x) * (hh8.x - wp.x) +
                                               (hh8.z - wp.z) * (hh8.z - wp.z));
                                }
                            }
                            // Serving the COORDINATE AS-IS, validated by
                            // the body's own column: if the body moved
                            // since the measurement the coordinate falls
                            // off the column (|lat| grows past 0.75 m)
                            // and the aim holds — no re-anchor, no speed
                            // estimator, the game's own geometry decides.
                            // A still body keeps a valid coordinate up to
                            // 5.0 s (chains drop in stretches — the
                            // 22:19 log shows posePos probing every few
                            // seconds per body).
                            // #251 — the pose-family gate is GONE: a
                            // measured on-column coordinate IS the head
                            // whatever the stance (the family check
                            // rejected real crouch/prone heads dy
                            // 0.77–1.10 while the pose byte lagged —
                            // exactly "ko aim được vào head thật").
                            // #252 — window 5 → 15 s: the 03:47 log's
                            // hold counter was 100 % `age` (283/283) —
                            // the pump measures bodies in bursts (some
                            // wrapper chains answer for seconds, others
                            // go quiet 10 s+), and the 5 s window threw
                            // away still-valid coordinates of STANDING
                            // targets. The column test is the mover
                            // detector: a body that walked drops its own
                            // old coordinate (|lat| grows past the gate),
                            // a still body keeps it. The stale tier
                            // (age ≥ 3 s) tightens the column to 0.60 m —
                            // a point that old must sit right on the body.
                            // #279 — A STILL BODY KEEPS ITS MEASURED
                            // COORDINATE. The 15 s cap aged out valid heads
                            // of standing enemies (`hold[age]=59` while the
                            // user was scoped on a motionless target) and
                            // the column test had already proven the point
                            // still sits on the body. The column gate IS
                            // the drift detector; a 60 s tier with a TIGHTER
                            // column (0.45 m) lets a genuinely still body
                            // keep serving instead of holding forever.
                            if (has8 && d8 > 0.28f && d8 < 2.35f &&
                                ((age8 < 15.0f &&
                                  (age8 < 3.0f ? (l8 < 0.75f) : (l8 < 0.60f))) ||
                                 (age8 < 60.0f && l8 < 0.45f))) {
                                t.headPos    = hh8;
                                t.headHeight = d8;
                                t.headBoneOK = YES;
                                t.chestPos   = (FFVector3){
                                    wp.x + (hh8.x - wp.x) * 0.72f,
                                    wp.y + (hh8.y - wp.y) * 0.72f,
                                    wp.z + (hh8.z - wp.z) * 0.72f};
                                sTrkSrc = 8;
                            } else {
                                if (!has8)             sRjNone8++;
                                else if (age8 >= 15.0f) sRjAge8++;
                                else if (d8 < 0.28f || d8 > 2.35f) sRjDy8++;
                                else                    sRjCol8++;
                                t.headPos    = prevHead;
                                t.chestPos   = prevChest;
                                t.headBoneOK = prevOK;
                                sTrkSrc = 0;
                            }
                        }
                    }
                }
                // ============================================================
                // #230 — HEAD JUMP GUARD (mirror of the feet guard above).
                // A measured head that moves > 0.80 m in 80 ms is a bad
                // read, not a sprint (6.5 m/s = 0.52 m per 80 ms): keep
                // the previous point and count this tick as a miss so the
                // aim point never teleports ("cà giật" on running targets).
                // ============================================================
                static uint64_t sHjEnt = 0;
                static FFVector3 sHjPrev = {0.f, 0.f, 0.f};
                static FFVector3 sHjFeet = {0.f, 0.f, 0.f};       // #250
                static CFAbsoluteTime sHjAt = 0;
                if (sTrkSrc > 0) {
                    BOOL hjJump = NO;
                    if (sHjEnt == t.address && (nowT - sHjAt) < 0.08f) {
                        float jhx = t.headPos.x - sHjPrev.x;
                        float jhy = t.headPos.y - sHjPrev.y;
                        float jhz = t.headPos.z - sHjPrev.z;
                        // #282 — MEASURED-SPEED-AWARE THRESHOLD. The fixed
                        // 0.80 m / 80 ms rejected REAL sprinting heads (a
                        // 6-7 m/s runner plus animation sway moves more
                        // than that) and froze the aim point on the old
                        // coordinate — the 16:00 log's "toc do bam aim cham
                        // … khong bat kip duoc dau dich". The body's own
                        // MEASURED feet displacement in the same window
                        // sets the allowance: real motion x1.6 + 0.45 m sway
                        // margin (pure measured geometry, nothing predicted);
                        // a genuine teleport still fails it and is rejected.
                        float hjDt282 = (float)(nowT - sHjAt);
                        if (hjDt282 < 0.005f) hjDt282 = 0.005f;
                        float fm282 = sqrtf((wp.x - sHjFeet.x) * (wp.x - sHjFeet.x) +
                                            (wp.y - sHjFeet.y) * (wp.y - sHjFeet.y) +
                                            (wp.z - sHjFeet.z) * (wp.z - sHjFeet.z));
                        float hjMax282 = 0.80f;
                        float allow282 = fm282 * 1.6f + 0.45f;
                        if (allow282 > hjMax282) hjMax282 = allow282;
                        if (hjMax282 > 2.5f) hjMax282 = 2.5f;
                        if (sqrtf(jhx * jhx + jhy * jhy + jhz * jhz) > hjMax282)
                            hjJump = YES;
                    }
                    if (hjJump) {
                        // #259 — KEEP SERVING THE KEPT POINT WHEN IT STILL
                        // BELONGS TO THE BODY. Zeroing sTrkSrc froze the
                        // camera for ticks on every legit fast head move
                        // (12:18 log: hold bursts interleaved with writes
                        // inside the same second, hold[none] climbing while
                        // the lock line showed hSrc=track one tick earlier).
                        // The kept point is a RECENT MEASURED coordinate —
                        // the #250 rule allows serving it as-is while it
                        // sits on the body's live column; a teleported or
                        // recycled body fails the column test and the aim
                        // still holds (the two-strike append guard upstream
                        // re-seeds the tracker within a second).
                        float hjD = sHjPrev.y - wp.y;
                        float hjL = sqrtf((sHjPrev.x - wp.x) * (sHjPrev.x - wp.x) +
                                          (sHjPrev.z - wp.z) * (sHjPrev.z - wp.z));
                        t.headPos    = sHjPrev;
                        t.headHeight = hjD;
                        if (hjD > 0.28f && hjD < 2.35f && hjL < 0.75f) {
                            t.headBoneOK = YES;
                            sTrkSrc = 8;
                        } else {
                            t.headBoneOK = NO;
                            sTrkSrc = 0;
                        }
                        // #250: keep the cache on the last GOOD coordinate
                        sMeasStore(t.address, sHjPrev, sHjFeet, sHjAt);
                        static CFAbsoluteTime sHjLog = 0;
                        if (nowT - sHjLog > 4.0) {
                            sHjLog = nowT;
                            void (^hj2)(NSString *) = reader.logHandler;
                            if (hj2) hj2(@"aim(245): head jump >0.80m/80ms rejected "
                                         @"(bad read, not motion) — holding last point");
                        }
                    } else {
                        sHjPrev = t.headPos; sHjAt = nowT; sHjEnt = t.address;
                        sHjFeet = wp;   // #250
                    }
                }
            }
            // #200 — ask the READER what it can actually see about the
            // body we are locked on. Runs ~15 s per entity, self-throttled.
            [reader ffLockProbe:t.address name:t.name feet:t.worldPos];
            // #220 — THE VELOCITY EMA RUNS OUTSIDE THE PRINT GATE.
            // #215 moved it into the 2 s gate believing the gate opened
            // every tick; it opens every 2 SECONDS, so dt2 was always
            // ≥ 2 s ≥ 0.35 → reset → `spd=0.0` on every line of the
            // build-219 log while the enemy ran. Update here (this whole
            // section is the 60 Hz head refresh), print inside the gate.
            static uint64_t sHdEnt = 0;
            static FFVector3 sHdPrev = {0.f, 0.f, 0.f};
            static CFAbsoluteTime sHdAt = 0;
            static float sHdVel[3] = {0.f, 0.f, 0.f};
            if (sHdEnt == t.address && sHdAt > 0) {
                float dt2 = (float)(nowT - sHdAt);
                if (dt2 > 0.004f && dt2 < 0.35f) {
                    float nvx = (t.headPos.x - sHdPrev.x) / dt2;
                    float nvy = (t.headPos.y - sHdPrev.y) / dt2;
                    float nvz = (t.headPos.z - sHdPrev.z) / dt2;
                    float nm = sqrtf(nvx * nvx + nvy * nvy + nvz * nvz);
                    if (nm < 14.f) {         // > 14 m/s = a bad read
                        sHdVel[0] += (nvx - sHdVel[0]) * 0.35f;
                        sHdVel[1] += (nvy - sHdVel[1]) * 0.35f;
                        sHdVel[2] += (nvz - sHdVel[2]) * 0.35f;
                    }
                } else if (dt2 >= 0.35f) {
                    sHdVel[0] = sHdVel[1] = sHdVel[2] = 0.f;
                }
            } else {
                sHdVel[0] = sHdVel[1] = sHdVel[2] = 0.f;
            }
            sHdEnt = t.address;
            sHdPrev = t.headPos; sHdAt = nowT;
            // 1 line / 2 s answers "is the aim locking the real head".
            if (nowT - sHeadLogAt > 2.0) {
                sHeadLogAt = nowT;
                {   // #204 — is the 60 Hz head check actually producing a
                    // measured point? fresh% = reads that matched the body's
                    // own feet ring; lag = how far behind the head chain is.
                    float fp = 0.f, lm = 0.f;
                    int carried = [reader ffHeadTrackStatEnt:t.address
                                                  freshPct:&fp outLagMs:&lm];
                    void (^ht)(NSString *) = reader.logHandler;
                    if (ht) ht([NSString stringWithFormat:
                        @"headTrk(204): fresh=%.0f%% carried=%d lag=%.0fms "
                        @"ring=240@60Hz per-target=%@",
                        (double)fp, carried, (double)lm,
                        t.name.length ? t.name : @"?"]);
                }
                void (^hh)(NSString *) = reader.logHandler;
                // #214 — the line the user asked for: the head point's
                // OWN lateral offset and its measured speed. `off=` is
                // head − feet (so a non-zero x/z proves the point is not
                // just a height); `spd=`/`v=` is the 60 Hz feet velocity
                // the lead is driven by (EMA updated EVERY head tick
                // above, outside this gate — #220).
                float vx = sHdVel[0], vy2 = sHdVel[1], vz = sHdVel[2];
                float spd = sqrtf(vx * vx + vy2 * vy2 + vz * vz);
                if (hh) hh([NSString stringWithFormat:
                    @"aimHead: %@ wp=(%.1f,%.1f,%.1f) head=(%.1f,%.1f,%.1f) "
                    @"off=(%.2f,%.2f,%.2f) spd=%.1fm/s v=(%.1f,%.1f) "
                    @"src=%d trk=%d lead=(%.2f,%.2f,%.2f) tgt=%d kn=%d",
                    t.name.length ? t.name : @"?", t.worldPos.x, t.worldPos.y, t.worldPos.z,
                    t.headPos.x, t.headPos.y, t.headPos.z,
                    (double)(t.headPos.x - t.worldPos.x),
                    (double)(t.headPos.y - t.worldPos.y),
                    (double)(t.headPos.z - t.worldPos.z),
                    (double)spd, (double)vx, (double)vz,
                    sTrkSrc, sTrkHave ? 1 : 0,
                    (double)sLeadLastA[0], (double)sLeadLastA[1], (double)sLeadLastA[2],
                    cfg.aimBone, t.knocked ? 1 : 0]);
            }
        }

        if (!best) {
            // #100 visible diagnosis: why nothing locked (rate-limited)
            static CFAbsoluteTime sAimScanAt = 0;
            CFAbsoluteTime tS = CFAbsoluteTimeGetCurrent();
            if (tS - sAimScanAt > 5.0) {
                sAimScanAt = tS;
                void (^h0)(NSString *) = [FFGameReader shared].logHandler;
                if (h0) h0([NSString stringWithFormat:
                    @"Aim scan: n=%lu inFov=0 fov=%.0fpx center=(%.0f,%.0f) z=%.2f gate=%d ads=%d measRej=%d outRing=%d offRej=%d farRej=%d nearMeas=%@ d=%.0fpx age=%.1fs nearOut=%@ d=%.0fpx",
                    (unsigned long)players.count, fovPx,
                    screenCenter.x, screenCenter.y, (double)[reader effectiveZoom],
                    1, trigAim,
                    rNoMeas, rCone, rOff, rFar,
                    nearMeasName.length ? nearMeasName : @"-",
                    (double)(nearMeasDist > 1e8f ? -1.f : nearMeasDist),
                    (double)nearMeasAge,
                    nearConeName.length ? nearConeName : @"-",
                    (double)(nearConeDist > 1e8f ? -1.f : nearConeDist)]);
            }
            return;
        }

        // ============================================================
        // #230 — MEASURED-OR-HOLD: THE AIM ONLY RUNS ON A REAL HEAD.
        // sTrkSrc > 0 = THIS tick's ladder produced a measured point
        // (1/2/5/6) or held the aim's OWN last measurement for less
        // than 0.45 s (8). Otherwise: HOLD. No write, no steering, no
        // table — "không lấy được toạ độ đầu thì thôi". The 0.45 s
        // grace turns source flapping into a steady hold instead of
        // an aim twitch.
        // ============================================================
        {
            // #248 — MEASURED-OR-HOLD, airtight. The old 0.45 s grace let
            // a FAILED ladder keep steering for up to 0.45 s at whatever
            // headPos held — and after a total failure that is the stance
            // TABLE point refreshFrame's entry write leaves behind
            // (20:56:17: aimT=feet+1.34 with hSrc=none). Rung 8 now
            // converts every gap into a re-anchored MEASURED point (0.45 s
            // any speed / 2.5 s still body), so sTrkSrc > 0 is exactly
            // "this tick carries a measured point" — and NOTHING else may
            // steer. sTrkSrc == 0 ⇒ hold the camera, always. This is the
            // user's rule in one line: đo được thì aim, không thì thôi.
            if (sTrkSrc == 0) {
                static CFAbsoluteTime sNoMLog = 0;
                if (nowT - sNoMLog > 1.5) {
                    sNoMLog = nowT;
                    void (^hnm)(NSString *) = reader.logHandler;
                    // #259 — DISCRIMINATOR: the 12:18 log left651 holds
                    // unexplained (cache empty? tracker reset? gate?). The
                    // line now reports the age of BOTH held sources: the
                    // aim's own measured-coordinate cache and the tracker's
                    // published head (-1 = the source has NO entry at all).
                    FFMeasSlot *msD = sMeasFind(best.address);
                    FFVector3 thD = {0.f, 0.f, 0.f};
                    float tAgeD = -1.f;
                    if (![reader ffAimLockHead:&thD ageS:&tAgeD]) tAgeD = -1.f;
                    if (hnm) hnm([NSString stringWithFormat:
                        @"aim(245): NO measured head (hSrc=none pick-rej=%d "
                        @"hold[none/age/col/dy]=%d/%d/%d/%d cacheAge=%.2f "
                        @"trkAge=%.2f) — aim holds, nothing written "
                        @"(no fixed-height fallback)",
                        rNoMeas, sRjNone8, sRjAge8, sRjCol8, sRjDy8,
                        msD ? (float)(nowT - msD->at) : -1.f, tAgeD]);
                }
                return;
            }
        }

        // ============================================================
        // TARGET POINT  (2026-12-18)
        // ============================================================
        // headPos / chestPos now come from the LIVE SKELETON — the
        // "Head" node resolved by name out of Entity+0x48's
        // Dictionary<string, ITransformNode> (see
        // FFBoneReader / refreshHeadFor). They follow crouch, crawl,
        // sitting, knock-down and jumping by construction, which is
        // exactly what the old "worldPos + 1.6 m" constant could not do
        // ("địch ngồi/nằm aim không theo đầu", "lệch khi chênh độ cao").
        {   // #156: one diagnostic line per target per 10 s, not per tick
            static CFAbsoluteTime sBoneDiagAt2 = 0;
            if (nowT - sBoneDiagAt2 > 10.0) {
                sBoneDiagAt2 = nowT;
                [reader boneMapDiag:best];
            }
        }
        // #270 — THE AIM POINT IS ALWAYS THE REAL HEAD COORDINATE.
        // The user's standing, repeated order: "aim đưa tâm tới toạ độ
        // đầu chứ ko phải đo độ lệch xong tuỳ chỉnh head point cho aim"
        // and "tôi cấm aim vào chest". The old cfg.aimBone branch
        // (1 = chestPos — a 0.72x-synthesized point; 2 = worldPos+0.90 —
        // a FIXED HEIGHT) is REMOVED: whatever the config says, tgt is
        // the MEASURED head coordinate the game produced. When no real
        // head exists for the target, the ladder above HOLDS (writes
        // nothing) — never a chest, never a constant, never a column.
        FFVector3 tgt = best.headPos;
        // #278 — SOURCE-SWITCH DE-JUMP (user: "mượt mà hơn, không giật
        // giật"). The ladder's rungs sit a few centimetres apart, and a
        // tick where the source switches (meas ↔ chain ↔ held) moved the
        // aim point by that offset in one frame — a visible crosshair
        // twitch on a standing target. When the source changed AND the
        // target is not moving fast (<1.5 m/s) AND the delta is a small
        // source offset (2 cm–0.6 m), the new point is blended 50/50 with
        // the previous one. Bigger changes keep their old behaviour (the
        // jump guard owns teleports) and a running target is never
        // blended (no added lag on movers).
        {
            static uint64_t sApEnt278 = 0;
            static FFVector3 sAp278 = {0.f, 0.f, 0.f};
            static CFAbsoluteTime sApAt278 = 0;
            static int sApSrc278 = -1;
            BOOL srcSwitched278 = (sTrkSrc != sApSrc278);
            if (sApEnt278 == best.address && srcSwitched278 &&
                (nowT - sApAt278) < 0.15) {
                float ax278 = tgt.x - sAp278.x;
                float ay278 = tgt.y - sAp278.y;
                float az278 = tgt.z - sAp278.z;
                float ad278 = sqrtf(ax278 * ax278 + ay278 * ay278 + az278 * az278);
                float spdAp278 = sqrtf(sLeadLastA[0] * sLeadLastA[0] +
                                       sLeadLastA[1] * sLeadLastA[1] +
                                       sLeadLastA[2] * sLeadLastA[2]);
                if (ad278 > 0.02f && ad278 < 0.6f && spdAp278 < 1.5f) {
                    tgt.x = sAp278.x + (tgt.x - sAp278.x) * 0.5f;
                    tgt.y = sAp278.y + (tgt.y - sAp278.y) * 0.5f;
                    tgt.z = sAp278.z + (tgt.z - sAp278.z) * 0.5f;
                }
            }
            sApEnt278 = best.address; sAp278 = tgt; sApAt278 = nowT;
            sApSrc278 = sTrkSrc;
        }
        // ab == 0 / 3 → headPos (chestPos is the neck when the head bone
        // is unavailable, so aimBone 3 degrades gracefully).

        // ============================================================
        // #201 — MOTION LEAD. "Lúc địch chạy và bắn aim bị lệch khó vào
        // đầu" is not a stance problem — it is a LATENCY problem. The aim
        // point is a snapshot of where the head was when the read
        // happened, and the loop then needs 2–3 ticks to put the
        // crosshair on it; by then the head has moved. The 20:25 log
        // measures the speed directly, on the locked target:
        //     tgt z 78.8 → 78.9 → 90.7 over 5 s, x −3.7 → −8.9 in 1 s
        // i.e. 5–7 m/s. At ~50 ms of loop latency that is 25–35 cm of
        // lag — wider than a head. A still target (0 m/s) is unaffected:
        // the lead is zeroed below 0.35 m/s.
        // Velocity is an exponential average of the per-tick delta, so a
        // single bad read cannot fling the crosshair, and it is reset on
        // target change and on a teleport-sized jump.
        static uint64_t sLeadEnt = 0;
        static FFVector3 sLeadPrev = {0.f, 0.f, 0.f};
        static float    sLeadVel[3] = {0.f, 0.f, 0.f};
        static CFAbsoluteTime sLeadAt = 0;
        static CFAbsoluteTime sLeadVelAt = 0;
        {
            uint64_t ea = best ? best.address : 0;
            BOOL same = (ea == sLeadEnt) && (sLeadEnt != 0);
            // ============================================================
            // #208 — WHY `lead` WAS ALWAYS (0.0,0.0,0.0).
            // The 21:59 log prints `lead=(0.0,0.0,0.0)` on EVERY locked
            // tick while the target is running 3–7 m/s (tgt x −30.6 →
            // −27.9 → −25.1 in one second, dist 4–11 m). With no lead the
            // aim is always pointed where the enemy WAS, which is exactly
            // "địch chạy thì aim không theo".
            // Cause: velocity was `delta / dtt` with dtt = the time since
            // the PREVIOUS AIM TICK (~16 ms). But the target position is
            // only re-read when it actually changes — the reader returns a
            // 0 delta on most of the 60 Hz ticks (cache / unchanged), so
            // the exponential average was fed 0.000 a few dozen times and
            // decayed to zero; on the tick where the position finally did
            // move, the delta was 0.3–0.5 m over 16 ms = 20–31 m/s and the
            // `vm < 16` sanity gate REJECTED it. Net effect: velocity was
            // permanently 0 for every body without a tracker sample.
            // Fix: measure over the time since the previous DISTINCT
            // position sample, not since the previous tick.
            // ============================================================
            float dtt = (float)(nowT - sLeadAt);
            if (!same) {
                sLeadVel[0] = sLeadVel[1] = sLeadVel[2] = 0.f;
                sLeadVelAt = nowT;
            } else {
                float dmx = tgt.x - sLeadPrev.x;
                float dmy = tgt.y - sLeadPrev.y;
                float dmz = tgt.z - sLeadPrev.z;
                float dm  = sqrtf(dmx * dmx + dmy * dmy + dmz * dmz);
                // #214 — 3 cm per 16 ms is 1.8 m/s: a WALKING enemy
                // (1.2-1.6 m/s) never produced a sample at all, so the
                // first ticks after a stand→walk transition had no
                // velocity exactly when the user needs it most. 1.5 cm is
                // 0.9 m/s at 60 Hz — still above read noise, well below
                // walking speed.
                if (dm > 0.015f && dtt > 0.006f && dtt < 0.35f) {
                    float vx = dmx / dtt, vy = dmy / dtt, vz = dmz / dtt;
                    float vm = sqrtf(vx * vx + vy * vy + vz * vz);
                    if (vm < 16.f) {          // >16 m/s = a bad read, not speed
                        const float a = 0.45f;   // ~2-sample time constant
                        sLeadVel[0] += (vx - sLeadVel[0]) * a;
                        sLeadVel[1] += (vy - sLeadVel[1]) * a;
                        sLeadVel[2] += (vz - sLeadVel[2]) * a;
                        sLeadVelAt = nowT;
                    }
                }
                // a body that stopped moving stops being led after 0.30 s
                // (otherwise the crosshair keeps overshooting a standing
                // enemy — the same class of bug as the oscillating aim).
                if (nowT - sLeadVelAt > 0.30) {
                    sLeadVel[0] = sLeadVel[1] = sLeadVel[2] = 0.f;
                }
            }
            // #204: the tracker measures the FEET velocity over the last
            // 5 aim ticks on a dense 60 Hz ring — that is a real motion
            // sample, not a difference between two aim points that a bad
            // read can corrupt. Prefer it whenever it is available.
            // ============================================================
            // #214 — THIS IS WHY `lead` WAS ALWAYS (0.0,0.0,0.0).
            // The tracker publishes a feet velocity `fv` from its 60 Hz
            // ring, but when the ring has fewer than 6 samples (the aim
            // only runs during a fire/ADS burst — `aim idle: … (gated)` on
            // most lines) `fv` is still (0,0,0), and `tm < 12` waved that
            // ZERO straight through, overwriting the good EMA velocity
            // above. Net effect: no lead, ever — the crosshair is always
            // pointed where the enemy WAS, which is exactly
            // "địch bắt đầu chuyển động là trượt đầu".
            // A tracker sample is now only accepted when it is a real
            // motion sample, measured from the FEET ring (not from head
            // point deltas, which the 0.28 m column filter flattens).
            // ============================================================
            // #275 — A STANDING ENEMY HAS NO LEAD. The 22:34 log prints
            // `spd=0.0m/s` together with `lead=(1.60,0.23,4.43)` — the
            // tracker ring served garbage velocity for a body whose aim
            // point had NOT moved, and the same garbage kept the center
            // hold from ever engaging (the aim rewrote every tick on a
            // still head). If the aim point has not moved for 0.25 s the
            // velocity is zero — whatever the tracker says.
            BOOL ptStill = (nowT - sLeadAt) > 0.25;
            if (ptStill) {
                sLeadVel[0] = sLeadVel[1] = sLeadVel[2] = 0.f;
            } else if (sTrkHave) {
                float tm = sqrtf(sTrkVel[0]*sTrkVel[0] + sTrkVel[1]*sTrkVel[1] +
                                 sTrkVel[2]*sTrkVel[2]);
                if (tm > 0.60f && tm < 12.f) {
                    sLeadVel[0] = sTrkVel[0];
                    sLeadVel[1] = sTrkVel[1];
                    sLeadVel[2] = sTrkVel[2];
                    sLeadVelAt = nowT;
                } else if (tm <= 0.60f) {
                    // #221 — the feet ring says the enemy is NOT moving
                    // (tm <= 0.60): any vertical velocity left in
                    // sLeadVel came from the aim-POINT delta, which
                    // steps when the latch height updates (a fresh dy
                    // read moved it 1.31 -> 1.71 in one tick on the
                    // build-220 log, and lead printed (0,1.63,0) with
                    // spd=0.0). Leading a standing enemy by that is
                    // exactly "the head point jumps while the enemy
                    // stands still" — zero vy; vx/vz stay (the tgt EMA
                    // still covers a slow walk the ring has not filled).
                    sLeadVel[1] = 0.f;
                }
            }
            // #208 — advance the reference point ONLY when the sample is
            // new; `sLeadAt` is the timestamp of that sample, so the next
            // division uses the real interval instead of one frame.
            if (!same ||
                sqrtf((tgt.x - sLeadPrev.x) * (tgt.x - sLeadPrev.x) +
                      (tgt.y - sLeadPrev.y) * (tgt.y - sLeadPrev.y) +
                      (tgt.z - sLeadPrev.z) * (tgt.z - sLeadPrev.z)) > 0.015f) {
                sLeadPrev = tgt; sLeadAt = nowT;
            }
            sLeadEnt = ea;
            float sp = sqrtf(sLeadVel[0]*sLeadVel[0] +
                             sLeadVel[1]*sLeadVel[1] +
                             sLeadVel[2]*sLeadVel[2]);
            sLeadLastA[0] = sLeadVel[0];
            sLeadLastA[1] = sLeadVel[1];
            sLeadLastA[2] = sLeadVel[2];
            if (sp > 0.35f) {
                // #214 — 55 ms was the pure loop latency, but the miss the
                // user reports happens at the START of the motion, where
                // three delays stack: the 60 Hz feet read (16 ms), the
                // step-converged rotation (2-3 ticks, 35-50 ms) and the
                // run animation itself (the head is 10-20 cm ahead of the
                // body column for the first 200 ms of a run — measured on
                // the +0xBB8/+0xF18 chains, dy 1.28-1.30 while running vs
                // 1.34 standing). 80 ms covers all three.
                const float LEAD_S = 0.080f;   // loop + animation latency
                float lx = sLeadVel[0] * LEAD_S;
                float ly = sLeadVel[1] * LEAD_S;
                float lz = sLeadVel[2] * LEAD_S;
                // #202 — a stale FEET read (the posePos lat=6…90 m cases)
                // makes one tick look like a 6 m teleport and the average
                // then reports 4–5 m/s for a body that is standing. Cap
                // the applied lead so noise can never drag the point off
                // the head; 0.35 m is the largest real per-55 ms motion
                // of a sprinting enemy (6.4 m/s).
                float lm = sqrtf(lx * lx + ly * ly + lz * lz);
                if (lm > 0.45f) { float k = 0.45f / lm; lx *= k; ly *= k; lz *= k; }
                // #250 — THE AIM POINT IS THE HEAD COORDINATE, PERIOD.
                // "aim đưa tâm tới toạ độ đầu chứ ko phải đo độ lệch xong
                // tuỳ chỉnh head point cho aim": no lead offset is added
                // to the target. The velocity EMA above stays for the log
                // (`lead=(…)` diagnostics only) — the crosshair is driven
                // onto the measured head coordinate itself; prediction
                // belongs to the player, not to the aim point.
            }
        }

        // ============================================================
        // STEERING  (2026-12-18 — closed loop in SCREEN space)
        // ============================================================
        // The old path built an ABSOLUTE quaternion from the world
        // direction (eye → target) and slerped the game's quaternion
        // toward it. That is exact only if the pivot the game rotates
        // about is bit-for-bit the point we call "eye" and the target is
        // exactly the point the game hit-tests. Every discrepancy shows
        // up as an angular offset — and because the offset is multiplied
        // by the elevation difference, the visible result was
        // "địch cao hơn → aim xuống dưới; địch thấp hơn → aim lên trên".
        // Jumping moved the pivot, so the aim slid off the body again.
        //
        // The new step is INCREMENTAL and self-measuring: the target is
        // projected through the SAME VP matrix the ESP draws with, the
        // pixel error from the crosshair is converted to an angle with
        // the live focal, and that exact angle is applied to the aim
        // quaternion the game currently holds. Whatever the pivot, the
        // scope offset or the FOV, the residual is re-measured every
        // tick and driven to zero — and a sign convention that is wrong
        // for this build is detected and flipped at runtime instead of
        // being latched once per session from a possibly-stale matrix.
        CGPoint tScr = [reader w2sX:tgt.x y:tgt.y z:tgt.z];
        BOOL haveScreen = isfinite(tScr.x) && isfinite(tScr.y) && tScr.x > -9990.f;
        float focalX = 0.f, focalY = 0.f;
        BOOL haveFocal = [reader cameraFocalX:&focalX y:&focalY] &&
                         focalX > 1.f && focalY > 1.f;
        BOOL focalFromVP = haveFocal;
        if (!haveFocal) {
            // 2026-12-18 (log 16:21): the whole aim fought itself because
            // `cameraFocalX:` returned NO, so every tick fell into the
            // ABSOLUTE solve (err 45° / 22° / 37.9° — the step was simply
            // the 900°/s rate cap) instead of the screen-space closed loop.
            // focal = (H/2) / tan(halfFov) and tan(halfFov) = tanH/zoom, so
            // the focal can always be rebuilt from the two values the
            // reader already publishes for the live VP:
            //     focalY = (H/2) * zoom / tanH      ( == (H/2) * r1 )
            float th = [reader tanH];
            float zoom = [reader effectiveZoom];
            float sh = [reader screenH];
            if (th > 0.05f && zoom > 0.5f && sh > 1.f) {
                focalY = 0.5f * sh * (zoom / th);
                focalX = focalY;                    // square pixels
                if (focalY > 40.f && focalY < 20000.f) haveFocal = YES;
            }
        }

        FFMemory *mem = [FFMemory shared];
        uint64_t aimAddr = lp.address + OFF_PLAYER_AIM_QUAT;
        float cur[4] = {0.f, 0.f, 0.f, 1.f};
        if (![mem read:aimAddr to:cur size:16]) {
            static CFAbsoluteTime sAimRdFail = 0;
            if (nowT - sAimRdFail > 5.0) {
                sAimRdFail = nowT;
                void (^h)(NSString *) = reader.logHandler;
                if (h) h([NSString stringWithFormat:
                    @"Aim read FAILED @0x%llX", aimAddr]);
            }
            return;
        }
        float cn = sqrtf(cur[0]*cur[0] + cur[1]*cur[1] + cur[2]*cur[2] + cur[3]*cur[3]);
        if (!(cn > 0.5f && cn < 2.f)) { cur[0] = 0.f; cur[1] = 0.f; cur[2] = 0.f; cur[3] = 1.f; }
        else { for (int i = 0; i < 4; i++) cur[i] /= cn; }

        // ============================================================
        // #220 — ANCHOR `cur` TO THE LIVE VIEW (kill the quat wind-up).
        // Build-219 log, 09:26:45→46: the lock line's aim quat walks
        //   q pitch −0.2° → −64.6° → −131.7° in two seconds while
        //   aimChk's camera stays within 0.2–2° of the target.
        // Cause: `cur` is read from memory BEFORE FFAimCoreAimAt runs,
        // then FFAimStepScreen integrates the STUCK view residual
        // (assist/recoil equilibrium ≈1.1°, kView 0.26–0.66) against
        // that stale anchor with nothing re-syncing it —
        // m_CurrentAimRotation spirals while the separate camera stays
        // put, and the game reads this quat for the shot, so bullets
        // fly off even with the crosshair parked on the head.
        // Fix: the camera IS the truth (#184 proved the mapping: yaw
        // same sign, pitch sign flipped — camP + wPit ≈ 0 when the aim
        // follows the view). Rebuild `cur` from the camera every tick;
        // the step then integrates only OUR correction on top of the
        // view. Memory stays as the fallback when the camera read fails.
        // The eye-pivot gate below has already rejected a junk camera
        // by the time this value is used, so a spectate/dead camera
        // cannot leak into a write.
        // ============================================================
        // #279 — set YES when the camera yaw/pitch read is a TORN (0,0)
        // sample this tick (see the anchor block below); consumed at the
        // write gate.
        static BOOL sCamTorn279 = NO;
        {
            float cyA = 0.f, cpA = 0.f;
            sCamTorn279 = NO;
            if ([reader camYawPitchYaw:&cyA pitch:&cpA]) {
                // #279 — A TORN (0,0) CAMERA READ IS NOT A VIEW. The 11:12
                // log teleported 90 m (respawn), camYawPitchYaw returned
                // EXACT (0.0,0.0), cur was anchored to the identity and
                // the loop wrote yaw=+140.9 with viewErr=140.9 — the view
                // yanked around on a garbage anchor (exactly the "giật"
                // the user feels). A real camera never reads exactly 0,0;
                // an exact-zero sample right after a teleport is torn.
                // Keep the memory anchor and HOLD THE WRITE this tick —
                // a wrong serve is worse than no serve.
                static BOOL sSeenYP279 = NO;
                static float sLastYaw279 = 0.f, sLastPit279 = 0.f;
                BOOL torn279 = (cyA == 0.f && cpA == 0.f &&
                                (!sSeenYP279 || sLastYaw279 != 0.f ||
                                 sLastPit279 != 0.f));
                if (torn279) {
                    sCamTorn279 = YES;
                    static CFAbsoluteTime sTornLog279 = 0;
                    if (nowT - sTornLog279 > 2.0) {
                        sTornLog279 = nowT;
                        void (^hT279)(NSString *) = reader.logHandler;
                        if (hT279) hT279(@"aim: camera yaw/pitch read TORN (0,0) — anchor kept, write held");
                    }
                } else {
                    float qv[4];
                    FFAimCoreQuatFromYawPitch(cyA * 57.2957795f,
                                              -cpA * 57.2957795f, qv);
                    for (int i = 0; i < 4; i++) cur[i] = qv[i];
                    sLastYaw279 = cyA; sLastPit279 = cpA; sSeenYP279 = YES;
                }
            }
        }

        // ---- smoothing / rate limit ------------------------------------
        static CFAbsoluteTime sAimLast = 0;
        float dt = nowT - sAimLast;
        sAimLast = nowT;
        if (dt < 1.f / 240.f) dt = 1.f / 240.f;
        if (dt > 1.f / 20.f) dt = 1.f / 20.f;

        // ============================================================
        // #278 — STEERING REWRITE (user: "viết lại cơ chế di chuyển tâm
        // lại để aim mượt mà nhanh chóng nhanh hơn mạnh hơn ghim chặt
        // hơn vào đầu nhiều hơn"). The old band gains closed only 68–85 %
        // of a mid residual per tick and the band edges themselves read
        // as speed jerks ("giật giật"). The game's own integration is the
        // real rate limiter (measured 0.1–0.6 of each commanded step,
        // never overshooting — #209/#210), so the commanded step is now
        // the FULL live residual every tick (gain 1.0, hard-capped) and
        // the smoothness comes from the slew shaping + oscillation
        // damping in the step below. The aim POINT is untouched by any of
        // this (#250: it stays the measured head coordinate).
        // ============================================================
        float gain = 1.f;   // #278: full residual close (was band-shaped)
        float snapDeg = cfg.aimSnapDeg;
        if (snapDeg < 0.6f) snapDeg = 0.6f;   // #273: snap lands ON the head
        float residRad278 = 0.f;   // #278: live residual angle (sign self-heal + log)
        float maxStepRad = cfg.aimMaxTurnRate * 3.14159265f / 180.f * dt;
        if (maxStepRad < 0.14f) maxStepRad = 0.14f;   // #287: floor 5.7→8.0°/tick — quicker catch-up on target switches (≈480°/s)
        // #275/#278 — a lock may start far off the crosshair: keep the
        // 5.7°-floor above and allow the configured cap to do the rest.
        // ============================================================
        // #209 — CLOSED LOOP ON THE VIEW, NOT ON OUR OWN ARITHMETIC.
        // The camera integrates only a FRACTION of the quaternion we write:
        //   21:59:24  err=3.3°  → turn=2.01°/tick   (k≈0.6)
        //   21:59:34  err=3.1°  → turn=0.49°/tick   (k≈0.16)
        //   22:00:05  err=11.0° → turn=1.20°/tick   (k≈0.11)
        // So a step equal to the residual needs 6–10 ticks — exactly the
        // "aim bắt tâm vào đầu chậm, cà giật" report. Commanding the
        // reciprocal of the measured k makes the point land in 1–2 ticks.
        // Clamped: never weaker than the configured gain, never more than
        // 3.5× (a 10° residual may then command 35°, the rate cap still
        // bounds it, and k is re-measured every tick so a bad estimate
        // self-corrects instead of ringing).
        // ============================================================
        // #210 — THE #209 OVERDRIVE IS REVERTED. IT MADE THE AIM WORSE.
        // 22:32 device log, on build 209, with the reciprocal-gain hack live:
        //     aimChk: dView=54.4        (was 1–16° on 208)
        //     aimChk: dView=-230.2
        //     aimView: viewErr=129.4deg / 54.5deg / 31.3deg
        //     aim(150): err=18.4 / 21.1 / 25.9 deg   ← the commanded step
        // `turn / prevStep` is NOT a clean gain estimate: `turn` also
        // contains the TARGET's own motion and the projection's own drift,
        // so dividing by it over-drove the write by 3.5× and flung the
        // camera past the head. Measured, rejected, reverted.
        // `kView` stays in the log as a DIAGNOSTIC only (`gainEff == gain`).
        // ============================================================
        // #278: gainEff removed with the band gains — the step above IS
        // the gain now (full residual, slew-shaped).

        // ---- learned sign conventions ----------------------------------
        // A build whose quaternion pitch axis is inverted would make the
        // loop diverge; instead of trusting a one-shot calibration taken
        // against a possibly stale matrix, watch the residual: if it keeps
        // GROWING while we steer, flip. This is the self-heal for
        // "aim ngược lên/xuống khi chênh độ cao".
        static int sSignYaw = 1, sSignPitch = 1;
        static float sPrevErrPx = -1.f;
        static int   sWorseTicks = 0;
        static CFAbsoluteTime sSignLogAt = 0;
        // #163: the camera channel carries its OWN signs — the quat
        // handedness and the camera-field direction are independent
        // conventions, and the camera loop below needs them.
        static int sCamDSignY = 1, sCamDSignP = 1;

        float errPx = 0.f;
        if (haveScreen) {
            float dxs = (float)tScr.x - (float)screenCenter.x;
            float dys = (float)tScr.y - (float)screenCenter.y;
            errPx = sqrtf(dxs * dxs + dys * dys);
            // #199 — THE OSCILLATION. `err` in the device log swings
            // 12.3° → 0.7° → 12.4° on the SAME target within one second
            // and never settles. That is this learner: a WALKING enemy
            // re-opens the residual every tick (we correct, he moves, the
            // residual grows by >6 px), 12 of those in a row flipped the
            // sign convention, the next ticks then steered the WRONG WAY
            // until it flipped back — the crosshair swings past the head
            // and back to where it started. A growing residual only means
            // "our sign is wrong" when the TARGET ITSELF is not moving;
            // when it is, growth is the enemy's own velocity. So the
            // target's per-tick motion now gates the counter.
            static FFVector3 sPrevTgtSgn;
            static BOOL sPrevTgtSeen = NO;
            float tmx = tgt.x - sPrevTgtSgn.x;
            float tmz = tgt.z - sPrevTgtSgn.z;
            float tgtMoved = sqrtf(tmx * tmx + tmz * tmz);
            BOOL tgtStill = (!sPrevTgtSeen) || (tgtMoved < 0.06f);
            sPrevTgtSgn = tgt; sPrevTgtSeen = YES;
            if (sPrevErrPx > 0.f) {
                if (errPx > sPrevErrPx + 6.f && tgtStill) sWorseTicks++;
                else if (errPx < sPrevErrPx - 2.f || !tgtStill) sWorseTicks = 0;
            }
            sPrevErrPx = errPx;
            if (sWorseTicks >= 12) {
                sWorseTicks = 0;
                // ============================================================
                // #207 — THE AUTO-FLIP IS GONE. IT WAS BREAKING THE AIMBOT.
                // 21:34:59 device log, verbatim:
                //   aim: residual growing while target still (err=245px)
                //        → flipped aim convention (yaw=-1 pitch=-1 camY=-1 camP=-1)
                // and from that second on `viewErr` NEVER converged again:
                //   18.2 → 10.2 → 19.5 → 8.6 → 14.1 → 15.1 → 18.4 deg
                // while the view WAS turning (aimView turn=2–3°/tick,
                // moved≈still). One 245 px residual — produced by a target
                // that had just teleported 25 m — inverted yaw AND pitch
                // for the rest of the session, and because the inverted
                // loop then produces a *steady* wrong residual instead of a
                // growing one, `sWorseTicks` never reached 12 again: the
                // flip was permanent. This is exactly "aimbot lỗi nặng".
                //
                // The pitch sign has a REAL calibration (sPitchSign, solved
                // against viewForward + the aim quat below); the yaw sign
                // comes from the projection residual itself. Neither needs
                // a residual-growth guess, so the learner is now read-only.
                // ============================================================
                if (nowT - sSignLogAt > 4.0) {
                    sSignLogAt = nowT;
                    void (^hS)(NSString *) = reader.logHandler;
                    if (hS) hS([NSString stringWithFormat:
                        @"aim: residual grew while target still (err=%.0fpx) — "
                        @"auto-flip DISABLED (#207); keeping yaw=%d pitch=%d ",
                        errPx, sSignYaw, sSignPitch]);
                }
            }
        } else {
            sPrevErrPx = -1.f;
        }

        // ---- aim source + world direction -------------------------------
        // Used by (a) the cold-start absolute solve and (b) the
        // rotate-direction fallback channel. The camera eye is preferred
        // when the pose walk is valid; the local head bone is the
        // second choice (it also tracks jump / crouch / prone).
        // ============================================================
        // #202 — THE EYE WAS SWITCHING SOURCE FROM TICK TO TICK.
        // `lp.headBoneOK` is only YES on the ticks where the local pose
        // walk succeeds, and it flickers — the 20:46 log shows the eye
        // moving between the two candidate sources on a 1 s cadence:
        //     eye=[-8.5,13.6,79.3]   (= local head, dy 1.34 over the feet)
        //     eye=[-9.8, 9.7,71.0]   (= camPose, 2–3 m behind, and 9 m off
        //                             when the camera read is bad:
        //                             20:46:33 "eye jump 9.6m rejected")
        // One pivot sits ON the head, the other 2–3 m behind it, so the
        // direction (tgt − eye) changes by several degrees every time the
        // source flips — at 48 m the 9 m camera error alone is 10.6°,
        // which is exactly the err=10.9–12.6° in this log.
        //
        // The head is the right pivot (the row above already says so), so
        // it is now the ONLY one: when the walk fails for a tick, the
        // last MEASURED head-minus-feet offset is re-applied to the live
        // feet (the same trick #198 uses per enemy) instead of jumping to
        // the camera. camPose is used only after 5 s with no head at all.
        // ============================================================
        // #218 — THE EYE IS THE CAMERA. FULL STOP.
        // The 06:41 log (build 217) printed this, and it is the whole
        // reason "aim bot vẫn thế":
        //   aim: eye source head → head-held (-10.7,10.3,23.2)
        //   aim(150) lock: … aimT=[-11.8,10.6,26.7] eye=[-10.7,10.3,23.1]
        //                  dist=2m err=3.1deg
        //   aim: eye jump 60.6m rejected (kept -10.7,10.3,23.2)
        // The pivot had collapsed ONTO THE TARGET's head: the "head" and
        // "head-held" sources take `lp.headPos`, and `lp` is re-resolved
        // every tick — when the spectate camera switched bodies, the local
        // struct came back holding the enemy's head. (tgt − eye) then
        // measured 2 m instead of 55 m, the commanded yaw was garbage
        // (viewErr=162.9deg), and the eye-jump guard dutifully PINNED that
        // body so the tick after could not recover either.
        // A bone is never an eye: the camera is. The head/head-held
        // sources (#202) are deleted, not disabled — they were the "aim at
        // a fixed spot" bug in #213 and the "aim at the enemy's head with
        // the enemy's head" bug here. Source classes, in order:
        //   proj  — the eye `project:` used this tick (same point the
        //           ESP dot was drawn from, #217)
        //   cam   — the calibrated camera position
        //   hold  — the last good camera eye, for at most 0.30 s
        // Anything else: no aim at all (the pivot gate below decides).
        // ============================================================
        FFVector3 aimSrc = (FFVector3){0.f, 0.f, 0.f};
        BOOL srcFromCamPose = NO;
        {
            static FFVector3 sCamEyeLast;
            static CFAbsoluteTime sCamEyeAt = 0;
            static int sSrcPrev = -1;
            static CFAbsoluteTime sSrcLogAt = 0;
            float camXYZ[3] = {0.f, 0.f, 0.f};
            BOOL haveProj = [reader projEye:camXYZ ageS:NULL];
            if (!haveProj) [reader camEye:camXYZ];
            BOOL camOK = isfinite(camXYZ[0]) && isfinite(camXYZ[1]) &&
                         isfinite(camXYZ[2]) &&
                         camXYZ[1] > 0.3f && camXYZ[1] < 500.f &&
                         !(fabsf(camXYZ[0]) < 0.01f && fabsf(camXYZ[2]) < 0.01f);
            int srcNow = -1;
            if (camOK) {
                aimSrc = (FFVector3){camXYZ[0], camXYZ[1], camXYZ[2]};
                srcFromCamPose = YES;
                sCamEyeLast = aimSrc;
                sCamEyeAt = nowT;
                srcNow = haveProj ? 0 : 1;
            } else if (sCamEyeAt > 0 && (nowT - sCamEyeAt) < 0.30) {
                aimSrc = sCamEyeLast;           // 0.3 s hold, never longer
                srcFromCamPose = YES;
                srcNow = 2;
            }
            if (srcNow != sSrcPrev && nowT - sSrcLogAt > 2.0) {
                sSrcLogAt = nowT;
                void (^hs2)(NSString *) = reader.logHandler;
                if (hs2) hs2([NSString stringWithFormat:
                    @"aim: eye src=%s (%.1f,%.1f,%.1f)",
                    srcNow < 0 ? "NONE" : (srcNow == 0 ? "proj" :
                                          (srcNow == 1 ? "cam" : "hold")),
                    aimSrc.x, aimSrc.y, aimSrc.z]);
            }
            sSrcPrev = srcNow;
        }
        // #188 — EYE JUMP GUARD, CAMERA-TO-CAMERA ONLY.
        // #213 made this 12 m for the camera pivot: a camera jump is a real
        // move (spectate switch / respawn), not a bad read. #202 read it the
        // other way round and pinned the *body* the camera had left behind;
        // with the bone sources gone there is no class change left to pin.
        {
            static FFVector3 sEyePrev;
            static CFAbsoluteTime sEyeAt = 0, sEyeLog = 0;
            static BOOL sEyeSeen = NO;
            float jx = aimSrc.x - sEyePrev.x;
            float jy = aimSrc.y - sEyePrev.y;
            float jz = aimSrc.z - sEyePrev.z;
            float jump = sqrtf(jx * jx + jy * jy + jz * jz);
            if (!srcFromCamPose) { sEyeSeen = NO; }
            else if (sEyeSeen && (nowT - sEyeAt) < 0.40f && jump > 12.0f) {
                aimSrc = sEyePrev;              // keep the last sane camera
                if (nowT - sEyeLog > 1.0) {
                    sEyeLog = nowT;
                    void (^hj)(NSString *) = reader.logHandler;
                    if (hj) hj([NSString stringWithFormat:
                        @"aim: eye jump %.1fm rejected (kept "
                        @"%.1f,%.1f,%.1f)", jump,
                        aimSrc.x, aimSrc.y, aimSrc.z]);
                }
            } else if (srcFromCamPose) {
                sEyePrev = aimSrc;
                sEyeAt = nowT;
                sEyeSeen = YES;
            }
            // #252 — TORN-PIVOT FLAG for the write gate below: a
            // tick-to-tick pivot move > 5 m (an ACCEPTED teleport like
            // 03:47:29's 43 m `cam moved`, or the rejected-jump keep
            // above) means the solve is aiming from a camera that is no
            // longer there. Walking/vehicles never move the pivot 5 m in
            // one 60 Hz tick (300 m/s) — only teleports and torn reads do.
            {
                static FFVector3 sPivotPrev = {0.f, 0.f, 0.f};
                static CFAbsoluteTime sPivotPrevAt = 0;
                // #258 — A SOURCE FLAP IS NOT A TORN READ. The 11:45 log
                // held the steer mid-engagement (`steer held` right after
                // our own 42°/tick snap) because the eye source swapped
                // proj↔camPose in one tick and the two sources' pivots sit
                // metres apart. Compare ONLY same-source samples; a source
                // change re-seeds instead of tearing (a real teleport moves
                // one source's own pivot >5 m and still tears).
                static int sPivotPrevSrc = -1;
                int psrcNow = srcFromCamPose ? 1 : 0;
                if (sPivotPrevAt > 0 && (nowT - sPivotPrevAt) < 0.15 &&
                    sPivotPrevSrc == psrcNow) {
                    float ppx = aimSrc.x - sPivotPrev.x;
                    float ppy = aimSrc.y - sPivotPrev.y;
                    float ppz = aimSrc.z - sPivotPrev.z;
                    sPivotTorn = (ppx * ppx + ppy * ppy + ppz * ppz) > 25.f;
                } else {
                    sPivotTorn = NO;
                }
                sPivotPrev = aimSrc; sPivotPrevAt = nowT;
                sPivotPrevSrc = psrcNow;
            }
        }
        // ============================================================
        // #213 — THE PIVOT MUST BE THE CAMERA, NOT A BODY.
        // 22:51 log (build 211): every aim line was computed from
        //   eye=[36.9,9.6,77.4]      ← lp.headPos, FROZEN for 30 s
        // while `viewDiag eye=` walked 39,78 → 17,73 and the camera
        // teleported twice (`cam moved` 12.2 m / 10.5 m in one sample).
        // The yaw that came out of that pivot was
        //   raw yaw=-92.4 cam=(-86.0) / raw yaw=-134.7 cam=(-44.2) dView=90.5
        // i.e. the game turned the view ~90-100° AWAY from the enemy, and
        // `err` sat at 9-15° for thirty seconds. That is what "aim vào một
        // vị trí cố định" is: the crosshair is computed from a point that
        // is not where the player is.
        // The camera position is the ONLY source that (a) is live, (b) is
        // the pivot the projection itself uses, so the commanded rotation
        // actually lands on the projected dot.
        {
            // ============================================================
            // #217 — PIVOT ABOUT THE EYE THE BOXES WERE DRAWN FROM.
            // `camEye` is `_camPos`; the projection does NOT always use it:
            // when the camera pose is stale or the walk fails, `project:`
            // switches to the aim-quat derived eye (#143/#157). The 06:23
            // log shows the consequence — `err` 3.9–12.1° at 4–10 m while
            // every standing target inside `aimView` read 0.3–1.9°: the
            // crosshair and the dot were computed from two different
            // points, and no gain tuning can close that gap.
            // `projEye:` publishes the exact eye used this tick.
            // ============================================================
            float cx[3] = {0.f, 0.f, 0.f};
            BOOL pivotFromProj = [reader projEye:cx ageS:NULL];
            if (!pivotFromProj) [reader camEye:cx];
            sAimEyeSrc284 = pivotFromProj ? 0 : 1;   // #284
            BOOL camJunk = !(isfinite(cx[0]) && isfinite(cx[1]) && isfinite(cx[2])) ||
                           cx[1] < 0.3f || cx[1] > 500.f ||
                           (fabsf(cx[0]) < 0.01f && fabsf(cx[2]) < 0.01f);
            float bx = lp.worldPos.x, by = lp.worldPos.y + 1.2f, bz = lp.worldPos.z;
            float dcb = -1.f;
            if (!camJunk) {
                float qx = cx[0] - bx, qy = cx[1] - by, qz = cx[2] - bz;
                dcb = sqrtf(qx * qx + qy * qy + qz * qz);
            }
            // A far camera is either (a) SPECTATING — the camera follows
            // another body and jumps 10-25 m between samples — or (b) a
            // FROZEN camera read (the #143 m_LocalPosition that never
            // moves). They need opposite handling, and the difference is
            // motion: a frozen value does not change between ticks.
            static FFVector3 sCamPrev; static CFAbsoluteTime sCamPrevAt = 0;
            BOOL camMoves = NO;
            if (sCamPrevAt > 0) {
                float mx = cx[0] - sCamPrev.x, my = cx[1] - sCamPrev.y,
                      mz = cx[2] - sCamPrev.z;
                if (mx * mx + my * my + mz * mz > 0.0025f) camMoves = YES;  // > 5 cm
            }
            sCamPrev = (FFVector3){cx[0], cx[1], cx[2]};
            sCamPrevAt = nowT;
            // #215 — A 0.35 s TIMER, NOT A MOTION TEST.
            // The 23:42 log shows the motion discriminator flip-flopping:
            //   23:42:53  camera FROZEN 93.9m from body → pivot = head
            //   23:43:00  camera 8.6m from local body → spectating, gated
            //   23:43:01  aim ran again from eye=[4.3,9.7,80.8] (the stale
            //             body) and produced raw yaw=+74.7 with the camera
            //             way off (dView=21.0)
            // i.e. between two samples the camera looked "still" and the
            // aim silently fell back to a body that was metres away. A
            // third-person camera NEVER sits more than 8 m from its body
            // for a third of a second during play, so the rule is now
            // simply: far for 0.35 s → do not aim at all.
            // #217 — SAFETY VALVE FOR A FROZEN LOCAL BODY.
            // If the body read itself freezes (the 06:24 log sat on
            // `body=15.4,9.5,84.3` for 15 s while the camera walked 19-34 m
            // away), `dcb` is meaningless and gating would switch the aim
            // off for the rest of the match. A body that has not moved
            // 2 cm in 2 s while the camera moved is a STALE READ, not a
            // spectate state — fall through and pivot on the (live) camera.
            static FFVector3 sBodyPrev; static CFAbsoluteTime sBodyMoveAt = 0;
            {
                float bdx = bx - sBodyPrev.x, bdy = by - sBodyPrev.y,
                      bdz = bz - sBodyPrev.z;
                if (bdx * bdx + bdy * bdy + bdz * bdz > 0.0004f)
                    sBodyMoveAt = nowT;
                sBodyPrev = (FFVector3){bx, by, bz};
            }
            BOOL bodyFrozen = (sBodyMoveAt > 0 && (nowT - sBodyMoveAt) > 2.0f);
            static CFAbsoluteTime sFarSince = 0, sPivotLog = 0;
            if (camJunk || dcb <= 8.0f || bodyFrozen) {
                sFarSince = 0;
            } else if (sFarSince == 0) {
                sFarSince = nowT;
            }
            // #216 — a 20 m+ camera is impossible in third person, so it
            // gets no grace period at all. The 00:06:08 line ran a full aim
            // tick from `src=cam d=73.3m (49.9,9.9,27.1) body=-15.6,9.8,60.0`
            // — the camera had just teleported 71 m (`cam moved` 49.9,27.1
            // → -13.1,60.0) — and produced viewErr=131°.
            BOOL farHard = (dcb > 20.0f);
            // #275 — FROZEN CAMERA ≠ SPECTATING. The 22:34 log gated the aim
            // for 216 s straight (`camera 113.8m from local body … camMoves=0`)
            // while the user was ALIVE and tapping fire (`cb=1 → fire=1`):
            // the camera OBJECT had been destroyed/recreated (death/respawn)
            // and nothing re-ran calibration, so the read stayed frozen at
            // (118.3,5.1,119.9). A camera that has NOT MOVED is a stale read
            // — heal it (re-probe) and pivot on the live body (the third-
            // person camera orbits the body at 1.5-3.5 m anyway). Only a
            // MOVING far camera is a real spectate.
            BOOL camFrozenFar = (!camJunk && !camMoves && dcb > 8.0f &&
                                 !bodyFrozen && lp.hp > 0);
            // #281 — A LIVE VP IS NEVER A REASON TO STOP STEERING. The
            // 14:40 session had the camPos read land on the wrong object
            // and this gate returned "aim gated" — while the VP matrix was
            // VALID (vpOK=1 stale=0) and the whole steer (tScr, the cur
            // anchor from viewForward, the quat + rotdir writes) is computed
            // FROM that VP. A far camera READ against a live VP is a bad
            // read, not a spectate: pivot on the live body and keep the
            // loop running.
            BOOL vpGood281 = ([reader vpOK] && ![reader vpIsStale]);
            if (!camJunk && !bodyFrozen && dcb > 8.0f && (farHard ||
                (sFarSince > 0 && (nowT - sFarSince) > 0.35))) {
                if (camFrozenFar || vpGood281) {
                    if (camFrozenFar)
                        [reader forceCameraReprobe];  // calibrate re-runs next refresh
                    if (nowT - sPivotLog > 3.0) {
                        sPivotLog = nowT;
                        void (^hp4)(NSString *) = reader.logHandler;
                        if (hp4) hp4([NSString stringWithFormat:
                            @"aim(245): camera read FROZEN %.1fm from LIVE body "
                            @"(stale read, camMoves=0) — re-probing camera, "
                            @"pivoting on the live body", dcb]);
                    }
                    aimSrc = (FFVector3){bx, by, bz};
                    srcFromCamPose = YES;
                    sFarSince = 0;
                } else {
                    // The third-person camera orbits the body at 1.5-3.5 m. Ten
                    // to twenty-five metres means the camera is following a
                    // DIFFERENT body — spectating after death. Nothing we write
                    // can hit anyone from there; keep the ESP, drop the aim.
                    if (nowT - sPivotLog > 3.0) {
                        sPivotLog = nowT;
                        void (^hp2)(NSString *) = reader.logHandler;
                        if (hp2) hp2([NSString stringWithFormat:
                            @"aim(245): camera %.1fm from local body for %.2fs "
                            @"(cam %.1f,%.1f,%.1f body %.1f,%.1f,%.1f camMoves=%d) "
                            @"— spectating / dead / bad camera read, aim gated",
                            dcb, (double)(nowT - sFarSince),
                            cx[0], cx[1], cx[2], bx, by, bz, camMoves ? 1 : 0]);
                    }
                    return;
                }
            }
            if (!srcFromCamPose && !camJunk) {
                aimSrc = (FFVector3){cx[0], cx[1], cx[2]};
                srcFromCamPose = YES;
                sAimEyeSrc284 = 1;   // #284 — real camera eye
                // the camera is authoritative — a camera jump is a real
                // move (spectate switch, respawn), never a bad read, so
                // the eye-jump guard must not pin the old point.
                static CFAbsoluteTime sPivotOkLog = 0;
                if (FFDiagVerbose() && nowT - sPivotOkLog > 10.0) {   // #272
                    sPivotOkLog = nowT;
                    void (^hp3)(NSString *) = reader.logHandler;
                    if (hp3) hp3([NSString stringWithFormat:
                        @"aimPivot(245): src=%s d=%.1fm (%.1f,%.1f,%.1f) "
                        @"body=%.1f,%.1f,%.1f bodyFrozen=%d",
                        pivotFromProj ? "proj" : "cam",
                        dcb, cx[0], cx[1], cx[2], bx, by, bz,
                        bodyFrozen ? 1 : 0]);
                }
            }
        }
        // #218 — no camera eye, no aim. Without this the tick fell through
        // to `dir = tgt - (0,0,0)` and aimed from the world origin.
        // #283 — A DEAD CAMERA READ IS NOT A DEAD AIM. The 16:26 log sat
        // with `viewDiag: … pose=0 … eye=(0,0,0)` — the camera native was
        // stale after a match change — and this return kept the aim dead
        // for the whole match. When the camera eye is unreadable but the
        // LOCAL BODY is alive and the VP matrix is live, pivot the aim eye
        // on the body: the same "pivot on the live body" fallback the
        // frozen-camera path already uses (the third-person camera orbits
        // the body at 1.5-3.5 m, and the steering residual is computed
        // FROM the VP, so a body-pivot eye still closes the loop).
        if (!srcFromCamPose) {
            BOOL vpGood283 = ([reader vpOK] && ![reader vpIsStale]);
            float bx283 = lp.worldPos.x, by283 = lp.worldPos.y + 1.2f,
                  bz283 = lp.worldPos.z;
            if (lp.hp > 0 && (bx283 != 0 || by283 != 0 || bz283 != 0) &&
                vpGood283) {
                aimSrc = (FFVector3){bx283, by283, bz283};
                srcFromCamPose = YES;
                sAimEyeSrc284 = 2;   // #284 — body pivot (last resort)
                static CFAbsoluteTime sBodyEyeLog283 = 0;
                if (nowT - sBodyEyeLog283 > 3.0) {
                    sBodyEyeLog283 = nowT;
                    void (^hbe)(NSString *) = reader.logHandler;
                    if (hbe) hbe(@"aim(245): camera eye unreadable — pivoting the "
                                 @"aim eye on the live body");
                }
            } else {
                return;
            }
        }
        FFAimVec3 dir = {tgt.x - aimSrc.x, tgt.y - aimSrc.y, tgt.z - aimSrc.z};
        float fl = sqrtf(dir.x * dir.x + dir.y * dir.y + dir.z * dir.z);
        if (fl < 0.3f) return;
        dir.x /= fl; dir.y /= fl; dir.z /= fl;

        // ============================================================
        // 2026-12-19 — AIM CORE (FFAimCore.h)
        // ============================================================
        // Two independent problems, two independent fixes:
        //
        // (1) THE GAME'S OWN AIM ASSIST. Free Fire's assist
        //     (Player.m_AimAssist @0x6B8 / EAimAssist) locks the
        //     crosshair to the enemy BODY collider and re-derives the
        //     view from it every frame. Once it parks on the torso the
        //     crosshair stops climbing — this is the "tâm game bắt vào
        //     người rồi thì hết lên đầu" report. FFAimCoreAssistOff
        //     clears the mode flag (GameModeSetting.BanAimAssist@0xC8)
        //     and sets the player's own mode to EAimAssist.AllOff.
        //
        // (2) THE AIM CHANNEL. When this build happens to run
        //     in-process (dylib injection), Player.SetAimRotation is
        //     called through IL2CPP — the game's own setter, so the
        //     shot direction and the aim state agree. As an external
        //     reader that path is unavailable and the camera loop
        //     below stays the driving channel; nothing breaks.
        {
            uint64_t matchG = [reader currentMatchInstance];   // #289 (same reader-authoritative fix)
            if (!matchG) matchG = [FFGame shared].matchInstance;
            // #219 — THE DEFAULT IS NOW "DO NOT KILL THE ASSIST".
            // The operator wants the game's own aim catch available while
            // the aimbot is on ("để game bắt tâm được khi bật aim bot"),
            // but the aim must not be pinned by it ("aim ko bị bắt tâm
            // của game ghì chặt lại"). Both are satisfied by keeping the
            // assist live and letting the closed screen loop (which
            // re-measures the REAL view every tick) compensate the
            // assist's body pull — the assist holds the target, the loop
            // drives the residual onto the head, and the higher gain
            // below makes our step dominate the assist's bias instead of
            // settling metres short on the torso.
            // #220 — THE ASSIST YIELDS WHILE WE STEER. Build-219 kept the
            // assist fully ON during the steer and the closed loop merely
            // "compensated" its body pull — but the pull is exactly what
            // pins the crosshair on the torso ("aim bot bị bắt tâm ghì
            // lại"). So while the aimbot is actively driving (locked,
            // eye resolved, step about to run) the player's EAimAssist
            // goes AllOff and BanAimAssist=1 for the duration (state 3).
            // This is NOT the #219 kill: the game's own catch returns
            // within ~0.4 s of the last steer tick (watchdog on the ESP
            // tick, and on stop), so "game bắt tâm được khi bật aim bot"
            // still holds — the assist just does not fight the climb.
            // aimKillGameAssist=YES keeps the permanent kill path.
            if (cfg.aimKillGameAssist) {
                FFAimCoreAssistOff(matchG, lp.address, YES);
            } else if (haveScreen && haveFocal) {
                // only hold the assist down while the closed loop can
                // actually steer this tick (no projection → no step →
                // nothing to protect, and the watchdog would keep the
                // assist yielded for a channel that is not running).
                int aw = FFAimCoreAssistSteer(matchG, lp.address);
                sSteerAt = nowT;
                if (aw > 0) {
                    void (^hAs)(NSString *) = reader.logHandler;
                    if (hAs) hAs([NSString stringWithFormat:
                        @"aim(245): assist YIELDS while steering (state=%d, "
                        @"ban=1, AllOff) — restored on release/lock loss", aw]);
                }
            } else if (![reader ffAimLockAddr]) {
                // #230 — no screen/focal AND no lock: hand the catch
                // back. With a lock we HOLD the yield (hysteresis, see
                // the watchdog) — no mid-lock flip-flop, no shake.
                FFAimCoreAssistOn(matchG, lp.address);
            }
            if (cfg.aimManagedWrite || cfg.aimSilent) {
                float eye[3] = { aimSrc.x, aimSrc.y, aimSrc.z };
                float tg3[3] = { tgt.x, tgt.y, tgt.z };
                BOOL ok = FFAimCoreAimAt(lp.address, eye, tg3,
                                         cfg.aimSilent, trigFire);
                // ============================================================
                // #206 — IS THE WRITE ACTUALLY MOVING THE VIEW?
                // 21:27 log: `scr=(321,263)` 60 px off the crosshair with
                // `err=11.7deg` on EVERY sample, while hSrc=meas and the
                // measured head matched posePos + GRAPH HUNT to 1 cm. So
                // the point is right and the CROSSHAIR never arrives.
                // `readback==wrote` only proves our own value survived a
                // microsecond; it says nothing about the camera. This
                // samples the real view (VP forward) once per aim tick and
                // counts how many ticks the view actually turned. If
                // `still` dominates while `err` stays at ~12°, the write
                // is not the channel the game integrates — no amount of
                // head tracking can fix that, and it becomes the target of
                // the next change instead of another guess.
                // ============================================================
                {
                    static float sPVF[3] = {0.f, 0.f, 0.f};
                    static BOOL  sPVFOK = NO;
                    float vfn[3];
                    if ([reader viewForward:vfn]) {
                        if (sPVFOK) {
                            float d = vfn[0]*sPVF[0] + vfn[1]*sPVF[1] + vfn[2]*sPVF[2];
                            if (d > 1.f) d = 1.f; else if (d < -1.f) d = -1.f;
                            float ang = acosf(d) * 57.29578f;
                            sVpTurnSum += ang; sVpTurnN++;
                            if (ang > 0.15f) sVpMoved++;
                            else if (ang < 0.02f) sVpStill++;
                            // #209 — HOW MUCH OF OUR STEP DOES THE GAME ACTUALLY
                            // APPLY? `ang` is the view movement THIS tick, which
                            // is the effect of LAST tick's commanded step
                            // (sPrevStepDeg). The 21:59 log pairs them:
                            //   err=11.0deg → turn=1.20deg/tick   (k = 0.11)
                            //   err=3.1deg  → turn=0.49deg/tick   (k = 0.16)
                            //   err=3.3deg  → turn=2.01deg/tick   (k = 0.61)
                            // i.e. the camera integrates only a fraction of the
                            // write, so "apply the whole residual each tick"
                            // still needs 6–10 ticks. Estimate k live (EMA) and
                            // command the reciprocal so the point lands in 1–2.
                            if (sPrevStepDeg > 0.40f && ang > 0.02f) {
                                float k = ang / sPrevStepDeg;
                                if (k > 0.05f && k < 1.60f) {
                                    sViewK += (k - sViewK) * 0.15f;
                                    if (sViewK < 0.15f) sViewK = 0.15f;
                                    if (sViewK > 1.00f) sViewK = 1.00f;
                                }
                            }
                        }
                        sPVF[0]=vfn[0]; sPVF[1]=vfn[1]; sPVF[2]=vfn[2]; sPVFOK=YES;
                    }
                }
                static CFAbsoluteTime sACLog = 0;
                if (nowT - sACLog > 8.0) {   // #272: was 4 s — 3 lines each (aimCore/aimChk/aimView)
                    sACLog = nowT;
                    // #178 — the two questions this line answers:
                    //   1) does the write STICK?      readback vs wrote
                    //   2) is the aim the actual VIEW? camera yaw vs wrote yaw
                    // Both are read back independently (the quat from the
                    // player object, the view from the VP matrix), so a dead
                    // channel cannot hide behind our own bookkeeping.
                    float wq[4] = { 0, 0, 0, 1 }, rbq[4] = { 0, 0, 0, 1 };
                    FFAimCoreLastQuat(wq);
                    [[FFMemory shared] read:lp.address + OFF_PLAYER_AIM_QUAT
                                        to:rbq size:16];
                    float wYaw = 0, wPit = 0, rYaw = 0, rPit = 0, camY = 0, camP = 0;
                    FFAimCoreQuatYawPitch(wq, &wYaw, &wPit);
                    FFAimCoreQuatYawPitch(rbq, &rYaw, &rPit);
                    BOOL camOK = [reader camYawPitchYaw:&camY pitch:&camP];
                    camY *= 57.29578f; camP *= 57.29578f;
                    // #258 — wrap dView into [-180,180]: the raw yaw delta
                    // printed -305.6° mid-engagement (a 54° error) and read
                    // like a catastrophic drift in the log.
                    float dViewN = camY - wYaw;
                    while (dViewN > 180.f) dViewN -= 360.f;
                    while (dViewN < -180.f) dViewN += 360.f;
                    void (^hAC)(NSString *) = reader.logHandler;
                    // #220 — FFBoneTRSStatus appended: the native-TRS
                    // composer (real animated bone chain) has been
                    // invisible in this line while the direct sweep says
                    // "0 candidates"; the next log must show whether the
                    // TRS sweep is latched, still running, or exhausted.
                    // #273 — the old line concatenated five DEAD
                    // subsystem status strings (managed get_method
                    // MISSING, il2cpp syms, "external reader …
                    // impossible", "sweep done, 0 candidates" ×2,
                    // "sw=closed … fa=closed dy<0.1 x50") — ~500 chars
                    // of pure waste every few seconds. Compact now.
                    if (hAC) hAC([NSString stringWithFormat:
                        @"aimCore: raw yaw=%+.1f pitch=%+.1f ok=%d",
                        wYaw, wPit, ok ? 1 : 0]);
                    if (hAC) hAC([NSString stringWithFormat:
                        @"aimChk: wrote=(%.1f,%.1f) readback=(%.1f,%.1f) "
                        @"cam=(%.1f,%.1f) camOK=%d dView=%.1f dStick=%.1f",
                        wYaw, wPit, rYaw, rPit, camY, camP, camOK ? 1 : 0,
                        dViewN, rYaw - wYaw]);
                    {   // #206 — the two numbers that settle it
                        float vfa[3] = {0.f, 0.f, 0.f};
                        float dReal = -1.f;
                        if ([reader viewForward:vfa]) {
                            // #218 — from the aim's own eye, not lp.headPos.
                            // This is why aimView read 162.9deg while the
                            // lock read err=3.1deg on the same tick: the
                            // two numbers used two different pivots.
                            float ax = tgt.x - aimSrc.x;
                            float ay = tgt.y - aimSrc.y;
                            float az = tgt.z - aimSrc.z;
                            float al = sqrtf(ax*ax + ay*ay + az*az);
                            if (al > 1e-3f) {
                                float c = (vfa[0]*ax + vfa[1]*ay + vfa[2]*az) / al;
                                if (c > 1.f) c = 1.f; else if (c < -1.f) c = -1.f;
                                dReal = acosf(c) * 57.29578f;
                            }
                        }
                        float turnAvg = sVpTurnN ? (sVpTurnSum / (float)sVpTurnN) : 0.f;
                        void (^hVR)(NSString *) = reader.logHandler;
                        if (hVR) hVR([NSString stringWithFormat:
                            @"aimView(245): viewErr=%.1fdeg (view vs the POINT) "
                            @"turn=%.2fdeg/tick kView=%.2f moved=%d still=%d of %d",
                            (double)dReal, (double)turnAvg, (double)sViewK,
                            sVpMoved, sVpStill, sVpTurnN]);
                        sVpMoved = 0; sVpStill = 0; sVpTurnN = 0; sVpTurnSum = 0.f;
                    }
                    // #184 — is the aim quat the real view channel?
                    // cam pitch is reported with the OPPOSITE sign
                    // convention to the aim pitch (cam -16.9 vs wrote
                    // +16.8 on the same frame), so the vertical check is
                    // camP + wPit, not camP - wPit.
                    {
                        static int sFollowN = 0;
                        BOOL camLive = camOK &&
                            (fabsf(camY) > 0.01f || fabsf(camP) > 0.01f);
                        BOOL follows = camLive &&
                            fabsf(camY - wYaw) < 8.f &&
                            fabsf(camP + wPit) < 8.f;
                        if (follows && sFollowN < 3) {
                            if (++sFollowN == 3) {
                                if (hAC) hAC([NSString stringWithFormat:
                                    @"aim: camera follows the aim quat "
                                    @"(dYaw=%.1f dPit=%.1f over 3 samples) "
                                    @"— retiring the camRot sweep",
                                    camY - wYaw, camP + wPit]);
                                [reader retireCamRotHunt];
                            }
                        } else if (!follows) {
                            sFollowN = 0;
                        }
                    }
                }
            }
            FFAimCoreEndTick();
        }

        // ---- the step ---------------------------------------------------
        float q[4];
        float err = 0.f;                 // telemetry: applied step (rad)
        // #287 — the signed step we commanded THIS tick (consumed by the
        // touch filter below to tell OUR steering from a finger).
        static float sCmdDeltaYaw287 = 0.f, sCmdDeltaPitch287 = 0.f;
        // ============================================================
        // #210 — FOCAL SELF-CALIBRATION: the commanded step was 5–10× the
        // real error, which is why the crosshair never DWELLED on the head.
        // 22:32 device log, one tick, two measurements of the same thing:
        //     aim(150): scr=(357,180)  err=9.6deg   ← pixel error → angle
        //     aimView:  viewErr=1.9deg              ← real angle to the point
        // The view was 1.9° away and the loop commanded 9.6°: it overshoots
        // by 5×, comes back, overshoots again — the "cà giật" the user sees,
        // and the reason a head-sized target is never held.
        // Cause: `FFAimStepScreen` converts pixels to an angle with the focal
        // we believe the game has (`foc=359` or `569`), while the REAL camera
        // focal is whatever it is. A wrong focal scales EVERY step.
        // Fix: measure the true focal every tick from the two independent
        // measurements — pxErr (projection) and viewErr (real view forward):
        //     f_true = pxErr / tan(viewErr)
        // and feed that to the step. Identity when they agree; clamped
        // 0.40–2.50 and EMA-smoothed so one bad frame cannot rescale it.
        // ============================================================
        // #273 — THE FOCAL NEVER WANDERS (user: "fix fov không bao giờ
        // bị biến đổi trong quá trình chơi"). The sFocK self-calibration
        // (f_true = pxErr / tan(viewErr), EMA-walked 0.75–1.35) was a
        // diagnostic-era patch: the 21:45 log shows it drifting the
        // effective focal 359 → 377 → 352 DURING play, which rescaled
        // every steering step ("fov tự nhỏ lại"). The live VP focal
        // (row lengths — rotation-invariant, see cameraFocalX:y:) is
        // accurate; it is now used exactly as read. sFocK + the aimFoc
        // log line are REMOVED ("xoá bỏ code logic thừa").
        float focalUseX = focalX, focalUseY = focalY;
        BOOL snapFlag278 = NO, dampFlag278 = NO, pinSkip281 = NO;
        BOOL sampleMoved290 = NO;   // #290 — assigned by the stream-tracking block in the deep steer   // #278/#281 telemetry
        BOOL tgtMoving287 = NO;   // #287 — target's own measured speed decides pin vs glide
        if (haveScreen && haveFocal) {
            // ============================================================
            // #278 — THE CROSSHAIR MOVEMENT, REWRITTEN. The desired step
            // is the FULL live screen residual converted to angles (pixel
            // offset → atan → radians) — measured, never predicted. Three
            // mechanisms shape the travel:
            //   SNAP     — inside the snap radius the loop lands exactly
            //              on the head in one tick and PINS (no tail, no
            //              orbit — "ghim chặt hơn vào đầu").
            //   SLEW     — outside it, the commanded angular step may only
            //              CHANGE by maxAccel per tick, so the crosshair
            //              accelerates and glides instead of jerking ("mượt
            //              mà"); a direction reversal may change 2× faster
            //              so a juking enemy is not lagged.
            //   DAMPING  — repeated residual sign flips while the target
            //              itself is still = the loop ringing against the
            //              game's assist/recoil: the step halves for a few
            //              ticks ("không giật giật"). Never a sign flip of
            //              the convention — only the step magnitude.
            // Own-body jump (user airborne) tightens the shaping: the
            // camera bobs vertically while jumping and that bob must not
            // shake the aim ("nhảy lên bắn … chặt hơn"). The composition
            // is the same proven one FFAimStepScreen used: world yaw
            // pre-multiply, local pitch post-multiply.
            // ============================================================
            float rx = (float)tScr.x - (float)screenCenter.x;
            float ry = (float)tScr.y - (float)screenCenter.y;
            float residPx281 = sqrtf(rx * rx + ry * ry);
            float desYaw = atanf(rx / MAX(focalUseX, 1.f)) * (float)sSignYaw;
            float desPit = atanf(ry / MAX(focalUseY, 1.f)) * (float)sSignPitch;
            float desMag = sqrtf(desYaw * desYaw + desPit * desPit);
            // ============================================================
            // #281 — THE SNAP RADIUS IS THE HEAD'S OWN SIZE, AND THE PIN IS
            // A REAL PIN. The 14:40 complaint — "ban can chien aim cu bi
            // hut kho vao dau tam cu rung rung" — came straight out of this
            // block: the old snap was a FIXED ~3.8 px (snapDeg) and even
            // inside it the loop KEPT WRITING the tiny residual every tick.
            // In close combat the head projects 20-150 px tall and the
            // measured head itself bobs a few px per tick while running — a
            // full-gain servo chasing that bob IS the rung. Two changes,
            // both from real measured geometry (head height, distance,
            // focal — nothing invented):
            //   (a) snapPx scales with the head's projected height: within
            //       45 % of the head's OWN pixel size the crosshair is ON
            //       the head — the loop PINS: no write at all this tick
            //       (the old "pin" still wrote every tick). Hysteresis 1.5x
            //       so the pin cannot flicker; capped at 48 px so a garbage
            //       close projection cannot freeze the aim.
            //   (b) the commanded step is PROPORTIONAL to the residual
            //       measured in head-widths: clamp(resid/headAng, 0.30,
            //       1.50). Close in (residual inside ~1 head width) the loop
            //       steps gently — no overshoot, no ring; far out it
            //       commands up to 1.5x — enough to catch a runner instead
            //       of trailing forever.
            // ============================================================
            float headAng281 = 0.f;   // the head's own angular height (rad)
            {
                float dHead = sqrtf((tgt.x - aimSrc.x) * (tgt.x - aimSrc.x) +
                                    (tgt.y - aimSrc.y) * (tgt.y - aimSrc.y) +
                                    (tgt.z - aimSrc.z) * (tgt.z - aimSrc.z));
                // #282 — THE SKULL SIZE IS head-to-chest, NOT head-over-feet.
                // best.headHeight is the head's height ABOVE THE FEET
                // (1.05-1.4 m); using it as the pin radius made the "snap"
                // 3-5x bigger than the actual skull, so in close combat the
                // loop pinned ~30 px AWAY from a 12 px head ("kho vao
                // dau"). The physical skull size is the MEASURED head-to-
                // chest distance (real chest node, or the composed chest);
                // 0.30 m standing fallback when neither is sane.
                float hM = 0.30f;
                float hx = best.headPos.x - best.chestPos.x;
                float hy = best.headPos.y - best.chestPos.y;
                float hz = best.headPos.z - best.chestPos.z;
                float hToC = sqrtf(hx * hx + hy * hy + hz * hz);
                if (hToC > 0.12f && hToC < 0.60f) hM = hToC;
                if (dHead > 0.4f) headAng281 = hM / dHead;
                if (headAng281 > 0.6f) headAng281 = 0.6f;
            }
            float snapPx278 = (focalUseY > 1.f)
                ? focalUseY * tanf(snapDeg * 3.14159265f / 180.f) : 3.f;
            {
                float headPx281 = headAng281 * MAX(focalUseY, 1.f);
                float snapByHead = 0.45f * headPx281;
                if (snapByHead > 48.f) snapByHead = 48.f;
                if (snapByHead > snapPx278) snapPx278 = snapByHead;
            }
            static BOOL sPinned281 = NO;
            static uint64_t sPinnedAddr281 = 0;
            if (sPinnedAddr281 != best.address) {   // target change = fresh pin state
                sPinned281 = NO; sPinnedAddr281 = best.address;
            }
            // #287 — MOVING TARGETS ARE GLIDED, NOT PINNED. The true pin
            // (#281, zero writes inside the snap radius) is right for a
            // STANDING enemy — it is what killed the "rung rung" on the
            // head. But a moving head drifts inside the snap zone with no
            // write at all until it crosses 1.5x, then the loop jumps —
            // "dật dật khi tâm cố bám" and the crosshair visibly lags the
            // enemy's real motion (user: "tốc độ tiệm cận tốc độ các
            // chuyển động thật"). The target's own speed (60 Hz feet
            // velocity, tracker when fresh) decides: > 0.30 m/s = moving
            // → the crosshair keeps WRITING small proportional steps
            // inside the zone (glide with the real motion); ≤ 0.30 m/s =
            // still → the true pin stays exactly as before.
            float tgtSpd287 = sqrtf(sLeadLastA[0] * sLeadLastA[0] +
                                    sLeadLastA[1] * sLeadLastA[1] +
                                    sLeadLastA[2] * sLeadLastA[2]);
            if (sTrkHave) {
                float ts287 = sqrtf(sTrkVel[0] * sTrkVel[0] +
                                    sTrkVel[1] * sTrkVel[1] +
                                    sTrkVel[2] * sTrkVel[2]);
                if (ts287 > tgtSpd287) tgtSpd287 = ts287;
            }
            // #291 — STREAM-RATE TRACKING, FIXED SIGNAL (supersedes #290).
            // #290 gated on sTrkSrc ("fresh this tick"), but that flag is
            // written by the refresh pump for the LAST body it processed —
            // usually NOT the locked one — so headFresh290 was false on
            // most locked ticks and the write-through never engaged (290
            // device log: still 60-75% still-ticks, "vẫn dật dật").
            // Correct signal, per locked body: the aim point stream itself.
            // tgt is this tick's picked measured head for `best` (fresh
            // rung, tracker, or #278 translated cache). If it displaced
            // >2.5 cm from the baseline sample (accumulating over <=0.1 s,
            // so slow strafes count too), the point just moved — moving
            // NOW: glide/write-through this tick. Static point: the #281
            // pin stands untouched. Baseline re-anchors on move, body
            // change, or 0.1 s age.
            static FFVector3 sLastSamp290 = {0.f, 0.f, 0.f};
            static uint64_t sLastSampAddr290 = 0;
            static CFAbsoluteTime sLastSampAt290 = 0;
            sampleMoved290 = NO;
            {
                BOOL sameBody291 = (sLastSampAddr290 == best.address && sLastSampAt290 > 0);
                if (sameBody291) {
                    float sdx290 = tgt.x - sLastSamp290.x;
                    float sdy290 = tgt.y - sLastSamp290.y;
                    float sdz290 = tgt.z - sLastSamp290.z;
                    sampleMoved290 = (sqrtf(sdx290*sdx290 + sdy290*sdy290 + sdz290*sdz290) > 0.025f);
                }
                if (sampleMoved290 || !sameBody291 || (nowT - sLastSampAt290) > 0.10) {
                    sLastSamp290 = tgt; sLastSampAddr290 = best.address; sLastSampAt290 = nowT;
                }
            }
            tgtMoving287 = (tgtSpd287 > 0.20f) || sampleMoved290;   // #291 flat gate (sTrkHave is pump-global too)
            BOOL inSnap278;
            if (sPinned281) {
                inSnap278 = residPx281 <= snapPx278 * 1.5f;   // exit hysteresis
                if (!inSnap278) sPinned281 = NO;
            } else {
                inSnap278 = residPx281 <= snapPx278;
                if (inSnap278) sPinned281 = YES;
            }
            snapFlag278 = inSnap278;
            if (!inSnap278) {
                float residAng281 = atanf(residPx281 / MAX(focalUseY, 1.f));
                float g281 = 1.f;
                if (headAng281 > 1e-4f) {
                    g281 = residAng281 / headAng281;
                    if (g281 < 0.30f) g281 = 0.30f;
                    if (g281 > 1.50f) g281 = 1.50f;
                }
                // #282 — ACTUATOR OVERDRIVE (the #209 fix, finally applied).
                // The camera integrates only a MEASURED fraction k of each
                // commanded step (sViewK EMA; the 16:00 log measured
                // kView=0.38-0.61) — commanding the raw residual therefore
                // leaves the camera trailing a running enemy forever ("toc
                // do bam aim cham … khong bat kip duoc dau dich"). Multiply
                // by the reciprocal of the MEASURED k, clamped [1.0, 2.5].
                // This compensates the ACTUATOR only — the aim point stays
                // the real measured head (#250 intact, no prediction).
                {
                    float k282 = sViewK;
                    if (!(k282 > 0.15f)) k282 = 0.15f;
                    if (k282 > 1.f) k282 = 1.f;
                    float od282 = 1.f / k282;
                    if (od282 < 1.f) od282 = 1.f;
                    if (od282 > 2.5f) od282 = 2.5f;
                    g281 *= od282;
                    if (g281 > 2.5f) g281 = 2.5f;
                }
                desYaw *= g281; desPit *= g281; desMag *= g281;
            }
            if (desMag > maxStepRad && desMag > 1e-6f) {
                float k278 = maxStepRad / desMag;
                desYaw *= k278; desPit *= k278;
            }
            residRad278 = atanf(residPx281 / MAX(focalUseY, 1.f));
            static float sStepYaw = 0.f, sStepPit = 0.f;
            static CFAbsoluteTime sStepAt = 0;
            float dtS = (float)(nowT - sStepAt);
            if (!(dtS > 0.f) || dtS > 0.1f) dtS = 1.f / 60.f;
            sStepAt = nowT;
            // own vertical motion (user jumping / falling)
            static float sOwnY278 = 0.f; static BOOL sOwnYHave278 = NO;
            float ownVy278 = (sOwnYHave278 && dtS > 1e-4f)
                ? fabsf(lp.worldPos.y - sOwnY278) / dtS : 0.f;
            sOwnY278 = lp.worldPos.y; sOwnYHave278 = YES;
            BOOL ownAir278 = ownVy278 > 1.5f;
            // #287 — FASTER SLEW RAMP (user: "mượt mà nhanh lẹ … tốc
            // độ tiệm cận tốc độ các chuyển động thật"): 0.10→0.16 rad
            // per tick of growth (5.7→9.2°/tick²) so the crosshair reaches
            // a strafer's speed in 1-2 ticks instead of 3-4, and the
            // reversal response 2→2.5× so a juking enemy is followed
            // without the old visible lag-then-catch burst.
            float maxAccel = 0.16f * (dtS * 60.f);
            if (sampleMoved290) maxAccel *= 2.0f;   // #290 ramp at stream rate, not shaper rate   // ≈9.2°/tick per tick ramp
            if (maxAccel < 0.05f) maxAccel = 0.05f;
            if (ownAir278) maxAccel *= 0.6f;
            float stepYaw, stepPit;
            if (inSnap278) {
                if (tgtMoving287) {
                    // #287 — GLIDE WITH THE REAL MOTION: the enemy is
                    // moving, so keep writing — a gentle proportional step
                    // tracks the head's own speed without chasing its bob
                    // (the residual is small inside the zone, and the
                    // slew shaper below still smooths each step).
                    float g287 = 0.85f;
                    {   // #290 — actuator overdrive, same as outside-snap:
                        // the camera applies only ~kView of each command, so
                        // the raw 0.85 glide trails the sample stream by ~half.
                        float k290 = sViewK;
                        if (!(k290 > 0.15f)) k290 = 0.15f;
                        if (k290 > 1.f) k290 = 1.f;
                        float od290 = 1.f / k290;
                        if (od290 < 1.f) od290 = 1.f;
                        if (od290 > 2.5f) od290 = 2.5f;
                        g287 *= od290;
                        if (g287 > 2.5f) g287 = 2.5f;
                    }
                    stepYaw = desYaw * g287; stepPit = desPit * g287;
                    sStepYaw = stepYaw; sStepPit = stepPit;
                } else {
                    // snap bypasses the slew shaper — pin to the head NOW,
                    // and reset the shaper at the pin (no stale ramp).
                    stepYaw = desYaw; stepPit = desPit;
                    sStepYaw = 0.f; sStepPit = 0.f;
                    pinSkip281 = YES;   // #281 — a real pin: zero writes while ON the head
                }
            } else {
                float ay = maxAccel, ap = maxAccel;
                if (desYaw * sStepYaw < 0.f) ay *= 2.5f;   // reversal: #287 faster still
                if (desPit * sStepPit < 0.f) ap *= 2.5f;
                float dys278 = desYaw - sStepYaw;
                float dps278 = desPit - sStepPit;
                if (dys278 > ay) dys278 = ay; else if (dys278 < -ay) dys278 = -ay;
                if (dps278 > ap) dps278 = ap; else if (dps278 < -ap) dps278 = -ap;
                stepYaw = sStepYaw + dys278;
                stepPit = sStepPit + dps278;
                sStepYaw = stepYaw; sStepPit = stepPit;
            }
            // ---- oscillation damping (anti "giật giật") -----------------
            {
                static float sPrevRX278 = 0.f, sPrevRY278 = 0.f;
                static int sFlipX278 = 0, sFlipY278 = 0;
                static CFAbsoluteTime sDampUntil278 = 0;
                static FFVector3 sDampTgt278 = {0.f, 0.f, 0.f};
                static BOOL sDampSeen278 = NO;
                float tmx278 = tgt.x - sDampTgt278.x;
                float tmz278 = tgt.z - sDampTgt278.z;
                BOOL still278 = (!sDampSeen278) ||
                    (sqrtf(tmx278 * tmx278 + tmz278 * tmz278) < 0.02f);
                sDampTgt278 = tgt; sDampSeen278 = YES;
                if (still278) {
                    if (sPrevRX278 * rx < 0.f) sFlipX278++; else sFlipX278 = 0;
                    if (sPrevRY278 * ry < 0.f) sFlipY278++; else sFlipY278 = 0;
                } else { sFlipX278 = 0; sFlipY278 = 0; }
                sPrevRX278 = rx; sPrevRY278 = ry;
                int flipNeed278 = ownAir278 ? 2 : 3;
                if (sFlipX278 >= flipNeed278 || sFlipY278 >= flipNeed278) {
                    sDampUntil278 = nowT + 0.12;
                    sFlipX278 = 0; sFlipY278 = 0;
                }
                if (nowT < sDampUntil278 && !inSnap278) {
                    stepYaw *= 0.5f; stepPit *= 0.5f;
                    dampFlag278 = YES;
                }
            }
            float q1[4];
            FFQuatRotY(cur, stepYaw, q1);
            FFQuatRotX(q1, stepPit, q);
            FFQuatNormalize(q);
            err = sqrtf(stepYaw * stepYaw + stepPit * stepPit);   // applied step (rad)
            sPrevStepDeg = err * 57.29578f;   // #209: input of the k estimator
            sCmdDeltaYaw287 = stepYaw;        // #287 — commanded direction
            sCmdDeltaPitch287 = stepPit;
        } else {
            // #162 (user: "xoá hẳn absolute resolve"): the absolute
            // quaternion solve is GONE. It built a direction from the world
            // eye and the pose-fallback head height, which is exactly the
            // "aim vào 1 chỗ cố định" behaviour: with h fixed at 1.62 m the
            // solved direction never depends on the target's real head, and
            // once the matrix exists the screen loop fights it. No matrix
            // ⇒ no aim this tick. Nothing is written, nothing is guessed.
            static CFAbsoluteTime sNoVpAt = 0;
            if (nowT - sNoVpAt > 3.0) {
                sNoVpAt = nowT;
                void (^hNV)(NSString *) = reader.logHandler;
                if (hNV) hNV(@"aim: no view matrix (haveScreen=0) — aim skipped, "
                             "absolute solve removed");
            }
            return;
        }

        // ---- write + verify -------------------------------------------
        static uint64_t sAimAddr = 0;
        static float sAimLastQ[4] = {0.f, 0.f, 0.f, 0.f};
        static BOOL sAimStuck = NO;
        BOOL sameAddr = (sAimAddr == aimAddr);
        if (!sameAddr) { sAimStuck = NO; sAimAddr = aimAddr; }
        BOOL identical = sameAddr &&
            fabsf(sAimLastQ[0] - q[0]) < 1e-5f &&
            fabsf(sAimLastQ[1] - q[1]) < 1e-5f &&
            fabsf(sAimLastQ[2] - q[2]) < 1e-5f &&
            fabsf(sAimLastQ[3] - q[3]) < 1e-5f;
        // Chỉ được bỏ qua lần ghi khi giá trị vừa ghi vẫn còn nằm
        // nguyên trong bộ nhớ (game không ghi đè) — nếu game ghi đè mỗi
        // frame thì phải ghi lại liên tục.
        BOOL canSkip = NO;
        int wroteThisTick = 0;
        if (identical && sAimStuck) {
            float rbSkip[4] = {0.f, 0.f, 0.f, 0.f};
            canSkip = [mem read:aimAddr to:rbSkip size:16] &&
                fabsf(rbSkip[0] - q[0]) < 5e-3f &&
                fabsf(rbSkip[1] - q[1]) < 5e-3f &&
                fabsf(rbSkip[2] - q[2]) < 5e-3f &&
                fabsf(rbSkip[3] - q[3]) < 5e-3f;
            if (!canSkip) sAimStuck = NO;
        }
        // #290 — stream write-through: a freshly Moved head sample earns
        // its step THIS tick; the identical-quat skip above must not eat
        // it. (Pin/center-hold below already stand down via tgtMoving287;
        // torn-pivot and touch holds further down still override.)
        if (sampleMoved290) canSkip = NO;
        // #281 — TRUE PIN: the crosshair is inside the head's own
        // projected pixel size (snapPx278 above). Write NOTHING this tick —
        // no quat, no rotdir, no counter bump — so the pinned view is rock
        // steady instead of micro-stepping every tick ("tam rung rung").
        if (!canSkip && pinSkip281) canSkip = YES;
        // #230 — CENTER HOLD: converged (< 2.5 px), still target (lead
        // < 0.5 m/s) and the last write survived read-back → do NOT
        // rewrite this tick. Re-writing a near-identical quat against a
        // live camera every tick is the micro-dither at the center of
        // the head ("cà giật"); the loop re-engages the moment recoil
        // or the target's own motion re-opens the residual.
        if (!canSkip && haveScreen && sAimStuck &&
            errPx >= 0.f && errPx < 1.2f && !tgtMoving287) {   // #273: 2.5→1.2 px — keep tightening onto the head; #287: a MOVING head is glided, never frozen
            float slx = sLeadLastA[0], sly = sLeadLastA[1], slz = sLeadLastA[2];
            if (sqrtf(slx * slx + sly * sly + slz * slz) < 0.5f) canSkip = YES;
        }
        // #252 — TORN PIVOT HOLD: the camera moved > 5 m this tick.
        // Writing from a pivot in transition steers the crosshair at a
        // direction computed from where the camera USED to be (03:47:29:
        // viewErr=155° right after a 43 m camera teleport) — exactly the
        // "aim vào chỗ khác" the user bans. Hold the write one tick; the
        // loop re-engages on the first stable frame.
        // #279 — torn camera yaw/pitch → no write this tick (same rule
        // as the torn pivot above: a wrong serve is worse than no serve).
        if (sCamTorn279) canSkip = YES;
        if (sPivotTorn) {
            canSkip = YES;
            static CFAbsoluteTime sPTLog = 0;
            if (nowT - sPTLog > 2.0) {
                sPTLog = nowT;
                void (^hpt)(NSString *) = reader.logHandler;
                if (hpt) hpt(@"aim(252): steer held — camera pivot jumped >5m "
                             @"(torn read / teleport), no write from a stale pivot");
            }
        }
        // #273 — TOUCH/GYRO FILTER (user: "giảm thiểu sự can thiệp
        // của cảm ứng … các tương tác làm aim bị rung được lọc đỡ").
        // The user's thumb/gyro ALSO rotates the camera. Pre-273 the
        // closed loop immediately steered BACK against that input every
        // tick — the fight IS the rung. If the camera moved since OUR
        // last commanded value by more than 2.5° while we were NOT
        // firing (recoil excluded on purpose), a finger/gyro is on the
        // view: yield 0.15 s and resume from the CURRENT view instead
        // of dragging back.
        float tVyaw = 0.f, tVpitch = 0.f;
        BOOL tCamOK = [reader camYawPitchYaw:&tVyaw pitch:&tVpitch];
        static float sCmdYaw = 0.f, sCmdPitch = 0.f;
        static float sCmdPrevYaw = 0.f, sCmdPrevPitch = 0.f;   // #275
        static BOOL sCmdHave = NO;
        static CFAbsoluteTime sTouchHoldAt = 0;
        BOOL touchHold = NO;
        BOOL tTorn279 = (tVyaw == 0.f && tVpitch == 0.f);   // #279: torn read
        // #287 — THE INVISIBLE FREEZE. The 18:19 log steered with
        // moved=59 still=98 of 166 ("dật dật khi aim hoạt động và di
        // chuyển tâm"): the #275 ownSteer test compared the camera's
        // ABSOLUTE position against the ABSOLUTE position we commanded
        // — but the game integrates only ~50 % of every commanded step
        // (kView=0.47), so the camera ALWAYS sits several degrees short
        // of sCmdYaw, uDy always points BACKWARD against our own last
        // step, the dot-product sign test failed and the loop declared
        // "finger on the view" — a 0.15 s FULL freeze (no quat write,
        // no camera write) every few ticks, invisible in the log. The
        // test now compares the camera's per-tick VELOCITY direction
        // against the direction of OUR last commanded step: the game's
        // partial integration moves the view the way we commanded (even
        // at half size) = our own steer; a finger/gyro moves the view
        // when we commanded nothing, or against the commanded direction.
        // Threshold 2.5→3° and the hold 0.15→0.12 s. Throttled log added
        // so a REAL touch event is visible in the next session.
        static float sViewPrevYaw287 = 0.f, sViewPrevPitch287 = 0.f;
        static BOOL  sViewPrevHave287 = NO;
        if (tCamOK && !tTorn279 && sCmdHave && !trigFire) {
            float uDy = tVyaw - sCmdYaw, uDp = tVpitch - sCmdPitch;
            float uMag = sqrtf(uDy * uDy + uDp * uDp);
            float vDy = sViewPrevHave287 ? (tVyaw - sViewPrevYaw287) : 0.f;
            float vDp = sViewPrevHave287 ? (tVpitch - sViewPrevPitch287) : 0.f;
            if (uMag > 0.0524f) {   // >3°
                float cDy = sCmdYaw - sCmdPrevYaw;
                float cDp = sCmdPitch - sCmdPrevPitch;
                float cMag = sqrtf(cDy * cDy + cDp * cDp);
                float vMag = sqrtf(vDy * vDy + vDp * vDp);
                // the direction we commanded THIS tick (the step below is
                // already computed): if we commanded ~nothing, any real
                // view motion is a finger.
                float cmdDy287 = sCmdDeltaYaw287, cmdDp287 = sCmdDeltaPitch287;
                float cmdMag287 = sqrtf(cmdDy287 * cmdDy287 +
                                        cmdDp287 * cmdDp287);
                BOOL ownDir;
                if (cmdMag287 > 1e-4f) {
                    ownDir = ((vDy * cmdDy287 + vDp * cmdDp287) > 0.f) &&
                             (vMag <= cmdMag287 * 1.6f + 0.02f);
                } else {
                    // commanded nothing this tick — the only legitimate
                    // motion is the game finishing the PREVIOUS command
                    ownDir = (cMag > 1e-4f) &&
                             ((vDy * cDy + vDp * cDp) > 0.f) &&
                             (vMag <= cMag * 1.35f + 0.02f);
                }
                if (!ownDir) {
                    sTouchHoldAt = nowT;
                    static CFAbsoluteTime sTouchLog287 = 0;
                    if (nowT - sTouchLog287 > 3.0) {
                        sTouchLog287 = nowT;
                        void (^hTc)(NSString *) = reader.logHandler;
                        if (hTc) hTc([NSString stringWithFormat:
                            @"aim(287): touch/gyro hold — view moved %.1f° off "
                            @"the commanded path (user input respected)",
                            (double)(uMag * 57.29578f)]);
                    }
                }
            }
        }
        if (tCamOK && !tTorn279) {
            sViewPrevYaw287 = tVyaw; sViewPrevPitch287 = tVpitch;
            sViewPrevHave287 = YES;
        }
        if (nowT - sTouchHoldAt < 0.12) {
            touchHold = YES;
            if (tCamOK) { sCmdPrevYaw = sCmdYaw; sCmdPrevPitch = sCmdPitch;
                          sCmdYaw = tVyaw; sCmdPitch = tVpitch; sCmdHave = YES; }
        }
        if (touchHold) canSkip = YES;   // finger on the view — don't fight it
        // #287 — the commanded direction is cleared ONLY when the loop
        // truly commanded nothing this tick (held/torn/pinned/touch).
        // The identical-value and center-hold skips keep their previous
        // command alive — the game is still integrating it, so motion
        // in that direction is OURS, not a finger.
        if (sCamTorn279 || sPivotTorn || touchHold || pinSkip281) {
            sCmdDeltaYaw287 = 0.f; sCmdDeltaPitch287 = 0.f;
        }

        if (!canSkip) {
            // #293 silent aim: snapshot the game's own quat BEFORE our
            // first write of the burst; restored untouched on idle. The
            // camLoop + rotDir channels below stay off while silent, so
            // the CAMERA never turns — only the aim quat carries the
            // solution to the shot. (Managed SetAimRotation is dead on
            // this external-reader build, #237 — raw channel only.)
            if (cfg.aimSilent && !sSilentSaved293) {
                float cur293[4] = {0.f, 0.f, 0.f, 1.f};
                if ([mem read:aimAddr to:cur293 size:16]) {
                    for (int i293 = 0; i293 < 4; i293++) sSilentQ293[i293] = cur293[i293];
                    sSilentSaved293 = YES;
                }
            }
            if (![mem write:aimAddr from:q size:16]) {
                static CFAbsoluteTime sAimFailAt = 0;
                if (nowT - sAimFailAt > 5.0) {
                    sAimFailAt = nowT;
                    void (^h)(NSString *) = reader.logHandler;
                    if (h) h([NSString stringWithFormat:
                        @"Aim write FAILED @0x%llX", aimAddr]);
                }
                NSLog(@"[Aim] write FAILED to 0x%llX", aimAddr);
            } else {
            wroteThisTick = 1;
            sAimLastQ[0] = q[0]; sAimLastQ[1] = q[1];
            sAimLastQ[2] = q[2]; sAimLastQ[3] = q[3];
            sAimStuck = NO;
            // Read-back: does the game keep what we wrote, or overwrite
            // it next frame? Overwrite ⇒ fall back to the auxiliary
            // channels below.
            float rb[4] = {0.f, 0.f, 0.f, 0.f};
            BOOL stuck = [mem read:aimAddr to:rb size:16] &&
                fabsf(rb[0] - q[0]) < 5e-3f &&
                fabsf(rb[1] - q[1]) < 5e-3f &&
                fabsf(rb[2] - q[2]) < 5e-3f &&
                fabsf(rb[3] - q[3]) < 5e-3f;
            // 2026-12-18 — WHY THE AIM NEVER MOVED (log 16:50):
            // `stuck=1` was reported on EVERY tick, so this whole fallback
            // block never ran. But stuck=1 only means "the value survived
            // the read-back a few microseconds later"; the game rewrites
            // m_CurrentAimRotation from its own recoil/aim state before the
            // next tick — which is exactly why q kept flipping sign, err
            // stayed at the same ~12° and the crosshair never followed.
            // The turn controller channel (rotate-direction) and the
            // "apply the new aim rotation" counter are the channels the
            // engine actually integrates, so they are now driven on EVERY
            // tick, unconditionally.
            if (stuck) sAimStuck = YES;
            int wroteRotDir = 0, wroteCnt = 0;
            uint64_t rdAddr = lp.address + OFF_PLAYER_ROTATE_DIR;
            float rd[3] = {0.f, 0.f, 0.f};
            if (cfg.aimRotateDirFallback && !cfg.aimSilent) {   // #293 silent: rotDir turns the camera — off
                // #281 — THE ROTDIR CHANNEL IS THE ONE THE ENGINE ACTUALLY
                // INTEGRATES (see above), and it was being fed `dir` =
                // normalize(tgt - aimSrc) — computed FROM the camera-read
                // eye. The 14:40 match had that eye land on the wrong
                // object (`lock ... eye=[-25.1,9.9,35.7]` vs `viewDiag ...
                // eye=(23,10,25)` — 50 m apart, the camPos read had
                // re-probed onto garbage), so EVERY tick wrote a rotate-
                // direction pointing the wrong way: the engine yanked the
                // view along it while the quat channel pulled back — that
                // is the "tam cu rung rung / aim cu bi hut" of close combat,
                // and why scoped (camera follows the QUAT there, div=0)
                // stayed clean while hip fire shook. The quat we write was
                // composed from the LIVE screen residual and the VP forward
                // (camYawPitchYaw IS viewForward) — its own forward IS the
                // direction we are commanding. Writing that keeps both
                // channels consistent with the projection the residual came
                // from: correct even when the eye read is garbage. Same
                // quat->forward math as _eyeFwd in FFGameReader.
                float rqx = q[0], rqy = q[1], rqz = q[2], rqw = q[3];
                rd[0] = 2.f * (rqw * rqy + rqx * rqz);
                rd[1] = 2.f * (rqy * rqz - rqw * rqx);
                rd[2] = 1.f - 2.f * (rqx * rqx + rqy * rqy);
                float rl2 = sqrtf(rd[0] * rd[0] + rd[1] * rd[1] + rd[2] * rd[2]);
                if (rl2 > 1e-3f) { rd[0] /= rl2; rd[1] /= rl2; rd[2] /= rl2; }
                if ([mem write:rdAddr from:rd size:12]) wroteRotDir = 1;
            }
            uint64_t cntAddr = lp.address + OFF_PLAYER_SETAIM_COUNT;
            if (cfg.aimBumpCount) {
                uint64_t c = 0;
                if ([mem readU64:cntAddr to:&c] &&
                    [mem writeU64:cntAddr val:c + 1]) wroteCnt = 1;
            }
            // #282 — WRITE BURST: WIN THE FRAME. In hip fire the game
            // rewrites the aim rotation every frame from its own camera
            // state (touch drag / recoil recovery), and our single write
            // per aim tick lost that fight — the 16:00 log shows the field
            // holding OUR exact value (readback ok) while the camera sat
            // 8-13 deg away, frozen on 63 of 132 ticks: "cu dat dat kho
            // vao dau". Three writes per tick make our command the live
            // value most of the frame, so the camera integrates it instead
            // of fighting it. Only while STEERING — the true pin (#281)
            // writes nothing at all once the crosshair is on the head.
            for (int wb282 = 0; wb282 < 2; wb282++) {
                [mem write:aimAddr from:q size:16];
                if (cfg.aimRotateDirFallback && wroteRotDir)
                    [mem write:rdAddr from:rd size:12];
                if (cfg.aimBumpCount && wroteCnt) {
                    uint64_t c2 = 0;
                    if ([mem readU64:cntAddr to:&c2])
                        [mem writeU64:cntAddr val:c2 + 1];
                }
            }
            // #163: the camera channel moved OUT of this block — it now
            // runs its own residual loop after canSkip (see below). The
            // absolute atan2/asin solve that used to live here is gone.
            static int sWdLast = -1;
            int wdNow = (wroteRotDir << 1) | wroteCnt;
            if (wdNow != sWdLast) {
                sWdLast = wdNow;
                void (^hW)(NSString *) = reader.logHandler;
                if (hW) hW([NSString stringWithFormat:
                    @"aim: channels quat=1 rotdir=%d bumpCount=%d",
                    wroteRotDir, wroteCnt]);
            }
        }
        }   // end if (!canSkip)

        // ---- #163: RESIDUAL-DRIVEN CAMERA LOOP -------------------------
        // Replaces the absolute eye→target solve that used to sit inside
        // `if (!canSkip)`: it wrote atan2/asin(dir) EVERY tick — an
        // eye-to-target vector whose angular shape barely changes while
        // the crosshair moves — so each enemy got one fixed camera
        // direction ("aimbot cứ aim về một chỗ cố định với mỗi ng
        // địch"), and once the game's aim assist parked the crosshair on
        // the body the residual went stale and the view stayed there
        // ("dừng ở thân, không di chuyển tâm đến đầu").
        // Now the camera field only receives an INCREMENTAL STEP
        // proportional to the LIVE screen residual, recomputed from the
        // projection every tick, so the loop keeps pushing the crosshair
        // up onto the head until it is centred — wherever it started.
        // Runs OUTSIDE canSkip on purpose: canSkip gates the quat/assist
        // channels (value survived read-back), while the camera must
        // close its own loop for as long as the trigger is held.
        static int sCamLoopLast = -1;
        int camLoopNow = 0;
        if (!cfg.aimSilent && cfg.aimDriveCamera && haveScreen && haveFocal &&   // #293 silent: camera untouched
            [reader camRotReady] && focalX > 1.f && focalY > 1.f) {
            float vyaw = 0.f, vpitch = 0.f;
            if ([reader camYawPitchYaw:&vyaw pitch:&vpitch]) {
                // residual against the SAME centre the detector uses
                float rdx = (float)tScr.x - (float)screenCenter.x;   // + = target right
                float rdy = (float)tScr.y - (float)screenCenter.y;   // + = target below
                // +yaw = turn right, +pitch = up (view convention)
                // #287 — camLoop gain 1.0→1.25: the camera channel closed
                // only ~half the residual per game frame (kView≈0.47) and
                // visibly trailed a moving head. A mild 1.25 boost tightens
                // the follow without overshoot (the command is re-derived
                // from the LIVE camera every tick, so it self-corrects).
                float gain287 = gain * 1.45f;   // #289 was 1.25 — camera channel still trailed strafers (kView~0.5 x 1.25 = 0.63/tick)
                float dYaw   =  (float)sCamDSignY * gain287 * atanf(rdx / focalX);
                float dPitch = -(float)sCamDSignP * gain287 * atanf(rdy / focalY);
                if (fabsf(dYaw) > maxStepRad)
                    dYaw = (dYaw > 0.f ? maxStepRad : -maxStepRad);
                if (fabsf(dPitch) > maxStepRad)
                    dPitch = (dPitch > 0.f ? maxStepRad : -maxStepRad);
                if (touchHold) {
                    // #273 — finger on the view: re-anchor, do NOT fight.
                    sCmdPrevYaw = sCmdYaw; sCmdPrevPitch = sCmdPitch;
                    sCmdYaw = vyaw; sCmdPitch = vpitch; sCmdHave = YES;
                } else if ([reader camRotDriveYaw:vyaw + dYaw pitch:vpitch + dPitch]) {
                    camLoopNow = 1;
                    sCmdPrevYaw = sCmdYaw; sCmdPrevPitch = sCmdPitch;
                    sCmdYaw = vyaw + dYaw; sCmdPitch = vpitch + dPitch; sCmdHave = YES;
                }
                static CFAbsoluteTime sCamLoopLogAt = 0;
                if (FFDiagVerbose() && nowT - sCamLoopLogAt > 2.0) {   // #273
                    sCamLoopLogAt = nowT;
                    void (^hCL)(NSString *) = reader.logHandler;
                    if (hCL) hCL([NSString stringWithFormat:
                        @"aim: camLoop dYaw=%+.3f dPitch=%+.3f (errPx=%.0f gain=%.2f) "
                        @"off=0x%llX/0x%llX",
                        dYaw * 57.29578f, dPitch * 57.29578f, errPx, gain,
                        (unsigned long long)[reader camYawOffResolved],
                        (unsigned long long)[reader camPitchOffResolved]]);
                }
            }
        }
        if (camLoopNow != sCamLoopLast) {
            sCamLoopLast = camLoopNow;
            void (^hCL2)(NSString *) = reader.logHandler;
            if (hCL2) hCL2([NSString stringWithFormat:
                @"aim: camLoop active=%d (off=0x%llX/0x%llX)", camLoopNow,
                (unsigned long long)[reader camYawOffResolved],
                (unsigned long long)[reader camPitchOffResolved]]);
        }

        // #139: self-recalibrating pitch sign. If our quaternion is accepted
        // by the game (sAimStuck) yet the aim error stays large for a long
        // run, the auto-detected sign is wrong for this build — re-derive it
        // from the validated VP look direction. We only calibrate from our own
        // persisted quaternion, so a game-overwrite cannot poison the compare.
        // #144: the old gate required sAimStuck — but DURING FIRING the
        // game keeps overwriting the quaternion with recoil, so the
        // sign self-correct never ran while the user is actually aiming
        // ("err=160/173" right after the shot). The compare here uses the
        // game's CURRENT VP forward (independent of our quat write), so
        // it is valid even with an overwritten quaternion. Keep only the
        // two safety properties: sustained large error (>25 deg) for
        // ~0.75 s, and a VP forward with a usable y component.
        static int sBadErrN = 0;
        // #278: trigger on the live RESIDUAL angle — `err` is now the
        // (rate-capped) applied step, which can never exceed ~15°/tick, so
        // the old `err > 25°` test could never fire again.
        if (residRad278 > 25.f * 3.14159265f / 180.f) {
            if (++sBadErrN > 45) {
                sBadErrN = 0;
                float vf2[3] = {0.f, 0.f, 0.f};
                BOOL have2 = [reader viewForward:vf2] && fabsf(vf2[1]) > 0.05f;
                // #144: VP fallback — rotate-direction vector (the game
                // direction always reflects the current aim view).
                if (!have2) {
                    FFMemory *mem2 = [FFMemory shared];
                    float rd2[3] = {0.f, 0.f, 0.f};
                    if ([mem2 read:lp.address + OFF_PLAYER_ROTATE_DIR to:rd2 size:12] &&
                        isfinite(rd2[0]) && isfinite(rd2[1]) && isfinite(rd2[2])) {
                        float rl = sqrtf(rd2[0]*rd2[0] + rd2[1]*rd2[1] + rd2[2]*rd2[2]);
                        if (rl > 1e-3f) {
                            vf2[0] = rd2[0] / rl; vf2[1] = rd2[1] / rl; vf2[2] = rd2[2] / rl;
                            have2 = (fabsf(vf2[1]) > 0.05f);
                        }
                    }
                }
                if (have2) {
                    float qc2[4];
                    if ([[FFMemory shared] read:aimAddr to:qc2 size:16]) {
                        float ql = sqrtf(qc2[0]*qc2[0] + qc2[1]*qc2[1] +
                                         qc2[2]*qc2[2] + qc2[3]*qc2[3]);
                        if (ql > 0.5f && ql < 2.f) {
                            for (int i = 0; i < 4; i++) qc2[i] /= ql;
                            FFAimVec3 u = [FFAim forwardFromQuat:qc2];
                            int ns = (u.y * vf2[1] > 0.f) ? -1 : 1;
                            if (ns != sPitchSign) {
                                sPitchSign = ns;
                                void (^hR)(NSString *) = reader.logHandler;
                                if (hR) hR([NSString stringWithFormat:
                                    @"aim: pitchSign self-corrected → %d", ns]);
                            }
                        }
                    }
                }
            }
        } else {
            sBadErrN = 0;
        }

        // ---- telemetry -------------------------------------------------
        // #150: detailed aim diagnostic — where is the aim steered to,
        // and is the write landing back in the game's black box. Logged
        // at ~1 Hz with the per-gate candidate rejection counts.
        void (^h)(NSString *) = [FFGameReader shared].logHandler;
        static CFAbsoluteTime sAimLogAt = 0;
        static CFAbsoluteTime sCandLogAt = 0;
        if (h && nowT - sAimLogAt > 1.0) {
            sAimLogAt = nowT;
            BOOL scopedNow = [reader scopedViewActive];
            NSString *targetName = (best && best.name.length) ? best.name : @"?";
            float headH2 = best ? FFPlayerHeadHeight(best) : 0.f;
            CGPoint hs2 = [reader w2sX:best ? best.worldPos.x : 0.f y:best ? best.worldPos.y + headH2 : 0.f z:best ? best.worldPos.z : 0.f];
            BOOL st = sAimStuck;
            BOOL co = [reader camEyeBoneSource];
            h([NSString stringWithFormat:
                @"aim(245) lock: %@ addr=0x%llX tgt=[%.1f,%.1f,%.1f] aimT=[%.1f,%.1f,%.1f] eye=[%.1f,%.1f,%.1f] headBest=[%.1f,%.1f,%.1f] scr=(%.0f,%.0f) dist=%.0fm err=%.1fdeg q=(%.3f,%.3f,%.3f,%.3f) ps=%d f=%d a=%d wrote=%d stuck=%d offScr=%d scoped=%d zoom=%.2f vpOK=%d stale=%d alive=%d self=%d mate=%d far=%d off=%d cone=%d tgtMate=%d tgtKn=%d tgtHeadH=%.2f hH=%.2f hOK=%d src=%@ path=%@ foc=%.0f lead=(%.1f,%.1f,%.1f) trk=%d tLag=%.2f hSrc=%s res=%.1f snap=%d damp=%d",
                targetName, best ? best.address : 0ULL,
                best ? best.worldPos.x : 0.f, best ? best.worldPos.y : 0.f, best ? best.worldPos.z : 0.f,
                tgt.x, tgt.y, tgt.z,
                aimSrc.x, aimSrc.y, aimSrc.z,
                best ? best.headPos.x : 0.f, best ? best.headPos.y : 0.f, best ? best.headPos.z : 0.f,
                hs2.x, hs2.y, fl, err * 57.2958f,
                q[0], q[1], q[2], q[3], pitchSign, trigFire ? 1 : 0, trigAim ? 1 : 0,
                wroteThisTick, st ? 1 : 0, (hs2.x < -9000.f) ? 1 : 0,
                scopedNow ? 1 : 0, (double)[reader effectiveZoom],
                [reader vpOK] ? 1 : 0, [reader vpIsStale] ? 1 : 0,
                rAlive, rSelf, rMate, rFar, rOff, rCone,
                (best && best.isTeammate) ? 1 : 0,
                (best && best.knocked) ? 1 : 0,
                headH2,
                // #203 — the offset ACTUALLY in use this tick (aimPos.y -
                // feet.y). Together with dot=(dx,dy)px in espDraw this is
                // the only pair of numbers that says whether the aim point
                // is on the real head or 30 cm under it.
                (best ? (best.headPos.y - best.worldPos.y) : 0.f),
                (best && best.headBoneOK) ? 1 : 0,
                sAimEyeSrc284 == 2 ? @"bodyPivot283"
                    : (srcFromCamPose ? @"camPose" : @"headPos"),
                (haveScreen && haveFocal) ? (focalFromVP ? @"S" : @"Sv") : @"A",
                (double)focalY,
                sLeadLastA[0], sLeadLastA[1], sLeadLastA[2],
                sTrkHave ? 1 : 0, (double)sTrkLag,
                // #230: 0 = no measured head (hold), 3/4 (table/seed)
                // are deleted; the hitbox rung reports as "pose" through
                // refreshHeadFor and shows its own `headBox HIT:` line.
                (sTrkSrc == 0) ? "none" :
                (sTrkSrc == 1) ? "track" :
                ((sTrkSrc == 2) ? "pose" :
                 ((sTrkSrc == 5) ? "chain" :
                  ((sTrkSrc == 6) ? "chainY" :
                   ((sTrkSrc == 7) ? "box" :
                    ((sTrkSrc == 8) ? "held" : [reader ffHeadSrcName]))))),
                (double)(residRad278 * 57.29578f),
                snapFlag278 ? 1 : 0, dampFlag278 ? 1 : 0]);
            // #150: candidate-gate summary, once per 6 log ticks — the
            // single number that answers "why is the aim not locking".
            if (nowT - sCandLogAt > 6.0) {
                sCandLogAt = nowT;
                h([NSString stringWithFormat:
                    @"aim(245) gates: players=%lu alive-rej=%d self-rej=%d mate-rej=%d far-rej=%d meas-rej=%d off-rej=%d ring-rej=%d candidates=%d fovPx=%.0f center=(%.0f,%.0f) eye=%.2f bone=%d adsEdges=%d trueSwaps=%d noSwaps=%d",
                    (unsigned long)players.count, rAlive, rSelf, rMate, rFar, rNoMeas, rOff, rCone, rOK,
                    fovPx, screenCenter.x, screenCenter.y,
                    [reader camEyeY], co ? 1 : 0,
                    [reader adsEdgesThisSession], [reader scopeSwapsThisSession],
                    [reader scopeNoSwapsThisSession]]);
            }
        }
    }
}

@end
