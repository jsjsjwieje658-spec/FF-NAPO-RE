#pragma once
#import <Foundation/Foundation.h>
#include <stdint.h>

// ============================================================
// FFFeatures — MISC feature engine  (2026-12-19, rebuilt #288)
// ============================================================
// Ported from mkiw1464-debug/hshshhzhzhzbz (FFEX, dylib-injected) to
// this build's READ/WRITE-OFFSET model, re-derived from the v1.135.2
// dump instead of FFEX's v1.132.1 values:
//
//   speed x2      PlayerAttributes.RunSpeedUpScale     @ Attr+0x2C8
//                 Player.Speed                          @ Player+0x5D8
//   fast fire     PlayerAttributes.ShootNoReload        @ Attr+0x111
//                 PlayerAttributes.ReloadNoConsumeAmmoclip @ Attr+0x110
//                 PlayerAttributes.BuffWeaponReloadScale   @ Attr+0x17C
//   fast medkit   PlayerAttributes.Eighth_GP_InfiniteHealer @ Attr+0x2B4
//   fast revive   GameModeSetting.RescueAssistTimeRatio  @ GMS+0x10EC
//                 GameModeSetting.TrapRescureTimeMS       @ GMS+0x680
//   no recoil     PlayerAttributes fields with Recoil/Scatter+Scale
//                 in the name — discovered at RUNTIME (#288), never a
//                 guessed offset.
//
// Attr = Player.PPDMHPONIEF (PlayerAttributes*) @ Player+0x7E8
// GMS  = MatchGame.m_GameModeSetting @ MatchGame+0x98
//        (fallback: GameFacade.CurrentGameModeSetting() via IL2CPP)
//
// #288 — what was broken before and is fixed here:
//  * SPEED RATCHET: Player.Speed was re-read every tick and multiplied
//    again (base × mult × mult …) until it hit the 30 cap, whatever the
//    slider said. The snapshot base is now multiplied — never the
//    already-patched live value.
//  * RELOAD SCALE REVERSED: BuffWeaponReloadScale was written 0.05.
//    Every *Scale field in this block multiplies the stat it names
//    (RunSpeedUpScale, BuffWeaponMoveSpeedScale…) and FFEX's working
//    build wrote 3.0/5.0 to speed these timers up — the scale is a
//    SPEED multiplier, so 0.05 made reloading ~20x SLOWER. Now
//    snapshot-relative ×10, clamped ≤ 20, only when the snapshot read
//    sane; the status line logs orig->want so the device log proves
//    the direction.
//  * RESTORE TO THE WRONG OBJECT: on a player/match change the old
//    snapshot values were written into the NEW attribute block.
//    Restore now writes to the exact objects the snapshot came from,
//    and each feature group (speed/fire/medkit/revive/recoil) is
//    restored individually the moment its own toggle goes off —
//    previously a still-on feature kept another feature's patch alive
//    forever.
//
// #288 — values (user-chosen "balanced"):
//  * speed: slider multiplier 1–4 (default 2.0), Player.Speed capped 30
//  * fast fire: no-reload flags + reload scale orig×10 (near-instant,
//    never 0/invalid)
//  * fast revive: RescueAssistTimeRatio orig×0.25 (floor 0.05) and
//    TrapRescureTimeMS orig/10 (floor 10 ms) — strongly reduced but
//    never 0, and never written blind: a failed/zero snapshot read
//    skips the write instead of overwriting with a guessed constant.
//
// #288 — field offsets are resolved BY NAME through IL2CPP at runtime
// (FFClassByName("PlayerAttributes") + FFGetFieldOffset), falling back
// to the hardcoded dump offsets above only when name resolution fails.
// The recoil feature enumerates PlayerAttributes for Recoil/Scatter
// fields once and logs every match (FFFeaturesRecoilProbe), so a
// feature that cannot apply is visible in the log instead of silent.
//
// Every write is snapshot-then-restore PER OBJECT: turning a toggle
// off puts the original byte/float back on the object it came from.

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    BOOL  speedX2;
    float speedMult;     // 2.0 default, clamped 1–4
    BOOL  fastFire;
    BOOL  fastMedkit;
    BOOL  fastRevive;
    BOOL  fastFall;      // #293 FallingSpeedUpScale x4
    BOOL  noRecoil;      // #288 — writes 0 to runtime-discovered Recoil/Scatter *Scale fields
} FFFeaturesCfg;

void FFFeaturesTick(uint64_t localPlayer, uint64_t matchGame,
                    const FFFeaturesCfg *cfg);
void FFFeaturesReset(void);              // match change → drop snapshots (objects dying)
void FFFeaturesRestoreAll(void);         // stop → put every snapshot original back now
NSString *FFFeaturesStatus(void);        // per-tick: applied state + orig->want values
NSString *FFFeaturesRecoilProbe(void);   // #288: resolved offsets + recoil field discovery

#ifdef __cplusplus
}
#endif
