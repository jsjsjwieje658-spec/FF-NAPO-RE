#import "FFGameReader.h"
#import "FFGame.h"
#import "FFMemory.h"
#import "FFCore.h"
#import "FFOffsets.h"
#include <math.h>
#include <string.h>

// ============================================================
// FFGameReader — EXTERNAL memory scanner
// Uses IL2CPP metadata parsing + pattern scanning
// ============================================================

@implementation FFGameReader {
    void (^_logHandler)(NSString *);

    uint64_t _gameBase;
    uint64_t _metadataBase;
    uint64_t _matchInstance;
    uint64_t _entityList;
    uint64_t _localPlayer;
    float _camMatrix[16];
    float _localPos[3];
    BOOL _resolved;
    // Cached scan results (never rescan these)
    uint64_t _cachedTypesArray;
    int32_t  _cachedTdIdx;
    int32_t  _cachedTdStride;
    int32_t  _cachedTdCount;
    BOOL     _cachedTdefInfo;
    BOOL     _resolving;
}

+ (instancetype)shared {
    static FFGameReader *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [self new];
        inst->_cachedTdIdx = -1;
    });
    return inst;
}

- (void)log:(NSString *)msg {
    if (!msg) return;
    NSLog(@"[GameReader] %@", msg);
    if (_logHandler) _logHandler(msg);
}

// ============================================================
// Helper: scan memory for a byte pattern
// ============================================================
- (uint64_t)scanForPattern:(const uint8_t *)pattern mask:(const char *)mask length:(size_t)len
                 startAddr:(uint64_t)start endAddr:(uint64_t)end {
    FFMemory *mem = [FFMemory shared];
    size_t chunkSize = 64 * 1024;
    uint8_t *buf = (uint8_t *)malloc(chunkSize);
    if (!buf) return 0;

    uint64_t result = 0;
    for (uint64_t addr = start; addr < end && !result; addr += chunkSize) {
        vm_size_t outSize = 0;
        if (vm_read_overwrite(mem.targetTask, addr, chunkSize, (vm_address_t)buf, &outSize) != KERN_SUCCESS)
            continue;

        for (size_t i = 0; i + len <= outSize; i++) {
            BOOL match = YES;
            for (size_t j = 0; j < len; j++) {
                if (mask[j] != '?' && buf[i + j] != pattern[j]) {
                    match = NO;
                    break;
                }
            }
            if (match) {
                result = addr + i;
                break;
            }
        }
        // Throttle: 1 sleep per 8 chunks (512KB) — ~100x faster full scan
        if (((addr - start) / chunkSize) % 8 == 0) usleep(100);
    }
    free(buf);
    return result;
}

// ============================================================
// Helper: find a null-terminated string in a memory region
// Returns offset from region start, or -1
// ============================================================
- (int32_t)findCStringInRegion:(uint64_t)region size:(uint32_t)size name:(const char *)name {
    FFMemory *mem = [FFMemory shared];
    size_t nlen = strlen(name);
    size_t chunkSize = 64 * 1024;
    uint8_t *buf = (uint8_t *)malloc(chunkSize);
    if (!buf) return -1;

    int32_t result = -1;
    for (uint32_t off = 0; off < size && result < 0; off += chunkSize) {
        size_t toRead = MIN(chunkSize, (size_t)(size - off));
        if (![mem read:region + off to:buf size:toRead]) continue;

        for (size_t i = 0; i + nlen < toRead; i++) {
            if (memcmp(buf + i, name, nlen) == 0 && buf[i + nlen] == 0) {
                result = (int32_t)(off + i);
                break;
            }
        }
    }
    free(buf);
    return result;
}

