#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

// ============================================================
// EXPANDED GAME READER — chi tiết hơn từ NAPO-ESP-FF REA
// Đọc entity list, vehicle, knock state, etc.
// ============================================================

@class FFPlayer;

// #126: calibrated per-entity world-position read (FFPosCache drives the
// ext-walk/native-walk cache) — the aim tick calls this at aim rate for
// the single chosen target so it tracks a running enemy tighter than
// the 30 Hz ESP pos phase.
#import "FFGame.h"

// 2026-12-18: stance-aware heights for a whole player. Uses the value
// the bone resolver measured (p.headHeight) when it is fresh, otherwise
// the pose table. NEVER a bare 1.6 m constant.
float FFPlayerHeadHeight(FFPlayer *p);
float FFPlayerChestHeight(FFPlayer *p);

@interface FFGameReader : NSObject

// Log callback - set by UI to display logs
@property (nonatomic, copy) void (^logHandler)(NSString *message);

+ (instancetype)shared;

// #184 — stop the camRot offset hunt once the aim quat is proven to drive
// the view (the sweep is 1297 reads of the LOCAL player at 20 Hz and it
// writes ±14° probes into a live aim).
- (void)retireCamRotHunt;

// Resolve all game objects (call once after IL2CPP init)
- (BOOL)resolve;

// Update all player data (call each tick)
- (NSArray<FFPlayer *> *)updatePlayers;
// #98: per-frame position/HP/liveness refresh — the0.5s scan only moves
// boxes at2Hz (couldn't track enemies) and never cleared dead/removed
// ones between scans. Cheap: PRI var0/1 + recycle + posExt per player.
- (void)refreshFrame:(NSArray<FFPlayer *> *)players;

// --- scoped (ADS) view helpers -------------------------------------
// #135/#144: the projection focal CHANGES when the scope opens.
// ESP tracks the TRUE scope magnification — boxes scale by _adsZ.
- (float)effectiveZoom;                 // 1 = hip-fire, >1 = scope magnification
- (BOOL)scopedViewActive;               // YES while scoped (|adsZ|>1.02)
- (BOOL)adsActive;                    // ADS/scope flag
// World-space look direction derived from the validated VP matrix
// (negated row 3). Used to self-calibrate the aim-quaternion convention.
- (BOOL)viewForward:(float *)out;
// #161 — camera yaw/pitch (radians) read out of the live view matrix
- (BOOL)camYawPitchYaw:(float *)yaw pitch:(float *)pitch;
- (void)camRotTick;                     // resolve the camera yaw/pitch offset
- (BOOL)camRotReady;                    // resolved + confirmed on 2 orientations
- (uint64_t)camYawOffResolved;
- (uint64_t)camPitchOffResolved;
- (BOOL)camRotDriveYaw:(float)yawRad pitch:(float)pitchRad;
- (float)aimRadiusPxForFov:(float)fovDeg
                       width:(float)w
                      height:(float)h;

// Get local player
- (FFPlayer *)localPlayer;

// #126 calibrated per-entity world position (fast chain, per-player cache)
- (FFVector3)readWorldPosC:(uint64_t)entity cache:(FFPosCache *)c;

// #126 camera eye copy — overlay ghost-hold guard
- (void)camEye:(float *)xyz;
// #217 — the eye `project:` used for the boxes/dots this tick.
- (BOOL)projEye:(float *)xyz ageS:(float *)age;
// #150: YES while the camera pose walk is valid this session (the
// camera-eye source the aimbot/ESP trust). Read-only.
- (BOOL)camPoseValid;

// #150: detailed scope/prone diagnostics — where the aim is steered and
// how ESP is drawn. See the 150-series commit docs for details.
- (float)camEyeY;          // actual head height used for projection this session
- (BOOL)camEyeBoneSource;  // YES = bone transform read gave a valid head height (crouch-aware), NO = fallback 1.6 m
- (void)scopeDiag;         // one-shot state dump for the log panel (scope/aim/ESP state)
- (int)adsEdgesThisSession; // total scope-flag edges (telemetry)
- (int)scopeSwapsThisSession;  // edges where the camera transform actually swapped
- (int)scopeNoSwapsThisSession; // edges with no camera transform change (telemetry)

