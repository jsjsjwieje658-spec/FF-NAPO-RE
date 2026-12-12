#import "FFOverlay.h"
#ifndef MIN
#define MIN(a,b) ((a)<(b)?(a):(b))
#endif
#import "FFGame.h"
#import "FFGameReader.h"
#import "FFConfig.h"

// ============================================================
// ESP OVERLAY — UIWindow riêng, draw boxes/lines/text
// Hiển thị CÙNG LÚC với app chính (multi-window)
// ============================================================

@interface FFOverlayView : UIView
@property (nonatomic, strong) NSArray *players;
@end

@implementation FFOverlayView

- (void)drawRect:(CGRect)rect {
    NSArray *players = self.players;
    if (!players || players.count == 0) return;
    
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    FFConfig *cfg = [FFConfig shared];
    CGRect screen = [UIScreen mainScreen].bounds;
    CGPoint center = CGPointMake(screen.size.width / 2, screen.size.height / 2);
    
    for (FFPlayer *p in players) {
        if (!p.alive) continue;
        
        // Skip if off-screen
        if (p.headScreenX < -100 || p.headScreenX > screen.size.width + 100) continue;
        if (p.headScreenY < -100 || p.headScreenY > screen.size.height + 100) continue;
        
        // Color: red = enemy, blue = teammate
        UIColor *boxColor = p.isTeammate ? [UIColor blueColor] : [UIColor redColor];
        UIColor *textColor = [UIColor whiteColor];
        
        // --- BOX ---
        if (cfg.espBoxes) {
            float boxW = p.screenHeight * 0.5;
            if (boxW < 20) boxW = 20;
            if (boxW > 200) boxW = 200;
            
            float x1 = p.headScreenX - boxW / 2;
            float y1 = p.headScreenY;
            float x2 = p.headScreenX + boxW / 2;
            float y2 = p.feetScreenY;
            
            if (y2 - y1 < 10) continue;
            
            // Box border
            [boxColor setStroke];
            CGContextSetLineWidth(ctx, 1.5);
            CGContextStrokeRect(ctx, CGRectMake(x1, y1, x2 - x1, y2 - y1));
            
            // Corner accents
            CGFloat cornerLen = MIN((x2-x1), (y2-y1)) * 0.2;
            CGContextSetLineWidth(ctx, 2.5);
            CGContextMoveToPoint(ctx, x1, y1 + cornerLen); CGContextAddLineToPoint(ctx, x1, y1); CGContextAddLineToPoint(ctx, x1 + cornerLen, y1);
            CGContextMoveToPoint(ctx, x2 - cornerLen, y1); CGContextAddLineToPoint(ctx, x2, y1); CGContextAddLineToPoint(ctx, x2, y1 + cornerLen);
            CGContextMoveToPoint(ctx, x1, y2 - cornerLen); CGContextAddLineToPoint(ctx, x1, y2); CGContextAddLineToPoint(ctx, x1 + cornerLen, y2);
            CGContextMoveToPoint(ctx, x2 - cornerLen, y2); CGContextAddLineToPoint(ctx, x2, y2); CGContextAddLineToPoint(ctx, x2, y2 - cornerLen);
            CGContextStrokePath(ctx);
        }
        
        // --- HEALTH BAR ---
        if (cfg.espHealth && p.maxHp > 0) {
            float pct = (float)p.hp / p.maxHp;
            if (pct > 1) pct = 1;
            float barH = (p.feetScreenY - p.headScreenY) * pct;
            
            UIColor *hpColor = pct > 0.5 ? [UIColor greenColor] :
                              pct > 0.25 ? [UIColor yellowColor] : [UIColor redColor];
            
            // Background
            [[UIColor colorWithWhite:0 alpha:0.5] setFill];
            CGContextFillRect(ctx, CGRectMake(p.headScreenX - 25, p.headScreenY, 5, p.feetScreenY - p.headScreenY));
            
            // Fill
            [hpColor setFill];
            CGContextFillRect(ctx, CGRectMake(p.headScreenX - 25, p.feetScreenY - barH, 5, barH));
        }
        
        // --- NAME ---
        if (cfg.espName && p.name.length > 0) {
            NSDictionary *attrs = @{
                NSFontAttributeName: [UIFont boldSystemFontOfSize:11],
                NSForegroundColorAttributeName: textColor
            };
            CGSize textSize = [p.name sizeWithAttributes:attrs];
            CGPoint textPos = CGPointMake(p.headScreenX - textSize.width / 2, p.headScreenY - textSize.height - 4);
            
            // Background
            [[UIColor colorWithWhite:0 alpha:0.6] setFill];
            CGContextFillRect(ctx, CGRectMake(textPos.x - 3, textPos.y - 1, textSize.width + 6, textSize.height + 2));
            
            [p.name drawAtPoint:textPos withAttributes:attrs];
        }
        
        // --- DISTANCE ---
        if (cfg.espDistance) {
            NSString *dist = [NSString stringWithFormat:@"%.0fm", p.distance];
            NSDictionary *dAttrs = @{
                NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightMedium],
                NSForegroundColorAttributeName: [UIColor cyanColor]
            };
            CGPoint dPos = CGPointMake(p.headScreenX - 15, p.feetScreenY + 4);
            
            [[UIColor colorWithWhite:0 alpha:0.5] setFill];
            CGSize dSize = [dist sizeWithAttributes:dAttrs];
            CGContextFillRect(ctx, CGRectMake(dPos.x - 2, dPos.y - 1, dSize.width + 4, dSize.height + 2));
            
            [dist drawAtPoint:dPos withAttributes:dAttrs];
        }
        
        // --- SNAPLINE ---
        if (cfg.espSnapline) {
            [[UIColor colorWithWhite:1 alpha:0.25] setStroke];
            CGContextSetLineWidth(ctx, 0.8);
            CGContextMoveToPoint(ctx, center.x, screen.size.height);
            CGContextAddLineToPoint(ctx, p.feetScreenX, p.feetScreenY);
            CGContextStrokePath(ctx);
        }
        
        // --- SKELETON (head-chest-body) ---
        if (cfg.espSkeleton) {
            [boxColor setStroke];
            CGContextSetLineWidth(ctx, 1);
            CGContextMoveToPoint(ctx, p.headScreenX, p.headScreenY);
            CGContextAddLineToPoint(ctx, (p.headScreen.x+p.feetScreen.x)/2, (p.headScreen.y+p.feetScreen.y)/2);
            CGContextAddLineToPoint(ctx, p.feetScreenX, p.feetScreenY);
            CGContextStrokePath(ctx);
        }
    }
    
    // --- CROSSHAIR ---
    [[UIColor whiteColor] setStroke];
    CGContextSetLineWidth(ctx, 1);
    CGContextMoveToPoint(ctx, center.x - 10, center.y);
    CGContextAddLineToPoint(ctx, center.x - 3, center.y);
    CGContextMoveToPoint(ctx, center.x + 3, center.y);
    CGContextAddLineToPoint(ctx, center.x + 10, center.y);
    CGContextMoveToPoint(ctx, center.x, center.y - 10);
    CGContextAddLineToPoint(ctx, center.x, center.y - 3);
    CGContextMoveToPoint(ctx, center.x, center.y + 3);
    CGContextAddLineToPoint(ctx, center.x, center.y + 10);
    CGContextStrokePath(ctx);
    
    // Center dot
    [[UIColor redColor] setFill];
    CGContextFillRect(ctx, CGRectMake(center.x - 1, center.y - 1, 2, 2));
}

