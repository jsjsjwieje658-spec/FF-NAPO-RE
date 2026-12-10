#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>

typedef struct { float x, y, z; } FFVector3;
typedef struct { float m[4][4]; } FFMatrix4x4;

@interface FFPlayer : NSObject
@property (nonatomic, assign) uint64_t address;
@property (nonatomic, assign) int index;
@property (nonatomic, assign) int team;
@property (nonatomic, assign) int hp, maxHp;
@property (nonatomic, assign) BOOL alive, knocked, visible, isTeammate;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) FFVector3 worldPos, headPos, chestPos;
@property (nonatomic, assign) CGPoint headScreen, feetScreen, center;
@property (nonatomic, assign) float headScreenX, headScreenY;
@property (nonatomic, assign) float feetScreenX, feetScreenY;
@property (nonatomic, assign) float chestScreenX, chestScreenY;
@property (nonatomic, assign) float distance, screenHeight;
- (void)updateFromAddress:(uint64_t)addr;
@end

@interface FFGame : NSObject

+ (instancetype)shared;

// Resolved pointers (từ IL2CPP runtime)
@property (nonatomic, assign) uint64_t matchInstance;
@property (nonatomic, assign) uint64_t localPlayer;
@property (nonatomic, assign) uint64_t entityDict;
@property (nonatomic, assign) uint64_t cameraTransform;

// State
@property (nonatomic, strong) NSArray<FFPlayer *> *players;
@property (nonatomic, assign) FFVector3 localPos;
@property (nonatomic, assign) int localTeam;
@property (nonatomic, assign) FFMatrix4x4 viewMatrix;

// Resolve all IL2CPP pointers (gọi 1 lần khi start)
- (BOOL)resolve;

// Đọc players mỗi frame
- (void)update;

// World → Screen
- (CGPoint)worldToScreen:(FFVector3)pos;

@end