// #127 last w2s failure reason: 1 calib, 2 behind, 3 up-degenerate,
// 4 fwd-degenerate, 5 VP-w, 6 nonfinite, 7 pose-center-reject, 8 ndc
- (int)projWhy;

// #128 HUD fire/ADS trigger: UIInGameScene.m_FireController ->
// UIHudButtonBaseController.IsButtonDown (fire held), and
// m_SightCtrl -> UIHudSightController.m_bSighting (scope
// open) + IsButtonDown (aim button held). Crosshair
// m_IsFiring is a backup fire signal (see FFOffsets.h for v1.135.2 offsets).
// Returns firing != 0.
// *aimType is (m_bSighting || aim-button-held) — the ADS/scope
// predicate; 1 = scoped/aiming. NOTE: this is NOT a stable "one
// transition" signal — the game can toggle it for a frame or two
// without the camera transform changing; consumers must key camera
// swaps off the transform, not off this flag.
- (BOOL)readFireState:(int *)aimType;

// ============================================================
// BONES (2026-12-18) — real skeleton, resolved by NAME
// ============================================================
// Entity.m_cachedTransformNodeDic @0x48 is
//     Dictionary<string, ITransformNode>
// so every entity exposes its own bone map, the same one the game's
// GetTransformNode(name) walks. Reading "Head"/"Neck"/chest out of it
// is exact (no index guessing) and stance-agnostic: the node is the
// live animated Transform, so crouch / prone / jump are handled by the
// skeleton itself instead of a hard-coded 1.6 m offset.
- (BOOL)boneNodeFor:(uint64_t)player
               name:(NSString * (^)(NSString *key))match
                out:(uint64_t *)outNode;
// Resolve + cache the head/chest/neck nodes of a player (2 Hz scan).
- (void)refreshBones:(FFPlayer *)p;
// Cheap per-frame update: recompute headPos/chestPos from the cached
// nodes (falls back to the stance-aware constant when the skeleton is
// not readable). Returns YES when the head came from a real bone.
// #215 — the +0x710 / +0xBB8 / +0xF18 POSE CHAIN. This is the read that
// actually answers on a remote body (`posePos: … +0x710 head=(12.81,9.69,
// 85.92) dy=1.34 dx=-0.08 dz=0.05 stand` — 3043/8451 ticks = 36 %), while
// `refreshHeadFor:` walks the UMA bone dictionary, which is all zeros on
// this build (`bone=0`, `k2=[…] h2=0x…` with every float 0). Exposed so the
// aim can use the measurement that exists instead of the stance table.
- (BOOL)ffPosePos:(uint64_t)entity feet:(FFVector3)feet out:(FFVector3 *)out;
// #230 — live HEAD coordinate from the game's own hitbox colliders
// (dump: Player CapsuleCollider @0xBD8 / List @0xC00 / JNHPMNJDKEN
// @0xBB8+0xF18 bounds). Band-gated over the feet; NO = no measurement.
- (BOOL)ffHitBoxHead:(uint64_t)entity feet:(FFVector3)feet out:(FFVector3 *)out srcOut:(int *)srcOut;
// #216 — the SAME chains, without the 0.45 m "head must sit on the body
// column" filter. The 00:06 log shows why that filter has to have a second
// path: `trùm quận 12` answered `+0x710 head=(1.82,9.73,78.15) dy=1.34`
// while the body had already run to z=78.9 — a 0.73 m lateral offset,
// rejected as "a neighbour's head", so every MOVING enemy fell back to the
// stance table. The pose buffer lags the body; a lagged head is still a
// measurement of the STANCE (dy 1.10 prone / 1.28 crouch / 1.34 stand).
- (BOOL)ffPoseHeadLoose:(uint64_t)entity feet:(FFVector3)feet
                    out:(FFVector3 *)out lat:(float *)lat;
