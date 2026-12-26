#import "FFOverlay.h"
#import <CoreText/CoreText.h>
#ifndef MIN
#define MIN(a,b) ((a)<(b)?(a):(b))
#endif
#ifndef MAX
#define MAX(a,b) ((a)>(b)?(a):(b))
#endif
#import <objc/message.h>
#import <dlfcn.h>
#import <stdlib.h>
#import <math.h>
#import <string.h>
#import <QuartzCore/QuartzCore.h>
#import "FFGame.h"
#import "FFGameReader.h"
#import "FFMemory.h"   // #126 perf readCount
#import "FFConfig.h"

// Route overlay diagnostics to the UI log (NSLog never reaches the panel)
static void FFOLog(NSString *msg) {
    void (^h)(NSString *) = [FFGameReader shared].logHandler;
    if (h) h(msg);
    else NSLog(@"%@", msg);
}

// ============================================================
// QUEUES
// ============================================================
// #129 ONE serial thread: update_data (ALL memory reads + w2s math)
// and the aim tick share this queue; the main thread only paints drawRect.
dispatch_queue_t FFESPQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("napo.esp.frame", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

// #131: bone resolution runs OFF the frame queue — refreshBones walks
// 3 bones (≈6-15 ms) inline and the boneMap diag (10 walks ≈10-20 ms)
// hitched ESP frames on the shared serial queue. Side queue; the aim
// tick re-reads the struct next cycle (worst case one stale frame).
dispatch_queue_t FFESPBoneQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("napo.esp.bone", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

// #136: aim gets its own serial queue. Previously aimTickWork was
// dispatched onto the ESP frame queue, so a slow frame (many players /
// bone refresh) delayed the aim write by tens of ms — visible as
// "aim giật, lúc ăn lúc không".
dispatch_queue_t FFAimQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("napo.aim.tick", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

// ============================================================
// FRAME BUFFER
// ============================================================

typedef struct {
    float x, y, width, height;
    uint8_t mate;      // 1 = teammate (blue), 0 = enemy (red)
    uint8_t hasHp;
    uint8_t knocked;   // #155 prone/down enemy (orange box + snapline)
    uint8_t dead;      // #155 dead enemy (dimmed grey box, empty HP bar)
    float hpPct;
} FFESPBox;

// One contiguous array of FFESPBox instead of a NSArray<NSValue> of
// per-player boxed values: removes N allocations + N memcpys per frame
// on the render thread (the dominant per-frame CPU cost at high player
// counts).
@interface FFESPFrame : NSObject
- (void)reset;
- (void)ensureCapacity:(NSUInteger)n;
- (void)append:(FFESPBox)b;
@property (nonatomic, readonly) FFESPBox *boxes;
@property (nonatomic, readonly) NSUInteger count;
@end

@implementation FFESPFrame {
    FFESPBox *_boxes;
    NSUInteger _count;
    NSUInteger _cap;
}

- (void)reset { _count = 0; }

- (void)ensureCapacity:(NSUInteger)n {
    if (n <= _cap) return;
    NSUInteger newCap = _cap ? _cap : 16;
    while (newCap < n) newCap *= 2;
    FFESPBox *nb = (FFESPBox *)realloc(_boxes, newCap * sizeof(FFESPBox));
    if (!nb) return;
    _boxes = nb;
    _cap = newCap;
}

- (void)append:(FFESPBox)b {
    [self ensureCapacity:_count + 1];
    if (_boxes) _boxes[_count++] = b;
}

- (FFESPBox *)boxes { return _boxes; }
- (NSUInteger)count { return _count; }

@end

// Cheap geometry fingerprint: lets the view skip a full repaint when
// nothing moved (static aim / menu open). Quantized to 0.5 px so a
// sub-pixel jitter does not force a repaint.
static uint64_t FFESPBoxHash(FFESPFrame *f, NSArray<FFPlayer *> *players) {
    uint64_t h = 1469598103934665603ULL;
    for (NSUInteger i = 0; i < f.count; i++) {
        FFESPBox b = f.boxes[i];
        int32_t q[4] = {
            (int32_t)lrintf(b.x * 2.f),
            (int32_t)lrintf(b.y * 2.f),
            (int32_t)lrintf(b.width * 2.f),
            (int32_t)lrintf(b.height * 2.f)
        };
        for (int k = 0; k < 4; k++) {
            uint32_t v = (uint32_t)q[k];
            for (int j = 0; j < 4; j++) {
                h ^= (v >> (j * 8)) & 0xFFu;
                h *= 1099511628211ULL;
            }
        }
        h = (h ^ (uint64_t)b.mate) * 1099511628211ULL;
        h = (h ^ (uint64_t)b.hasHp) * 1099511628211ULL;
        h = (h ^ (uint64_t)b.knocked) * 1099511628211ULL;
        h = (h ^ (uint64_t)b.dead) * 1099511628211ULL;
        int bucket = (int)(b.hpPct * 16.f);
        h = (h ^ (uint32_t)bucket) * 1099511628211ULL;
        if (i < players.count) {
            NSString *nm = players[i].name;
            if (nm.length) {
                uint64_t nh = 2166136261ULL;
                const char *s = nm.UTF8String;
                for (size_t k = 0; s && s[k]; k++) {
                    nh ^= (unsigned char)s[k];
                    nh *= 1099511628211ULL;
                }
                h = (h ^ nh) * 1099511628211ULL;
            }
        }
    }
    return h;
}

// ============================================================
// ESP VIEW — single drawRect pass, CGPath based
// ============================================================
// #203 — declared here: the draw pass now projects the aim point itself,
// and the definition lives further down the file.
CGPoint FFESPProject(FFGameReader *reader, FFVector3 w, CGFloat VW, CGFloat VH);

@interface FFESPView : UIView
- (void)update_data;
@end

// ============================================================
// #275 — BOX LATCH + SMOOTHING (per player address)
// ============================================================
// The latch keeps the last drawn rect for a blink (0.35 s) so a projection
// hiccup never drops the box, and the smoother eases each new rect toward
// it (the projection jitters a pixel or two per frame — the raw rect read
// as a vibrating box). A >140 px jump is a teleport: snap, never glide.
typedef struct { uint64_t ad; FFESPBox b; CFAbsoluteTime at; } FFESPLatch;
static FFESPLatch sBoxLatch[32];
static int sBoxLatchN = 0;
// #286 — ZOOM-CHANGE SNAP. The smoother eases a box toward its new
// rect — right for 1-2 px projection jitter, WRONG for a scope
// change, where every box legitimately JUMPS to its new zoomed
// position: the ease made the whole set glide across the screen for
// several frames ("vẽ lệch hẳn khỏi ng địch xong lại bth"). When
// the effective zoom changes between frames, every box SNAPS instead
// of gliding. Set once per frame in update_data, consumed by
// FFESPBoxSmooth.
static float sEspZoomPrev286 = 1.f;
static BOOL  sEspZoomSnap286 = NO;
static CFAbsoluteTime sEspZoomChgAt287 = 0;   // #287 — last zoom change (morph guard)

static FFESPLatch *FFESPLatchFor(uint64_t ad, BOOL create) {
    FFESPLatch *freeS = NULL;
    for (int i = 0; i < 32; i++) {
        if (sBoxLatch[i].ad == ad && ad) return &sBoxLatch[i];
        if (!sBoxLatch[i].ad && !freeS) freeS = &sBoxLatch[i];
    }
    if (!create) return NULL;
    if (freeS) { sBoxLatchN++; return freeS; }
    return &sBoxLatch[ad % 32];   // full: evict by address hash
}
static BOOL FFESPBoxLatchTake(uint64_t ad, CFAbsoluteTime now, FFESPBox *out,
                             float win) {
    FFESPLatch *l = FFESPLatchFor(ad, NO);
    // #278 — blink window 0.35 → 0.25 s: the latch exists for a PROJECTION
    // HICCUP on a visible enemy, not to keep a box alive after it left.
    // #286 — 0.25 → 0.5 s: a scope-swap hiccup can junk the projection
    // for ~0.5 s; the latch now covers it so a visible box never
    // blinks out. Genuine exits are unaffected — the sentinel/oob paths
    // CLEAR the latch instantly (they do not serve it), so "gone
    // means gone" is preserved exactly.
    // #287 — the window is now a PARAMETER: while the VP matrix itself
    // is STALE (scope-open morph — the 18:19 log blanked 1-2 s with
    // vpStale=1, nFinite=14, grace=0 because the 0.5 s latch expired
    // INSIDE the morph) the caller passes 2.5 s, so the last good box
    // stays visible until the new matrix lands. A healthy matrix keeps
    // the short 0.5 s window exactly.
    if (!l || l->ad != ad || (now - l->at) > win) return NO;
    *out = l->b;
    return YES;
}
// #278 — instant removal: a box that left the frame is dropped AND its
// latch entry cleared, so nothing can serve a ghost rect afterwards.
static void FFESPBoxLatchClear(uint64_t ad) {
    FFESPLatch *l = FFESPLatchFor(ad, NO);
    if (l && l->ad == ad) { l->ad = 0; l->at = 0; }
}
static void FFESPBoxLatchPut(uint64_t ad, FFESPBox b, CFAbsoluteTime now) {
    FFESPLatch *l = FFESPLatchFor(ad, YES);
    if (!l) return;
    l->ad = ad; l->b = b; l->at = now;
}
static void FFESPBoxSmooth(uint64_t ad, FFESPBox *b, CFAbsoluteTime now) {
    if (sEspZoomSnap286) return;   // #286 — scope change: snap, never glide
    FFESPLatch *l = FFESPLatchFor(ad, NO);
    if (!l || l->ad != ad || (now - l->at) > 1.2) return;
    float ocx = l->b.x + l->b.width * 0.5f, ocy = l->b.y + l->b.height * 0.5f;
    float ncx = b->x + b->width * 0.5f, ncy = b->y + b->height * 0.5f;
    float jx = ncx - ocx, jy = ncy - ocy;
    if (jx * jx + jy * jy > 140.f * 140.f) return;   // teleport → snap
    // #278 — ADAPTIVE SMOOTHING (user: "vẽ không còn bị giật giật").
    // A fixed 0.5 alpha either let a standing box shimmer (the projection
    // jitters a pixel or two every frame) or lagged a running one. The
    // alpha now follows the box's own MEASURED motion per update: still →
    // heavy damping (rock-steady box), walking → balanced, fast → tight
    // tracking. The SIZE eases more slowly than the position so a
    // measured-head box height change glides instead of popping.
    float step = sqrtf(jx * jx + jy * jy);
    float aPos, aSize;
    if (step < 1.0f)      { aPos = 0.22f; aSize = 0.18f; }   // still: steady
    else if (step < 4.0f) { aPos = 0.45f; aSize = 0.30f; }   // walking
    else                  { aPos = 0.75f; aSize = 0.45f; }   // running: tight
    b->x = l->b.x + (b->x - l->b.x) * aPos;
    b->y = l->b.y + (b->y - l->b.y) * aPos;
    b->width = l->b.width + (b->width - l->b.width) * aSize;
    b->height = l->b.height + (b->height - l->b.height) * aSize;
}

// #279 — FEET-GARBAGE REBUILD. During respawn waves the entity's feet/
// worldPos read collapses (corpse teleport) while the MEASURED head still
// projects fine — the dot is drawn from it and stays on screen. The feet-
// based box then computes bh<2 (tiny) or lands off-screen (oob) and the
// whole ESP blanked ("ESP blank … tiny=13"). When that happens, rebuild the
// box anchored at the head point itself, sized by the last MEASURED box of
// this entity (both real measured entries — no fabricated coordinates).
// Returns YES when a rebuilt box was appended.
static BOOL FFESPRebuildFromHead(FFGameReader *reader, FFPlayer *p,
                                 CGFloat VW, CGFloat VH, CFAbsoluteTime now,
                                 FFESPFrame *scratch, NSMutableArray *boxP) {
    if (!(p.headMeasAt > 0 && (now - p.headMeasAt) < 3.0)) return NO;
    if (!(p.headPos.y > p.worldPos.y + 0.25f)) return NO;
    CGPoint hp = FFESPProject(reader, p.headPos, VW, VH);
    if (!isfinite(hp.x) || !isfinite(hp.y)) return NO;
    if (hp.x < 0 || hp.x > VW || hp.y < 0 || hp.y > VH) return NO;  // head off-screen too → genuinely gone
    FFESPLatch *l = FFESPLatchFor(p.address, NO);
    if (!(l && l->ad == p.address && (now - l->at) < 2.0)) return NO;
    if (l->b.width < 6.f || l->b.height < 10.f) return NO;
    FFESPBox nb = l->b;
    nb.x = (float)hp.x - nb.width * 0.5f;
    nb.y = (float)hp.y;
    FFESPBoxSmooth(p.address, &nb, now);
    [scratch append:nb];
    [boxP addObject:p];
    FFESPBoxLatchPut(p.address, nb, now);
    return YES;
}

@implementation FFESPView {
    dispatch_source_t        _pump;        // #97 single 60 Hz GCD timer
    FFESPFrame              *_scratch;     // built on FFESPQueue
    FFESPBox                *_frontBoxes;  // main-thread copy (paint source)
    NSUInteger               _frontCap;
    NSUInteger               _frontCount;
    NSArray<FFPlayer *>     *_frontPlayers;
    uint64_t                 _frontHash;
    uint64_t                 _cfgStamp;
    int                      _paintTick;
    // #203 — where the aim point sat relative to the body box this frame
    // (pixels; y negative = the aim point is above the body top).
    float                    _dotDy;
    float                    _dotDx;
    int                      _dotN;
    int                      _dotAllN;   // #254: every drawn dot (locked + untracked)
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.contentMode = UIViewContentModeRedraw;

        _scratch = [FFESPFrame new];
        _paintTick = 0;

        // #97/#272 — single GCD pump, now 120 Hz (was 60): the frame
        // hash skips the repaint when nothing moved, so a static scene
        // costs one hash per tick, while a MOVING scene hands drawRect
        // twice the data rate — the boxes track the GPU instead of
        // sampling it (user: "vẽ esp 60Hz mượt mà tiệm cận tốc độ vẽ
        // của GPU"). 60 Hz panels get the same frames with half the
        // latency; 120 Hz ProMotion panels get true 120 Hz ESP.
        // (CADisplayLink throttles when the app is backgrounded → choppy
        // ESP; GCD timers keep firing with audio bg.)
        _pump = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                        FFESPQueue());   // #129 off main
        dispatch_source_set_timer(_pump, dispatch_time(DISPATCH_TIME_NOW, 0),
                                  NSEC_PER_SEC / 120, NSEC_PER_SEC / 480);
        __weak FFESPView *wself = self;
        dispatch_source_set_event_handler(_pump, ^{
            FFESPView *s = wself;
            if (!s) return;
            if (!s.window) return;
            @autoreleasepool {   // #126 NSValue/NSString churn per frame
                [s update_data];
            }
        });
        dispatch_resume(_pump);
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.superview) self.frame = self.superview.bounds;
    [self setNeedsDisplay];
}

// ---- #136/#126 SINGLE-STREAM RENDER -------------------------------------
// box + snapline + HP + name + FOV in ONE pass. No CALayer pools, no
// CATextLayers, no per-player path objects: one CGPath per colour and a
// single stroke/fill commit each.
- (void)drawRect:(CGRect)rect {
    [super drawRect:rect];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGFloat VW = self.bounds.size.width, VH = self.bounds.size.height;
    if (VW < 1 || VH < 1) return;

    // Redraw content mode already clears the layer; clear explicitly so
    // a partial repaint can never leave a trail.
    CGContextClearRect(ctx, CGRectMake(0, 0, VW, VH));

    FFConfig *cfg = [FFConfig shared];
    if (!cfg.espEnabled) {
        _frontCount = 0;
        return;
    }

    FFGameReader *reader = [FFGameReader shared];
    // #144/#135: the FOV circle matches the aim cone in
    // aimRadiusPxForFov — same angular cone, magnified by the
    // scoped zoom (1 = hip-fire).
    // 2026-12-18: the circle is computed with the SAME function the
    // aimbot uses to decide whether a target is inside its FOV, so the
    // drawn ring and the lock cone can never disagree (they did: the
    // ring used a 90°-normalised guess × the _adsZ latch while the lock
    // used the same guess × a different latch value).
    CGFloat r = [reader aimRadiusPxForFov:cfg.aimFov width:(float)VW height:(float)VH];
    if (!isfinite(r) || r <= 0.f) r = 0.f;
    if (r > 1.f) {
        CGContextSetStrokeColorWithColor(ctx,
            [UIColor colorWithRed:0 green:0.85 blue:1 alpha:0.75].CGColor);
        CGContextSetLineWidth(ctx, 1.5);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(VW * 0.5 - r, VH * 0.5 - r, r * 2, r * 2));
    }

    if (_frontCount == 0) return;

    CGMutablePathRef red  = CGPathCreateMutable();   // enemy boxes + snaplines
    CGMutablePathRef headDot = CGPathCreateMutable(); // exact aim point (head bone)
    CGMutablePathRef headEst = CGPathCreateMutable(); // #239 estimated head (unmeasured, hollow)
    CGMutablePathRef blue = CGPathCreateMutable();   // teammate boxes (unused — hard-off)
    CGMutablePathRef orange = CGPathCreateMutable(); // prone/knocked enemies
    CGMutablePathRef dead = CGPathCreateMutable();   // dead enemies (dim grey + empty bar)
    CGMutablePathRef hpBg = CGPathCreateMutable();
    CGMutablePathRef hpG  = CGPathCreateMutable();
    CGMutablePathRef hpY  = CGPathCreateMutable();
    CGMutablePathRef hpR  = CGPathCreateMutable();

    for (NSUInteger i = 0; i < _frontCount; i++) {
        FFESPBox b = _frontBoxes[i];
        // NaN passes `width < 0.5f` (every comparison with NaN is false), so
        // test the negated form: a NaN rect reaches CoreGraphics and trips
        // CGPathAddRoundedRect's internal assertion -> abort.
        if (!(b.width >= 0.5f && b.height >= 0.5f)) continue;
        if (!isfinite(b.x) || !isfinite(b.y) ||
            !isfinite(b.width) || !isfinite(b.height)) continue;
        if (b.width > 1e6f || b.height > 1e6f ||
            b.x < -1e5f || b.y < -1e5f) continue;
        FFPlayer *p = (i < _frontPlayers.count) ? _frontPlayers[i] : nil;

        // Corner radius must stay <= half of the smaller side, otherwise
        // CGPathAddRoundedRect asserts (tiny far-away boxes are the norm).
        float cr = MIN(3.f, b.width * 0.5f);
        cr = MIN(cr, b.height * 0.5f);
        if (!(cr > 0.f)) continue;

        // #155: 3 box colours — red enemy, orange prone/knocked enemy,
        // blue teammate, grey dead (empty HP bar). Snapline matches.
        CGMutablePathRef body = b.mate ? blue : (b.dead ? dead : (b.knocked ? orange : red));
        CGPathAddRoundedRect(body, NULL,
            CGRectMake(b.x, b.y, b.width, b.height), cr, cr);

        // snapline: screen bottom-centre → box bottom-centre (same colour pass)
        if (cfg.espSnapline) {
            CGPathMoveToPoint(body, NULL, VW * 0.5f, VH);
            CGPathAddLineToPoint(body, NULL, b.x + b.width * 0.5f, b.y + b.height);
        }

        // 2026-12-18: mark the exact point the aimbot steers at (the
        // live Head bone + lift). If this dot is not on the head, the
        // bone resolver is not locked yet — it is the one visual that
        // makes "aim lệch đầu" immediately obvious.
        if (!b.dead && !b.mate && p) {
            // ============================================================
            // #205 — THE DOT IS THE AIM POINT, NOT THE BOX.
            // p.headPos is rewritten every ESP frame by refreshFrame: from
            // the pose TABLE when the bone chain does not answer, so a dot
            // drawn from it is a function of the box — which is exactly
            // what the user kept seeing ("head point dính với esp").
            // For the LOCKED body the dot now comes from the 60 Hz
            // tracker, the same value the aim steers at. If the tracker
            // has no measured head this frame the dot is NOT drawn at all
            // — an absent dot is honest, a dot on the table height is not.
            // ============================================================
            BOOL locked = (p.address != 0 && p.address == [reader ffAimLockAddr]);
            // ============================================================
            // #206 — THE DOT MUST LIVE IN THE SAME PROJECTION AS THE BOX.
            // #205 drew it with raw w2sX while the box uses FFESPProject
            // (which carries the scope scale kx), so at kx=0.63–0.73 the
            // dot was displaced from the box by up to (1−kx)·radius — on
            // screen it left the enemy even though the WORLD point was
            // right. The dot is now the box's own feet point + the
            // measured head height, projected by the box's own function:
            // it can only be off the enemy if the box is.
            // ============================================================
            // #240 — FULL 3D POINT: draw at the measured head point
            // itself (lean x/z included), not feet+hOff. The #206
            // feet-column shortcut left the dot visibly behind a
            // running head ("esp head không dính đầu thật").
            // ============================================================
            // #251 — THE DOT IS A MEASURED COORDINATE OR NOTHING.
            // "head pos tôi thấy … cứ ở giữa box esp": the old hollow
            // ESTIMATE dot sat at the stance height on the body column
            // whenever no measurement existed — a synthesized head the
            // user read as the real one. The marker now shows ONLY a
            // coordinate the game actually produced (pump/rung
            // measurements via ffHeadObserve): solid = fresh (<2.5 s),
            // hollow = stale (2.5–5 s), ABSENT = never measured. No
            // estimate is ever drawn — the same rule the aim obeys.
            FFVector3 hPt = p.headPos;
            BOOL have = NO, meas = NO;
            {
                FFVector3 lh = {0.f, 0.f, 0.f};
                float age = 999.f;
                BOOL got = locked
                    ? [reader ffHeadDotFor:p.address feetNow:p.worldPos head:&lh ageS:&age]   // #292 locked too: same slot, planted on live feet
                    : [reader ffHeadDotFor:p.address feetNow:p.worldPos head:&lh ageS:&age];
                if (got && age < 15.0f) {   // #252: mirror rung 8's window
                    float hOff = lh.y - p.worldPos.y;   // measured, this body
                    float ldx = lh.x - p.worldPos.x, ldz = lh.z - p.worldPos.z;
                    float lLat = sqrtf(ldx * ldx + ldz * ldz);
                    float lMax = 0.75f;   // #292 planted point: measured offset is column-bound by construction — no mover expiry
                    if (hOff > 0.25f && hOff < 2.10f && lLat < lMax) {
                        have = YES; hPt = lh;
                        meas = (age < 2.5f);   // solid fresh / hollow stale
                    }
                }
            }
            if (have) {
                FFVector3 ap = hPt;   // #240 full 3D head point (was feet+hOff)
                CGPoint ad = FFESPProject(reader, ap, VW, VH);
                CGPoint bg = FFESPProject(reader, p.worldPos, VW, VH);
                if (isfinite(ad.x) && isfinite(ad.y)) {
                    CGFloat r = locked ? 5.f : (meas ? 3.f : 2.5f);
                    CGPathAddEllipseInRect(meas ? headDot : headEst, NULL,
                        CGRectMake(ad.x - r, ad.y - r, r * 2.f, r * 2.f));
                    _dotAllN++;   // #254: count every drawn dot (was locked-only)
                    if (locked && isfinite(bg.x) && isfinite(bg.y) &&
                        ad.x > -1000 && ad.x < VW + 1000 &&
                        ad.y > -1000 && ad.y < VH + 1000) {   // #243: behind-camera projections explode to ±1e4 px (finite!) — not a dot offset
                        // aim column: the measured head down to this body's
                        // own feet (same projection ⇒ it must end under the
                        // enemy; if it does not, the point is wrong)
                        CGPathMoveToPoint(headDot, NULL, ad.x, ad.y);
                        CGPathAddLineToPoint(headDot, NULL, ad.x, bg.y);
                        _dotDy = (float)(ad.y - b.y);   // <0 = above box top
                        _dotDx = (float)(ad.x - (b.x + b.width * 0.5f));
                        _dotN++;
                    }
                }
            }
        }

        // health bar (left of box): background ALWAYS (empty bar), fill
        // only when the enemy is alive with hp>0 — a dead enemy shows an
        // empty bar, never a stale half one (reported "thanh máu cạn").
        if (cfg.espHealth && p && b.hasHp) {
            CGFloat bx = b.x - 8.f, bw = 4.f;
            CGPathAddRect(hpBg, NULL, CGRectMake(bx, b.y, bw, b.height));
            if (!b.dead && b.hpPct > 0.f) {
                CGFloat fh = b.height * b.hpPct;
                if (!isfinite(fh)) continue;
                if (fh < 0.5f) fh = 0.5f;
                if (fh > b.height) fh = b.height;
                CGMutablePathRef fill = (b.hpPct > 0.5f) ? hpG : ((b.hpPct > 0.25f) ? hpY : hpR);
                CGPathAddRect(fill, NULL, CGRectMake(bx, b.y + b.height - fh, bw, fh));
            }
        }
    }

    // CGContextFillPath/StrokePath act on the *current* path: each CGPath
    // has to be added before it is painted (there is no (ctx, path) variant).
    [[UIColor colorWithWhite:0 alpha:0.5] setFill];
    CGContextAddPath(ctx, hpBg);
    CGContextFillPath(ctx);
    [[UIColor greenColor] setFill];
    CGContextAddPath(ctx, hpG);
    CGContextFillPath(ctx);
    [[UIColor yellowColor] setFill];
    CGContextAddPath(ctx, hpY);
    CGContextFillPath(ctx);
    [[UIColor redColor] setFill];
    CGContextAddPath(ctx, hpR);
    CGContextFillPath(ctx);

    // #251 — WHITE SLIM THEME (user: "esp line và box thon gọn mà chuyển
    // sang màu trắng"): enemy boxes + snaplines pure white 1.2 px,
    // knocked dimmer white, dead faint white. The yellow head dot and
    // the HP bar keep their colours (status, not decoration).
    [[UIColor colorWithRed:1 green:1 blue:1 alpha:0.95] setStroke];
    CGContextSetLineWidth(ctx, 1.2);
    CGContextAddPath(ctx, red);
    CGContextStrokePath(ctx);
    [[UIColor colorWithRed:0 green:0.45 blue:1 alpha:0.85] setStroke];
    CGContextAddPath(ctx, blue);
    CGContextStrokePath(ctx);
    // knocked enemy — dim white (still distinct from the alive box)
    [[UIColor colorWithRed:1 green:1 blue:1 alpha:0.65] setStroke];
    CGContextSetLineWidth(ctx, 1.2);
    CGContextAddPath(ctx, orange);
    CGContextStrokePath(ctx);
    [[UIColor colorWithRed:1 green:1 blue:0 alpha:0.95] setFill];
    CGContextAddPath(ctx, headDot);
    CGContextFillPath(ctx);
    // #239 estimated head bones — hollow yellow (unmeasured estimate)
    [[UIColor colorWithRed:1 green:1 blue:0 alpha:0.9] setStroke];
    CGContextSetLineWidth(ctx, 1.5);
    CGContextAddPath(ctx, headEst);
    CGContextStrokePath(ctx);

    // dead enemy — faint white (distinct from alive, all-white theme)
    [[UIColor colorWithRed:1 green:1 blue:1 alpha:0.35] setStroke];
    CGContextSetLineWidth(ctx, 1.0);
    CGContextAddPath(ctx, dead);
    CGContextStrokePath(ctx);

    CGPathRelease(red);
    CGPathRelease(headDot);
    CGPathRelease(headEst);
    CGPathRelease(blue);
    CGPathRelease(orange);
    CGPathRelease(dead);
    CGPathRelease(hpBg);
    CGPathRelease(hpG);
    CGPathRelease(hpY);
    CGPathRelease(hpR);

    // name above box — shaped CTLine cached per name (text layout was
    // the render hot path before the cache).
    if (cfg.espName) {
        static NSMutableDictionary *lc = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ lc = [NSMutableDictionary dictionary]; });
        for (NSUInteger i = 0; i < _frontCount; i++) {
            FFPlayer *p = (i < _frontPlayers.count) ? _frontPlayers[i] : nil;
            if (!p || !p.name.length) continue;
            FFESPBox b = _frontBoxes[i];
            CTLineRef line = (__bridge CTLineRef)lc[p.name];
            if (!line) {
                if (lc.count > 64) [lc removeAllObjects];
                NSDictionary *attr = @{
                    (__bridge NSString *)kCTFontAttributeName:
                        [UIFont boldSystemFontOfSize:10],
                    (__bridge NSString *)kCTForegroundColorAttributeName:
                        [UIColor whiteColor],
                    (__bridge NSString *)kCTStrokeWidthAttributeName: @(-2.0),
                    (__bridge NSString *)kCTStrokeColorAttributeName:
                        [UIColor blackColor]
                };
                NSAttributedString *as = [[NSAttributedString alloc]
                    initWithString:p.name attributes:attr];
                line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
                if (line) {
                    lc[p.name] = (__bridge id)line;
                    CFRelease(line);
                }
            }
            if (!line) continue;
            CGFloat ascent = 0, descent = 0, leading = 0;
            double tw = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
            CGFloat nx = b.x + b.width * 0.5f - (CGFloat)tw * 0.5f;
            if (nx < 2) nx = 2;
            if (nx + tw > VW - 2) nx = VW - 2 - tw;
            CGFloat ny = b.y - 15;
            if (ny < 0) ny = 0;
            // UIKit's context has a y-flipped CTM — CTLineDraw renders
            // glyphs upside-down without a flipped text matrix.
            CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(1.0, -1.0));
            CGContextSetTextPosition(ctx, nx, ny + ascent);
            CTLineDraw(line, ctx);
        }
    }
}

