#pragma once
#import <Foundation/Foundation.h>

// ============================================================
// EXPANDED GAME READER — chi tiết hơn từ NAPO-ESP-FF REA
// Đọc entity list, vehicle, knock state, etc.
// ============================================================

@class FFPlayer;

@interface FFGameReader : NSObject

+ (instancetype)shared;

// Resolve all game objects (call once after IL2CPP init)
- (BOOL)resolve;

// Update all player data (call each tick)
- (NSArray<FFPlayer *> *)updatePlayers;

// Get local player
- (FFPlayer *)localPlayer;

// Get current match status
- (int)matchStatus;

// Get all entities (players + vehicles + items)
- (NSArray *)allEntities;

// Get camera matrix for worldToScreen
- (void)cameraMatrix:(float *)outMatrix; // 16 floats

// Get local player position
- (void)localPosition:(float *)outPos; // 3 floats

@end

// ============================================================
// FFPlayer — player data struct
// ============================================================

@interface FFPlayer : NSObject

@property (nonatomic) uint64_t address;
@property (nonatomic) int teamId;
@property (nonatomic, strong) NSString *name;
@property (nonatomic) int hp;
@property (nonatomic) int maxHp;
@property (nonatomic) BOOL alive;
@property (nonatomic) BOOL knocked;
@property (nonatomic) BOOL isBot;
@property (nonatomic) BOOL isTeammate;

// Bones (world position)
@property (nonatomic) float headX, headY, headZ;
@property (nonatomic) float chestX, chestY, chestZ;
@property (nonatomic) float bodyX, bodyY, bodyZ;
@property (nonatomic) float leftFootX, leftFootY, leftFootZ;
@property (nonatomic) float rightFootX, rightFootY, rightFootZ;

// Screen position (calculated)
@property (nonatomic) float headScreenX, headScreenY;
@property (nonatomic) float feetScreenX, feetScreenY;
@property (nonatomic) float screenHeight;
@property (nonatomic) float distance;

- (void)updateFromAddress:(uint64_t)addr;
- (void)worldToScreenWithMatrix:(const float *)matrix screenW:(float)sw screenH:(float)sh;

@end
