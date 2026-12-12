#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import "FFCheat.h"
#import "FFOverlay.h"
#import "FFConfig.h"
#import "FFMemory.h"
#import "FFGameReader.h"
#import "FFGame.h"

@interface FFMainVC : UIViewController
@end

@implementation FFMainVC {
    UILabel *_statusLabel;
    UILabel *_pidLabel;
    UILabel *_playerLabel;
    UISwitch *_espSw;
    UISwitch *_aimSw;
    UISwitch *_snapSw;
    UISwitch *_hpSw;
    UISwitch *_nameSw;
    UISlider *_fovSl;
    UISlider *_smoothSl;
    UISlider *_distSl;
    UILabel *_fovLb;
    UILabel *_smoothLb;
    UILabel *_distLb;
    UITextView *_logView;
    UIButton *_startBtn;
    UIButton *_stopBtn;
    UIButton *_scanBtn;
    NSMutableArray *_processList;
    NSTimer *_timer;
    CLLocationManager *_locMgr;   // background keep-alive (aim while in game)
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.12 alpha:1.0];
    [self buildUI];
    [self loadConfig];
    [self log:@"NAPO ESP RE v1.0" level:@"INFO"];
    [self log:@"External Memory Scanner ready" level:@"INFO"];
    
    // Wire GameReader logs to UI
    __weak typeof(self) weakSelf = self;
    [FFGameReader shared].logHandler = ^(NSString *msg) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf log:msg level:@"INFO"];
        });
    };
}

- (void)buildUI {
    CGFloat w = self.view.bounds.size.width;
    CGFloat y = 50;
    
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(15, y, w-30, 35)];
    title.text = @"NAPO ESP RE";
    title.textColor = [UIColor cyanColor];
    title.font = [UIFont boldSystemFontOfSize:26];
    [self.view addSubview:title];
    y += 40;
    
    UIView *sBar = [[UIView alloc] initWithFrame:CGRectMake(15, y, w-30, 30)];
    sBar.backgroundColor = [UIColor colorWithWhite:0.15 alpha:1];
    sBar.layer.cornerRadius = 6;
    [self.view addSubview:sBar];
    
    _statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(10, 0, w-140, 30)];
    _statusLabel.text = @"● IDLE";
    _statusLabel.textColor = [UIColor grayColor];
    _statusLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    [sBar addSubview:_statusLabel];
    
    _pidLabel = [[UILabel alloc] initWithFrame:CGRectMake(w-140, 0, 120, 30)];
    _pidLabel.text = @"PID: -";
    _pidLabel.textColor = [UIColor lightGrayColor];
    _pidLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    _pidLabel.textAlignment = NSTextAlignmentRight;
    [sBar addSubview:_pidLabel];
    y += 36;
    
    _playerLabel = [[UILabel alloc] initWithFrame:CGRectMake(15, y, w-30, 22)];
    _playerLabel.text = @"Players: 0";
    _playerLabel.textColor = [UIColor yellowColor];
    _playerLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    [self.view addSubview:_playerLabel];
    y += 28;
    
    // Toggles — dùng local pointers, không cần double pointer
    _espSw = [self addRow:@"ESP" atY:y]; y += 36;
    _aimSw = [self addRow:@"Aimbot" atY:y]; y += 36;
    _snapSw = [self addRow:@"Snapline" atY:y]; y += 36;
    _hpSw = [self addRow:@"Health Bar" atY:y]; y += 36;
    _nameSw = [self addRow:@"Player Name" atY:y]; y += 40;
    
    // Sliders
    y = [self addSlider:@"FOV" tag:1 min:5 max:60 val:15 atY:y];
    y = [self addSlider:@"Smooth" tag:2 min:1 max:10 val:3 atY:y];
    y = [self addSlider:@"Max Dist" tag:3 min:50 max:500 val:300 atY:y];
    y += 5;
    
    // Buttons
    CGFloat bw = (w - 40) / 2;
    _startBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _startBtn.frame = CGRectMake(15, y, bw, 45);
    [_startBtn setTitle:@"▶ START" forState:UIControlStateNormal];
    _startBtn.backgroundColor = [UIColor colorWithRed:0 green:0.6 blue:0.2 alpha:1];
    [_startBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _startBtn.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    _startBtn.layer.cornerRadius = 8;
    [_startBtn addTarget:self action:@selector(startScan) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_startBtn];
    
    _stopBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _stopBtn.frame = CGRectMake(25 + bw, y, bw, 45);
    [_stopBtn setTitle:@"■ STOP" forState:UIControlStateNormal];
    _stopBtn.backgroundColor = [UIColor colorWithRed:0.7 green:0 blue:0 alpha:1];
    [_stopBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _stopBtn.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    _stopBtn.layer.cornerRadius = 8;
    _stopBtn.enabled = NO;
    _stopBtn.alpha = 0.5;
    [_stopBtn addTarget:self action:@selector(stopScan) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_stopBtn];
    y += 55;
    
    // Log
    UILabel *lt = [[UILabel alloc] initWithFrame:CGRectMake(15, y, 150, 22)];
    lt.text = @"📋 LOGS";
    lt.textColor = [UIColor cyanColor];
    lt.font = [UIFont boldSystemFontOfSize:13];
    [self.view addSubview:lt];
    y += 26;
    
    CGFloat lh = self.view.bounds.size.height - y - 30;
    _logView = [[UITextView alloc] initWithFrame:CGRectMake(15, y, w-30, lh)];
    _logView.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1];
    _logView.textColor = [UIColor greenColor];
    _logView.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    _logView.editable = NO;
    _logView.layer.cornerRadius = 6;
    _logView.layer.borderWidth = 1;
    _logView.layer.borderColor = [UIColor colorWithWhite:0.3 alpha:1].CGColor;
    [self.view addSubview:_logView];
}