// 2026-12-18 (#156) — ESP WORLD→SCREEN WITH THE SCOPE REMOVED.
// The VP matrix already contains the scope magnification, so every box
// grew by the zoom factor (1.00 → 3.76 in the user's log) the instant a
// scope opened: "ESP tự đổi kích thước khi mở scope". The fix is exact,
// not a fudge: screen offset ∝ focal ∝ zoom, therefore dividing the
// offset from the screen centre by `effectiveZoom` restores the pixel
// geometry the ESP had at hip FOV. Aim keeps using w2sX (it must follow
// the real camera), only the DRAW goes through this.
// Hip-fire focal ROW LENGTHS (see FFGameReader.cameraFocalX) captured
// while the scope is CLOSED — the geometry the ESP restores itself to.
static float FFESPHipM0 = 0.f, FFESPHipM5 = 0.f;
static float FFESPLastKx = 1.f, FFESPLastKy = 1.f;   // diag
// #164 — TRUE-position projection (chosen directly by the user): boxes
// and snaplines use the RAW scoped matrix, so a box sits exactly on the
// zoomed enemy at the zoomed size (fixes "box sai kích thước / không
// bám địch" while scoped). The #156 hip-normalised projection survives
// as FFESPHipProject below: the aim-lock cone uses THAT one, because
// the FOV ring it is checked against is a zoom-stable UI circle (Fix E,
// #163) — ring+gate stay angular, boxes stay world-anchored.
CGPoint FFESPProject(FFGameReader *reader, FFVector3 w,
                     CGFloat VW, CGFloat VH) {
    (void)VW; (void)VH;
    return [reader w2sX:w.x y:w.y z:w.z];
}

