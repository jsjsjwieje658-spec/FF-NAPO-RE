#pragma once
#import <Foundation/Foundation.h>

// ============================================================
// EXPANDED GAME READER — chi tiết hơn từ NAPO-ESP-FF REA
// Đọc entity list, vehicle, knock state, etc.
// ============================================================

@class FFPlayer;

@interface FFGameReader : NSObject

// Log callback - set by UI to display logs
@property (nonatomic, copy) void (^logHandler)(NSString *message);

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
