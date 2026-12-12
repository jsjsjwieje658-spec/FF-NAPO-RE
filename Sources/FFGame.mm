#import "FFGame.h"
#import <UIKit/UIKit.h>
#import "FFCore.h"
#import "FFMemory.h"
#import "FFOffsets.h"
#import "FFGameReader.h"
#include <math.h>
#include <string.h>

// Decode a ReplicationData element by EReplicationInfoGroup (dump.cs 497248):
// 0=INT8 1=UINT8 2=INT16 3=UINT16 4=INT32 5=UINT32 6=BOOL 7=FLOAT32 8=UINT64 9=INT64
static int32_t FFRepI(FFMemory *mem, uint64_t elem) {
    if (!elem || elem < 0x100000000ULL || elem >= 0x800000000ULL) return 0;
    int32_t g = 0; uint64_t v = 0;
    [mem read:elem + OFF_REPL_DATA_GROUP to:&g size:4];
    [mem read:elem + OFF_REPL_DATA_VALUE to:&v size:8];
    switch (g) {
        case 0: return (int32_t)(int8_t)(v & 0xFF);
        case 1: return (int32_t)(uint8_t)(v & 0xFF);
        case 2: return (int32_t)(int16_t)(v & 0xFFFF);
        case 3: return (int32_t)(uint16_t)(v & 0xFFFF);
        case 4: return (int32_t)(v & 0xFFFFFFFF);
        case 5: return (int32_t)(v & 0xFFFFFFFF);
        case 6: return (v & 1) ? 1 : 0;
        case 7: { float f = 0; memcpy(&f, &v, 4); return (int32_t)(f + 0.5f); }
        default: return (int32_t)(v & 0xFFFFFFFF);
    }
}

