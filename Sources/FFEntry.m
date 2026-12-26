#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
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
    UISwitch *_speedSw;   // #289 MISC — in the REAL menu (FFMenu was never presented)
    UISwitch *_fireSw;
    UISwitch *_medSw;
    UISwitch *_revSw;
    UISwitch *_nrSw;
    UISwitch *_fallSw;    // #293
    UISwitch *_silentSw;  // #293
    UISwitch *_underSw;   // #293
    UISwitch *_pullSw;    // #293
    UIScrollView *_scroll;
    UISlider *_fovSl;
    UISlider *_smoothSl;
    UISlider *_distSl;
    UILabel *_fovLb;
    UILabel *_smoothLb;
    UILabel *_distLb;
    UITextView *_logView;
    NSMutableArray *_logBuf;    // #99 coalesced log lines
    BOOL _flushPending;          // #99 max one flush scheduled
    UIButton *_startBtn;
    UIButton *_stopBtn;
    UIButton *_scanBtn;
    UIButton *_copyBtn;
    NSMutableArray *_processList;
    NSTimer *_timer;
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
    // #289 — scrollable content: the MISC section pushed the log view off
    // small screens. Everything lands in _scroll (contentSize set at the
    // end of buildUI); self.view.bounds still drives layout widths.
    _scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    _scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_scroll];
    CGFloat y = 50;
    
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(15, y, w-30, 35)];
    title.text = @"NAPO ESP RE";
    title.textColor = [UIColor cyanColor];
    title.font = [UIFont boldSystemFontOfSize:26];
    [_scroll addSubview:title];
    y += 40;
    
    UIView *sBar = [[UIView alloc] initWithFrame:CGRectMake(15, y, w-30, 30)];
    sBar.backgroundColor = [UIColor colorWithWhite:0.15 alpha:1];
    sBar.layer.cornerRadius = 6;
    [_scroll addSubview:sBar];
    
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
    [_scroll addSubview:_playerLabel];
    y += 28;
    
    // Toggles — dùng local pointers, không cần double pointer
    _espSw = [self addRow:@"ESP" atY:y]; y += 36;
    _aimSw = [self addRow:@"Aimbot" atY:y]; y += 36;
    _snapSw = [self addRow:@"Snapline" atY:y]; y += 36;
    _hpSw = [self addRow:@"Health Bar" atY:y]; y += 36;
    _nameSw = [self addRow:@"Player Name" atY:y]; y += 40;

    // #289 — MISC section in the REAL menu. FFMenu.mm carried these rows
    // since #288 but nothing ever presented FFMenu ("không thấy Misc để
    // bật/tắt"); FFConfig already persists every field below.
    FFConfig *cfgUI = [FFConfig shared];   // re-seeded from disk in loadConfig
    UILabel *miscHdr = [[UILabel alloc] initWithFrame:CGRectMake(15, y, w-30, 22)];
    miscHdr.text = @"—— MISC ——";
    miscHdr.textColor = [UIColor cyanColor];
    miscHdr.font = [UIFont boldSystemFontOfSize:13];
    [_scroll addSubview:miscHdr];
    y += 24;
    _speedSw = [self addRow:@"Speed Hack" atY:y]; y += 36;
    y = [self addSlider:@"Speed x" tag:4 min:1.0 max:4.0 val:cfgUI.speedMultiplier atY:y];
    _fireSw = [self addRow:@"Fast Fire" atY:y]; y += 36;
    _medSw = [self addRow:@"Fast Medkit" atY:y]; y += 36;
    _revSw = [self addRow:@"Fast Revive" atY:y]; y += 36;
    _nrSw = [self addRow:@"No Recoil" atY:y]; y += 36;
    _fallSw = [self addRow:@"Fast Parachute" atY:y]; y += 36;   // #293
    _silentSw = [self addRow:@"Silent Aim" atY:y]; y += 36;     // #293
    _underSw = [self addRow:@"Underground" atY:y]; y += 36;     // #293
    _pullSw = [self addRow:@"Pull Enemy" atY:y]; y += 40;       // #293
    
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
    [_scroll addSubview:_startBtn];
    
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
    [_scroll addSubview:_stopBtn];
    y += 55;
    
    // Log
    UILabel *lt = [[UILabel alloc] initWithFrame:CGRectMake(15, y, 150, 22)];
    lt.text = @"📋 LOGS";
    lt.textColor = [UIColor cyanColor];
    lt.font = [UIFont boldSystemFontOfSize:13];
    [_scroll addSubview:lt];

    // COPY ALL — dumps the entire log to the clipboard in one tap
    _copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    _copyBtn.frame = CGRectMake(w - 110, y - 4, 95, 30);
    [_copyBtn setTitle:@"📋 COPY ALL" forState:UIControlStateNormal];
    _copyBtn.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1];
    [_copyBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _copyBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    _copyBtn.layer.cornerRadius = 6;
    [_copyBtn addTarget:self action:@selector(copyLog) forControlEvents:UIControlEventTouchUpInside];
    [_scroll addSubview:_copyBtn];
    y += 26;
    
    CGFloat lh = 220;   // #289 fixed log height inside the scroll
    _logView = [[UITextView alloc] initWithFrame:CGRectMake(15, y, w-30, lh)];
    _logView.backgroundColor = [UIColor colorWithWhite:0.05 alpha:1];
    _logView.textColor = [UIColor greenColor];
    _logView.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
    _logView.editable = NO;
    _logView.layer.cornerRadius = 6;
    _logView.layer.borderWidth = 1;
    _logView.layer.borderColor = [UIColor colorWithWhite:0.3 alpha:1].CGColor;
    [_scroll addSubview:_logView];
    _scroll.contentSize = CGSizeMake(w, y + lh + 36);   // #289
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
    
    [_scroll addSubview:row];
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
    vl.text = [NSString stringWithFormat:tag == 4 ? @"%.1f" : @"%.0f", val];   // #289 Speed x decimals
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
    
    [_scroll addSubview:row];
    return y + 44;
}