// ============================================================
// RESOLVE — parse IL2CPP metadata to find game objects
// ============================================================
- (BOOL)resolve {
    if (_resolved) return YES;
    if (_resolving) return NO;   // already scanning on another call
    _resolving = YES;

    FFMemory *mem = [FFMemory shared];
    [self log:@"Resolving via IL2CPP metadata..."];

    // ========================================================
    // Step 1: Find global-metadata.dat in memory (magic 0xFAB11BAF)
    // ========================================================
    uint64_t md = _metadataBase;
    if (!md) {
        md = [self scanForPattern:(uint8_t[]){0xAF,0x1B,0xB1,0xFA}
                             mask:"xxxx" length:4
                        startAddr:0x100000000ULL endAddr:0x400000000ULL];
        if (!md) {
            [self log:@"Failed to find metadata (0xFAB11BAF)"];
            _resolving = NO;
            return NO;
        }
        _metadataBase = md;
    }
    [self log:[NSString stringWithFormat:@"Metadata base: 0x%llX", md]];

    // ========================================================
    // Step 2: Parse metadata header
    // Header is uint32 array. Key indices:
    //   [1]=version, [6]=stringOffset, [7]=stringSize
    //   [24]=tdefOffset, [25]=tdefSize
    //   [26]=imageOffset, [27]=imageSize
    // ========================================================
    uint32_t hdr[48] = {0};
    if (![mem read:md to:hdr size:192]) {
        [self log:@"Cannot read metadata header"];
        _resolving = NO;
        return NO;
    }

    uint32_t ver    = hdr[1];
    uint32_t strOff = hdr[6],  strSz  = hdr[7];
    uint32_t tdOff  = hdr[40], tdSz   = hdr[41];   // v24-v31: typeDefinitions
    uint32_t imgOff = hdr[42], imgSz  = hdr[43];   // v24-v31: images

    uint64_t strTable  = md + strOff;
    uint64_t tdTable   = md + tdOff;
    uint64_t imgTable  = md + imgOff;

    [self log:[NSString stringWithFormat:@"v%d  str@0x%X+%u  tdef@0x%X+%u  img@0x%X+%u",
                ver, strOff, strSz, tdOff, tdSz, imgOff, imgSz]];

    if (ver < 24 || ver > 32 || tdSz == 0 || strSz == 0) {
        [self log:@"Invalid metadata header"];
        _resolving = NO;
        return NO;
    }

    // ========================================================
    // Step 3: Find "GameFacade" in string table
    // GameFacade has static field CurrentMatchGame @ 0x8
    // ========================================================
    int32_t gfStrIdx = [self findCStringInRegion:strTable size:strSz name:"GameFacade"];
    if (gfStrIdx < 0) {
        [self log:@"'GameFacade' string not found in metadata"];
        _resolving = NO;
        return NO;
    }
    [self log:[NSString stringWithFormat:@"GameFacade string idx: %d", gfStrIdx]];

    // ========================================================
    // Step 4: Detect type definition stride
    // Parse images to find maxEnd = max(typeStart + typeCount)
    // Then find stride where tdefSize / stride == maxEnd
    // ========================================================
    int32_t tdStride = 0, tdCount = 0;
    if (_cachedTdefInfo) {
        tdStride = _cachedTdStride;
        tdCount = _cachedTdCount;
    } else {
        int32_t maxEnd = 0;
        int32_t imgCount = (int32_t)(imgSz / 0x28); // image stride = 0x28
        for (int32_t i = 0; i < imgCount; i++) {
            uint32_t img[10] = {0};
            if (![mem read:imgTable + (uint64_t)i * 0x28 to:img size:0x28]) continue;
            int32_t typeStart = (int32_t)img[2]; // offset 0x08
            int32_t typeCount = (int32_t)img[3]; // offset 0x0C
            int32_t end = typeStart + typeCount;
            if (end > maxEnd) maxEnd = end;
        }

        // Try strides from 0x80 down to 0x30, step 4
        for (int st = 0x80; st >= 0x30; st -= 4) {
            if (tdSz % st == 0 && tdSz / st == maxEnd) {
                tdStride = st;
                break;
            }
        }
        // Fallback: any stride that divides tdSz
        if (!tdStride) {
            for (int st = 0x80; st >= 0x30; st -= 4) {
                if (tdSz % st == 0) {
                    tdStride = st;
                    break;
                }
            }
        }
        if (!tdStride) {
            [self log:[NSString stringWithFormat:@"Cannot detect tdef stride (tdSz=%u maxEnd=%d)", tdSz, maxEnd]];
            _resolving = NO;
            return NO;
        }
        tdCount = (int32_t)(tdSz / tdStride);
        _cachedTdStride = tdStride;
        _cachedTdCount = tdCount;
        _cachedTdefInfo = YES;
    }
    [self log:[NSString stringWithFormat:@"tdef: stride=0x%X count=%d", tdStride, tdCount]];

    // ========================================================
    // Step 5: Find GameFacade type definition index
    // Type def name index is at offset 0x00 of each entry
    // ========================================================
    int32_t gfTdIdx = _cachedTdIdx;
    if (gfTdIdx < 0) {
        for (int32_t i = 0; i < tdCount; i++) {
            uint32_t nameIdx = 0;
            if (![mem read:tdTable + (uint64_t)i * tdStride to:&nameIdx size:4]) continue;
            if ((int32_t)nameIdx == gfStrIdx) {
                gfTdIdx = i;
                break;
            }
        }
        if (gfTdIdx < 0) {
            [self log:@"GameFacade type definition not found"];
            _resolving = NO;
            return NO;
        }
        _cachedTdIdx = gfTdIdx;
    }
    [self log:[NSString stringWithFormat:@"GameFacade tdef idx: %d", gfTdIdx]];

    // ========================================================
    // Step 6: Find MetadataRegistration in binary
    // Pattern: two consecutive uint64 == tdCount
    // Located at MetadataRegistration + 0x50 (typeDefinitionsSizesCount)
    // types pointer is at MetadataRegistration + 0x28
    // ========================================================
    uint64_t typesArray = _cachedTypesArray;
    if (!typesArray) {
        uint64_t needle[2] = {(uint64_t)tdCount, (uint64_t)tdCount};
        uint8_t *nBytes = (uint8_t *)needle;

        uint64_t scanStart = 0x100000000ULL;
        uint64_t scanEnd   = 0x400000000ULL;
        size_t chunkSize = 64 * 1024;
        uint8_t *buf = (uint8_t *)malloc(chunkSize);
        if (!buf) { _resolving = NO; return NO; }

        for (uint64_t addr = scanStart; addr < scanEnd && !typesArray; addr += chunkSize) {
            vm_size_t outSize = 0;
            if (vm_read_overwrite(mem.targetTask, addr, chunkSize, (vm_address_t)buf, &outSize) != KERN_SUCCESS)
                continue;

            for (size_t i = 0; i + 16 <= outSize; i += 8) {
                if (memcmp(buf + i, nBytes, 16) == 0) {
                    // Found pattern at addr+i = MetadataRegistration + 0x50
                    // types pointer at (addr+i) - 0x28
                    uint64_t typesPtr = 0;
                    uint64_t candidate = (addr + i) - 0x28;
                    if ([mem read:candidate to:&typesPtr size:8] && typesPtr > 0x100000000) {
                        // Verify: first entry should be a valid pointer
                        uint64_t first = 0;
                        if ([mem read:typesPtr to:&first size:8] && first > 0x100000000) {
                            typesArray = typesPtr;
                            [self log:[NSString stringWithFormat:@"MetadataRegistration @ 0x%llX", candidate]];
                            break;
                        }
                    }
                }
            }
            usleep(200);
        }
        free(buf);
        if (!typesArray) {
            [self log:@"MetadataRegistration not found"];
            _resolving = NO;
            return NO;
        }
        _cachedTypesArray = typesArray;
    }
    [self log:[NSString stringWithFormat:@"Types array: 0x%llX", typesArray]];

    // ========================================================
    // Step 7: Get GameFacade's Il2CppType from types array
    // types[tdIdx] → Il2CppType*
    // ========================================================
    uint64_t gfType = 0;
    if (![mem read:typesArray + (uint64_t)gfTdIdx * 8 to:&gfType size:8] || !gfType) {
        [self log:@"Cannot read GameFacade Il2CppType"];
        _resolving = NO;
        return NO;
    }
    [self log:[NSString stringWithFormat:@"GameFacade Il2CppType: 0x%llX", gfType]];

    // ========================================================
    // Step 8: Get class pointer from Il2CppType
    // Il2CppType->data.klass at offset 0x00 (for CLASS type)
    // ========================================================
    uint64_t gfClass = 0;
    if (![mem read:gfType to:&gfClass size:8] || !gfClass) {
        [self log:@"Cannot read class pointer from Il2CppType"];
        _resolving = NO;
        return NO;
    }
    [self log:[NSString stringWithFormat:@"GameFacade class: 0x%llX", gfClass]];

    // ========================================================
    // Step 9: Get static_fields from class
    // Il2CppClass.static_fields at offset 0xB8
    // ========================================================
    uint64_t staticFields = 0;
    if (![mem read:gfClass + 0xB8 to:&staticFields size:8] || !staticFields) {
        [self log:@"Cannot read static_fields from class"];
        _resolving = NO;
        return NO;
    }
    [self log:[NSString stringWithFormat:@"GameFacade static_fields: 0x%llX", staticFields]];

    // ========================================================
    // Step 10: Read CurrentMatchGame (static_fields + 0x8)
    // This is a MatchGame* pointer (null if not in match)
    // ========================================================
    uint64_t currentMatch = 0;
    if (![mem read:staticFields + 0x8 to:&currentMatch size:8] || !currentMatch) {
        [self log:@"CurrentMatchGame is NULL (not in match yet?)"];
        _resolved = YES;      // resolve succeeded structurally; just not in match
        _resolving = NO;
        return NO;
    }
    _matchInstance = currentMatch;
    [self log:[NSString stringWithFormat:@"CurrentMatchGame: 0x%llX", _matchInstance]];

    // ========================================================
    // Step 11: Find entity list
    // MatchGame.m_ReplicationEntitis at offset 0xC0
    // Type: Dictionary<uint, ReplicationEntity>
    // Dictionary layout: entries@0x08, count@0x10
    // ========================================================
    uint64_t entityDict = 0;
    if ([mem read:_matchInstance + 0xC0 to:&entityDict size:8] && entityDict) {
        _entityList = entityDict;

        // Read Dictionary fields
        uint64_t entries = 0;
        int32_t count = 0;
        [mem read:entityDict + 0x08 to:&entries size:8];
        [mem read:entityDict + 0x10 to:&count size:4];

        [self log:[NSString stringWithFormat:@"m_ReplicationEntitis: 0x%llX (entries=0x%llX count=%d)",
                    entityDict, entries, count]];
    } else {
        // Fallback: scan match instance for entity list heuristic
        [self log:@"m_ReplicationEntitis not at 0xC0, scanning..."];
        for (int offset = 0x10; offset < 0x200; offset += 8) {
            uint64_t ptr = 0;
            [mem read:_matchInstance + offset to:&ptr size:8];
            if (ptr && ptr > 0x100000000) {
                int32_t cnt = 0;
                // Try Dictionary count at +0x10
                [mem read:ptr + 0x10 to:&cnt size:4];
                if (cnt >= 1 && cnt <= 500) {
                    _entityList = ptr;
                    [self log:[NSString stringWithFormat:@"Found entity dict at match+0x%X: 0x%llX (count=%d)",
                                offset, ptr, cnt]];
                    break;
                }
                // Try List count at +0x18
                [mem read:ptr + 0x18 to:&cnt size:4];
                if (cnt >= 1 && cnt <= 500) {
                    _entityList = ptr;
                    [self log:[NSString stringWithFormat:@"Found entity list at match+0x%X: 0x%llX (count=%d)",
                                offset, ptr, cnt]];
                    break;
                }
            }
        }
    }

    // ========================================================
    // Step 12: Find local player from entity list
    // For Dictionary: iterate entries, each entry has value at some offset
    // ========================================================
    if (_entityList) {
        uint64_t entries = 0;
        int32_t count = 0;
        [mem read:_entityList + 0x08 to:&entries size:8];
        [mem read:_entityList + 0x10 to:&count size:4];

        if (entries && count > 0 && count <= 500) {
            // Dictionary<uint, ReplicationEntity> entry layout:
            // Option A (with padding): hashCode(4) next(4) key(4) pad(4) value(8) = 24 bytes
            // Option B (no padding):   hashCode(4) next(4) key(4) value(8) = 20 bytes
            // Try 24-byte entries first
            for (int entrySize = 24; entrySize >= 20 && !_localPlayer; entrySize -= 4) {
                for (int i = 0; i < count && i < 100; i++) {
                    uint64_t entryAddr = entries + (uint64_t)i * entrySize;
                    uint64_t entity = 0;
                    // value is at entry + (entrySize - 8)
                    [mem read:entryAddr + (entrySize - 8) to:&entity size:8];
                    if (entity && entity > 0x100000000) {
                        // Verify it looks like a valid entity (check Entity.m_CachedTransform at +0x58)
                        uint64_t transform = 0;
                        [mem read:entity + OFF_ENTITY_TRANSFORM to:&transform size:8];
                        if (transform && transform > 0x100000000) {
                            _localPlayer = entity;
                            [self log:[NSString stringWithFormat:@"Local player (entry %d): 0x%llX", i, entity]];
                            break;
                        }
                    }
                }
            }

            // Fallback: try List layout (items@0x10, count@0x18)
            if (!_localPlayer) {
                uint64_t items = 0;
                int32_t listCount = 0;
                [mem read:_entityList + 0x10 to:&items size:8];
                [mem read:_entityList + 0x18 to:&listCount size:4];
                if (items && listCount > 0 && listCount <= 500) {
                    uint64_t first = 0;
                    [mem read:items to:&first size:8];
                    if (first && first > 0x100000000) {
                        _localPlayer = first;
                        [self log:[NSString stringWithFormat:@"Local player (list[0]): 0x%llX", first]];
                    }
                }
            }
        }
    }

    _resolved = YES;
    _resolving = NO;
    [self log:[NSString stringWithFormat:@"Resolve DONE. match=0x%llX list=0x%llX local=0x%llX",
                _matchInstance, _entityList, _localPlayer]];

    return (_matchInstance != 0);
}

