#import "FFOverlay.h"
#import "FFGame.h"

// ============================================================
// ESP OVERLAY — UIWindow riêng, draw boxes/lines/text
// ============================================================

@interface FFOverlayView : UIView
@property (nonatomic, strong) NSArray *players;
@end

@implementation FFOverlayView

- (void)drawRect:(CGRect)rect {
    if (!self.players) return;
    
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    
    for (FFPlayer *p in self.players) {
        if (!p.alive) continue;
        if (p.headScreen.x < -100 || p.headScreen.x > rect.size.width + 100) continue;
        if (p.headScreen.y < -100 || p.headScreen.y > rect.size.height + 100) continue;
        
        // Color: red = enemy, green = teammate
        // (team check done by caller; here just draw)
        UIColor *boxColor = [UIColor redColor];
        UIColor *textColor = [UIColor whiteColor];
        
        // --- BOX ---
        float boxW = p.screenHeight * 0.5;
        float x1 = p.headScreen.x - boxW / 2;
        float y1 = p.headScreen.y;
        float x2 = p.headScreen.x + boxW / 2;
        float y2 = p.feetScreen.y;
        
        if (y2 - y1 < 5) continue; // too small
        
        [boxColor setStroke];
        CGContextSetLineWidth(ctx, 1.5);
        CGContextStrokeRect(ctx, CGRectMake(x1, y1, x2 - x1, y2 - y1));
        
        // --- HEALTH BAR (left side) ---
        if (p.maxHp > 0) {
            float pct = (float)p.hp / p.maxHp;
            float barH = (y2 - y1) * pct;
            UIColor *hpColor = pct > 0.5 ? [UIColor greenColor] :
                              pct > 0.25 ? [UIColor yellowColor] : [UIColor redColor];
            [hpColor setFill];
            CGContextFillRect(ctx, CGRectMake(x1 - 5, y2 - barH, 3, barH));
        }
        
        // --- NAME ---
        if (p.name.length > 0) {
            NSDictionary *attrs = @{
                NSFontAttributeName: [UIFont systemFontOfSize:10],
                NSForegroundColorAttributeName: textColor
            };
            CGSize textSize = [p.name sizeWithAttributes:attrs];
            CGPoint textPos = CGPointMake(p.headScreen.x - textSize.width / 2,
                                          y1 - textSize.height - 2);
            // Background
            [[UIColor colorWithWhite:0 alpha:0.5] setFill];
            CGContextFillRect(ctx, CGRectMake(textPos.x - 2, textPos.y - 1,
                                              textSize.width + 4, textSize.height + 2));
            [p.name drawAtPoint:textPos withAttributes:attrs];
        }
        
        // --- DISTANCE ---
        NSString *dist = [NSString stringWithFormat:@"%.0fm", p.distance];
        NSDictionary *dAttrs = @{
            NSFontAttributeName: [UIFont systemFontOfSize:9],
            NSForegroundColorAttributeName: [UIColor cyanColor]
        };
        CGPoint dPos = CGPointMake(p.headScreen.x - 15, y2 + 2);
        [dist drawAtPoint:dPos withAttributes:dAttrs];
        
        // --- SNAPLINE (from bottom center to player) ---
        [[UIColor colorWithWhite:1 alpha:0.3] setStroke];
        CGContextSetLineWidth(ctx, 0.5);
        CGContextMoveToPoint(ctx, rect.size.width / 2, rect.size.height);
        CGContextAddLineToPoint(ctx, p.feetScreen.x, p.feetScreen.y);
        CGContextStrokePath(ctx);
    }
    
    // --- CROSSHAIR ---
    CGPoint c = CGPointMake(rect.size.width / 2, rect.size.height / 2);
    [[UIColor whiteColor] setStroke];
    CGContextSetLineWidth(ctx, 1);
    CGContextMoveToPoint(ctx, c.x - 8, c.y);
    CGContextAddLineToPoint(ctx, c.x + 8, c.y);
    CGContextMoveToPoint(ctx, c.x, c.y - 8);
    CGContextAddLineToPoint(ctx, c.x, c.y + 8);
    CGContextStrokePath(ctx);
}

@end

@implementation FFOverlay {
    UIWindow *_window;
    FFOverlayView *_view;
}

+ (instancetype)shared {
    static FFOverlay *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (void)show {
    if (_window) { _window.hidden = NO; return; }
    
    CGRect screen = [UIScreen mainScreen].bounds;
    
    _window = [[UIWindow alloc] initWithFrame:screen];
    _window.windowLevel = UIWindowLevelStatusBar + 100;
    _window.backgroundColor = [UIColor clearColor];
    _window.userInteractionEnabled = NO; // passthrough
    
    _view = [[FFOverlayView alloc] initWithFrame:screen];
    _view.backgroundColor = [UIColor clearColor];
    _view.opaque = NO;
    
    [_window addSubview:_view];
    [_window makeKeyAndVisible];
    // Restore key window to game
    // (game's window becomes key again automatically)
}

- (void)hide {
    _window.hidden = YES;
}

- (void)drawPlayers:(NSArray *)players {
    _view.players = players;
    [_view setNeedsDisplay];
}

@end