// ============================================================
// ACTIONS
// ============================================================

- (void)sliderChanged:(UISlider *)sender {
    UILabel *vl = [_scroll viewWithTag:(int)sender.tag + 100];
    if ([vl isKindOfClass:[UILabel class]]) {
        vl.text = [NSString stringWithFormat:@"%.0f", sender.value];
    }
    
    FFConfig *cfg = [FFConfig shared];
    if (sender.tag == 1) cfg.aimFov = sender.value;
    if (sender.tag == 2) cfg.aimSmooth = sender.value;
    if (sender.tag == 3) cfg.espMaxDistance = sender.value;
    if (sender.tag == 4) { cfg.speedMultiplier = sender.value; vl.text = [NSString stringWithFormat:@"%.1f", sender.value]; }   // #289
    [cfg save];
}

- (void)toggleChanged:(UISwitch *)sender {
    FFConfig *cfg = [FFConfig shared];
    if (sender == _espSw) {
        cfg.espEnabled = sender.on;
        // ESP ON must guarantee the overlay window exists (Start also
        // shows it via FFCheat, but toggling ESP alone used to leave
        // the window uncreated → nothing ever drew).
        if (sender.on) [[FFOverlay shared] show];
    }
    if (sender == _aimSw) cfg.aimEnabled = sender.on;   // #99 no location ask
    if (sender == _snapSw) cfg.espSnapline = sender.on;
    if (sender == _hpSw) cfg.espHealth = sender.on;
    if (sender == _nameSw) cfg.espName = sender.on;
    if (sender == _speedSw) cfg.speedHack = sender.on;    // #289
    if (sender == _fireSw) cfg.fastFire = sender.on;
    if (sender == _medSw) cfg.fastMedkit = sender.on;
    if (sender == _revSw) cfg.fastRevive = sender.on;
    if (sender == _nrSw) cfg.noRecoil = sender.on;
    if (sender == _fallSw) cfg.fastFall = sender.on;         // #293
    if (sender == _silentSw) cfg.aimSilent = sender.on;      // #293
    if (sender == _underSw) cfg.underground = sender.on;     // #293
    if (sender == _pullSw) cfg.pullEnemy = sender.on;        // #293
    [cfg save];
    [self log:[NSString stringWithFormat:@"%@ → %@", sender.on ? @"ON" : @"OFF",
        sender == _espSw ? @"ESP" : sender == _aimSw ? @"Aimbot" :
        sender == _snapSw ? @"Snapline" : sender == _hpSw ? @"Health" :
        sender == _nameSw ? @"Name" : sender == _speedSw ? @"Speed" :
        sender == _fireSw ? @"FastFire" : sender == _medSw ? @"FastMedkit" :
        sender == _revSw ? @"FastRevive" : @"NoRecoil"]   // #289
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

    _statusLabel.text = @"● SCANNING";
    _statusLabel.textColor = [UIColor greenColor];
    _startBtn.enabled = NO; _startBtn.alpha = 0.5;
    _stopBtn.enabled = YES; _stopBtn.alpha = 1.0;
    
    if (_timer) { [_timer invalidate]; _timer = nil; }  // no double-timer leak
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.05 target:self selector:@selector(tick) userInfo:nil repeats:YES];   // #282: cadence decided inside tick
    [self log:@"Scanner running!" level:@"OK"];
}