@end

// ============================================================
// FFSystemWindow — TrollSpeed/Fl0rk system-window trick:
// UIWindow with _isSystemWindow=YES is composited by the
// WindowServer ABOVE all apps → ESP visible while Free Fire is
// foreground (our process stays alive via location background).
// ============================================================
@interface FFSystemWindow : UIWindow
@end
@implementation FFSystemWindow
+ (BOOL)_isSystemWindow { return YES; }
- (BOOL)_isWindowServerHostingManaged { return NO; }
- (BOOL)_isSecure { return YES; }
- (BOOL)_shouldCreateContextAsSecure { return YES; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event { return nil; }
@end

// ============================================================
// FFOverlay — singleton window manager
// ============================================================

@implementation FFOverlay {
    UIWindow *_window;
    FFOverlayView *_view;
    NSTimer *_drawTimer;
}

+ (instancetype)shared {
    static FFOverlay *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (void)show {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_window) {
            self->_window.hidden = NO;
            return;
        }
        
        CGRect screen = [UIScreen mainScreen].bounds;
        
        // SYSTEM window (TrollSpeed trick) → renders over Free Fire even
        // when our app is backgrounded. Not made key: no touch stealing.
        self->_window = [[FFSystemWindow alloc] initWithFrame:screen];
        self->_window.windowLevel = UIWindowLevelStatusBar + 100;
        self->_window.backgroundColor = [UIColor clearColor];
        self->_window.userInteractionEnabled = NO; // passthrough touches

        self->_view = [[FFOverlayView alloc] initWithFrame:screen];
        self->_view.backgroundColor = [UIColor clearColor];
        self->_view.opaque = NO;
        self->_view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        [self->_window addSubview:self->_view];
        self->_window.hidden = NO;   // visible WITHOUT becoming key

        NSLog(@"[Overlay] Shown (system window)");
    });
}

- (void)hide {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_window.hidden = YES;
        [self->_drawTimer invalidate];
        self->_drawTimer = nil;
        NSLog(@"[Overlay] Hidden");
    });
}

- (void)drawPlayers:(NSArray *)players {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_view.players = players;
        [self->_view setNeedsDisplay];
    });
}

@end
