#import "FFMenu.h"
#import <objc/runtime.h>
#import "FFConfig.h"
#import "FFCheat.h"

// ============================================================
// MENU VIEW — custom UIView với toggle buttons
// ============================================================

@interface FFMenuView : UIView
@end

@implementation FFMenuView {
    UILabel *_title;
    UIScrollView *_scrollView;
    NSMutableArray<UIButton *> *_buttons;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.85];
        self.layer.cornerRadius = 12;
        self.layer.borderWidth = 1;
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        
        _buttons = [NSMutableArray array];
        
        // Title
        _title = [[UILabel alloc] initWithFrame:CGRectMake(10, 10, frame.size.width - 20, 30)];
        _title.text = @"NAPO ESP RE";
        _title.textColor = [UIColor cyanColor];
        _title.font = [UIFont boldSystemFontOfSize:18];
        [self addSubview:_title];
        
        // Scroll view for buttons
        _scrollView = [[UIScrollView alloc] initWithFrame:CGRectMake(10, 45, frame.size.width - 20, frame.size.height - 55)];
        [self addSubview:_scrollView];
        
        [self buildMenu];
    }
    return self;
}

- (void)buildMenu {
    FFConfig *cfg = [FFConfig shared];
    CGFloat y = 0;
    CGFloat btnH = 36;
    CGFloat spacing = 6;
    
    // ESP section
    [self addSection:@"ESP" atY:&y];
    [self addToggle:@"Boxes" get:^BOOL{ return cfg.espBoxes; } set:^(BOOL v){ cfg.espBoxes = v; } atY:&y];
    [self addToggle:@"Health" get:^BOOL{ return cfg.espHealth; } set:^(BOOL v){ cfg.espHealth = v; } atY:&y];
    [self addToggle:@"Name" get:^BOOL{ return cfg.espName; } set:^(BOOL v){ cfg.espName = v; } atY:&y];
    [self addToggle:@"Distance" get:^BOOL{ return cfg.espDistance; } set:^(BOOL v){ cfg.espDistance = v; } atY:&y];
    [self addToggle:@"Snapline" get:^BOOL{ return cfg.espSnapline; } set:^(BOOL v){ cfg.espSnapline = v; } atY:&y];
    
    // AIM section
    [self addSection:@"AIMBOT" atY:&y];
    [self addToggle:@"Enabled" get:^BOOL{ return cfg.aimEnabled; } set:^(BOOL v){ cfg.aimEnabled = v; } atY:&y];
    [self addToggle:@"Team Check" get:^BOOL{ return cfg.aimTeamCheck; } set:^(BOOL v){ cfg.aimTeamCheck = v; } atY:&y];
    [self addSlider:@"FOV" min:5 max:60 value:cfg.aimFov onChange:^(float v){ cfg.aimFov = v; } atY:&y];
    [self addSlider:@"Smooth" min:1 max:10 value:cfg.aimSmooth onChange:^(float v){ cfg.aimSmooth = v; } atY:&y];
    
    // MISC section
    [self addSection:@"MISC" atY:&y];
    [self addToggle:@"No Recoil" get:^BOOL{ return cfg.noRecoil; } set:^(BOOL v){ cfg.noRecoil = v; } atY:&y];
    [self addToggle:@"Speed Hack" get:^BOOL{ return cfg.speedHack; } set:^(BOOL v){ cfg.speedHack = v; } atY:&y];
    
    // Save button
    UIButton *saveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    saveBtn.frame = CGRectMake(0, y + spacing, _scrollView.frame.size.width, btnH);
    [saveBtn setTitle:@"💾 Save Config" forState:UIControlStateNormal];
    saveBtn.backgroundColor = [UIColor darkGrayColor];
    [saveBtn setTitleColor:[UIColor greenColor] forState:UIControlStateNormal];
    saveBtn.layer.cornerRadius = 6;
    [saveBtn addTarget:self action:@selector(saveConfig) forControlEvents:UIControlEventTouchUpInside];
    [_scrollView addSubview:saveBtn];
    y += btnH + spacing;
    
    _scrollView.contentSize = CGSizeMake(_scrollView.frame.size.width, y);
}

- (void)addSection:(NSString *)name atY:(CGFloat *)y {
    *y += 10;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, *y, _scrollView.frame.size.width, 24)];
    label.text = name;
    label.textColor = [UIColor yellowColor];
    label.font = [UIFont boldSystemFontOfSize:14];
    [_scrollView addSubview:label];
    *y += 28;
}

