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
@property (nonatomic) float espMaxDistance;

// AIM
@property (nonatomic) BOOL aimEnabled;
@property (nonatomic) float aimFov;
@property (nonatomic) float aimSmooth;
@property (nonatomic) BOOL aimTeamCheck;
@property (nonatomic) int aimBone; // 0=head, 1=chest, 2=body

// MISC
@property (nonatomic) BOOL noRecoil;
@property (nonatomic) BOOL speedHack;
@property (nonatomic) float speedMultiplier;

// Save/Load
- (void)save;
- (void)load;
- (void)resetDefaults;

@end
