#pragma once
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface FFCheat : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL espEnabled;
@property (nonatomic, assign) BOOL aimEnabled;
@property (nonatomic, assign) float aimFov;
@property (nonatomic, assign) float aimSmooth;
@property (nonatomic, assign) BOOL aimTeamCheck;

- (void)start;
- (void)stop;

// Main loops (gọi từ timer/thread)
- (void)tick;           // Đọc game state
- (void)aimTick;        // Tính aim + inject touch

@end