// ============================================================
// UPDATE PLAYERS — read entity list and build FFPlayer array
// ============================================================
- (NSArray<FFPlayer *> *)updatePlayers {
    NSMutableArray<FFPlayer *> *players = [NSMutableArray array];

    if (!_resolved) [self resolve];
    if (!_entityList) return players;

    FFMemory *mem = [FFMemory shared];

    // Try Dictionary layout first: entries@0x08, count@0x10
    uint64_t entries = 0;
    int32_t count = 0;
    [mem read:_entityList + 0x08 to:&entries size:8];
    [mem read:_entityList + 0x10 to:&count size:4];

    BOOL isDictionary = (entries && count > 0 && count <= 500);

    if (!isDictionary) {
        // Try List layout: items@0x10, count@0x18
        [mem read:_entityList + 0x10 to:&entries size:8];
        [mem read:_entityList + 0x18 to:&count size:4];
        isDictionary = NO;
    }

    if (!entries || count <= 0 || count > 500) {
        return players;
    }

    [self log:[NSString stringWithFormat:@"Reading %d entities from 0x%llX (%@)",
                count, entries, isDictionary ? @"Dictionary" : @"List"]];

    if (isDictionary) {
        // Dictionary<uint, ReplicationEntity> iteration
        // Entry: hashCode(4) next(4) key(4) [pad(4)] value(8)
        for (int entrySize = 24; entrySize >= 20; entrySize -= 4) {
            if (players.count > 0) break; // already found with this size

            for (int i = 0; i < count; i++) {
                uint64_t entryAddr = entries + (uint64_t)i * entrySize;
                uint64_t entity = 0;
                [mem read:entryAddr + (entrySize - 8) to:&entity size:8];

                if (entity && entity > 0x100000000) {
                    FFPlayer *p = [FFPlayer new];
                    [p updateFromAddress:entity];
                    if (p.address && p.address != _localPlayer) {
                        [players addObject:p];
                    }
                }
            }
        }
    } else {
        // List<T> iteration: each item is a pointer
        for (int i = 0; i < count; i++) {
            uint64_t entity = 0;
            [mem read:entries + (uint64_t)i * 8 to:&entity size:8];
            if (entity && entity > 0x100000000) {
                FFPlayer *p = [FFPlayer new];
                [p updateFromAddress:entity];
                if (p.address && p.address != _localPlayer) {
                    [players addObject:p];
                }
            }
        }
    }

    NSLog(@"[GameReader] Found %lu players", (unsigned long)players.count);
    return players;
}

