#import "FFGameReader.h"
#import "FFGame.h"
#import "FFMemory.h"
#import "FFCore.h"
#import "FFOffsets.h"
#include <math.h>
#include <string.h>
#ifndef memmem
extern "C" void *memmem(const void *haystack, size_t haystackLen,
                        const void *needle, size_t needleLen);
#endif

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
    uint64_t _cachedClassAddr;    // GameFacade Il2CppClass (name-scan result)
    uint64_t _staticFieldsAddr;   // GameFacade static_fields block
    CFAbsoluteTime _lastFailAt;   // resolve backoff (anti-spam)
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
    // Backoff: max 1 retry / 2s after a failure (anti-spam)
    if (_lastFailAt > 0 && (CFAbsoluteTimeGetCurrent() - _lastFailAt) < 2.0) return NO;

    FFMemory *mem = [FFMemory shared];
    if (!mem.attached) return NO;   // detached: silent, no log spam

    _resolving = YES;
    _lastFailAt = CFAbsoluteTimeGetCurrent();  // attempt stamp, cleared on success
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
    // Step 6: Locate GameFacade Il2CppClass via name-pointer scan
    // class->name / class->namespaze point INTO the mapped metadata
    // string heap, whose addresses we already know:
    //   S_name = strTable + nameIndex
    //   S_ns   = strTable + namespaceIndex
    // Scan process memory for the 8-byte value S_name, then validate
    // that +8 (or nameOff+8) equals S_ns. No MetadataRegistration needed.
    // ========================================================
    uint64_t gfClass = _cachedClassAddr;
    if (!gfClass) {
        uint32_t nsIdx = 0;
        [mem read:tdTable + (uint64_t)gfTdIdx * tdStride + 4 to:&nsIdx size:4];
        uint64_t nameStrAddr = strTable + (uint64_t)gfStrIdx;
        uint64_t nsStrAddr   = strTable + (uint64_t)nsIdx;
        [self log:[NSString stringWithFormat:@"Class scan: name@0x%llX ns@0x%llX (\"%s\")",
                    nameStrAddr, nsStrAddr, "GameFacade"]];

        uint8_t needle[8];
        memcpy(needle, &nameStrAddr, 8);

        uint64_t ranges[4][2] = {
            {0x100000000ULL, 0x140000000ULL},
            {0x140000000ULL, 0x1C0000000ULL},
            {0x1C0000000ULL, 0x400000000ULL},
            {0x400000000ULL, 0x800000000ULL},
        };
        size_t chunkSize = 256 * 1024;
        uint8_t *buf = (uint8_t *)malloc(chunkSize);
        if (!buf) { _resolving = NO; return NO; }

        for (int r = 0; r < 4 && !gfClass; r++) {
            uint64_t scanStart = ranges[r][0], scanEnd = ranges[r][1];
            [self log:[NSString stringWithFormat:@"Scanning %llX-%llX ...", scanStart, scanEnd]];
            uint64_t chunkNo = 0;
            for (uint64_t addr = scanStart; addr < scanEnd && !gfClass; addr += (chunkSize - 8)) {
                vm_size_t outSize = 0;
                if (vm_read_overwrite(mem.targetTask, addr, chunkSize, (vm_address_t)buf, &outSize) != KERN_SUCCESS)
                    continue;
                if (outSize < 8) continue;

                uint8_t *p = buf;
                size_t remain = (size_t)outSize;
                while (remain >= 8 && !gfClass) {
                    uint8_t *hit = (uint8_t *)memmem(p, remain, needle, 8);
                    if (!hit) break;
                    uint64_t hitAddr = addr + (uint64_t)(hit - buf);
                    // Validate candidate class structs: name at nameOff, ns at nameOff+8
                    for (int nameOff = 8; nameOff <= 32 && !gfClass; nameOff += 8) {
                        uint64_t K = hitAddr - (uint64_t)nameOff;
                        if (K < 0x100000000ULL) continue;
                        uint64_t ns = 0;
                        if ([mem read:K + nameOff + 8 to:&ns size:8] && ns == nsStrAddr) {
                            uint64_t image = 0;
                            [mem read:K to:&image size:8];
                            if (image >= 0x100000000ULL && image <= 0x800000000ULL) {
                                gfClass = K;
                                [self log:[NSString stringWithFormat:@"GameFacade class: 0x%llX (nameOff=%d)", K, nameOff]];
                                break;
                            }
                        }
                    }
                    p = hit + 1;
                    remain = (size_t)outSize - (size_t)(p - buf);
                }
                // throttle: 1 sleep per 16 chunks (4MB)
                if ((++chunkNo & 0xF) == 0) usleep(200);
            }
            if (!gfClass) [self log:[NSString stringWithFormat:@"  not in %llX-%llX", scanStart, scanEnd]];
        }
        free(buf);
        if (!gfClass) {
            [self log:@"GameFacade class not found (name scan)"];
            _resolving = NO;
            return NO;
        }
        _cachedClassAddr = gfClass;
    }

    // ========================================================
    // Step 7: static_fields from Il2CppClass (offset 0xB8 for v29+)
    // ========================================================
    uint64_t staticFields = 0;
    [mem read:gfClass + 0xB8 to:&staticFields size:8];
    if (!staticFields || staticFields < 0x100000000ULL || staticFields > 0x800000000ULL) {
        // Fallback: probe nearby offsets for a readable heap block
        uint64_t found = 0;
        for (uint32_t off = 0x60; off <= 0x150 && !found; off += 8) {
            uint64_t cand = 0;
            if (![mem read:gfClass + off to:&cand size:8]) continue;
            if (cand < 0x100000000ULL || cand > 0x800000000ULL) continue;
            uint64_t probe = 0;
            if ([mem read:cand + 0x10 to:&probe size:8]) {
                found = cand;
                [self log:[NSString stringWithFormat:@"static_fields via scan @ class+0x%X", off]];
            }
        }
        staticFields = found;
    }
    if (!staticFields) {
        [self log:@"Cannot read static_fields from class"];
        _resolving = NO;
        return NO;
    }
    _staticFieldsAddr = staticFields;
    [self log:[NSString stringWithFormat:@"GameFacade static_fields: 0x%llX", staticFields]];

    // ========================================================
    // Step 10: Read CurrentMatchGame (static_fields + 0x8)
    // This is a MatchGame* pointer (null if not in match)
    // ========================================================
    uint64_t currentMatch = 0;
    [mem read:staticFields + 0x8 to:&currentMatch size:8];
    if (currentMatch && (currentMatch < 0x100000000ULL || currentMatch > 0x800000000ULL)) {
        [self log:[NSString stringWithFormat:@"CurrentMatchGame garbage 0x%llX (bad static_fields?)", currentMatch]];
        currentMatch = 0;
    }
    if (!currentMatch) {
        [self log:@"CurrentMatchGame is NULL (not in match yet?)"];
        _resolved = YES;      // resolve succeeded structurally; just not in match
        _resolving = NO;
        _lastFailAt = 0;      // structural success — clear backoff
        return NO;
    }
    _matchInstance = currentMatch;
    [self log:[NSString stringWithFormat:@"CurrentMatchGame: 0x%llX", _matchInstance]];

    // ========================================================
    // Step 11: Find entity list
    // MatchGame.m_ReplicationEntitis at offset 0xC0
    // Type: Dictionary<uint, ReplicationEntity>
    // Dictionary: header 0x10 + _entries@0x18 + _count@0x20
    // ========================================================
    uint64_t entityDict = 0;
    [mem read:_matchInstance + 0xC0 to:&entityDict size:8];
    if (entityDict >= 0x100000000ULL && entityDict <= 0x800000000ULL) {
        _entityList = entityDict;

        uint64_t entries = 0;
        int32_t count = 0;
        [mem read:entityDict + 0x18 to:&entries size:8];
        [mem read:entityDict + 0x20 to:&count size:4];

        [self log:[NSString stringWithFormat:@"m_ReplicationEntitis: 0x%llX (entries=0x%llX count=%d)",
                    entityDict, entries, count]];
    } else {
        // Fallback: scan match instance for a dict-like object
        [self log:@"m_ReplicationEntitis not at 0xC0, scanning..."];
        for (int offset = 0x10; offset < 0x200; offset += 8) {
            uint64_t ptr = 0;
            [mem read:_matchInstance + offset to:&ptr size:8];
            if (ptr > 0x100000000ULL && ptr < 0x800000000ULL) {
                uint64_t e2 = 0;
                int32_t c2 = 0;
                if ([self readDict:ptr entries:&e2 count:&c2]) {
                    _entityList = ptr;
                    [self log:[NSString stringWithFormat:@"Found entity dict at match+0x%X: 0x%llX (count=%d)",
                                offset, ptr, c2]];
                    break;
                }
            }
        }
    }

    [self resolveLocal];

    _resolved = YES;
    _resolving = NO;
    _lastFailAt = 0;
    [self log:[NSString stringWithFormat:@"Resolve DONE. match=0x%llX list=0x%llX local=0x%llX",
                _matchInstance, _entityList, _localPlayer]];

    return (_matchInstance != 0);
}


