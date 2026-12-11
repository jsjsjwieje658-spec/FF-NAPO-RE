#import "FFGameReader.h"
#import "FFGame.h"
#import "FFMemory.h"
#import "FFCore.h"
#import "FFOffsets.h"
#include <math.h>

// ============================================================
// FFGameReader — EXTERNAL memory scanner
// Uses pattern scanning instead of IL2CPP runtime calls
// ============================================================

@implementation FFGameReader {
    void (^_logHandler)(NSString *);

    uint64_t _gameBase;
    uint64_t _matchInstance;
    uint64_t _entityList;
    uint64_t _localPlayer;
    float _camMatrix[16];
    float _localPos[3];
    BOOL _resolved;
}

+ (instancetype)shared {
    static FFGameReader *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (void)log:(NSString *)msg {
    if (!msg) return;
    NSLog(@"[GameReader] %@", msg);
    if (_logHandler) _logHandler(msg);
}

- (BOOL)resolve {
    if (_resolved) return YES;
    
    [self log:[NSString stringWithFormat:@"Resolving game objects via pattern scan..."]];
    
    // Step 1: Find GameAssembly.dylib base
    _gameBase = [[FFMemory shared] findPatternInModule:"GameAssembly.dylib" 
                                               pattern:(uint8_t[]){0x00} 
                                                  mask:"?" 
                                                 length:1];
    
    // Alternative: find by known IL2CPP metadata signature
    // IL2CPP metadata header starts with 0xF0 0x1B 0x00 0x00 (version 24.x)
    if (!_gameBase) {
        _gameBase = [[FFMemory shared] findPattern:(uint8_t[]){0xF0, 0x1B, 0x00, 0x00} 
                                              mask:"xxxx" 
                                             length:4];
    }
    
    if (!_gameBase) {
        [self log:[NSString stringWithFormat:@"Failed to find game base"]];
        return NO;
    }
    [self log:[NSString stringWithFormat:@"Game base: 0x%llX", _gameBase]];
    
    // Step 2: Find MatchGame static field by scanning for known patterns
    // MatchGame.m_Match is a static field containing pointer to current match
    // Pattern: look for static field access instructions
    
    // Find "MatchGame" class name string in memory
    uint64_t matchGameStr = [[FFMemory shared] findString:"MatchGame"];
    if (matchGameStr) {
        [self log:[NSString stringWithFormat:@"Found 'MatchGame' string at: 0x%llX", matchGameStr]];
        
        // Find references to this string (in class metadata)
        // Class metadata has name pointer at offset 0x08 (Il2CppClass.name)
        // Search for pointers to this string
        uint64_t classRef = [[FFMemory shared] findStringRef:"MatchGame"];
        if (classRef) {
            [self log:[NSString stringWithFormat:@"Found class reference at: 0x%llX", classRef]];
            // Class structure: name@0x08, static_fields@0xB8
            uint64_t staticFields = 0;
            [[FFMemory shared] readPtr:classRef + OFF_KLASS_STATIC_FIELDS to:&staticFields];
            if (staticFields) {
                _matchInstance = staticFields;
                [self log:[NSString stringWithFormat:@"Static fields: 0x%llX", _matchInstance]];
            }
        }
    }
    
    // Step 3: Find entity list by scanning for array patterns
    // Unity List<T> or Dictionary has items pointer at 0x10, count at 0x18
    // Look for a structure that looks like entity list
    
    // Try to find by scanning for typical entity count (8-64 players in FF)
    // Pattern: int32 count (8-64) followed by array pointer
    // This is heuristic - in production would use better patterns
    
    // Step 4: Find local player
    // LocalPlayer is usually accessible via static field or singleton
    // Try common offsets from MatchGame
    
    if (_matchInstance) {
        // Try reading entity list from match instance
        // Common pattern: match + some_offset -> entity container
        for (int offset = 0x10; offset < 0x200; offset += 8) {
            uint64_t ptr = 0;
            [[FFMemory shared] readPtr:_matchInstance + offset to:&ptr];
            if (ptr && ptr > 0x100000000) {
                // Check if it looks like a valid heap pointer
                // Read count field
                int32_t count = 0;
                [[FFMemory shared] read:ptr + OFF_LIST_COUNT to:&count size:4];
                if (count >= 1 && count <= 200) {
                    _entityList = ptr;
                    [self log:[NSString stringWithFormat:@"Found entity list at match+0x%X: 0x%llX (count=%d)", offset, ptr, count]];
                    break;
                }
            }
        }
    }
    
    // Step 5: Find local player from entity list
    if (_entityList) {
        uint64_t items = 0;
        [[FFMemory shared] readPtr:_entityList + OFF_LIST_ITEMS to:&items];
        if (items) {
            int32_t count = 0;
            [[FFMemory shared] read:_entityList + OFF_LIST_COUNT to:&count size:4];
            
            // First entity is often local player
            if (count > 0) {
                uint64_t firstEntity = 0;
                [[FFMemory shared] readPtr:items to:&firstEntity];
                if (firstEntity) {
                    _localPlayer = firstEntity;
                    [self log:[NSString stringWithFormat:@"Local player: 0x%llX", _localPlayer]];
                }
            }
        }
    }
    
    _resolved = YES;
    [self log:[NSString stringWithFormat:@"Resolve complete. match=0x%llX list=0x%llX local=0x%llX", 
          _matchInstance, _entityList, _localPlayer]];
    
    return (_matchInstance != 0 || _entityList != 0);
}

- (NSArray<FFPlayer *> *)updatePlayers {
    NSMutableArray<FFPlayer *> *players = [NSMutableArray array];
    
    if (!_resolved) [self resolve];
    if (!_entityList) return players;
    
    // Read List<T>: items@0x10, count@0x18
    uint64_t items = 0;
    int32_t count = 0;
    
    [[FFMemory shared] readPtr:_entityList + OFF_LIST_ITEMS to:&items];
    [[FFMemory shared] read:_entityList + OFF_LIST_COUNT to:&count size:4];
    
    if (count <= 0 || count > 200 || !items) {
        [self log:[NSString stringWithFormat:@"Invalid entity list: items=0x%llX count=%d", items, count]];
        return players;
    }
    
    [self log:[NSString stringWithFormat:@"Reading %d entities from 0x%llX", count, items]];
    
    // Each item in List<T> is a pointer (8 bytes on64-bit)
    for (int i = 0; i < count; i++) {
        uint64_t entityAddr = 0;
        [[FFMemory shared] readPtr:items + i * 8 to:&entityAddr];
        
        if (entityAddr && entityAddr > 0x100000000) {
            FFPlayer *p = [FFPlayer new];
            [p updateFromAddress:entityAddr];
            
            if (p.address != _localPlayer) {
                [players addObject:p];
            }
        }
    }
    
    NSLog(@"[GameReader] Found %lu players", (unsigned long)players.count);
    return players;
}

- (FFPlayer *)localPlayer {
    if (!_localPlayer) {
        [self resolve];
    }
    if (!_localPlayer) return nil;
    
    FFPlayer *p = [FFPlayer new];
    [p updateFromAddress:_localPlayer];
    return p;
}

- (int)localTeamId {
    FFPlayer *lp = [self localPlayer];
    return lp ? lp.team : -1;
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
    // For external, we need to find camera via pattern scan
    // Unity Camera.main -> m_CachedCamera -> projectionMatrix
    
    // Try to find camera by scanning for typical matrix patterns
    // View-projection matrix has distinctive values (perspective projection)
    
    // Simplified: try to find via singleton pattern
    uint64_t cameraStr = [[FFMemory shared] findString:"Camera"];
    if (cameraStr) {
        uint64_t cameraRef = [[FFMemory shared] findStringRef:"Camera"];
        if (cameraRef) {
            uint64_t staticFields = 0;
            [[FFMemory shared] readPtr:cameraRef + OFF_KLASS_STATIC_FIELDS to:&staticFields];
            if (staticFields) {
                // Camera.main is usually first static field
                uint64_t mainCamera = 0;
                [[FFMemory shared] readPtr:staticFields to:&mainCamera];
                if (mainCamera) {
                    // Read view-projection matrix from camera
                    // Offset needs to be found - try common Unity offsets
                    for (int off = 0x200; off < 0x800; off += 4) {
                        float test[16];
                        [[FFMemory shared] read:mainCamera + off to:test size:64];
                        // Check if it looks like a matrix (first element ~1.0 for perspective)
                        if (fabsf(test[0] - 1.0f) < 0.1f && fabsf(test[5] - 1.0f) < 0.1f) {
                            memcpy(outMatrix, test, 64);
                            return;
                        }
                    }
                }
            }
        }
    }
}

- (void)localPosition:(float *)outPos {
    if (_localPlayer) {
        // Read transform position from local player
        uint64_t transform = 0;
        [[FFMemory shared] readPtr:_localPlayer + OFF_BONE_BODY to:&transform];
        if (transform) {
            uint64_t go = 0;
            [[FFMemory shared] readPtr:transform + OFF_GO_TRANSFORM to:&go];
            if (go) {
                [[FFMemory shared] read:go + OFF_TRANSFORM_POS to:outPos size:12];
            }
        }
    }
}

@end
