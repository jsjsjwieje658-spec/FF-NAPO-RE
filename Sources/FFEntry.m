#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FFCheat.h"
#import "FFOverlay.h"
#import "FFConfig.h"
#import "FFMemory.h"

// ============================================================
// NAPO-ESP-RE — External Memory Scanner (full app)
// Giống NAPO-ESP-FF.Tipa: app riêng, đọc RAM FF từ ngoài
// ============================================================

// ============================================================
// LOG VIEW CELL
// ============================================================

@interface FFLogCell : UITableViewCell
- (void)addLog:(NSString *)msg level:(NSString *)level;
@end

@implementation FFLogCell

- (void)addLog:(NSString *)msg level:(NSString *)level {
    // Not used - we use text view directly
}

@end

// ============================================================
// MAIN VIEW CONTROLLER
// ============================================================

@interface FFMainVC : UIViewController <UITextViewDelegate>

@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *pidLabel;
@property (nonatomic, strong) UILabel *playerCountLabel;
@property (nonatomic, strong) UISwitch *espSwitch;
@property (nonatomic, strong) UISwitch *aimSwitch;
@property (nonatomic, strong) UISwitch *snaplineSwitch;
@property (nonatomic, strong) UISwitch *healthSwitch;
@property (nonatomic, strong) UISwitch *nameSwitch;
@property (nonatomic, strong) UISlider *fovSlider;
@property (nonatomic, strong) UISlider *smoothSlider;
@property (nonatomic, strong) UISlider *distanceSlider;
@property (nonatomic, strong) UILabel *fovLabel;
@property (nonatomic, strong) UILabel *smoothLabel;
@property (nonatomic, strong) UILabel *distanceLabel;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIButton *startBtn;
@property (nonatomic, strong) UIButton *stopBtn;
@property (nonatomic, strong) UIButton *clearLogBtn;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) NSTimer *updateTimer;
@property (nonatomic, strong) NSTimer *logTimer;

@end

@implementation FFMainVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.12 alpha:1.0];
    
    [self buildUI];
    [self loadConfig];
    
    // Log initial
    [self log:@"NAPO ESP RE v1.0" level:@"INFO"];
    [self log:@"External Memory Scanner" level:@"INFO"];
    [self log:@"Tap START to begin scanning" level:@"INFO"];
}

- (void)dealloc {
    [_updateTimer invalidate];
    [_logTimer invalidate];
}

// ============================================================
// BUILD UI
// ============================================================