// #164: hip-normalised screen space (FOV ring + aim-lock cone).
// NON-static — FFCheat gates target selection through it.
CGPoint FFESPHipProject(FFGameReader *reader, FFVector3 w,
                        CGFloat VW, CGFloat VH) {
    CGPoint s = [reader w2sX:w.x y:w.y z:w.z];
    if (!isfinite(s.x) || !isfinite(s.y) || s.x <= -9990.f) return s;
    float m0 = 0.f, m5 = 0.f;
    BOOL terms = [reader vpFocalRowsR0:&m0 r1:&m5];
    float zoom = [reader effectiveZoom];
    float aspect = (VH > 1) ? (VW / VH) : 1.78f;
    // A hip-fire matrix is isotropic: r0 = r1/aspect. Only remember the
    // reference when that holds AND the scope is really closed — during a
    // scope transition `effectiveZoom` briefly reads ~1.0 while the matrix
    // is already scoped, and caching m0 there poisoned kx (log: hipM0
    // drifting 0.97 → 0.19 → 0.13 within seconds).
    BOOL hipClean = terms && fabsf(m0 * aspect - m5) < 0.30f * m5;
    if (!(zoom > 1.02f)) {
        if (hipClean) { FFESPHipM0 = m0; FFESPHipM5 = m5; }
        FFESPLastKx = FFESPLastKy = 1.f;
        return s;
    }
    // 2026-12-18: the scoped VP is NOT a uniformly scaled hip VP — the log
    // shows m0=0.81 while m5=2.75 (0.81*aspect = 1.44), i.e. the two focal
    // terms scale differently. One shared 1/zoom factor therefore cannot
    // restore both axes. Correct PER AXIS against the hip terms:
    //   kx = m0_hip / m0_now ,  ky = m5_hip / m5_now
    // (identical to 1/zoom when the matrix does scale uniformly, so this is
    // strictly a superset of the previous behaviour).
    float kx = 0.f, ky = 0.f;
    if (terms && FFESPHipM0 > 0.02f && FFESPHipM5 > 0.02f) {
        kx = FFESPHipM0 / m0;      // r0_hip / r0_now
        ky = FFESPHipM5 / m5;      // r1_hip / r1_now
    }
    if (!(kx > 0.f) || !(ky > 0.f) || kx > 1.6f || ky > 1.6f) {
        kx = ky = 1.f / zoom;                   // fallback: uniform
    }
    // A stale/torn matrix makes the row query fail for a frame or two; the
    // correction must not snap back to 1.000 there (log: r0=0.00 with
    // zoom>1 → boxes jumped to full hip size for one frame).
    static float sLastKx = 1.f, sLastKy = 1.f;
    if (!terms && zoom > 1.02f && sLastKx < 0.99f) { kx = sLastKx; ky = sLastKy; }
    else { sLastKx = kx; sLastKy = ky; }
    if (kx < 0.06f) kx = 0.06f;
    if (ky < 0.06f) ky = 0.06f;
    if (kx > 1.f) kx = 1.f;
    if (ky > 1.f) ky = 1.f;
    FFESPLastKx = kx; FFESPLastKy = ky;
    CGFloat cx = VW * 0.5f, cy = VH * 0.5f;
    s.x = cx + (s.x - cx) * kx;
    s.y = cy + (s.y - cy) * ky;
    return s;
}