- (BOOL)refreshHeadFor:(FFPlayer *)p;

// #246 — REAL BONE READ (BoneOffsets.md 2026-12-22). Resolves the head
// (and optionally the chest) from the symbol-verified Player fields:
//   Player+0xA98 AEBHJNEMBIC = get_HeadBoneTransform → rig bone_Head
//   Player+0x720 HMLALBOMDAL = GetHeadTF (alias)
// node+0x10 → managed Transform → native compose (Fl0rk walk with the
// bone's OWN matrix entry; root-anchored layout latch). This is the
// animated skull the game registers hits on — the aim's target point
// comes straight from here (src=9), every older rung is a proxy.
- (BOOL)ffRealBoneFor:(FFPlayer *)p head:(FFVector3 *)h chest:(FFVector3 *)c;

// #232 — one 10 s field-inventory line for a body the aim pick just
// rejected as unmeasurable (meas-rej): every pointer that could still
// hold its real head, as dy/lat against its own feet. aimProbe only
// ran for LOCKED targets, so the failing 11-13 of 14 were never seen.
// #233: dist = eye→feet metres (tests the near=fresh / far=origin
// correlation); rotates so a different failing body is named each time.
- (void)ffHeadMissDiag:(FFPlayer *)p dist:(float)dist;

// #204 — DEDICATED 60 Hz HEAD TRACKER for the locked target.
// Runs once per aim tick (not once per pose-refresh window), keeps a
// 1.6 s ring of that body's FEET and a measured head-minus-feet offset,
// and returns a head that is attached to the body's own column.
// #211 — the MEASURED head-minus-feet offset this body has already
// published, whether or not it is the body we are aiming at. Lets the aim
// start from a real head the moment the lock switches, instead of the
// stance table.
- (BOOL)ffHeadOffFor:(uint64_t)addr off:(FFVector3 *)out ageS:(float *)age;
- (BOOL)ffHeadTrackTick:(FFPlayer *)p outHead:(FFVector3 *)head
                outVel:(FFVector3 *)vel outLagS:(float *)lagS;
- (void)ffHeadTrackReset;
// #220 — feed a MEASURED head (a same-tick head/feet pair) into the
// tracker's latch from any caller that just resolved one. The ESP pump's
// refreshHeadFor runs at 30 Hz for every rostered body and gets clean
// reads far more often than the aim's own chain polls (build-219 log:
// posePos fresh=3193 while hSrc stayed table/none — the clean reads
// existed, they just never reached this table, so the 15 s carry never
// started and every lock re-acquired from zero).
- (void)ffHeadObserve:(uint64_t)ent head:(FFVector3)h feet:(FFVector3)f
                 pose:(int)pose;
// #205 — the aim lock and the ESP must point at the SAME measured head.
// The overlay used to draw its dot from p.headPos, which the 60 Hz ESP
// refresh rewrote from the pose TABLE every frame — so the dot followed
// the box, never the measured bone ("head point vẫn dính với esp").
- (void)ffSetAimLock:(uint64_t)addr;
- (uint64_t)ffAimLockAddr;
- (BOOL)ffAimLockHead:(FFVector3 *)out ageS:(float *)ageS;
- (BOOL)ffLastHeadFor:(uint64_t)addr head:(FFVector3 *)out ageS:(float *)age;
- (BOOL)ffHeadDotFor:(uint64_t)addr feetNow:(FFVector3)feet head:(FFVector3 *)out ageS:(float *)age;   // #292 planted-on-feet measured head (box/dot)   // #251 any-body dot
- (const char *)ffHeadSrcName;   // "meas" | "held" | "none"
- (int)ffHeadTrackStat:(float *)freshPct outLagMs:(float *)lagMs;
- (int)ffHeadTrackStatEnt:(uint64_t)ent freshPct:(float *)freshPct outLagMs:(float *)lagMs;   // #257 per-target
// JKLBHBEFFAI physx pose (-1 = unknown this frame).
- (int)poseFor:(uint64_t)player;
// One-shot: dump every bone key of the local/selected entity (lets the
// build self-document which rig names this version uses).
// #200 — probe the entity the aim is LOCKED ON (not the local player):
// the five proven graph pairs, its own Player+0x16B8 bone dict, and a
// one-hop graph hunt for that body. ~15 s cadence per entity.
- (void)ffLockProbe:(uint64_t)entity name:(NSString *)name feet:(FFVector3)feet;
- (void)boneMapDiag:(FFPlayer *)p;
// Live focal length in PIXELS of the current view (0.5*W*|m0|,
// 0.5*H*|m5|). The aim solver needs it to turn a pixel error into an
// angle. Returns NO when no matrix is available.
- (BOOL)cameraFocalX:(float *)fx y:(float *)fy;
// Why the last head read used the fallback (0 = bone ok).
- (NSString *)boneStateFor:(FFPlayer *)p;