- (void)buildUI {
    CGFloat w = self.view.bounds.size.width;
    CGFloat y = 50;
    
    // Title
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(15, y, w-30, 35)];
    title.text = @"NAPO ESP RE";
    title.textColor = [UIColor cyanColor];
    title.font = [UIFont boldSystemFontOfSize:26];
    [self.view addSubview:title];
    y += 40;
    
    // Status bar
    UIView *statusBar = [[UIView alloc] initWithFrame:CGRectMake(15, y, w-30, 30)];
    statusBar.backgroundColor = [UIColor colorWithWhite:0.15 alpha:1];
    statusBar.layer.cornerRadius = 6;
    [self.view addSubview:statusBar];
    
    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(10, 0, w-50, 30)];
    self.statusLabel.text = @"● IDLE";
    self.statusLabel.textColor = [UIColor grayColor];
    self.statusLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    [statusBar addSubview:self.statusLabel];
    
    self.pidLabel = [[UILabel alloc] initWithFrame:CGRectMake(w-140, 0, 120, 30)];
    self.pidLabel.text = @"PID: -";
    self.pidLabel.textColor = [UIColor lightGrayColor];
    self.pidLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.pidLabel.textAlignment = NSTextAlignmentRight;
    [statusBar addSubview:self.pidLabel];
    y += 38;
    
    // Player count
    self.playerCountLabel = [[UILabel alloc] initWithFrame:CGRectMake(15, y, w-30, 22)];
    self.playerCountLabel.text = @"Players: 0 | HP: - | Distance: -";
    self.playerCountLabel.textColor = [UIColor yellowColor];
    self.playerCountLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    [self.view addSubview:self.playerCountLabel];
    y += 28;
    
    // Toggle buttons
    y = [self addToggle:@"ESP" switch:&_espSwitch atY:y];
    y = [self addToggle:@"Aimbot" switch:&_aimSwitch atY:y];
    y = [self addToggle:@"Snapline" switch:&_snaplineSwitch atY:y];
    y = [self addToggle:@"Health Bar" switch:&_healthSwitch atY:y];
    y = [self addToggle:@"Player Name" switch:&_nameSwitch atY:y];
    y += 5;
    
    // Sliders
    y = [self addSlider:@"FOV" slider:&_fovSlider label:&_fovLabel min:5 max:60 value:15 atY:y];
    y = [self addSlider:@"Smooth" slider:&_smoothSlider label:&_smoothLabel min:1 max:10 value:3 atY:y];
    y = [self addSlider:@"Max Dist" slider:&_distanceSlider label:&_distanceLabel min:50 max:500 value:300 atY:y];
    y += 5;
    
    // Buttons
    CGFloat btnW = (w - 40) / 2;
    
    self.startBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.startBtn.frame = CGRectMake(15, y, btnW, 45);
    [self.startBtn setTitle:@"▶ START" forState:UIControlStateNormal];
    self.startBtn.backgroundColor = [UIColor colorWithRed:0 green:0.6 blue:0.2 alpha:1];
    [self.startBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.startBtn.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    self.startBtn.layer.cornerRadius = 8;
    [self.startBtn addTarget:self action:@selector(startScanner) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.startBtn];
    
    self.stopBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.stopBtn.frame = CGRectMake(25 + btnW, y, btnW, 45);
    [self.stopBtn setTitle:@"■ STOP" forState:UIControlStateNormal];
    self.stopBtn.backgroundColor = [UIColor colorWithRed:0.7 green:0 blue:0 alpha:1];
    [self.stopBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.stopBtn.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    self.stopBtn.layer.cornerRadius = 8;
    self.stopBtn.enabled = NO;
    self.stopBtn.alpha = 0.5;
    [self.stopBtn addTarget:self action:@selector(stopScanner) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.stopBtn];
    y += 55;
    
    // Log section
    UILabel *logTitle = [[UILabel alloc] initWithFrame:CGRectMake(15, y, 150, 22)];
    logTitle.text = @"📋 LOGS";
    logTitle.textColor = [UIColor cyanColor];
    logTitle.font = [UIFont boldSystemFontOfSize:13];
    [self.view addSubview:logTitle];
    
    self.clearLogBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.clearLogBtn.frame = CGRectMake(w-70, y, 55, 22);
    [self.clearLogBtn setTitle:@"Clear" forState:UIControlStateNormal];
    self.clearLogBtn.titleLabel.font = [UIFont systemFontOfSize:11];
    [self.clearLogBtn addTarget:self action:@selector(clearLog) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.clearLogBtn];
    y += 26;
    
    // Log view
    CGFloat logH = self.view.bounds.size.height - y - 30;
    self.logView = [[UITextView alloc] initWithFrame:CGRectMake(15, y, w-30, logH)];
    self.logView.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1];
    self.logView.textColor = [UIColor greenColor];
    self.logView.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.logView.editable = NO;
    self.logView.layer.cornerRadius = 6;
    self.logView.layer.borderWidth = 1;
    self.logView.layer.borderColor = [UIColor colorWithWhite:0.3 alpha:1].CGColor;
    [self.view addSubview:self.logView];
}

- (CGFloat)addToggle:(NSString *)name switch:(UISwitch **)swPtr atY:(CGFloat)y {
    CGFloat w = self.view.bounds.size.width;
    
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(15, y, w-30, 32)];
    
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(10, 0, 200, 32)];
    label.text = name;
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:14];
    [row addSubview:label];
    
    UISwitch *sw = [[UISwitch alloc] init];
    sw.frame = CGRectMake(w-30-70, 1, 51, 31);
    sw.onTintColor = [UIColor colorWithRed:0 green:0.7 blue:0.3 alpha:1];
    [row addSubview:sw];
    *swPtr = sw;
    
    [self.view addSubview:row];
    return y + 36;
}