// ============================================================
// Dictionary reader — dump.cs field order with IL2CPP object
// header (0x10): _buckets@0x10, _entries@0x18, _count@0x20.
// Device evidence: +0x08=monitor(0), +0x10=_buckets ptr (its low
// 32 bits were misread as garbage count 801645120).
// ============================================================
- (BOOL)readDict:(uint64_t)dict entries:(uint64_t *)entries count:(int32_t *)count {
    if (!dict || dict < 0x100000000ULL || dict > 0x800000000ULL) return NO;
    FFMemory *mem = [FFMemory shared];
    uint64_t e = 0;
    int32_t c = 0;
    // Layout A (correct): _entries @+0x18, _count @+0x20
    [mem read:dict + 0x18 to:&e size:8];
    [mem read:dict + 0x20 to:&c size:4];
    if (e >= 0x100000000ULL && e <= 0x800000000ULL && c > 0 && c <= 1000) {
        *entries = e; *count = c; return YES;
    }
    // Layout B (legacy): entries @+0x08, count @+0x10
    [mem read:dict + 0x08 to:&e size:8];
    [mem read:dict + 0x10 to:&c size:4];
    if (e >= 0x100000000ULL && e <= 0x800000000ULL && c > 0 && c <= 1000) {
        *entries = e; *count = c; return YES;
    }
    return NO;
}