// ---- update_data: build the frame on FFESPQueue, paint on main --------
- (void)update_data {
    CFAbsoluteTime tUp0 = CFAbsoluteTimeGetCurrent();   // #126 perf
    FFConfig *cfg = [FFConfig shared];
    NSArray<FFPlayer *> *players = [FFGame shared].players;
    FFGameReader *reader = [FFGameReader shared];

    CGFloat VW = self.bounds.size.width, VH = self.bounds.size.height;
    // #95: W2S target = LIVE view bounds (portrait over our app,
    // landscape over FF) — init-time max/min was always-landscape.
    if (VW > 1 && VH > 1) [reader setScreenW:(float)VW h:(float)VH];
    {   // #286 — zoom-change detection (drives the box snap above).
        // Must sit AFTER `reader` exists (the compile error when this
        // sat at the top of the method resolved `reader` to read()).
        float zNow286 = [reader effectiveZoom];
        sEspZoomSnap286 = (fabsf(zNow286 - sEspZoomPrev286) > 0.04f);
        if (sEspZoomSnap286) sEspZoomChgAt287 = tUp0;   // #287 morph guard
        sEspZoomPrev286 = zNow286;
    }
    // Validate the VP matrix against the CURRENT screen size, not the
    // previous frame's.
    [reader beginFrameVP];

    // #293 — độn thổ / kéo địch mover (raw transform-list writes).
    [reader ffTickTweaksUnderground:cfg.underground pullEnemy:cfg.pullEnemy players:players];

    [_scratch reset];
    NSMutableArray<FFPlayer *> *boxP = [NSMutableArray arrayWithCapacity:16];

    // #131: ESP OFF + aim ON → 30 Hz warm refresh (caches stay hot: no
    // cold-scan spike when ESP is re-enabled). Aim needs fresh positions
    // far faster than the 0.5 s scan cadence — 10 Hz made the lead visibly
    // lag behind strafing targets, 30 Hz keeps lead error < ~2 m at
    // typical closing speeds without doubling the read cost.
    if (!cfg.espEnabled && players.count && cfg.aimEnabled) {
        static int sWarmTick = 0;
        if ((sWarmTick++ % 4) == 0) [reader refreshFrame:players];   // #272 — pump 120 Hz → still ~30 Hz warm
    }

    // #150: per-gate rejection counters for the ESP draw. The detailed
    // log lands in the 2 s cadence below — it answers "how is ESP drawn
    // and why is a box missing" for every frame.
    int espDead = 0, espMate = 0, espNonFinite = 0, espOob = 0, espTiny = 0, espDrawn = 0, espProne = 0;
    int espGrace = 0;   // #275: boxes held by the latch instead of blinking out

    // #155: teammates are NEVER drawn — the user asked for "ESP + aim
    // must not draw mates" — the espTeammate toggle is retained for
    // config compat but ignored here (hard-off).
    if (cfg.espEnabled && players.count) {
        [reader refreshFrame:players];   // #98 positions/HP/death
        // #280 — NEVER DRAW THE LOCAL PLAYER. The game's entity list
        // carries OUR own avatar whenever it is alive in the world — the
        // 11:43 log, alone in the room, printed "ESP boxes=1 players=1"
        // with the single box drawn on the user's own body (camera inside
        // that body → tiny=1). The aim has always rejected self
        // (`self-rej`); the ESP never did. The list ITSELF keeps the local
        // entity (the pump measures OUR head through it and the aim's eye
        // reads it) — only the DRAW skips it, which covers both the box
        // and the dot (boxP is built here).
        FFPlayer *lpSelf280 = [reader localPlayer];
        uint64_t selfAd280 = lpSelf280 ? lpSelf280.address : 0;
        for (FFPlayer *p in players) {
            if (p.isTeammate) { espMate++; continue; }
            if (selfAd280 && p.address == selfAd280) continue;
            BOOL dead = !p.alive;
            if (dead) espDead++;
            // #156: scope-compensated projection — the box keeps the
            // size/position it had at hip FOV.
            // #203 — THE BOX IS NO LONGER BUILT FROM THE HEAD POINT.
            // The yellow "aim point" dot used to be placed at the TOP OF
            // THE BOX, and the box top WAS the head point, so the dot was
            // always exactly on the box by construction: a wrong head
            // height could never show up on screen. The box is now
            // anchored to the FEET with a fixed 1.62 m standing body
            // height, and the dot is drawn at the real aim point, so the
            // dot visibly sits above / below / beside the body when the
            // resolver is wrong.
            CGPoint f, h;
            BOOL feetDead283 =
                (p.worldPos.x == 0.f && p.worldPos.y == 0.f &&
                 p.worldPos.z == 0.f) ||
                !isfinite(p.worldPos.x) || !isfinite(p.worldPos.y) ||
                !isfinite(p.worldPos.z);
            // #286 — THE BOX IS ANCHORED ON THE REAL MEASURED HEAD.
            // User (build 285): "esp còn có lúc vẽ lệch hẳn khỏi ng
            // địch xong lại bth". The old primary path built the box
            // from the FEET read (+ a derived top height) while the DOT
            // was drawn at the measured head — whenever the feet read
            // lagged or glitched (running, stance change, respawn
            // wave) the BOX sat visibly off the enemy's real head and
            // snapped back when the read recovered (285 log: dot=
            // (16,7)px / (7,-19)px — the dot 16-19 px above the box
            // top, i.e. the box drawn below the real head). The
            // measured head is the authoritative coordinate (the aim
            // steers at exactly it — the user's standing rule), so the
            // box TOP is now the projected measured head and the bottom
            // is the head minus THIS body's own measured height. No
            // fresh measurement → the old feet path takes over. Real
            // measured entries only; nothing fabricated.
            FFVector3 lh286 = {0.f, 0.f, 0.f};
            float la286 = 999.f;
            BOOL haveHead286 = [reader ffHeadDotFor:p.address feetNow:p.worldPos head:&lh286
                                              ageS:&la286] && la286 < 2.5f &&   // #292 planted point tracks movers; matches dot solid window
                               isfinite(lh286.x) && isfinite(lh286.y) &&
                               isfinite(lh286.z);
            if (haveHead286) {
                float hh286 = 0.f;
                float feetDy286 = lh286.y - p.worldPos.y;
                if (!feetDead283 && feetDy286 > 0.35f && feetDy286 < 2.4f) {
                    hh286 = feetDy286;               // feet+head agree: real span
                } else if (p.headHeight > 0.3f && p.headHeight < 2.4f) {
                    hh286 = p.headHeight;            // measured stance height
                } else {
                    hh286 = 1.62f;                   // standing fallback constant
                }
                h = FFESPProject(reader, lh286, VW, VH);
                FFVector3 bot286 = { lh286.x, lh286.y - hh286, lh286.z };
                f = FFESPProject(reader, bot286, VW, VH);
            } else if (!feetDead283) {
                f = FFESPProject(reader, p.worldPos, VW, VH);
                FFVector3 top = p.worldPos;
                // #275 — SMART BOX TOP: the REAL measured head when a fresh one
                // exists (stand ~1.34-1.91 m, crouch ~1.1 m, prone ~0.55-0.8 m) —
                // the fixed +1.62 m drew a floating box over a prone enemy and a
                // too-tall box over a croucher. The constant stays only as the
                // fallback (a measurement or the old number, never a made-up
                // head — the user's standing rule).
                float topH = 1.62f;
                if (p.headMeasAt > 0 && p.headPos.y > p.worldPos.y + 0.35f &&
                    p.headPos.y < p.worldPos.y + 2.4f &&
                    (tUp0 - p.headMeasAt) < 2.0) {
                    topH = (p.headPos.y - p.worldPos.y) + 0.10f;
                }
                top.y += topH;
                h = FFESPProject(reader, top, VW, VH);
            } else {
                // #283 — HEAD-ANCHORED BOX WHEN THE FEET READ IS DEAD. A
                // calib gap (new match / camera swap) can leave worldPos at
                // 0 and every box was culled tiny/oob — "ESP blank why=1" —
                // while the skeleton head WAS being measured (boneFK/posePos
                // compose without the camera position offset). When the feet
                // are unreadable, anchor the box on the MEASURED head: top =
                // the real head, bottom = head − the measured head height
                // (the #275 constant stays as the height fallback only).
                // Real measured entries only; the normal path above takes
                // back over the instant the feet read returns.
                FFVector3 lh283 = {0.f, 0.f, 0.f};
                float la283 = 999.f;
                if (![reader ffLastHeadFor:p.address head:&lh283 ageS:&la283] ||
                    !(la283 < 3.0f)) { espNonFinite++; continue; }
                float hh283 = (p.headHeight > 0.3f && p.headHeight < 2.4f)
                              ? p.headHeight : 1.62f;
                h = FFESPProject(reader, lh283, VW, VH);
                FFVector3 bot283 = { lh283.x, lh283.y - hh283, lh283.z };
                f = FFESPProject(reader, bot283, VW, VH);
            }
            FFESPBox bLat;
            // #286 — CLASSIFY THE FAILURE. w2sX refuses a point BEHIND
            // the camera with the finite sentinel (−9999,−9999) — that
            // is a GENUINE exit (the enemy is not on screen) and must
            // vanish INSTANTLY (user: "vanish cleanly … no delayed
            // disappearance"). Only a non-finite coordinate (a torn
            // read) is a HICCUP worth the latch grace. Before this,
            // every behind-camera enemy was counted "tiny" and served
            // by the latch — boxes lingered after leaving and the tiny
            // counter read 13 while the enemies were genuinely behind
            // the view (285 log: "tiny=13 oob=1 … why=2"). The
            // sentinel is trusted only while the VP itself is HEALTHY;
            // during a stale window the sentinel may be garbage, so the
            // latch covers it instead (no blink during scope swaps).
            // #292 — "healthy" now means the matrix was ACCEPTED within the
            // last 0.20 s. The old vpOK&&!stale also covered the 0.60 s
            // junk-HOLD window, where _vpCur is the PRE-SWAP matrix:
            // every enemy sentinel'd behind it and the instant-clear
            // path wiped all boxes (291: oob=13/14 grace=0 bursts next
            // to boxes=5-7 = the flicker). During hold/frozen/stale
            // windows the latch grace carries the boxes until the
            // settled matrix lands; a LIVE matrix keeps the clean
            // instant vanish untouched.
            BOOL vpHealthy286 = [reader vpFresh292];
            BOOL hSent286 = (h.x <= -9990.f || h.y <= -9990.f);
            BOOL fSent286 = (f.x <= -9990.f || f.y <= -9990.f);
            BOOL projBad = !isfinite(h.x) || !isfinite(h.y) ||
                           !isfinite(f.x) || !isfinite(f.y);
            if (hSent286 || fSent286 || projBad) {
                if (FFESPRebuildFromHead(reader, p, VW, VH, tUp0, _scratch, boxP)) {
                    espGrace++;
                    continue;
                }
                if (vpHealthy286 && (hSent286 || fSent286)) {
                    // genuine exit (behind the camera, matrix trusted) →
                    // clean, instant vanish
                    FFESPBoxLatchClear(p.address);
                    espOob++;
                    continue;
                }
                if (FFESPBoxLatchTake(p.address, tUp0, &bLat,
                                      vpHealthy286 ? 0.5f : 1.6f /* #289 was 2.5 — boxes froze at dead positions through long VP outages */)) {
                    [_scratch append:bLat];
                    [boxP addObject:p];
                    espGrace++;
                } else {
                    // #279 — keep the latch: a torn projection read is
                    // not an exit (only the genuine-exit paths clear).
                    espNonFinite++;
                }
                continue;
            }

            // Fl0rk has no minimums: focal≈318px makes a 1.6m player only
            // ~4px tall at 140m — the old bh<10 gate culled everyone
            // beyond 50m. width = height/2 like Fl0rk.
            float bh = fabsf((float)(f.y - h.y));
            float bw = bh * 0.5f;
            // #139: NaN/zero guards — a NaN box would hand CGPathAddRoundedRect
            // a non-finite rect and crash the draw (jetsam). `bh < 2` alone is
            // NOT enough because NaN < 2 is false.
            if (!isfinite(bh) || !isfinite(bw) || bh < 2) {
                // #279 — feet garbage: try the head-anchored rebuild first.
                if (FFESPRebuildFromHead(reader, p, VW, VH, tUp0, _scratch, boxP)) {
                    espGrace++;
                    continue;
                }
                // #286 — a sub-2px projection with a HEALTHY matrix means
                // the enemy is genuinely far away (or right at the
                // behind-camera edge) — nothing to draw, and nothing to
                // hold either: clear cleanly. While the matrix is
                // STALE the tiny read may itself be the glitch → serve
                // the latch (no blink during scope transitions).
                if (vpHealthy286 && isfinite(bh) && bh < 2.f) {
                    FFESPBoxLatchClear(p.address);
                    espTiny++;
                    continue;
                }
                if (FFESPBoxLatchTake(p.address, tUp0, &bLat,
                                      vpHealthy286 ? 0.5f : 1.6f /* #289 was 2.5 — boxes froze at dead positions through long VP outages */)) {
                    [_scratch append:bLat];
                    [boxP addObject:p];
                    espGrace++;
                } else {
                    // #279 — do NOT clear the latch on a tiny projection:
                    // the size memory feeds the head-rebuild on the next
                    // tick. Only a genuine exit clears (see the oob path).
                    espTiny++;
                }
                continue;
            }
            if (bw > 300) bw = 300;
            // #278 — CLEAN EXIT (user: "fix esp lúc ra khỏi khung hình …
            // chỉnh lại clean draw khi esp ra khỏi khung không để dầy dầy
            // dít"). The box is drawn exactly where the projection puts it
            // (CoreGraphics clips at the screen edge — the old 40 px EDGE
            // CLAMP that pinned boxes INTO view is gone; it is exactly what
            // stacked ghost boxes on the frame edge while an enemy walked
            // off screen). A box that no longer intersects the viewport at
            // all is REMOVED INSTANTLY and its latch cleared — no 0.25 s
            // lingering, no "một tí sau mới biến mất". A partially visible
            // box (a close-range enemy whose head projects above the top
            // edge) still intersects the screen and still draws — so the
            // #275 close-range no-blink fix is preserved without the
            // clamping.
            float bx0 = (float)h.x - bw * 0.5f;
            float by0 = (float)h.y;
            BOOL intersects = !(bx0 > VW || bx0 + bw < 0 || by0 > VH || by0 + bh < 0);
            if (!intersects) {
                // #279 — the feet can project off-screen (garbage worldPos)
                // while the measured head is still inside the viewport:
                // rebuild from the head. Only a genuine exit (head also
                // outside) clears instantly — clean exit stays.
                if (FFESPRebuildFromHead(reader, p, VW, VH, tUp0, _scratch, boxP)) {
                    espGrace++;
                    continue;
                }
                // #287 — ZOOM-MORPH GUARD. The 18:19 log blanked on every
                // scope CLOSE ("ESP blank … oob=14") because the held
                // matrix was still the SCOPED one while the view had
                // already zoomed out — every on-screen enemy projected
                // outside and the instant-clear oob path wiped all 14
                // boxes for a few frames. The enemy did NOT leave the
                // frame; the matrix was mid-morph. For 0.4 s after any
                // zoom change the oob path serves the latch instead of
                // clearing — the box holds its last position until the
                // settled matrix takes over, then snaps (no blink, no
                // glide). A genuine exit (no zoom change around it) is
                // still cleared INSTANTLY — the "gone means gone" rule
                // is untouched.
                if (sEspZoomChgAt287 > 0 && (tUp0 - sEspZoomChgAt287) < 0.40) {
                    if (FFESPBoxLatchTake(p.address, tUp0, &bLat, 0.5f)) {
                        [_scratch append:bLat];
                        [boxP addObject:p];
                        espGrace++;
                        continue;
                    }
                }
                FFESPBoxLatchClear(p.address);
                espOob++;
                continue;
            }
            espDrawn++;
            if (!dead && p.knocked) espProne++;

            // #99: refresh aim target screen coords at render rate.
            p.headScreenX = (float)h.x;
            p.headScreenY = (float)h.y;

            FFESPBox b;
            b.x = bx0;
            b.y = by0;
            b.width = bw;
            b.height = bh;
            b.mate = 0;                      // mates never drawn (hard-off)
            // 2026-12-18: "dead" for the BAR comes from the authoritative
            // corpse signal (roster isDead / posture KNOCKDOWN / hp 0),
            // never from hp alone — survival resets hp to 100/200 on
            // death, which is the "thanh máu còn một nửa" the user saw.
            BOOL corpse = p.charDead || dead;
            b.dead = corpse ? 1 : 0;         // dim box + empty bar
            b.knocked = (!corpse && (p.stanceDown || p.knocked)) ? 1 : 0;
            b.hasHp = (p.maxHp > 0) ? 1 : 0;
            b.hpPct = corpse ? 0.f :
                ((p.maxHp > 0) ? MIN(1.f, MAX(0.f, (float)p.hp / (float)p.maxHp)) : 0.f);

            // #275 — SMOOTH: ease toward the new rect instead of snapping
            // (the projection jitters a pixel or two per frame; the old raw
            // rect read as a vibrating box). A real teleport (>140 px jump)
            // snaps — a box must never glide across the screen.
            FFESPBoxSmooth(p.address, &b, tUp0);

            [_scratch append:b];
            [boxP addObject:p];
            FFESPBoxLatchPut(p.address, b, tUp0);
        }
    }

    // ---- frame hash + handoff -----------------------------------------
    uint64_t h = FFESPBoxHash(_scratch, boxP);
    uint64_t cfgStamp = ((uint64_t)(cfg.espEnabled ? 1 : 0) << 1) |
                        ((uint64_t)(cfg.espHealth ? 1 : 0) << 2) |
                        ((uint64_t)(cfg.espName ? 1 : 0) << 3) |
                        ((uint64_t)(cfg.espSnapline ? 1 : 0) << 4) |
                        ((uint64_t)lrintf(cfg.aimFov * 4.f) << 5);
    BOOL cfgChanged = (cfgStamp != _cfgStamp);
    _cfgStamp = cfgStamp;

    if (h == _frontHash && !cfgChanged && _scratch.count == _frontCount) {
        // Nothing moved: skip the repaint entirely (static scene).
    } else if (_scratch.count > 0 || _frontCount > 0) {
        // An empty frame is dispatched too: it is what clears the last
        // boxes when ESP is switched off (or every target dies).
        NSUInteger n = _scratch.count;
        FFESPBox *tmp = NULL;
        if (n > 0) {
            tmp = (FFESPBox *)malloc(n * sizeof(FFESPBox));
            if (!tmp) return;
            memcpy(tmp, _scratch.boxes, n * sizeof(FFESPBox));
        }
        NSArray<FFPlayer *> *snap = [boxP copy];
        uint64_t th = h;
        __weak FFESPView *ws = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            FFESPView *s = ws;
            if (!s) { free(tmp); return; }
            [s applyFrame:tmp count:n hash:th players:snap];
        });
    }

    // #99 log smoothing: boxes= change-only + ≥2s gap (the 0/1 flapping
    // near screen edges spammed ~10 lines/s and lagged the log panel)
    static NSInteger sLastN = -1, sLastP = -1;
    static CFAbsoluteTime sBoxesLogAt = 0;
    CFAbsoluteTime tNow = CFAbsoluteTimeGetCurrent();
    if (((NSInteger)_scratch.count != sLastN || (NSInteger)players.count != sLastP)
        && tNow - sBoxesLogAt > 2.0) {
        sBoxesLogAt = tNow;
        sLastN = (NSInteger)_scratch.count;
        sLastP = (NSInteger)players.count;
        FFOLog([NSString stringWithFormat:@"ESP boxes=%lu players=%lu",
                (unsigned long)_scratch.count, (unsigned long)players.count]);
    }

    // #150: detailed ESP draw log — where the boxes came from, how many
    // pixels they drew, which projection path carried them, and WHY the
    // rest were dropped (the answer to "esp lỗi khi mở scope / nằm xuống").
    static CFAbsoluteTime sDrawLogAt = 0;
    if (tNow - sDrawLogAt > 5.0) {   // #272: was 2 s — two long lines each (espDraw + espK)
        sDrawLogAt = tNow;
        FFOLog([NSString stringWithFormat:
            @"espDraw(150): boxes=%lu drawn=%d dead=%d mate=%d kn=%d nFinite=%d oob=%d tiny=%d grace=%d vp=%d/%d/%d zoom=%.2f tanH=%.2f eye=%.2f bone=%d vpNat=0x%llX vpOff=0x%X scr=(%.0f,%.0f) dot=(%.0f,%.0f)px n=%d",
            (unsigned long)_scratch.count, espDrawn, espDead, espMate,
            espProne, espNonFinite, espOob, espTiny, espGrace,
            [reader vpOK] ? 1 : 0, [reader vpIsStale] ? 1 : 0, [reader projWhy],
            (double)[reader effectiveZoom], (double)[reader tanH],
            (double)[reader camEyeY], [reader camEyeBoneSource] ? 1 : 0,
            (unsigned long long)[reader vpNat], (unsigned int)[reader vpOff],
            (VW > 1 && VH > 1) ? (VW * 0.5f) : 0.f, (VW > 1 && VH > 1) ? (VH * 0.5f) : 0.f,
            (double)(_dotN ? _dotDy : 0.f), (double)(_dotN ? _dotDx : 0.f), _dotAllN]);   // #254 n = all drawn dots; offset prints only for the lock (#243)
        if (_dotN == 0) { _dotDx = 0.f; _dotDy = 0.f; }   // #239: no stale lock offset
        _dotN = 0;
        _dotAllN = 0;
        {   // #157: makes the scope compensation auditable from the log
            float m0 = 0.f, m5 = 0.f;
            BOOL terms = [reader vpFocalRowsR0:&m0 r1:&m5];
            // #239: FFESPLastKx only refreshes inside FFESPHipProject;
            // while the aim idles it kept the last scoped factor and the
            // log printed kx=0.630 at zoom=1.00 — report hip size at hip.
            float zoomNow = [reader effectiveZoom];
            float kxLog = (zoomNow > 1.02f) ? FFESPLastKx : 1.f;
            float kyLog = (zoomNow > 1.02f) ? FFESPLastKy : 1.f;
            FFOLog([NSString stringWithFormat:
                @"espK(158): kx=%.3f ky=%.3f zoom=%.2f r0=%.2f r1=%.2f hipR0=%.2f hipR1=%.2f (1.000/1.000 = hip size)",
                (double)kxLog, (double)kyLog,
                (double)[reader effectiveZoom],
                terms ? (double)m0 : 0.0, terms ? (double)m5 : 0.0,
                (double)FFESPHipM0, (double)FFESPHipM5]);
        }
    }

    // #293 — a mass instant-clear spike means the ACCEPTED matrix is
    // wrong (fresh-but-bad): force a validated re-probe instead of
    // blanking confidently until the frozen detector notices.
    if (espOob >= 6 && espDrawn == 0 && espGrace == 0 && players.count >= 6) {
        [reader ffForceVPReprobe292];
    }

    // #103: WHY blank? one line per ≥5 s with per-gate counts.
    BOOL computedBlank = (cfg.espEnabled && _scratch.count == 0 && players.count > 2);
    static CFAbsoluteTime sBlankLogAt = 0;
    if (computedBlank && tNow - sBlankLogAt > 5.0) {
        sBlankLogAt = tNow;
        float eye3[3] = {0, 0, 0};
        [reader camEye:eye3];
        FFOLog([NSString stringWithFormat:
            @"ESP blank: players=%lu vpStale=%d why=%d z=%.2f nf=%d tiny=%d oob=%d grace=%d vpAge=%.2f",
            (unsigned long)players.count, [reader vpIsStale],
            [reader projWhy], (double)[reader effectiveZoom],
            espNonFinite, espTiny, espOob, espGrace, (double)[reader vpGoodAge292]]);
    }

    // #126 perf: update_data duration + vm_read rate (1 line / 10 s)
    static CFAbsoluteTime sPerfAt = 0;
    static uint64_t sPerfRc = 0;
    if (tNow - sPerfAt > 10.0) {
        uint64_t rc = [[FFMemory shared] readCount];
        FFOLog([NSString stringWithFormat:
            @"perf: up=%.2fms reads=%llu/s boxes=%lu",
            (tNow - tUp0) * 1000.0,
            (unsigned long long)((rc - sPerfRc) / 10),
            (unsigned long)_scratch.count]);
        sPerfAt = tNow;
        sPerfRc = rc;
    }
}

