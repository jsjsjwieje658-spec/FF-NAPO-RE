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
    _espMaxDistance = 300.0f;
    
    // AIM defaults
    _aimEnabled = NO;
    _aimFov = 15.0f;
    _aimSmooth = 3.0f;
    _aimTeamCheck = YES;
    _aimBone = 0; // head
    
    // MISC defaults
    _noRecoil = NO;
    _speedHack = NO;
    _speedMultiplier = 1.5f;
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
    [ud setFloat:_espMaxDistance forKey:@"espMaxDistance"];
    
    // AIM
    [ud setBool:_aimEnabled forKey:@"aimEnabled"];
    [ud setFloat:_aimFov forKey:@"aimFov"];
    [ud setFloat:_aimSmooth forKey:@"aimSmooth"];
    [ud setBool:_aimTeamCheck forKey:@"aimTeamCheck"];
    [ud setInteger:_aimBone forKey:@"aimBone"];
    
    // MISC
    [ud setBool:_noRecoil forKey:@"noRecoil"];
    [ud setBool:_speedHack forKey:@"speedHack"];
    [ud setFloat:_speedMultiplier forKey:@"speedMultiplier"];
    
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
    if ([ud objectForKey:@"espMaxDistance"]) _espMaxDistance = [ud floatForKey:@"espMaxDistance"];
    
    // AIM
    if ([ud objectForKey:@"aimEnabled"]) _aimEnabled = [ud boolForKey:@"aimEnabled"];
    if ([ud objectForKey:@"aimFov"]) _aimFov = [ud floatForKey:@"aimFov"];
    if ([ud objectForKey:@"aimSmooth"]) _aimSmooth = [ud floatForKey:@"aimSmooth"];
    if ([ud objectForKey:@"aimTeamCheck"]) _aimTeamCheck = [ud boolForKey:@"aimTeamCheck"];
    if ([ud objectForKey:@"aimBone"]) _aimBone = [ud integerForKey:@"aimBone"];
    
    // MISC
    if ([ud objectForKey:@"noRecoil"]) _noRecoil = [ud boolForKey:@"noRecoil"];
    if ([ud objectForKey:@"speedHack"]) _speedHack = [ud boolForKey:@"speedHack"];
    if ([ud objectForKey:@"speedMultiplier"]) _speedMultiplier = [ud floatForKey:@"speedMultiplier"];
}

@end