- (UISwitch *)addRow:(NSString *)name atY:(CGFloat)y {
    CGFloat w = self.view.bounds.size.width;
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(15, y, w-30, 32)];
    
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(10, 0, 200, 32)];
    lb.text = name;
    lb.textColor = [UIColor whiteColor];
    lb.font = [UIFont systemFontOfSize:14];
    [row addSubview:lb];
    
    UISwitch *sw = [[UISwitch alloc] init];
    sw.frame = CGRectMake(w-30-70, 1, 51, 31);
    sw.onTintColor = [UIColor colorWithRed:0 green:0.7 blue:0.3 alpha:1];
    [sw addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:sw];
    
    [self.view addSubview:row];
    return sw;
}

- (CGFloat)addSlider:(NSString *)name tag:(NSInteger)tag min:(float)mn max:(float)mx val:(float)val atY:(CGFloat)y {
    CGFloat w = self.view.bounds.size.width;
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(15, y, w-30, 40)];
    
    UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(10, 0, 80, 20)];
    lb.text = name;
    lb.textColor = [UIColor whiteColor];
    lb.font = [UIFont systemFontOfSize:12];
    [row addSubview:lb];
    
    UILabel *vl = [[UILabel alloc] initWithFrame:CGRectMake(w-80, 0, 55, 20)];
    vl.text = [NSString stringWithFormat:@"%.0f", val];
    vl.textColor = [UIColor cyanColor];
    vl.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    vl.textAlignment = NSTextAlignmentRight;
    vl.tag = tag + 100;
    [row addSubview:vl];
    
    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(10, 20, w-50, 20)];
    sl.minimumValue = mn;
    sl.maximumValue = mx;
    sl.value = val;
    sl.tag = tag;
    [sl addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:sl];
    
    [self.view addSubview:row];
    return y + 44;
}

// ============================================================
// ACTIONS
// ============================================================

- (void)sliderChanged:(UISlider *)sender {
    UILabel *vl = [self.view viewWithTag:(int)sender.tag + 100];
    if ([vl isKindOfClass:[UILabel class]]) {
        vl.text = [NSString stringWithFormat:@"%.0f", sender.value];
    }
    
    FFConfig *cfg = [FFConfig shared];
    if (sender.tag == 1) cfg.aimFov = sender.value;
    if (sender.tag == 2) cfg.aimSmooth = sender.value;
    if (sender.tag == 3) cfg.espMaxDistance = sender.value;
    [cfg save];
}

