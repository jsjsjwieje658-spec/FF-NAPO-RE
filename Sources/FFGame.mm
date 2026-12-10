#import "FFGame.h"
#import <UIKit/UIKit.h>
#import "FFCore.h"
#import "FFMemory.h"
#import "FFOffsets.h"
#include <math.h>

@implementation FFPlayer
- (void)updateFromAddress:(uint64_t)addr {
    self.address = addr;
    if (addr == 0) { self.alive = NO; return; }
    uint64_t namePtr = 0;
    if ([[FFMemory shared] readPtr:addr + OFF_PLAYER_NAME to:&namePtr] && namePtr)
        self.name = [[FFMemory shared] readIL2CPPString:namePtr];
    int32_t team = 0;
    [[FFMemory shared] read:addr + OFF_PLAYER_TEAM to:&team size:4];
    self.team = team;
    uint64_t repData = 0;
    if ([[FFMemory shared] readPtr:addr + OFF_PLAYER_REPDATA to:&repData] && repData) {
        int32_t hp = 0, maxHp = 0;
        [[FFMemory shared] read:repData + OFF_REP_HP to:&hp size:4];
        [[FFMemory shared] read:repData + OFF_REP_MAX_HP to:&maxHp size:4];
        self.hp = hp; self.maxHp = maxHp; self.alive = (hp > 0);
    }
    uint8_t flags = 0;
    [[FFMemory shared] readU8:addr + OFF_PLAYER_IS_BOT to:&flags];
    self.visible = (flags == 0);
    [[FFMemory shared] readU8:addr + OFF_PLAYER_IS_KNOCKED to:&flags];
    self.knocked = (flags != 0);
    float boneData[3];
    if ([[FFMemory shared] read:addr + OFF_BONE_HEAD to:boneData size:12]) {
        FFVector3 hp = self.headPos; hp.x=boneData[0]; hp.y=boneData[1]; hp.z=boneData[2]; self.headPos = hp;
    }
    if ([[FFMemory shared] read:addr + OFF_BONE_CHEST to:boneData size:12]) {
        FFVector3 cp = self.chestPos; cp.x=boneData[0]; cp.y=boneData[1]; cp.z=boneData[2]; self.chestPos = cp;
    }
    if ([[FFMemory shared] read:addr + OFF_BONE_BODY to:boneData size:12]) {
        FFVector3 wp = self.worldPos; wp.x=boneData[0]; wp.y=boneData[1]; wp.z=boneData[2]; self.worldPos = wp;
    }
}
@end

@implementation FFGame {
    void *_matchKlass;
    void *_playerKlass;
    void *_localKlass;
    CGSize _screen;
}