- (void)stopScan {
    [[FFCheat shared] stop];
    [[FFMemory shared] detach];
    // #99: no location keep-alive exists anymore — background aim runs
    // on the silent-audio keep-alive only (no permission dialog ever).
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
    // #282 — MATCH-ENTRY BURST + ADAPTIVE CADENCE ("tang toc kha nang
    // quet … de khi vao tran la san sang luon khong phai doi quet dich").
    // The scan used to ride whatever timer was created last (startScan
    // built a 0.5 s one = 2 Hz — a full second of blind boxes at every
    // match start). The timer now always fires 20x/s and the SCAN itself
    // is gated here: full rate (0.05 s) for 4 s after the roster appears
    // or jumps (match just populated / players streamed in), then 0.25 s
    // steady — twice the old steady rate and 10x at match entry, with the
    // single-flight guard keeping the cost bounded.
    static CFAbsoluteTime sNextScan282 = 0;
    static NSUInteger sLastCount282 = 0;
    static CFAbsoluteTime sBurstUntil282 = 0;
    CFAbsoluteTime tNow282 = CFAbsoluteTimeGetCurrent();
    NSUInteger pub282 = [FFGame shared].players.count;
    if (pub282 != sLastCount282) {
        if (pub282 > 0 && sLastCount282 == 0) sBurstUntil282 = tNow282 + 4.0;
        if (pub282 > sLastCount282 + 3) sBurstUntil282 = tNow282 + 4.0;
        sLastCount282 = pub282;
    }
    if (tNow282 < sNextScan282 && tNow282 >= sBurstUntil282) return;
    sNextScan282 = tNow282 + (tNow282 < sBurstUntil282 ? 0.05 : 0.25);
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

- (void)copyLog {
    NSString *txt = self->_logView.text ?: @"";
    if (txt.length == 0) {
        [self log:@"Log is empty" level:@"INFO"];
        return;
    }
    [UIPasteboard generalPasteboard].string = txt;
    [self log:[NSString stringWithFormat:@"Copied %lu chars of log to clipboard",
               (unsigned long)txt.length] level:@"OK"];
}

// #99 log smoothing: per-line UITextView append+scroll on the main queue
// was the "log causes lag" source. Lines are buffered and flushed at <=4 Hz
// in ONE text replace; the view is trimmed to the last ~60 KB so long
// sessions never grow unbounded.
- (void)flushLogBuf {
    NSArray *buf;
    @synchronized (self->_logBuf) {
        self->_flushPending = NO;
        if (self->_logBuf.count == 0) return;
        buf = [self->_logBuf copy];
        [self->_logBuf removeAllObjects];
    }
    NSString *joined = [buf componentsJoinedByString:@""];
    NSString *text = [(self->_logView.text ?: @"") stringByAppendingString:joined];
    if (text.length > 60000) {
        text = [text substringFromIndex:text.length - 60000];
        NSRange nl = [text rangeOfString:@"\n"];
        if (nl.location != NSNotFound) text = [text substringFromIndex:nl.location + 1];
    }
    self->_logView.text = text;
    if (text.length > 0)
        [self->_logView scrollRangeToVisible:NSMakeRange(text.length - 1, 1)];
}

- (void)log:(NSString *)msg level:(NSString *)level {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [NSDateFormatter new];
        fmt.dateFormat = @"HH:mm:ss";
    });
    NSString *line = [NSString stringWithFormat:@"[%@] [%@] %@\n",
                      [fmt stringFromDate:[NSDate date]], level, msg];
    NSLog(@"[NAPO] [%@] %@", level, msg);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_logBuf) self->_logBuf = [NSMutableArray array];
        @synchronized (self->_logBuf) {
            [self->_logBuf addObject:line];
            if (!self->_flushPending) {
                self->_flushPending = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.25 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [self flushLogBuf];
                });
            }
        }
    });
}

- (void)loadConfig {
    FFConfig *cfg = [FFConfig shared];
    [cfg load];
    _espSw.on = cfg.espEnabled;
    _aimSw.on = cfg.aimEnabled;
    _snapSw.on = cfg.espSnapline;
    _hpSw.on = cfg.espHealth;
    _nameSw.on = cfg.espName;
    // #289 — MISC states + slider positions seeded from the LIVE config
    // (buildUI ran before load, so its built-in defaults are stale here).
    _speedSw.on = cfg.speedHack;
    _fireSw.on = cfg.fastFire;
    _medSw.on = cfg.fastMedkit;
    _revSw.on = cfg.fastRevive;
    _nrSw.on = cfg.noRecoil;
    _fallSw.on = cfg.fastFall;       // #293
    _silentSw.on = cfg.aimSilent;    // #293
    _underSw.on = cfg.underground;   // #293
    _pullSw.on = cfg.pullEnemy;      // #293
    {
        struct { NSInteger tag; float v; BOOL dec; } rows289[] = {
            {1, cfg.aimFov, NO}, {2, cfg.aimSmooth, NO},
            {3, cfg.espMaxDistance, NO}, {4, cfg.speedMultiplier, YES},
        };
        for (int i = 0; i < 4; i++) {
            UISlider *sl = (UISlider *)[_scroll viewWithTag:(int)rows289[i].tag];
            if ([sl isKindOfClass:[UISlider class]]) sl.value = rows289[i].v;
            UILabel *lb = (UILabel *)[_scroll viewWithTag:(int)rows289[i].tag + 100];
            if ([lb isKindOfClass:[UILabel class]])
                lb.text = [NSString stringWithFormat:rows289[i].dec ? @"%.1f" : @"%.0f", rows289[i].v];
        }
    }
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