// Get current match status
- (int)matchStatus;
- (uint64_t)currentMatchInstance;   // #289 reader-authoritative MatchGame* (FFGame's copy stays 0 in reader mode)

// Get all entities (players + vehicles + items)
- (NSArray *)allEntities;

// Get camera matrix for worldToScreen
- (void)cameraMatrix:(float *)outMatrix; // 16 floats

// Get local player position
- (void)localPosition:(float *)outPos; // 3 floats

// Fl0rk-style VP-matrix world-to-screen: beginFrameVP refreshes the
// 16-float matrix (probed once on the camera native); w2sX: uses it
// when active, otherwise falls back to our lookAt project:.
- (void)beginFrameVP;
- (void)forceCameraReprobe;   // #275: frozen camera read → recalibrate camera + VP
- (BOOL)vpOK;
- (BOOL)vpFresh292;   // #292 matrix accepted <0.20 s ago (overlay instant-clear gate)
- (float)vpGoodAge292;
- (void)ffForceVPReprobe292;   // #293 mass-sentinel spike -> immediate validated re-probe
- (void)ffTickTweaksUnderground:(BOOL)under pullEnemy:(BOOL)pull players:(NSArray<FFPlayer *> *)players;   // #293 độn thổ + kéo địch
- (float)tanH;     // hip tan-half currently used by project()
- (float)screenW;  // projection target size (aim focal fallback)
- (float)screenH;
// Row LENGTHS of the live VP = cot(fovH/2) / cot(fovV/2). These are the
// only rotation-invariant focal terms (m0/m5 alone mix in the camera
// yaw/pitch). Returned as r0 (horizontal) and r1 (vertical).
- (BOOL)vpFocalRowsR0:(float *)r0 r1:(float *)r1;
- (uint64_t)vpNat; // camera-native VP slot being probed (0 = none)
- (uint32_t)vpOff; // offset of the matrix inside the native
       // #150: VP matrix probed and applied this frame (vs lookAt fallback)
- (BOOL)vpIsStale;   // #103: current VP matrix failed per-frame validation   // #100 invalidate a bad probed matrix → lookAt fallback
- (CGPoint)w2sX:(float)x y:(float)y z:(float)z;
// #95: keep projection target in sync with the OVERLAY view bounds
// (portrait NAPO view = 414x736, FF landscape view = 736x414).
- (void)setScreenW:(float)w h:(float)h;

// #112: fill/refresh the roster nickname map (nameplate → PlayerData).
// Reads the shared sUIBKlass (fire path sets it via async classScan);
// never scans synchronously on the scan queue (#148).
- (void)rosterEnsure;

@end

// #178 — diagnostics that must reach the ON-SCREEN LOG PANEL. NSLog goes
// to the device syslog and is invisible in the app's log, which is why the
// bone-layout probe never showed up in the 12:15 report.
void FFDiagLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

// #112: roster nickname for an entity (HMGPJFPFGNN key @Player+0x480) —
// nil when the map is empty or the key has no nameplate entry.
NSString *FFRosterNameForEntity(uint64_t addr);
NSString *FFRosterKeyDiag(uint64_t addr);   // #120 one-shot key compare

// ============================================================