// ============================================================
// STEP 12 — find local player from entity list (re-runnable)
// ============================================================
- (void)resolveLocal {
    FFMemory *mem = [FFMemory shared];
    if (!mem.attached || !_entityList) return;

    // Local player candidates:
    //  1) MatchGame.m_Match (0x90) -> JMAGGLCNGIG + 0xD8 (single protected Player field)
    //  2) entity with MainCameraTransform @0x3E8 non-null (camera owner = local)
    //  3) first entity with valid transform (legacy fallback)
    uint64_t localCand = 0;
    uint64_t matchObj = 0;
    if (_matchInstance &&
        [mem read:_matchInstance + 0x90 to:&matchObj size:8] &&
        matchObj > 0x100000000ULL && matchObj < 0x800000000ULL) {
        [mem read:matchObj + 0xD8 to:&localCand size:8];
        if (localCand < 0x100000000ULL || localCand > 0x800000000ULL) localCand = 0;
    }

    uint64_t entries = 0;
    int32_t count = 0;
    BOOL isDict = [self readDict:_entityList entries:&entries count:&count];
    if (!isDict) {
        // List layout: _items@0x10, _size@0x18
        [mem read:_entityList + 0x10 to:&entries size:8];
        [mem read:_entityList + 0x18 to:&count size:4];
        if (entries < 0x100000000ULL || entries > 0x800000000ULL || count <= 0 || count > 1000) return;
        isDict = NO;
    }

    uint64_t firstValid = 0;
    uint64_t camLocal = 0;

    for (int pass = 0; pass < 2 && !_localPlayer; pass++) {
        int entrySize = (pass == 0) ? 24 : 20;   // Dictionary Entry: try padded then packed
        if (!isDict) entrySize = 8;              // List: pointer array

        for (int i = 0; i < count && i < 1000; i++) {
            uint64_t entity = 0;
            if (isDict) {
                uint64_t entryAddr = entries + (uint64_t)i * entrySize;
                [mem read:entryAddr + (entrySize - 8) to:&entity size:8];
            } else {
                [mem read:entries + (uint64_t)i * 8 to:&entity size:8];
            }
            if (entity < 0x100000000ULL || entity > 0x800000000ULL) continue;

            uint64_t transform = 0;
            [mem read:entity + OFF_ENTITY_TRANSFORM to:&transform size:8];
            if (transform < 0x100000000ULL) continue;

            if (!firstValid) firstValid = entity;

            // Candidate 1: exact match with Match's Player field
            if (localCand && entity == localCand) {
                _localPlayer = entity;
                [self log:[NSString stringWithFormat:@"Local player (Match+0xD8): 0x%llX", entity]];
                break;
            }
            // Candidate 2: owns the main camera transform
            if (!camLocal) {
                uint64_t cam = 0;
                [mem read:entity + 0x3E8 to:&cam size:8];
                if (cam > 0x100000000ULL && cam < 0x800000000ULL) camLocal = entity;
            }
        }
        if (!isDict) break;  // list layout: single pass (entrySize fixed)
    }

    if (!_localPlayer && localCand) {
        uint64_t tr = 0;
        [mem read:localCand + OFF_ENTITY_TRANSFORM to:&tr size:8];
        if (tr > 0x100000000ULL) {
            _localPlayer = localCand;
            [self log:[NSString stringWithFormat:@"Local player (Match+0xD8 direct): 0x%llX", localCand]];
        }
    }
    if (!_localPlayer && camLocal) {
        _localPlayer = camLocal;
        [self log:[NSString stringWithFormat:@"Local player (MainCamera): 0x%llX", camLocal]];
    }
    if (!_localPlayer && firstValid) {
        _localPlayer = firstValid;
        [self log:[NSString stringWithFormat:@"Local player (first entity): 0x%llX", firstValid]];
    }
}

