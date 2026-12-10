#pragma once
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface FFOverlay : NSObject
+ (instancetype)shared;
- (void)show;
- (void)hide;
- (void)drawPlayers:(NSArray *)players;
@end
