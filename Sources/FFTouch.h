#pragma once
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface FFTouch : NSObject
+ (instancetype)shared;
- (void)tapAt:(CGPoint)pt;
- (void)moveTo:(CGPoint)pt;
@end