- (void)addToggle:(NSString *)name get:(BOOL(^)(void))get set:(void(^)(BOOL))set atY:(CGFloat *)y {
    CGFloat btnH = 36;
    CGFloat spacing = 6;
    
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.frame = CGRectMake(0, *y, _scrollView.frame.size.width, btnH);
    btn.tag = (NSInteger)set; // store set block
    
    BOOL on = get();
    NSString *title = [NSString stringWithFormat:@"  %@: %@", name, on ? @"ON" : @"OFF"];
    [btn setTitle:title forState:UIControlStateNormal];
    btn.backgroundColor = on ? [UIColor colorWithRed:0 green:0.5 blue:0 alpha:0.3] : [UIColor colorWithRed:0.5 green:0 blue:0 alpha:0.3];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    btn.layer.cornerRadius = 6;
    
    // Store blocks
    objc_setAssociatedObject(btn, "get", get, OBJC_ASSOCIATION_COPY);
    objc_setAssociatedObject(btn, "set", set, OBJC_ASSOCIATION_COPY);
    objc_setAssociatedObject(btn, "name", name, OBJC_ASSOCIATION_COPY);
    
    [btn addTarget:self action:@selector(toggleClicked:) forControlEvents:UIControlEventTouchUpInside];
    [_scrollView addSubview:btn];
    [_buttons addObject:btn];
    
    *y += btnH + spacing;
}

- (void)addSlider:(NSString *)name min:(float)min max:(float)max value:(float)value onChange:(void(^)(float))onChange atY:(CGFloat *)y {
    CGFloat rowH = 50;
    CGFloat spacing = 6;
    
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(0, *y, _scrollView.frame.size.width, rowH)];
    
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 80, 20)];
    label.text = name;
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:12];
    [row addSubview:label];
    
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(85, 0, row.frame.size.width - 90, 20)];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = value;
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(slider, "onChange", onChange, OBJC_ASSOCIATION_COPY);
    [row addSubview:slider];
    
    [_scrollView addSubview:row];
    *y += rowH + spacing;
}

- (void)toggleClicked:(UIButton *)sender {
    void(^get)(void) = objc_getAssociatedObject(sender, "get");
    void(^set)(BOOL) = objc_getAssociatedObject(sender, "set");
    NSString *name = objc_getAssociatedObject(sender, "name");
    
    if (get && set) {
        // Toggle: we need to track state
        static NSMutableDictionary *states;
        if (!states) states = [NSMutableDictionary dictionary];
        
        BOOL current = [states[name] boolValue];
        BOOL newVal = !current;
        states[name] = @(newVal);
        set(newVal);
        
        NSString *title = [NSString stringWithFormat:@"  %@: %@", name, newVal ? @"ON" : @"OFF"];
        [sender setTitle:title forState:UIControlStateNormal];
        sender.backgroundColor = newVal ? [UIColor colorWithRed:0 green:0.5 blue:0 alpha:0.3] : [UIColor colorWithRed:0.5 green:0 blue:0 alpha:0.3];
    }
}

- (void)sliderChanged:(UISlider *)slider {
    void(^onChange)(float) = objc_getAssociatedObject(slider, "onChange");
    if (onChange) onChange(slider.value);
}

- (void)saveConfig {
    [[FFConfig shared] save];
    
    // Visual feedback
    _title.text = @"Saved!";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self->_title.text = @"NAPO ESP RE";
    });
}

@end

// ============================================================
// FFMenu — singleton manager
// ============================================================

@implementation FFMenu {
    UIWindow *_window;
    FFMenuView *_menuView;
    BOOL _visible;
}

+ (instancetype)shared {
    static FFMenu *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (void)show {
    if (_visible) return;
    _visible = YES;
    
    if (!_window) {
        CGRect screen = [UIScreen mainScreen].bounds;
        _window = [[UIWindow alloc] initWithFrame:screen];
        _window.windowLevel = UIWindowLevelStatusBar + 200;
        _window.backgroundColor = [UIColor clearColor];
        
        // Tap gesture to toggle menu
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(hide)];
        tap.cancelsTouchesInView = NO;
        
        // Menu view (3-finger tap to show, but for now just always show)
        CGRect menuFrame = CGRectMake(screen.size.width * 0.1, screen.size.height * 0.2,
                                       screen.size.width * 0.8, screen.size.height * 0.6);
        _menuView = [[FFMenuView alloc] initWithFrame:menuFrame];
        [_window addSubview:_menuView];
    }
    
    _window.hidden = NO;
}

- (void)hide {
    _visible = NO;
    _window.hidden = YES;
}

- (void)toggle {
    if (_visible) [self hide];
    else [self show];
}

@end
