#import "FFGameReader.h"
#import "FFGame.h"
#import "FFMemory.h"
#import "FFCore.h"
#import "FFOffsets.h"

// ============================================================
// FFPlayer implementation
// ============================================================


// ============================================================
// FFGameReader implementation
// ============================================================

@implementation FFGameReader {
    uint64_t _matchInstance;
    uint64_t _entityDict;
    uint64_t _localPlayer;
    float _camMatrix[16];
    float _localPos[3];
}

+ (instancetype)shared {
    static FFGameReader *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (BOOL)resolve {
    NSLog(@"[GameReader] Resolving game objects...");
    
    // Get MatchGame instance (static field)
    _matchInstance = FFGetStaticField(FFClassByName("MatchGame"), "m_Match");
    if (!_matchInstance) {
        NSLog(@"[GameReader] Failed to get MatchGame instance");
        return NO;
    }
    NSLog(@"[GameReader] MatchGame: 0x%llX", _matchInstance);
    
    // Get entity dictionary
    uint64_t dictPtr = 0;
    [[FFMemory shared] readPtr:_matchInstance + OFF_ENTITY_DICT to:&dictPtr];
    _entityDict = dictPtr;
    NSLog(@"[GameReader] EntityDict: 0x%llX", _entityDict);
    
    // Get local player
    _localPlayer = FFGetStaticField(FFClassByName("MatchGame"), "LocalPlayer");
    NSLog(@"[GameReader] LocalPlayer: 0x%llX", _localPlayer);
    
    NSLog(@"[GameReader] Resolved OK");
    return YES;
}

- (NSArray<FFPlayer *> *)updatePlayers {
    NSMutableArray<FFPlayer *> *players = [NSMutableArray array];
    
    if (!_entityDict) return players;
    
    // Read dictionary: items@0x10, count@0x18, array@0x20
    uint64_t items = 0, array = 0;
    int32_t count = 0;
    
    [[FFMemory shared] readPtr:_entityDict + 0x10 to:&items]; // buckets    [[FFMemory shared] read:_entityDict + 0x18 to:&count size:4];
    [[FFMemory shared] readPtr:_entityDict + 0x20 to:&array]; // entries
    
    if (count <= 0 || count > 200) return players;
    
    // Iterate entries (each entry is ~24 bytes: key, value, next)
    for (int i = 0; i < count; i++) {
        uint64_t entryAddr = array + i * 24;
        uint64_t entityAddr = 0;
        
        // Value is at offset 8 in entry
        [[FFMemory shared] readPtr:entryAddr + 8 to:&entityAddr];
        
        if (entityAddr && entityAddr != 0xFFFFFFFFFFFFFFFF) {
            FFPlayer *p = [FFPlayer new];
            [p updateFromAddress:entityAddr];
            if (p.alive && p.address != _localPlayer) {
                p.visible = (p.team == [self localTeamId]);
                [players addObject:p];
            }
        }
    }
    
    return players;
}

- (FFPlayer *)localPlayer {
    if (!_localPlayer) return nil;
    FFPlayer *p = [FFPlayer new];
    [p updateFromAddress:_localPlayer];
    return p;
}

- (int)localTeamId {
    if (!_localPlayer) return -1;
    int32_t team = 0;
    [[FFMemory shared] read:_localPlayer + OFF_PLAYER_TEAM to:&team size:4];
    return team;
}

- (int)matchStatus {
    if (!_matchInstance) return 0;
    int32_t status = 0;
    [[FFMemory shared] read:_matchInstance + OFF_MATCH_STATUS to:&status size:4];
    return status;
}

- (NSArray *)allEntities {
    return [self updatePlayers];
}

- (void)cameraMatrix:(float *)outMatrix {
    // Read from camera object
    uint64_t camera = FFGetStaticField(FFClassByName("UnityEngine"), "main");
    if (camera) {
        // Read view-projection matrix
        // Unity Camera has internal matrix at known offset
        // This is simplified - need to find actual offset
        uint64_t camData = 0;
        [[FFMemory shared] readPtr:camera + OFF_CAMERA_MATRIX to:&camData];
        if (camData) {
            [[FFMemory shared] read:camData to:outMatrix size:64]; // 16 floats
        }
    }
}

- (void)localPosition:(float *)outPos {
    if (_localPlayer) {
        [[FFMemory shared] read:_localPlayer + OFF_LOCAL_POS to:outPos size:12]; // Vector3
    }
}

@end