@implementation FFPlayer
- (void)updateFromAddress:(uint64_t)addr {
    self.address = addr;
    if (addr == 0) { self.alive = NO; return; }
    FFMemory *mem = [FFMemory shared];

    // Name — OriginalNickName@0x498 works for LOCAL but reads 1-char/nil
    // for other players (run74). When weak (<2 chars) try sibling string
    // fields: 0x490 (protected), 0x520/0x460/0x468 (property backings).
    uint64_t namePtr = 0;
    NSString *name = nil;
    if ([mem readPtr:addr + OFF_PLAYER_NAME to:&namePtr] && namePtr)
        name = [mem readIL2CPPString:namePtr];
    if (name.length < 2) {
        static const int altOffs[4] = {0x490, 0x520, 0x460, 0x468};
        NSString *best = nil;
        int bestOff = 0;
        for (int i = 0; i < 4; i++) {
            uint64_t p = 0;
            if (![mem readPtr:addr + (uint64_t)altOffs[i] to:&p] || !p) continue;
            if (p < 0x100000000ULL || p > 0x800000000ULL) continue;
            NSString *s = [mem readIL2CPPString:p];
            if (s.length < 2 || s.length > 20) continue;
            if ([s rangeOfString:@"_"].location != NSNotFound) continue;
            if ([s hasPrefix:@"TXT"] || [s hasPrefix:@"UI"] || [s hasPrefix:@"txt"]) continue;
            if (!best || s.length > best.length) { best = s; bestOff = altOffs[i]; }
        }
        if (best) {
            static BOOL sNameTryLogged = NO;
            if (!sNameTryLogged) {
                sNameTryLogged = YES;
                NSString *c[5]; int co[5] = {0x498, 0x490, 0x520, 0x460, 0x468};
                for (int i = 0; i < 5; i++) {
                    uint64_t p = 0; c[i] = @"-";
                    if ([mem readPtr:addr + (uint64_t)co[i] to:&p] && p > 0x100000000ULL)
                        c[i] = [mem readIL2CPPString:p] ?: @"(nil)";
                }
                NSString *line = [NSString stringWithFormat:
                    @"nameTry: 498=%@ 490=%@ 520=%@ 460=%@ 468=%@ → off0x%X",
                    c[0], c[1], c[2], c[3], c[4], bestOff];
                void (^h)(NSString *) = [FFGameReader shared].logHandler;
                if (h) h(line); else NSLog(@"[FF] %@", line);
            }
            name = best;
        }
    }
    self.name = name;

    int32_t team = 0;
    [mem read:addr + OFF_PLAYER_TEAM to:&team size:4];
    self.team = team;

    // HP — PRIMARY: PRI pool (set_CurHP @file0x565e718: w2=0x17=23, mask
    // 0xffff → var23 UINT16 hp; dump 23:g3=UINT16 confirms; max=var24).
    // FALLBACK: PlayerAttributes 0xE4/0xE8 (reads 0 in lobby).
    int32_t hp = 0, maxHp = 0;
    BOOL hpFromPool = NO;
    uint64_t pool = 0, items = 0;
    [mem read:addr + OFF_PRI_POOL to:&pool size:8];
    if (pool > 0x100000000ULL && pool < 0x800000000ULL)
        [mem read:pool + OFF_PRI_ITEMS to:&items size:8];
    if (items > 0x100000000ULL && items < 0x800000000ULL) {
        int32_t alen = 0;
        [mem read:items + 0x18 to:&alen size:4];
        if (alen >= 140 && alen <= 300) {
            // Candidate indices (setter proof = 23; runtime dumps show
            // 113/136/112 as constant-100 stats — take first sane pair).
            static const int hpIdx[5]  = {PRI_VAR_HP, 113, 136, 112, 50};
            static const int maxIdx[6] = {PRI_VAR_MAXHP, 137, 138, 52, 112, 113};
            for (int i = 0; i < 5 && hp == 0; i++) {
                if (hpIdx[i] >= alen) continue;
                uint64_t e = 0;
                [mem read:items + 0x20 + (uint64_t)hpIdx[i] * 8 to:&e size:8];
                int32_t v = FFRepI(mem, e);
                if (v >= 1 && v <= 20000) hp = v;
            }
            for (int i = 0; i < 6 && maxHp == 0; i++) {
                if (maxIdx[i] >= alen) continue;
                uint64_t e = 0;
                [mem read:items + 0x20 + (uint64_t)maxIdx[i] * 8 to:&e size:8];
                int32_t v = FFRepI(mem, e);
                if (v >= hp && v <= 20000) maxHp = v;
            }
            if (hp >= 1 && hp <= 20000) {
                if (maxHp < hp) maxHp = hp;   // max not replicated → assume full
                hpFromPool = YES;
            }
        }
    }
    if (!hpFromPool) {
        // Fallback: PlayerAttributes* @+0x768 → hp int@0xE4, maxHp uint@0xE8
        uint64_t attr = 0;
        [mem readPtr:addr + OFF_PLAYER_ATTR to:&attr];
        hp = 0; maxHp = 0;
        if (attr > 0x100000000ULL && attr < 0x800000000ULL) {
            [mem read:attr + OFF_HP_CURRENT to:&hp size:4];
            uint32_t m = 0;
            [mem read:attr + OFF_HP_MAX to:&m size:4];
            maxHp = (int32_t)m;
            if (hp < 0 || hp > 20000 || maxHp < 1 || maxHp > 20000 ||
                hp > maxHp + 500) {
                hp = 0; maxHp = 0;
            }
        }
    }
    self.hp = hp;
    self.maxHp = maxHp;
    // Unknown hp (no pool / no attr read: hp=0,max=0) ≠ dead — training
    // targets and pool-less entities would all vanish (run79 dead=1 on
    // every w=1 world-accept). Dead only when a pool reports hp<=0.
    self.alive = (hp > 0) || (maxHp <= 0);

    // Recycled entity (Entity.m_Recycle @0x28) → treat as dead/gone
    uint8_t recycle = 0;
    [mem readU8:addr + OFF_ENTITY_RECYCLE to:&recycle];
    if (recycle) self.alive = NO;

    uint8_t flags = 0;
    [mem readU8:addr + OFF_PLAYER_IS_BOT to:&flags];
    self.visible = (flags == 0);
    [mem readU8:addr + OFF_PLAYER_IS_KNOCKED to:&flags];
    self.knocked = (flags != 0);

    // Positions are filled by FFGameReader (chain:
    // Entity.m_CachedTransform@0x58 → m_CachedPtr@0x10 → native → calibrated offset).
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
        
        // Read flags — same unknown-hp rule as updateFromAddress:
        // no repData (hp=max=0) → alive unless IS_DEAD says otherwise.
        p.alive = (p.hp > 0 || p.maxHp <= 0) &&
                  !FFReadBOOL(player + OFF_IS_DEAD);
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
