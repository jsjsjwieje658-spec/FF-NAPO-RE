#pragma once
#import <Foundation/Foundation.h>

// ============================================================
// CONFIG — settings management (JSON persistence)
// ============================================================

@interface FFConfig : NSObject

+ (instancetype)shared;

// ESP
@property (nonatomic) BOOL espEnabled;
@property (nonatomic) BOOL espBoxes;
@property (nonatomic) BOOL espHealth;
@property (nonatomic) BOOL espName;
@property (nonatomic) BOOL espDistance;
@property (nonatomic) BOOL espSnapline;
@property (nonatomic) BOOL espSkeleton;
@property (nonatomic) BOOL espHeadDot;   // #239 ESP head-bone dot (measured solid / estimated hollow)
// #139: draw teammates. Default OFF so a teammate never flips into/out of
// the draw set when an enemy enters/leaves the radius (the old allMateFrame
// logic drew mates ONLY while no enemy was present, then switched to enemies
// the moment one appeared — the reported flicker).
@property (nonatomic) BOOL espTeammate;
@property (nonatomic) float espMaxDistance;

// AIM
@property (nonatomic) BOOL aimEnabled;
@property (nonatomic) float aimFov;
@property (nonatomic) float aimSmooth;
@property (nonatomic) BOOL aimTeamCheck;
@property (nonatomic) int aimBone; // 0=head, 1=chest, 2=body, 3=neck
// #136
@property (nonatomic, readonly) BOOL aimAlwaysOn; // kept for binary compat — ALWAYS NO: always-on removed (aim only while shooting)
@property (nonatomic) BOOL aimBumpCount;       // tăng CallSetAimRotationCount sau mỗi lần ghi
@property (nonatomic) BOOL aimRotateDirFallback; // ghi m_CurrentRotateDirection khi quat bị ghi đè
@property (nonatomic) BOOL aimDriveCamera;      // #161: lái yaw/pitch của CAMERA (kênh game thật sự đọc khi bắn)
@property (nonatomic) float aimMaxTurnRate;    // deg/s — trần tốc độ quay mỗi tick
@property (nonatomic) float aimSnapDeg;        // deadband (deg) để snap hẳn vào đích
@property (nonatomic) int aimPitchSign;        // 0 = tự dò, 1 / -1 = ép cố định
// 2026-12-19 — aim pipeline (see FFAimCore.h)
@property (nonatomic) BOOL aimManagedWrite;     // Player.SetAimRotation qua IL2CPP (kênh game thật)
@property (nonatomic) BOOL aimSilent;           // silent aim: chỉ ghi đúng lúc bắn rồi trả lại
@property (nonatomic) BOOL aimKillGameAssist;   // tắt aim assist của game (BanAimAssist + EAimAssist.AllOff)
// 2026-12-19 (#179) — engagement: semi-auto fire flaps 1 frame on / N off,
// so a strict "only while the trigger is down" gate gave the aim ONE tick
// per shot and the crosshair never climbed. Hold the gate open briefly and
// let ADS engage too.
@property (nonatomic) BOOL aimOnAds;         // aim khi đang ADS/scope (không cần bấm bắn)
@property (nonatomic) float aimHoldSecs;     // giữ gate mở sau lần bắn cuối (giây)

// MISC
@property (nonatomic) BOOL noRecoil;
@property (nonatomic) BOOL speedHack;
@property (nonatomic) float speedMultiplier;
// 2026-12-19 — MISC port từ FFEX (dylib) sang offset v1.135.2
@property (nonatomic) BOOL fastFire;            // ShootNoReload + ReloadNoConsumeAmmoclip + reload scale
@property (nonatomic) BOOL fastMedkit;          // PlayerAttributes.InfiniteHealer
@property (nonatomic) BOOL fastRevive;
@property (nonatomic) BOOL fastFall;              // #293 FallingSpeedUpScale x4 (nhảy dù nhanh)
@property (nonatomic) BOOL underground;           // #293 độn thổ: pin local y=-60 while ON
@property (nonatomic) BOOL pullEnemy;             // #293 kéo địch theo tâm khi bắn          // GameModeSetting rescue ratio / trap rescue ms

// Save/Load
- (void)save;
- (void)load;
- (void)resetDefaults;

@end