- (void)toggleChanged:(UISwitch *)sender {
    FFConfig *cfg = [FFConfig shared];
    if (sender == _espSw) cfg.espEnabled = sender.on;
    if (sender == _aimSw) cfg.aimEnabled = sender.on;
    if (sender == _snapSw) cfg.espSnapline = sender.on;
    if (sender == _hpSw) cfg.espHealth = sender.on;
    if (sender == _nameSw) cfg.espName = sender.on;
    [cfg save];
    [self log:[NSString stringWithFormat:@"%@ → %@", sender.on ? @"ON" : @"OFF",
        sender == _espSw ? @"ESP" : sender == _aimSw ? @"Aimbot" :
        sender == _snapSw ? @"Snapline" : sender == _hpSw ? @"Health" : @"Name"]
        level:@"CFG"];
}

- (void)scanProcesses {
    [self log:@"Scanning all processes..." level:@"INFO"];
    
    NSArray<NSDictionary *> *procs = [FFMemory listAllProcesses];
    if (procs.count == 0) {
        [self log:@"No processes found (check entitlements!)" level:@"ERR"];
        return;
    }
    
    [self log:[NSString stringWithFormat:@"Found %lu processes", (unsigned long)procs.count] level:@"OK"];
    
    // Sort by PID
    NSArray *sorted = [procs sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"pid"] compare:b[@"pid"]];
    }];
    
    // Show picker
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Select Process"
                                                                  message:[NSString stringWithFormat:@"%lu processes found", (unsigned long)sorted.count]
                                                           preferredStyle:UIAlertControllerStyleAlert];
    
    // Add first 15 processes as actions (alert has limit)
    NSInteger maxActions = MIN(15, (NSInteger)sorted.count);
    for (NSInteger i = 0; i < maxActions; i++) {
        NSDictionary *p = sorted[i];
        NSString *title = [NSString stringWithFormat:@"[%d] %@", [p[@"pid"] intValue], p[@"name"]];
        UIAlertAction *action = [UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self selectProcess:[p[@"pid"] intValue]];
        }];
        [alert addAction:action];
    }
    
    // Add "Find Free Fire" option
    [alert addAction:[UIAlertAction actionWithTitle:@"🎯 Auto-Find Free Fire" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self startScan];
    }]];
    
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)selectProcess:(pid_t)pid {
    [self log:[NSString stringWithFormat:@"Selected PID: %d", pid] level:@"INFO"];

    if (![[FFMemory shared] attachToPID:pid]) {
        [self log:[NSString stringWithFormat:@"Failed to attach to PID %d (check entitlements!)", pid] level:@"ERR"];
        return;
    }

    [self log:[NSString stringWithFormat:@"Attached to PID %d", pid] level:@"OK"];
    _pidLabel.text = [NSString stringWithFormat:@"PID: %d", pid];

    // Start cheat
    [[FFCheat shared] start];

    // Background keep-alive (same as startScan — aim must survive app switch)
    if (!_locMgr) {
        _locMgr = [CLLocationManager new];
        [_locMgr requestWhenInUseAuthorization];
        [_locMgr startUpdatingLocation];
        [self log:@"Location keep-alive ON (aim works in background)" level:@"OK"];
    }

    if (!_timer) {
        _timer = [NSTimer scheduledTimerWithTimeInterval:0.05 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    }

    [self log:@"Scanner running!" level:@"OK"];
}

- (void)startScan {
    [self log:@"Finding Free Fire..." level:@"INFO"];
    
    pid_t pid = [FFMemory findFreeFirePID];
    if (pid < 0) {
        [self log:@"FF not found! Open game first." level:@"ERR"];
        _statusLabel.text = @"● NO FF";
        _statusLabel.textColor = [UIColor redColor];
        return;
    }
    
    [self log:[NSString stringWithFormat:@"Found PID %d", pid] level:@"OK"];
    
    if (![[FFMemory shared] attachToPID:pid]) {
        [self log:@"Attach failed (need entitlement)" level:@"ERR"];
        _statusLabel.text = @"● FAILED";
        _statusLabel.textColor = [UIColor redColor];
        return;
    }
    
    [self log:@"Attached!" level:@"OK"];
    _pidLabel.text = [NSString stringWithFormat:@"PID: %d", pid];

    [[FFCheat shared] start];

    // Background keep-alive: iOS suspends backgrounded apps (timers die).
    // Continuous location updates keep NAPOESP alive so the aimbot keeps
    // writing while the user is inside Free Fire. (Info.plist:
    // UIBackgroundModes=location + usage description.)
    if (!_locMgr) {
        _locMgr = [CLLocationManager new];
        [_locMgr requestWhenInUseAuthorization];
        [_locMgr startUpdatingLocation];
        [self log:@"Location keep-alive ON (aim works in background)" level:@"OK"];
    }

    _statusLabel.text = @"● SCANNING";
    _statusLabel.textColor = [UIColor greenColor];
    _startBtn.enabled = NO; _startBtn.alpha = 0.5;
    _stopBtn.enabled = YES; _stopBtn.alpha = 1.0;
    
    if (_timer) { [_timer invalidate]; _timer = nil; }  // no double-timer leak
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [self log:@"Scanner running!" level:@"OK"];
}

- (void)stopScan {
    [[FFCheat shared] stop];
    [[FFMemory shared] detach];
    [_locMgr stopUpdatingLocation];
    [_timer invalidate]; _timer = nil;
    
    _statusLabel.text = @"● STOPPED";
    _statusLabel.textColor = [UIColor grayColor];
    _pidLabel.text = @"PID: -";
    _playerLabel.text = @"Players: 0";
    _startBtn.enabled = YES; _startBtn.alpha = 1.0;
    _stopBtn.enabled = NO; _stopBtn.alpha = 0.5;
    [self log:@"Stopped" level:@"INFO"];
}

- (void)tick {
    // Heavy memory scanning MUST NOT run on main thread (10s watchdog).
    // Single-flight: drop the tick if the previous scan is still running
    // (prevents queue buildup + log spam after Stop).
    static dispatch_queue_t scanQueue;
    static dispatch_once_t onceToken;
    static _Atomic(BOOL) busy = NO;
    dispatch_once(&onceToken, ^{
        scanQueue = dispatch_queue_create("com.napo.esp.scan", DISPATCH_QUEUE_SERIAL);
    });
    if (busy) return;
    busy = YES;
    dispatch_async(scanQueue, ^{
        FFGameReader *reader = [FFGameReader shared];
        NSArray *players = [reader updatePlayers];
        NSUInteger count = players.count;
        dispatch_async(dispatch_get_main_queue(), ^{
            // Publish to FFGame so FFCheat tick/aim see the same array (6r)
            [FFGame shared].players = players;
            self->_playerLabel.text = [NSString stringWithFormat:@"Players: %lu", (unsigned long)count];
            // Draw (or clear when ESP is off — don't leave stale boxes)
            [[FFOverlay shared] drawPlayers:
                [FFConfig shared].espEnabled ? players : @[]];
        });
        busy = NO;
    });
}

// ============================================================
// LOG
// ============================================================

- (void)log:(NSString *)msg level:(NSString *)level {
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] [%@] %@\n", [fmt stringFromDate:[NSDate date]], level, msg];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_logView.text = [self->_logView.text stringByAppendingString:line];
        if (self->_logView.text.length > 0) {
            NSRange r = NSMakeRange(self->_logView.text.length - 1, 1);
            [self->_logView scrollRangeToVisible:r];
        }
    });
    NSLog(@"[NAPO] [%@] %@", level, msg);
}

- (void)loadConfig {
    FFConfig *cfg = [FFConfig shared];
    [cfg load];
    _espSw.on = cfg.espEnabled;
    _aimSw.on = cfg.aimEnabled;
    _snapSw.on = cfg.espSnapline;
    _hpSw.on = cfg.espHealth;
    _nameSw.on = cfg.espName;
}

@end

// ============================================================
// APP DELEGATE
// ============================================================

@interface FFAppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation FFAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[FFMainVC alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([FFAppDelegate class]));
    }
}