// Main-thread apply: memcpy the snapshot, then repaint only if the
// geometry actually changed (setNeedsDisplay is coalesced by UIKit, so
// a single call per changed frame is enough).
- (void)applyFrame:(FFESPBox *)tmp
             count:(NSUInteger)n
             hash:(uint64_t)h
           players:(NSArray<FFPlayer *> *)players {
    if (n == 0) {
        free(tmp);
        _frontCount = 0;
        _frontPlayers = nil;
        _frontHash = h;
        [self setNeedsDisplay];
        return;
    }
    if (_frontCap < n) {
        FFESPBox *nb = (FFESPBox *)realloc(_frontBoxes, n * sizeof(FFESPBox));
        if (!nb) { free(tmp); return; }
        _frontBoxes = nb;
        _frontCap = n;
    }
    memcpy(_frontBoxes, tmp, n * sizeof(FFESPBox));
    free(tmp);
    _frontCount = n;
    _frontPlayers = players;
    _frontHash = h;
    // #135: with many targets, paint every other frame — the overlay is
    // still 30 Hz (imperceptible for boxes) while the render thread gets
    // an idle slot for memory reads.
    _paintTick++;
    if (n > 14 && (_paintTick & 1)) return;
    [self setNeedsDisplay];
}

- (void)dealloc {
    if (_pump) dispatch_source_cancel(_pump);
    free(_frontBoxes);
}