// ============================================================
// LOCAL PLAYER
// ============================================================
- (FFPlayer *)localPlayer {
    if (!_localPlayer) [self resolve];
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

// ============================================================
// CAMERA MATRIX — heuristic scan for view-projection matrix
// ============================================================
- (void)cameraMatrix:(float *)outMatrix {
    // Try to find camera via GameFacade.CurrentGame or similar
    // For now, scan memory for a perspective projection matrix pattern

    FFMemory *mem = [FFMemory shared];

    // Find "Camera" string and its class static fields
    uint64_t camStr = [self scanForPattern:(uint8_t[]){'C','a','m','e','r','a',0}
                                      mask:"xxxxxx?" length:7
                                 startAddr:0x100000000ULL endAddr:0x400000000ULL];
    if (!camStr) return;

    // Search for a pointer to this string in class structures
    // Then read static_fields and find Camera.main
    // This is a simplified heuristic
    uint8_t ptrBytes[8];
    for (int i = 0; i < 8; i++) ptrBytes[i] = (camStr >> (i * 8)) & 0xFF;

    uint64_t camRef = [self scanForPattern:ptrBytes mask:"????????" length:8
                                 startAddr:0x100000000ULL endAddr:0x400000000ULL];
    if (!camRef) return;

    uint64_t staticFields = 0;
    [mem read:camRef + OFF_KLASS_STATIC_FIELDS to:&staticFields size:8];
    if (!staticFields) return;

    uint64_t mainCamera = 0;
    [mem read:staticFields to:&mainCamera size:8];
    if (!mainCamera) return;

    // Scan for view-projection matrix (first element ~1.0 for perspective)
    for (int off = 0x200; off < 0x800; off += 4) {
        float test[16];
        [mem read:mainCamera + off to:test size:64];
        if (fabsf(test[0] - 1.0f) < 0.1f && fabsf(test[5] - 1.0f) < 0.1f) {
            memcpy(outMatrix, test, 64);
            return;
        }
    }
}

// ============================================================
// LOCAL POSITION — read transform position
// ============================================================
- (void)localPosition:(float *)outPos {
    if (!_localPlayer) return;

    FFMemory *mem = [FFMemory shared];
    uint64_t transform = 0;
    [mem read:_localPlayer + OFF_ENTITY_TRANSFORM to:&transform size:8];
    if (transform) {
        uint64_t go = 0;
        [mem read:transform + OFF_GO_TRANSFORM to:&go size:8];
        if (go) {
            [mem read:go + OFF_TRANSFORM_POS to:outPos size:12];
        }
    }
}

@end
