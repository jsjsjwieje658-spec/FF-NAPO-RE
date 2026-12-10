#pragma once
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// ============================================================
// MENU — in-game overlay menu (từ FFEX ModMenu)
// ============================================================

@interface FFMenu : NSObject

+ (instancetype)shared;
- (void)show;
- (void)hide;
- (void)toggle;

@end
