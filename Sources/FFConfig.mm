#import "FFConfig.h"

#define CONFIG_PATH @"/var/mobile/Library/Preferences/com.napo.esp.re.plist"

@implementation FFConfig

+ (instancetype)shared {
    static FFConfig *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ 
        inst = [self new];
        [inst load];
    });
    return inst;
}

- (instancetype)init {
    if (self = [super init]) {
        [self resetDefaults];
    }
    return self;
}

- (void)resetDefaults {
    // ESP defaults
    _espEnabled = YES;
    _espBoxes = YES;
    _espHealth = YES;
    _espName = YES;
    _espDistance = YES;
    _espSnapline = NO;
    _espSkeleton = NO;
    _espHeadDot = YES;   // #239: head-bone dot on by default
    _espTeammate = NO; // #139: hidden by default, prevents teammate/enemy swap flicker
    _espMaxDistance = 300.0f;
    
    // AIM defaults
    _aimEnabled = NO;
    _aimFov = 25.0f;   // #129 wider assist cone — 15° (or an old 5°
                       // save = 23px circle) only locked when the
                       // crosshair was already on target = "aimlock"
    _aimSmooth = 3.0f;
    _aimTeamCheck = YES;
    _aimBone = 0; // head
    // #136
    _aimAlwaysOn = NO;   // #141/#143 aim-when-shooting ONLY — always-on removed entirely
    _aimBumpCount = YES;
    _aimRotateDirFallback = YES;
    _aimDriveCamera = YES;
    _aimMaxTurnRate = 900.0f;
    _aimSnapDeg = 0.6f;
    _aimPitchSign = 0;   // 0 = tự dò, ±1 = ép cố định
    _aimManagedWrite = YES;   // aim qua API của game (FFAimCore)
    _aimSilent = NO;          // silent aim mặc định TẮT (bullet đi theo đầu, tâm không xoay)
    _aimKillGameAssist = NO;  // #219 — MẶC ĐỊNH GIỮ aim assist của game
                              // (BanAimAssist=0, EAimAssist.AllOn): game
                              // vẫn bắt tâm được khi bật aim bot; aimbot
                              // tự bù lực kéo thân bằng closed loop.
    _aimOnAds = YES;          // #179 ngắm (ADS/scope) là aim luôn
    _aimHoldSecs = 0.15f;     // #179 cầu nối cho súng bán tự động
    
    // MISC defaults
    _noRecoil = NO;
    _speedHack = NO;
    _speedMultiplier = 2.0f;
    _fastFire = NO;
    _fastMedkit = NO;
    _fastRevive = NO;
    _fastFall = NO;       // #293
    _underground = NO;    // #293
    _pullEnemy = NO;      // #293
}

// ============================================================
// SAVE/LOAD (NSUserDefaults → plist)
// ============================================================

- (void)save {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    
    // ESP
    [ud setBool:_espEnabled forKey:@"espEnabled"];
    [ud setBool:_espBoxes forKey:@"espBoxes"];
    [ud setBool:_espHealth forKey:@"espHealth"];
    [ud setBool:_espName forKey:@"espName"];
    [ud setBool:_espDistance forKey:@"espDistance"];
    [ud setBool:_espSnapline forKey:@"espSnapline"];
    [ud setBool:_espSkeleton forKey:@"espSkeleton"];
    [ud setBool:_espHeadDot forKey:@"espHeadDot"];
    [ud setBool:_espTeammate forKey:@"espTeammate"]; // #139
    [ud setFloat:_espMaxDistance forKey:@"espMaxDistance"];
    
    // AIM
    [ud setBool:_aimEnabled forKey:@"aimEnabled"];
    [ud setFloat:_aimFov forKey:@"aimFov"];
    [ud setFloat:_aimSmooth forKey:@"aimSmooth"];
    [ud setBool:_aimTeamCheck forKey:@"aimTeamCheck"];
    [ud setInteger:_aimBone forKey:@"aimBone"];
    // #136
    [ud setBool:_aimBumpCount forKey:@"aimBumpCount"];
    [ud setBool:_aimRotateDirFallback forKey:@"aimRotateDirFallback"];
    [ud setBool:_aimDriveCamera forKey:@"aimDriveCamera"];
    [ud setFloat:_aimMaxTurnRate forKey:@"aimMaxTurnRate"];
    [ud setFloat:_aimSnapDeg forKey:@"aimSnapDeg"];
    [ud setInteger:_aimPitchSign forKey:@"aimPitchSign"];
    [ud setBool:_aimManagedWrite forKey:@"aimManagedWrite"];
    [ud setBool:_aimSilent forKey:@"aimSilent"];
    [ud setBool:_aimKillGameAssist forKey:@"aimKillGameAssist"];
    [ud setBool:_aimOnAds forKey:@"aimOnAds"];
    [ud setFloat:_aimHoldSecs forKey:@"aimHoldSecs"];
    
    // MISC
    [ud setBool:_noRecoil forKey:@"noRecoil"];
    [ud setBool:_speedHack forKey:@"speedHack"];
    [ud setFloat:_speedMultiplier forKey:@"speedMultiplier"];
    [ud setBool:_fastFire forKey:@"fastFire"];
    [ud setBool:_fastMedkit forKey:@"fastMedkit"];
    [ud setBool:_fastRevive forKey:@"fastRevive"];
    [ud setBool:_fastFall forKey:@"fastFall"];           // #293
    [ud setBool:_underground forKey:@"underground"];     // #293
    [ud setBool:_pullEnemy forKey:@"pullEnemy"];         // #293
    
    [ud synchronize];
}