// ============================================================
// UPDATE PLAYERS — read entity list and build FFPlayer array
// ============================================================
- (NSArray<FFPlayer *> *)updatePlayers {
    NSMutableArray<FFPlayer *> *players = [NSMutableArray array];

    FFMemory *mem = [FFMemory shared];
    if (!mem.attached) return players;   // detached: silent
    if (!_resolved) {
        if (![self resolve]) return players;
    }

    // Detect match enter/leave: re-read CurrentMatchGame each tick
    if (_staticFieldsAddr) {
        uint64_t m = 0;
        [mem read:_staticFieldsAddr + 0x8 to:&m size:8];
        if (m && (m < 0x100000000ULL || m > 0x800000000ULL)) m = 0;
        if (m != _matchInstance) {
            _matchInstance = m;
            _entityList = 0;
            _localPlayer = 0;
            _resolved = NO;   // re-run (fast: class/static/tdef all cached)
            if (![self resolve]) return players;
        }
    }

    // Local player may not have been in the dict yet (late join) — retry
    if (_entityList && !_localPlayer) [self resolveLocal];

    if (!_entityList) return players;

    // Dictionary: _entries@0x18, _count@0x20 (header 0x10)
    uint64_t entries = 0;
    int32_t count = 0;
    BOOL isDictionary = [self readDict:_entityList entries:&entries count:&count];

    if (!isDictionary) {
        // Try List layout: _items@0x10, _size@0x18
        [mem read:_entityList + 0x10 to:&entries size:8];
        [mem read:_entityList + 0x18 to:&count size:4];
        if (entries < 0x100000000ULL || entries > 0x800000000ULL || count <= 0 || count > 1000) {
            return players;
        }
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

                if (entity >= 0x100000000ULL && entity <= 0x800000000ULL) {
                    uint64_t tr = 0;
                    [mem read:entity + OFF_ENTITY_TRANSFORM to:&tr size:8];
                    if (tr < 0x100000000ULL) continue;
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
            if (entity >= 0x100000000ULL && entity <= 0x800000000ULL) {
                uint64_t tr = 0;
                [mem read:entity + OFF_ENTITY_TRANSFORM to:&tr size:8];
                if (tr < 0x100000000ULL) continue;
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