+ (instancetype)shared {
    static FFGame *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (instancetype)init {
    if (self = [super init]) {
        _screen = [UIScreen mainScreen].bounds.size;
        _players = @[];
    }
    return self;
}

// ============================================================
// RESOLVE: tìm class + static fields qua IL2CPP API
// ============================================================
- (BOOL)resolve {
    if (!FFIl2CppInit()) return NO;
    
    // Find key classes
    _matchKlass = FFClassByName("MatchGame");
    _playerKlass = FFClassByName("Player");
    _localKlass = FFClassByName("EMKJHAJNPDH");  // obfuscated LocalPlayer class
    
    if (!_matchKlass) {
        // Try alternative names
        _matchKlass = FFClassByName("GameManager");
    }
    
    NSLog(@"[FFGame] MatchGame: %p, Player: %p, Local: %p",
          _matchKlass, _playerKlass, _localKlass);
    
    // Resolve static field → match instance
    if (_matchKlass) {
        _matchInstance = FFGetStaticField(_matchKlass, "m_Match");
        if (!_matchInstance)
            _matchInstance = FFGetStaticField(_matchKlass, "instance");
        if (!_matchInstance)
            _matchInstance = FFGetStaticField(_matchKlass, "Instance");
    }
    
    // Resolve local player from static field
    if (_localKlass) {
        _localPlayer = FFGetStaticField(_localKlass, "PDBGEOANOEP");
        if (!_localPlayer)
            _localPlayer = FFGetStaticField(_localKlass, "localPlayer");
    }
    
    NSLog(@"[FFGame] match=%llx local=%llx", _matchInstance, _localPlayer);
    
    return _matchInstance != 0;
}

// ============================================================
// UPDATE: đọc players mỗi frame
// ============================================================
- (void)update {
    if (!_matchInstance) return;
    
    NSMutableArray *result = [NSMutableArray array];
    
    // Get entity dictionary from match
    // Dictionary<int, ReplicationEntity> layout:
    //   entries ptr @ dict+0x10 (or +OFF_LIST_ITEMS)
    //   count @ dict+0x18
    uint64_t dict = FFRead64(_matchInstance + OFF_ENTITY_DICT);
    if (!dict) return;
    
    // Try List layout first
    int count = (int)FFRead32(dict + OFF_LIST_COUNT);
    uint64_t items = FFRead64(dict + OFF_LIST_ITEMS);
    
    if (!items || count <= 0 || count > 128) {
        // Try Dictionary layout (entries array)
        items = FFRead64(dict + 0x10);
        count = (int)FFRead32(dict + 0x18);
        if (!items || count <= 0 || count > 128) return;
    }
    
    for (int i = 0; i < count; i++) {
        uint64_t entity = FFRead64(items + OFF_ARRAY_DATA + i * 8);
        if (!entity) continue;
        
        // Entity → Player object
        uint64_t player = FFRead64(entity + 0x10);  // typical wrapper offset
        if (!player) player = entity;  // maybe direct
        
        FFPlayer *p = [FFPlayer new];
        p.address = player;
        p.index = i;
        
        // Read name
        uint64_t namePtr = FFRead64(player + OFF_PLAYER_NAME);
        p.name = FFReadString(namePtr) ?: @"?";
        
        // Read team
        p.team = (int)FFRead32(player + OFF_PLAYER_TEAM);
        
        // Read HP via RepData
        uint64_t repData = FFRead64(player + OFF_REP_HP);
        if (repData) {
            p.hp = (int)FFRead32(repData + OFF_HP_CURRENT);
            p.maxHp = (int)FFRead32(repData + OFF_HP_MAX);
        }
        
        // Read flags
        p.alive = p.hp > 0 && !FFReadBOOL(player + OFF_IS_DEAD);
        p.knocked = FFReadBOOL(player + OFF_PLAYER_IS_KNOCKED);
        
        // Read position from bone transform
        uint64_t headNode = FFRead64(player + OFF_BONE_HEAD);
        if (headNode) {
            uint64_t transform = FFRead64(headNode + OFF_GO_TRANSFORM);
            if (transform) {
                FFVector3 hp = p.headPos;
                hp.x = FFReadF32(transform + OFF_TRANSFORM_POS);
                hp.y = FFReadF32(transform + OFF_TRANSFORM_POS + 4);
                hp.z = FFReadF32(transform + OFF_TRANSFORM_POS + 8);
                p.headPos = hp;
            }
        }
        
        // Read chest bone
        uint64_t chestNode = FFRead64(player + OFF_BONE_CHEST);
        if (chestNode) {
            uint64_t transform = FFRead64(chestNode + OFF_GO_TRANSFORM);
            if (transform) {
                FFVector3 cp = p.chestPos;
                cp.x = FFReadF32(transform + OFF_TRANSFORM_POS);
                cp.y = FFReadF32(transform + OFF_TRANSFORM_POS + 4);
                cp.z = FFReadF32(transform + OFF_TRANSFORM_POS + 8);
                p.chestPos = cp;
            }
        }
        
        // World position (approximate from head)
        p.worldPos = p.headPos;
        
        // Distance to local player
        if (_localPlayer) {
            uint64_t localHead = FFRead64(_localPlayer + OFF_BONE_HEAD);
            if (localHead) {
                uint64_t lt = FFRead64(localHead + OFF_GO_TRANSFORM);
                if (lt) {
                    _localPos.x = FFReadF32(lt + OFF_TRANSFORM_POS);
                    _localPos.y = FFReadF32(lt + OFF_TRANSFORM_POS + 4);
                    _localPos.z = FFReadF32(lt + OFF_TRANSFORM_POS + 8);
                }
            }
            _localTeam = (int)FFRead32(_localPlayer + OFF_PLAYER_TEAM);
        }
        
        float dx = p.worldPos.x - _localPos.x;
        float dy = p.worldPos.y - _localPos.y;
        float dz = p.worldPos.z - _localPos.z;
        p.distance = sqrtf(dx*dx + dy*dy + dz*dz);
        
        // Project to screen
        p.headScreen = [self worldToScreen:p.headPos];
        p.feetScreen = [self worldToScreen:p.worldPos];
        p.center = CGPointMake((p.headScreen.x + p.feetScreen.x) / 2,
                               (p.headScreen.y + p.feetScreen.y) / 2);
        p.screenHeight = fabs(p.headScreen.y - p.feetScreen.y);
        
        [result addObject:p];
    }
    
    self.players = result;
}

// ============================================================
// WORLD → SCREEN (view matrix projection)
// ============================================================
- (CGPoint)worldToScreen:(FFVector3)pos {
    // Read view matrix from camera
    // For now, use simple projection (placeholder — needs camera matrix)
    float clipX = pos.x * _viewMatrix.m[0][0] + pos.y * _viewMatrix.m[0][1] +
                  pos.z * _viewMatrix.m[0][2] + _viewMatrix.m[0][3];
    float clipY = pos.x * _viewMatrix.m[1][0] + pos.y * _viewMatrix.m[1][1] +
                  pos.z * _viewMatrix.m[1][2] + _viewMatrix.m[1][3];
    float clipW = pos.x * _viewMatrix.m[3][0] + pos.y * _viewMatrix.m[3][1] +
                  pos.z * _viewMatrix.m[3][2] + _viewMatrix.m[3][3];
    
    if (clipW < 0.001f) return CGPointMake(-1, -1);
    
    float ndcX = clipX / clipW;
    float ndcY = clipY / clipW;
    
    return CGPointMake((ndcX + 1.0f) * 0.5f * _screen.width,
                       (1.0f - ndcY) * 0.5f * _screen.height);
}

@end