@end

// ============================================================
// FFSystemWindow — TrollSpeed/Fl0rk system-window trick
// ============================================================
@interface FFSystemWindow : UIWindow
@end
@implementation FFSystemWindow
+ (BOOL)_isSystemWindow { return YES; }
- (BOOL)_isWindowServerHostingManaged { return NO; }
- (BOOL)_isSecure { return YES; }
- (BOOL)_shouldCreateContextAsSecure { return YES; }
// #97: SpringBoard-side pass-through — a hosted window that participates
// in hit-testing eats the whole screen (TheBall/TrollSpeed lesson).
- (BOOL)_ignoresHitTest { return YES; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event { return nil; }
@end

// ============================================================
// FFOverlay — singleton window manager (Fl0rk HUDMainApplication
// delegate structure: landscape window + SBS registration)
// ============================================================

// Fl0rk HUDLandscapeContainerViewController — the window's rootViewController
// MUST declare landscape: _setInterfaceOrientation: consults it, otherwise
// the window adopts our portrait app orientation and content lands off-screen.
@interface FFHUDContainerVC : UIViewController @end
@implementation FFHUDContainerVC
- (void)viewDidLoad { [super viewDidLoad]; self.view.backgroundColor = [UIColor clearColor]; }
// #96: LOCKED landscape — the window is always built landscape (user
// directive: ESP on → landscape immediately); mask matches.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }
@end

@implementation FFOverlay {
    UIWindow *_window;
    FFESPView *_view;
}

+ (instancetype)shared {
    static FFOverlay *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (void)show {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_window) {
            self->_window.hidden = NO;
            [self registerWithSBS:3];
            return;
        }

        // #96 LOCKED LANDSCAPE (user directive): ESP is landscape the
        // moment it's toggled on. Identity transform + _setInterfaceOrientation:
        // ONLY — the rotation dance transposed box coordinates ("lệch").
        UIInterfaceOrientation ori = UIInterfaceOrientationLandscapeRight;

        FFHUDContainerVC *container = [[FFHUDContainerVC alloc] init];

        self->_view = [[FFESPView alloc] initWithFrame:CGRectZero];
        self->_view.translatesAutoresizingMaskIntoConstraints = NO;
        self->_view.backgroundColor = [UIColor clearColor];
        self->_view.opaque = NO;
        self->_view.userInteractionEnabled = NO;
        [container.view addSubview:self->_view];
        [NSLayoutConstraint activateConstraints:@[
            [self->_view.leadingAnchor constraintEqualToAnchor:container.view.leadingAnchor],
            [self->_view.trailingAnchor constraintEqualToAnchor:container.view.trailingAnchor],
            [self->_view.topAnchor constraintEqualToAnchor:container.view.topAnchor],
            [self->_view.bottomAnchor constraintEqualToAnchor:container.view.bottomAnchor]]];

        self->_window = [[FFSystemWindow alloc] initWithFrame:CGRectZero];
        [self->_window setRootViewController:container];
        self->_window.windowLevel = 10000010.0;
        self->_window.backgroundColor = [UIColor clearColor];
        self->_window.userInteractionEnabled = NO;
        self->_window.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        // geometry: landscape frame + _setInterfaceOrientation:, NO rotation
        CGRect sb = UIScreen.mainScreen.bounds;
        CGFloat W = MAX(sb.size.width, sb.size.height);
        CGFloat H = MIN(sb.size.width, sb.size.height);
        CGRect frame = CGRectMake(0, 0, W, H);
        [self->_window setFrame:frame];
        self->_window.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));

        SEL setOrientSel = NSSelectorFromString(@"_setInterfaceOrientation:");
        if ([self->_window respondsToSelector:setOrientSel]) {
            NSMethodSignature *sig = [self->_window methodSignatureForSelector:setOrientSel];
            if (sig) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setSelector:setOrientSel];
                [inv setTarget:self->_window];
                NSInteger v = (NSInteger)ori;
                [inv setArgument:&v atIndex:2];
                [inv invoke];
            }
        }

        [container.view setNeedsLayout];
        [container.view layoutIfNeeded];
        self->_view.frame = container.view.bounds;

        [self->_window setHidden:NO];
        [self->_window makeKeyAndVisible];
        [self registerWithSBS:3];

        FFOLog([NSString stringWithFormat:@"Overlay shown (LOCKED landscape, level=10000010, ori=%ld)",
                (long)ori]);

        // #94 one-shot structural dump → next log pinpoints display issues
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            unsigned int ctx = 0;
            SEL selCtx = NSSelectorFromString(@"_contextId");
            if (self->_window && [self->_window respondsToSelector:selCtx])
                ctx = ((unsigned int (*)(id, SEL))objc_msgSend)(self->_window, selCtx);
            FFOLog([NSString stringWithFormat:
                @"VIS hid=%d lev=%.0f winF=%@ winB=%@ tf=(%.2f,%.2f) rvc=%d "
                @"viewF=%@ sup=%p dotSup=%d ctx=%u",
                self->_window.hidden, self->_window.windowLevel,
                NSStringFromCGRect(self->_window.frame),
                NSStringFromCGRect(self->_window.bounds),
                self->_window.transform.a, self->_window.transform.b,
                self->_window.rootViewController ? 1 : 0,
                self->_view ? NSStringFromCGRect(self->_view.frame) : @"nil",
                self->_view.superview,
                self->_view ? (self->_view.layer.sublayers.count > 0 ? 1 : 0) : 0,
                ctx]);
        });
    });
}