- (void)load {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    
    // ESP
    if ([ud objectForKey:@"espEnabled"]) _espEnabled = [ud boolForKey:@"espEnabled"];
    if ([ud objectForKey:@"espBoxes"]) _espBoxes = [ud boolForKey:@"espBoxes"];
    if ([ud objectForKey:@"espHealth"]) _espHealth = [ud boolForKey:@"espHealth"];
    if ([ud objectForKey:@"espName"]) _espName = [ud boolForKey:@"espName"];
    if ([ud objectForKey:@"espDistance"]) _espDistance = [ud boolForKey:@"espDistance"];
    if ([ud objectForKey:@"espSnapline"]) _espSnapline = [ud boolForKey:@"espSnapline"];
    if ([ud objectForKey:@"espSkeleton"]) _espSkeleton = [ud boolForKey:@"espSkeleton"];
    if ([ud objectForKey:@"espTeammate"]) _espTeammate = [ud boolForKey:@"espTeammate"]; // #139
    if ([ud objectForKey:@"espMaxDistance"]) _espMaxDistance = [ud floatForKey:@"espMaxDistance"];
    
    // AIM
    if ([ud objectForKey:@"aimEnabled"]) _aimEnabled = [ud boolForKey:@"aimEnabled"];
    if ([ud objectForKey:@"aimFov"]) _aimFov = [ud floatForKey:@"aimFov"];
    if (_aimFov < 10.f) _aimFov = 25.f;   // #129 migrate too-tight saves
    if ([ud objectForKey:@"aimSmooth"]) _aimSmooth = [ud floatForKey:@"aimSmooth"];
    if ([ud objectForKey:@"aimTeamCheck"]) _aimTeamCheck = [ud boolForKey:@"aimTeamCheck"];
    if ([ud objectForKey:@"aimBone"]) _aimBone = [ud integerForKey:@"aimBone"];
    // #136
    (void)[ud boolForKey:@"aimAlwaysOn"];   // #143 legacy key IGNORED — always-on is off in this build
    _aimAlwaysOn = NO;
    if ([ud objectForKey:@"aimBumpCount"]) _aimBumpCount = [ud boolForKey:@"aimBumpCount"];
    if ([ud objectForKey:@"aimRotateDirFallback"])
        _aimRotateDirFallback = [ud boolForKey:@"aimRotateDirFallback"];
    if ([ud objectForKey:@"aimDriveCamera"])
        _aimDriveCamera = [ud boolForKey:@"aimDriveCamera"];
    if ([ud objectForKey:@"aimMaxTurnRate"]) _aimMaxTurnRate = [ud floatForKey:@"aimMaxTurnRate"];
    if ([ud objectForKey:@"aimSnapDeg"]) _aimSnapDeg = [ud floatForKey:@"aimSnapDeg"];
    if ([ud objectForKey:@"aimPitchSign"]) _aimPitchSign = [ud integerForKey:@"aimPitchSign"];
    if ([ud objectForKey:@"aimManagedWrite"]) _aimManagedWrite = [ud boolForKey:@"aimManagedWrite"];
    if ([ud objectForKey:@"aimSilent"]) _aimSilent = [ud boolForKey:@"aimSilent"];
    if ([ud objectForKey:@"aimKillGameAssist"]) _aimKillGameAssist = [ud boolForKey:@"aimKillGameAssist"];
    // #219 — ONE-TIME MIGRATION: builds ≤218 defaulted this ON, so every
    // existing save carries YES and would keep killing the game's aim
    // assist after the update. Flip it to NO once (version-gated); after
    // that the toggle persists normally like any other setting.
    if ([ud integerForKey:@"cfgVer"] < 219) {
        _aimKillGameAssist = NO;
        [ud setBool:NO forKey:@"aimKillGameAssist"];
        [ud setInteger:219 forKey:@"cfgVer"];
    }
    if ([ud objectForKey:@"aimOnAds"]) _aimOnAds = [ud boolForKey:@"aimOnAds"];
    if ([ud objectForKey:@"aimHoldSecs"]) _aimHoldSecs = [ud floatForKey:@"aimHoldSecs"];
    
    // MISC
    if ([ud objectForKey:@"noRecoil"]) _noRecoil = [ud boolForKey:@"noRecoil"];
    if ([ud objectForKey:@"speedHack"]) _speedHack = [ud boolForKey:@"speedHack"];
    if ([ud objectForKey:@"speedMultiplier"]) _speedMultiplier = [ud floatForKey:@"speedMultiplier"];
    if ([ud objectForKey:@"fastFire"]) _fastFire = [ud boolForKey:@"fastFire"];
    if ([ud objectForKey:@"fastMedkit"]) _fastMedkit = [ud boolForKey:@"fastMedkit"];
    if ([ud objectForKey:@"fastRevive"]) _fastRevive = [ud boolForKey:@"fastRevive"];
    if ([ud objectForKey:@"fastFall"]) _fastFall = [ud boolForKey:@"fastFall"];           // #293
    if ([ud objectForKey:@"underground"]) _underground = [ud boolForKey:@"underground"]; // #293
    if ([ud objectForKey:@"pullEnemy"]) _pullEnemy = [ud boolForKey:@"pullEnemy"];       // #293
}

@end
