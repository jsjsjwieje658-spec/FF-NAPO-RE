#import "FFGameReader.h"
#import "FFGame.h"
#import "FFMemory.h"
#import "FFCore.h"
#import "FFOffsets.h"

// ============================================================
// FFPlayer implementation
// ============================================================

@implementation FFPlayer

- (void)updateFromAddress:(uint64_t)addr {
    self.address = addr;
    if (addr == 0) {
        self.alive = NO;
        return;
    }
    
    // Read name (OriginalNickName)
    uint64_t namePtr = 0;
    if ([[FFMemory shared] readPtr:addr + OFF_PLAYER_NAME to:&namePtr] && namePtr) {
        self.name = [[FFMemory shared] readIL2CPPString:namePtr];
    }
    
    // Read team
    int32_t team = 0;
    [[FFMemory shared] read:addr + OFF_PLAYER_TEAM to:&team size:4];
    self.team = team;
    
    // Read HP from RepData
    uint64_t repData = 0;
    if ([[FFMemory shared] readPtr:addr + OFF_PLAYER_REPDATA to:&repData] && repData) {
        int32_t hp = 0, maxHp = 0;
        [[FFMemory shared] read:repData + OFF_REP_HP to:&hp size:4];
        [[FFMemory shared] read:repData + OFF_REP_MAX_HP to:&maxHp size:4];
        self.hp = hp;
        self.maxHp = maxHp;
        self.alive = (hp > 0);
    }
    
    // Read flags
    uint8_t flags = 0;
    [[FFMemory shared] readU8:addr + OFF_PLAYER_IS_BOT to:&flags];
    self.visible = (flags == 0);
    
    [[FFMemory shared] readU8:addr + OFF_PLAYER_IS_KNOCKED to:&flags];
    self.knocked = (flags != 0);
    
    // Read bones (head, chest, feet)
    // Bones are at addr + OFF_BONE_xxx (array of Vector3)
    float boneData[3];
    
    // Head bone
    if ([[FFMemory shared] read:addr + OFF_BONE_HEAD to:boneData size:12]) {
        FFVector3 hp = self.headPos;
        hp.x = boneData[0]; hp.y = boneData[1]; hp.z = boneData[2];
        self.headPos = hp;
    }
    
    // Chest bone
    if ([[FFMemory shared] read:addr + OFF_BONE_CHEST to:boneData size:12]) {
        FFVector3 cp = self.chestPos;
        cp.x = boneData[0]; cp.y = boneData[1]; cp.z = boneData[2];
        self.chestPos = cp;
    }
    
    // Body bone (feet)
    if ([[FFMemory shared] read:addr + OFF_BONE_BODY to:boneData size:12]) {
        FFVector3 wp = self.worldPos;
        wp.x = boneData[0]; wp.y = boneData[1]; wp.z = boneData[2];
        self.worldPos = wp;
        self.feetScreenX = boneData[0]; // temp, will convert later
        self.feetScreenY = boneData[1];
    }
}

- (void)worldToScreenWithMatrix:(const float *)matrix screenW:(float)sw screenH:(float)sh {
    if (!matrix) return;
    
    // Head → screen
    float cw = self.headPos.x * matrix[3] + self.headPos.y * matrix[7] + self.headPos.z * matrix[11] + matrix[15];
    if (cw > 0.001f) {
        float cx = self.headPos.x * matrix[0] + self.headPos.y * matrix[4] + self.headPos.z * matrix[8]  + matrix[12];
        float cy = self.headPos.x * matrix[1] + self.headPos.y * matrix[5] + self.headPos.z * matrix[9]  + matrix[13];
        self.headScreenX = (cx / cw + 1.0f) * 0.5f * sw;
        self.headScreenY = (1.0f - cy / cw) * 0.5f * sh;
    }
    
    // Feet → screen
    cw = self.worldPos.x * matrix[3] + self.worldPos.y * matrix[7] + self.worldPos.z * matrix[11] + matrix[15];
    if (cw > 0.001f) {
        float cx = self.worldPos.x * matrix[0] + self.worldPos.y * matrix[4] + self.worldPos.z * matrix[8]  + matrix[12];
        float cy = self.worldPos.x * matrix[1] + self.worldPos.y * matrix[5] + self.worldPos.z * matrix[9]  + matrix[13];
        self.feetScreenX = (cx / cw + 1.0f) * 0.5f * sw;
        self.feetScreenY = (1.0f - cy / cw) * 0.5f * sh;
    }
    
    // Calculate screen height (for box size)
    self.screenHeight = fabsf(self.feetScreenY - self.headScreenY);
    
    // Calculate distance
    float dx = self.headPos.x, dy = self.headPos.y, dz = self.headPos.z;
    // Need local player pos for distance - simplified
    self.distance = sqrtf(dx * dx + dy * dy + dz * dz);
}

@end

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