- (CGFloat)addSlider:(NSString *)name slider:(UISlider **)slPtr label:(UILabel **)lbPtr min:(float)min max:(float)max value:(float)val atY:(CGFloat)y {
    CGFloat w = self.view.bounds.size.width;
    
    UIView *row = [[UIView alloc] initWithFrame:CGRectMake(15, y, w-30, 40)];
    
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(10, 0, 80, 20)];
    label.text = name;
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:12];
    [row addSubview:label];
    
    UILabel *valLabel = [[UILabel alloc] initWithFrame:CGRectMake(w-80, 0, 55, 20)];
    valLabel.text = [NSString stringWithFormat:@"%.0f", val];
    valLabel.textColor = [UIColor cyanColor];
    valLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    valLabel.textAlignment = NSTextAlignmentRight;
    [row addSubview:valLabel];
    *lbPtr = valLabel;
    
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(10, 20, w-50, 20)];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = val;
    slider.onTintColor = [UIColor cyanColor];
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:slider];
    *slPtr = slider;
    
    [self.view addSubview:row];
    return y + 44;
}

// ============================================================
// ACTIONS
// ============================================================

- (void)sliderChanged:(UISlider *)sender {
    // Update labels
    if (sender == self.fovSlider) self.fovLabel.text = [NSString stringWithFormat:@"%.0f", sender.value];
    if (sender == self.smoothSlider) self.smoothLabel.text = [NSString stringWithFormat:@"%.0f", sender.value];
    if (sender == self.distanceSlider) self.distanceLabel.text = [NSString stringWithFormat:@"%.0f", sender.value];
    
    // Update config
    FFConfig *cfg = [FFConfig shared];
    cfg.aimFov = self.fovSlider.value;
    cfg.aimSmooth = self.smoothSlider.value;
    cfg.espMaxDistance = self.distanceSlider.value;
    [cfg save];
}

- (void)startScanner {
    [self log:@"Starting scanner..." level:@"INFO"];
    
    // Find FF process
    pid_t pid = [FFMemory findFreeFirePID];
    if (pid < 0) {
        [self log:@"Free Fire not found! Open the game first." level:@"ERROR"];
        self.statusLabel.text = @"● NO FF PROCESS";
        self.statusLabel.textColor = [UIColor redColor];
        return;
    }
    
    [self log:[NSString stringWithFormat:@"Found FF: PID %d", pid] level:@"OK"];
    
    // Attach
    FFMemory *mem = [FFMemory shared];
    if (![mem attachToPID:pid]) {
        [self log:@"Attach failed! Need entitlement/jailbreak." level:@"ERROR"];
        self.statusLabel.text = @"● ATTACH FAILED";
        self.statusLabel.textColor = [UIColor redColor];
        return;
    }
    
    [self log:@"Attached to process" level:@"OK"];
    self.pidLabel.text = [NSString stringWithFormat:@"PID: %d", pid];
    
    // Start cheat engine
    [[FFCheat shared] start];
    
    // Update UI
    self.statusLabel.text = @"● SCANNING";
    self.statusLabel.textColor = [UIColor greenColor];
    self.startBtn.enabled = NO;
    self.startBtn.alpha = 0.5;
    self.stopBtn.enabled = YES;
    self.stopBtn.alpha = 1.0;
    
    [self log:@"Scanner started!" level:@"OK"];
    [self log:@"Switch to Free Fire to see ESP" level:@"INFO"];
    
    // Start update timer
    self.updateTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
        target:self selector:@selector(updateStatus) userInfo:nil repeats:YES];
}