// SBSAccessibilityWindowHostingController — Fl0rk registerWindowWithContextID:
- (void)registerWithSBS:(int)attemptsLeft {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class cls = objc_getClass("SBSAccessibilityWindowHostingController");
        if (!cls) {
            dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                   RTLD_LAZY);
            cls = objc_getClass("SBSAccessibilityWindowHostingController");
        }
        if (!cls) {
            FFOLog(@"SBS host class missing (window only visible in-app)");
            return;
        }

        id host = [[cls alloc] init];
        unsigned int ctx = 0;
        SEL selCtx = NSSelectorFromString(@"_contextId");
        if (self->_window && [self->_window respondsToSelector:selCtx]) {
            ctx = ((unsigned int (*)(id, SEL))objc_msgSend)(self->_window, selCtx);
        }
        double lvl = self->_window ? self->_window.windowLevel : 10000010.0;
        SEL selReg = NSSelectorFromString(@"registerWindowWithContextID:atLevel:");

        if (ctx != 0 && [host respondsToSelector:selReg]) {
            ((void (*)(id, SEL, unsigned int, double))objc_msgSend)(host, selReg, ctx, lvl);
            FFOLog([NSString stringWithFormat:@"SBS registered ctx=%u lvl=%.0f", ctx, lvl]);
            return;
        }
        if (attemptsLeft > 0 && ctx == 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self registerWithSBS:attemptsLeft - 1];
            });
            return;
        }
        FFOLog([NSString stringWithFormat:@"SBS register FAILED ctx=%u", ctx]);
    });
}

- (void)hide {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_window.hidden = YES;
        FFOLog(@"Overlay hidden");
    });
}

- (void)drawPlayers:(NSArray *)players {
    // Fl0rk structure: update_data (@60fps) pulls [FFGame shared].players
    // itself; this method stays for API compat only. Switching ESP off (or
    // losing every target) clears the boxes via the empty-frame handoff in
    // update_data, not here.
    (void)players;
}

@end