- (void)stopScanner {
    [self log:@"Stopping scanner..." level:@"INFO"];
    
    [[FFCheat shared] stop];
    [[FFMemory shared] detach];
    
    [self.updateTimer invalidate];
    self.updateTimer = nil;
    
    // Update UI
    self.statusLabel.text = @"● STOPPED";
    self.statusLabel.textColor = [UIColor grayColor];
    self.pidLabel.text = @"PID: -";
    self.playerCountLabel.text = @"Players: 0 | HP: - | Distance: -";
    self.startBtn.enabled = YES;
    self.startBtn.alpha = 1.0;
    self.stopBtn.enabled = NO;
    self.stopBtn.alpha = 0.5;
    
    [self log:@"Scanner stopped" level:@"INFO"];
}

- (void)updateStatus {
    FFGameReader *reader = [FFGameReader shared];
    NSArray *players = [reader updatePlayers];
    
    self.playerCountLabel.text = [NSString stringWithFormat:@"Players: %lu", (unsigned long)players.count];
    
    if (players.count > 0) {
        FFPlayer *first = players[0];
        self.playerCountLabel.text = [NSString stringWithFormat:
            @"Players: %lu | HP: %d | Dist: %.0fm",
            (unsigned long)players.count, first.hp, first.distance];
    }
}

// ============================================================
// LOGGING
// ============================================================

- (void)log:(NSString *)msg level:(NSString *)level {
    NSDateFormatter *fmt = [NSDateFormatter new];
    fmt.dateFormat = @"HH:mm:ss";
    NSString *ts = [fmt stringFromDate:[NSDate date]];
    
    NSString *line = [NSString stringWithFormat:@"[%@] [%@] %@\n", ts, level, msg];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        self.logView.text = [self.logView.text stringByAppendingString:line];
        // Auto-scroll to bottom
        if (self.logView.text.length > 0) {
            NSRange range = NSMakeRange(self.logView.text.length - 1, 1);
            [self.logView scrollRangeToVisible:range];
        }
    });
    
    NSLog(@"[NAPO] [%@] %@", level, msg);
}

- (void)clearLog {
    self.logView.text = @"";
    [self log:@"Log cleared" level:@"INFO"];
}

// ============================================================
// CONFIG LOAD/SAVE
// ============================================================

- (void)loadConfig {
    FFConfig *cfg = [FFConfig shared];
    [cfg load];
    
    self.espSwitch.on = cfg.espEnabled;
    self.aimSwitch.on = cfg.aimEnabled;
    self.snaplineSwitch.on = cfg.espSnapline;
    self.healthSwitch.on = cfg.espHealth;
    self.nameSwitch.on = cfg.espName;
    
    self.fovSlider.value = cfg.aimFov;
    self.smoothSlider.value = cfg.aimSmooth;
    self.distanceSlider.value = cfg.espMaxDistance;
    
    self.fovLabel.text = [NSString stringWithFormat:@"%.0f", cfg.aimFov];
    self.smoothLabel.text = [NSString stringWithFormat:@"%.0f", cfg.aimSmooth];
    self.distanceLabel.text = [NSString stringWithFormat:@"%.0f", cfg.espMaxDistance];
    
    // Add switch listeners
    [self.espSwitch addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    [self.aimSwitch addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    [self.snaplineSwitch addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    [self.healthSwitch addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    [self.nameSwitch addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
}

- (void)toggleChanged:(UISwitch *)sender {
    FFConfig *cfg = [FFConfig shared];
    
    if (sender == self.espSwitch) cfg.espEnabled = sender.on;
    if (sender == self.aimSwitch) cfg.aimEnabled = sender.on;
    if (sender == self.snaplineSwitch) cfg.espSnapline = sender.on;
    if (sender == self.healthSwitch) cfg.espHealth = sender.on;
    if (sender == self.nameSwitch) cfg.espName = sender.on;
    
    [cfg save];
    [self log:[NSString stringWithFormat:@"%@: %@", sender.isOn ? @"ON" : @"OFF",
        sender == self.espSwitch ? @"ESP" :
        sender == self.aimSwitch ? @"Aimbot" :
        sender == self.snaplineSwitch ? @"Snapline" :
        sender == self.healthSwitch ? @"Health" : @"Name"]
        level:@"CONFIG"];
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

// ============================================================
// MAIN
// ============================================================

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([FFAppDelegate class]));
    }
}
