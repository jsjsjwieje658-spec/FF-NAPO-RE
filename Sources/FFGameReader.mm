#import "FFGameReader.h"
#import "FFGame.h"
#import "FFMemory.h"
#import "FFCore.h"
#import "FFConfig.h"
#import "FFOffsets.h"
#import <UIKit/UIKit.h>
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

    // Position/camera calibration (6r): engine Transform fields are stripped
    // from metadata — native layout unknown → probe candidates once per match.
    uint64_t _camMgr;             // MatchGame.m_CameraControllerManager
    int      _posOffset;          // native world-pos X offset (calibrated)
    int      _posOffZ;            // scattered layout: x@_posOffset y@_posOffY z@_posOffZ
    int      _posOffY;
    FFVector3 _camPos;            // native camera world position (calibrated)
    uint64_t _camNat;             // camera transform native (per-tick refresh)
    int      _camPosOff;          // offset where the camera position lives
    NSString *_localName;         // local player's name (world-avatar match)
    BOOL     _camCalibrated;      // per-match calibration done
    BOOL     _posProbeLogged;     // probe dump once per match
    float    _screenW, _screenH;  // app screen (projection target)
    int      _localTeam;          // local player team id
    CFAbsoluteTime _lastCalibAt;  // calibrate retry throttle (5 s)
    int      _calibAttempts;      // per-match attempt counter (verbose ≤2, give up at 3)
    uint64_t _probeNats[6];       // native transforms (collected each tick)
    int      _probeSrc[6];        // 0=list 1=entity-dict 2=player-dict 3=local 4=backup(dict)
    uint64_t _probeEnt[6];        // managed entity each probe came from
    int      _probeNatN;
    uint64_t _playerKlass;        // il2CppClass* of local (== Player klass filter)
    uint64_t _matchObj;           // JMAGGLCNGIG (Match+0x90): holds List<Player>s
    BOOL     _srcLogged;          // per-match player-source stats emitted
}

+ (instancetype)shared {
    static FFGameReader *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [self new];
        inst->_cachedTdIdx = -1;
        CGRect sc = [UIScreen mainScreen].bounds;
        inst->_screenW = sc.size.width;
        inst->_screenH = sc.size.height;
        inst->_posOffset = 0;   // stale persisted offsets were lobby garbage
        inst->_posOffZ = 0;
        inst->_posOffY = 0;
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

    // ========================================================
    // Camera controller manager (dump-verified: MatchGame+0xD8)
    // ========================================================
    uint64_t mgr = 0;
    [mem read:_matchInstance + OFF_MATCH_CAMERA_MANAGER to:&mgr size:8];
    if (mgr > 0x100000000ULL && mgr < 0x800000000ULL) {
        _camMgr = mgr;
        uint64_t camObj = 0;
        [mem read:mgr + OFF_CAMMGR_CAMERA to:&camObj size:8];
        [self log:[NSString stringWithFormat:@"CameraControllerManager: 0x%llX Camera*: 0x%llX",
                    mgr, camObj]];
    } else {
        _camMgr = 0;
        [self log:@"CameraControllerManager not at Match+0xD8"];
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
    _matchObj = (matchObj > 0x100000000ULL && matchObj < 0x800000000ULL) ? matchObj : 0;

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

    // ---- Local = known Player instance: capture klass + prove hp/name offsets ----
    if (_localPlayer && !_playerKlass) {
        uint64_t k = 0;
        [mem read:_localPlayer to:&k size:8];
        if (k > 0x100000000ULL && k < 0x800000000ULL) {
            _playerKlass = k;
            [self log:[NSString stringWithFormat:@"Lklass=0x%llX (Player filter)", k]];
        }
        // Raw ints around hp: attr+0xC0..+0xF4 (hp 0xE4 / max 0xE8 per dump)
        uint64_t attr = 0;
        [mem read:_localPlayer + OFF_PLAYER_ATTR to:&attr size:8];
        if (attr > 0x100000000ULL && attr < 0x800000000ULL) {
            int32_t raw[14] = {0};
            [mem read:attr + 0xC0 to:raw size:56];
            [self log:[NSString stringWithFormat:
                @"Lattr=0x%llX C0-D8: %d %d %d %d %d %d %d | DC-F4: %d %d %d %d %d %d %d",
                attr, raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6],
                raw[7], raw[8], raw[9], raw[10], raw[11], raw[12], raw[13]]];
        } else {
            [self log:[NSString stringWithFormat:@"Lattr=INVALID 0x%llX", attr]];
        }
        // Name proof: Player.OriginalNickName@0x498 must be an IL2CPP string
        uint64_t np = 0;
        [mem read:_localPlayer + OFF_PLAYER_NAME to:&np size:8];
        if (np > 0x100000000ULL && np < 0x800000000ULL) {
            int32_t len = 0;
            [mem read:np + 0x10 to:&len size:4];
            if (len > 0 && len <= 64) {
                int n = len < 32 ? len : 32;
                uint16_t chars[32] = {0};
                [mem read:np + 0x14 to:chars size:(size_t)n * 2];
                char ascii[33] = {0};
                for (int i = 0; i < n; i++)
                    ascii[i] = (chars[i] >= 32 && chars[i] < 127) ? (char)chars[i] : '?';
                [self log:[NSString stringWithFormat:@"Lname: len=%d str=%s", len, ascii]];
            } else {
                [self log:[NSString stringWithFormat:@"Lname: ptr=0x%llX len=%d (bad)", np, len]];
            }
            // Store full name — the in-match world avatar carries the same
            // name (roster local's own transform has no position).
            NSString *lns = [mem readIL2CPPString:np];
            if (lns.length >= 1 && lns.length <= 64) _localName = lns;
        } else {
            [self log:[NSString stringWithFormat:@"Lname: ptr=0x%llX (invalid)", np]];
        }

        // ---- PRI pool dump: Player.get_CurHP reads via m_PRIDataPool@+0x70
        //      (disassembled from UnityFramework: ldr x19,[this,#0x70] → invoke),
        //      NOT via PlayerAttributes. Dump every replication var. ----
        uint64_t pool = 0;
        [mem read:_localPlayer + 0x70 to:&pool size:8];
        if (pool > 0x100000000ULL && pool < 0x800000000ULL) {
            uint64_t items = 0;
            int32_t maxVar = 0;
            [mem read:pool + 0x10 to:&items size:8];
            [mem read:pool + 0x18 to:&maxVar size:4];
            int32_t alen = 0;
            if (items > 0x100000000ULL && items < 0x800000000ULL)
                [mem read:items + 0x18 to:&alen size:4];
            [self log:[NSString stringWithFormat:
                @"PRI: pool=0x%llX items=0x%llX maxVar=%d arrLen=%d",
                pool, items, maxVar, alen]];
            if (items > 0x100000000ULL && items < 0x800000000ULL && alen > 0 && alen <= 300) {
                NSMutableString *line = [NSMutableString stringWithString:@"PRIvars:"];
                for (int i = 0; i < alen; i++) {
                    uint64_t elem = 0;
                    [mem read:items + 0x20 + (uint64_t)i * 8 to:&elem size:8];
                    if (elem < 0x100000000ULL || elem > 0x800000000ULL) continue;
                    int32_t grp = 0; uint64_t val = 0;
                    [mem read:elem + 0x10 to:&grp size:4];
                    [mem read:elem + 0x18 to:&val size:8];
                    [line appendFormat:@" %d:g%d=%d/%.1f", i, grp,
                        (int)(int32_t)(val & 0xFFFFFFFF), *(const float *)&val];
                    if (line.length > 380) { [self log:line]; line = [NSMutableString stringWithString:@"PRIvars+"]; }
                }
                [self log:line];
            }
        } else {
            [self log:[NSString stringWithFormat:@"PRI: pool=INVALID 0x%llX (this+0x70)", pool]];
        }

        // ---- hp pair-candidate scan: PlayerAttributes 0x10..0x160 ----
        if (attr > 0x100000000ULL && attr < 0x800000000ULL) {
            int32_t v[80] = {0};
            [mem read:attr + 0x10 to:v size:320];
            NSMutableString *sc = [NSMutableString stringWithString:@"LattrScan:"];
            for (int i = 0; i < 79; i++) {
                int a = v[i], b = v[i + 1];
                if (a >= 50 && a <= 20000 && b >= a && b <= 20000)
                    [sc appendFormat:@" 0x%X=%d/%d", 0x10 + i * 4, a, b];
            }
            if (sc.length > 10) [self log:sc];
        }
        // ---- hp pair-candidate scan: local Player object 0x10..0x1000 ----
        {
            NSMutableString *sc = [NSMutableString stringWithString:@"LobjScan:"];
            int32_t v[64] = {0};
            for (int base = 0x10; base < 0x1C00; base += 256) {
                [mem read:_localPlayer + base to:v size:256];
                for (int i = 0; i < 63; i++) {
                    int a = v[i], b = v[i + 1];
                    if (a >= 50 && a <= 20000 && b >= a && b <= 20000)
                        [sc appendFormat:@" 0x%X=%d/%d", base + i * 4, a, b];
                }
            }
            if (sc.length > 10) [self log:sc];
        }
    }
}

// ============================================================
// WORLD POSITION — Entity.m_CachedTransform@0x58 (managed)
//   → Object.m_CachedPtr@0x10 (native Transform*)
//   → native + _posOffset (auto-calibrated; engine fields stripped
//      from il2cpp metadata so the offset is probed at runtime).
// ============================================================
// forward decls (defined below the reader helpers)
static BOOL FFValidTripletW(float x, float y, float z);

- (FFVector3)readWorldPos:(uint64_t)entity {
    FFVector3 v = {0, 0, 0};
    if (!entity) return v;
    FFMemory *mem = [FFMemory shared];
    // Path 1 (world entities): chase Transform -> m_CachedPtr -> native
    // and read the locked camera offset (same native-Transform class).
    if (_posOffset > 0) {
        uint64_t tr = 0, nat = 0;
        [mem read:entity + OFF_ENTITY_TRANSFORM to:&tr size:8];
        if (tr >= 0x100000000ULL && tr <= 0x800000000ULL) {
            [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8];
            if (nat >= 0x100000000ULL && nat <= 0x800000000ULL) {
                float fx = 0, fy = 0, fz = 0;
                if ([mem read:nat + _posOffset to:&fx size:4]) {
                    if (_posOffZ > 0) [mem read:nat + _posOffZ to:&fz size:4];
                    if (_posOffY > 0) [mem read:nat + _posOffY to:&fy size:4];
                    if (isfinite(fx) && isfinite(fy) && isfinite(fz)) {
                        if (fy < -200.f || fy > 2000.f) fy = 0.f;
                        // W gate: reject (0,0,0)/config/pointer junk —
                        // callers skip pos=0 instead of drawing origin
                        // boxes (run78 origin-boxes).
                        if (FFValidTripletW(fx, fy, fz)) {
                            v.x = fx; v.y = fy; v.z = fz;
                            return v;
                        }
                    }
                }
            }
        }
    }
    // Path 2 (Player/roster layout): inline position @0xD0 — the local
    // player shows D0:68.5 D4:11.4 D8:17.7 in run81 and lobby avatars
    // were the same in run73. World entities have no float there, so
    // this fails safely to zeros.
    float ix = 0, iy = 0, iz = 0;
    if ([mem read:entity + 0xD0 to:&ix size:4] &&
        [mem read:entity + 0xD4 to:&iy size:4] &&
        [mem read:entity + 0xD8 to:&iz size:4] &&
        isfinite(ix) && isfinite(iy) && isfinite(iz) &&
        FFValidTripletW(ix, iy, iz)) {
        v.x = ix; v.y = iy; v.z = iz;
    }
    return v;
}

// Best-effort runtime klass name: Il2CppClass.name is a plain C string
// (char* into metadata), NOT an il2cpp String — run77 kfn=?/? came from
// reading it as readIL2CPPString. Probe pointer slots +0x10..+0x30, then
// validate as an identifier-ish C string.
static NSString *FFKlassName(FFMemory *mem, uint64_t k) {
    if (!k || k < 0x100000000ULL || k > 0x800000000ULL) return nil;
    for (int off = 0x10; off <= 0x30; off += 8) {
        uint64_t p = 0;
        [mem read:k + (uint64_t)off to:&p size:8];
        if (p < 0x100000000ULL || p > 0x800000000ULL) continue;
        char buf[48] = {0};
        if (![mem read:p to:buf size:47]) continue;
        size_t L = strnlen(buf, 47);
        if (L < 2 || L > 40) continue;
        BOOL ok = ((buf[0] >= 'A' && buf[0] <= 'Z') ||
                   (buf[0] >= 'a' && buf[0] <= 'z') || buf[0] == '_');
        for (size_t i = 0; ok && i < L; i++) {
            char c = buf[i];
            if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                  (c >= '0' && c <= '9') || c == '_' || c == '.' ||
                  c == '`' || c == '+'))
                ok = NO;
        }
        if (ok) {
            buf[L] = 0;
            return [NSString stringWithUTF8String:buf];
        }
    }
    return nil;
}

// Walk runtime klass parent chain (parent ptr among +0x40..+0x58, v31
// layout varies by build) — accept if any hop == the local Player klass.
static BOOL FFIsSubclass(FFMemory *mem, uint64_t k, uint64_t base) {
    if (!k || k < 0x100000000ULL || k > 0x800000000ULL) return NO;
    for (int hop = 0; hop < 5; hop++) {
        uint64_t nxt = 0;
        for (int po = 0; po < 4; po++) {
            uint64_t q = 0;
            [mem read:k + 0x40 + (uint64_t)po * 8 to:&q size:8];
            if (q == base) return YES;
            if (!nxt && q >= 0x100000000ULL && q <= 0x800000000ULL && q != k)
                nxt = q;
        }
        if (!nxt) return NO;
        k = nxt;
    }
    return NO;
}

static BOOL FFValidTriplet(float x, float y, float z) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return NO;
    if (fabsf(x) > 2000.f || fabsf(z) > 2000.f) return NO;  // map + lobby islands
    if (y < -200.f || y > 500.f) return NO;                 // terrain/air/sky range
    // Spread: uniform vectors (1,1,1)/(0.75,…) are scale/config, never positions
    float mn = x < y ? (x < z ? x : z) : (y < z ? y : z);
    float mx = x > y ? (x > z ? x : z) : (y > z ? y : z);
    if (mx - mn < 0.5f) return NO;
    // At least two components ≥1 (kills axis vectors like (0,0,6.9))
    int big = (fabsf(x) >= 1.f) + (fabsf(y) >= 1.f) + (fabsf(z) >= 1.f);
    if (big < 2) return NO;
    return YES;
}

// WIDE variant for the entity offset scan: camera altitude in-match can
// reach ~1500 (aircraft, run77 cam y=1102) so y caps at 2000; axis bound
// 5000 kills pointer-bits-as-float (~42000 this session, ~2400 earlier).
static BOOL FFValidTripletW(float x, float y, float z) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return NO;
    if (fabsf(x) > 5000.f || fabsf(z) > 5000.f) return NO;
    if (y < -200.f || y > 2000.f) return NO;
    float mn = x < y ? (x < z ? x : z) : (y < z ? y : z);
    float mx = x > y ? (x > z ? x : z) : (y > z ? y : z);
    // spread >= 2 (was 0.5): run78 locked config (1.0,1.0,0.0) at 0x128 —
    // real world positions are metres apart, config vectors are not.
    if (mx - mn < 2.f) return NO;
    int big = (fabsf(x) >= 1.f) + (fabsf(y) >= 1.f) + (fabsf(z) >= 1.f);
    if (big < 2) return NO;
    return YES;
}

// Wide probe: EVERY 4 bytes from 0x10 to 0x1FC (the old 0x10-step list
// skipped 0x38/0x48/0x58… — the real position may sit between).
#define FF_PROBE_START 0x10
#define FF_PROBE_END   0x3F4
#define FF_PROBE_STEP  4
#define FF_PROBE_N     (((FF_PROBE_END) - (FF_PROBE_START)) / (FF_PROBE_STEP) + 1)

static void FFHexLine(FFMemory *mem, uint64_t addr, const char *tag, char *out, size_t outSz) {
    uint64_t q[10] = {0};
    [mem read:addr to:q size:80];
    int n = snprintf(out, outSz, "%s:", tag);
    for (int i = 0; i < 10 && n < (int)outSz - 24; i++)
        n += snprintf(out + n, outSz - n, " %016llX", q[i]);
}

// Compact "interesting float" dump: every 4 bytes 0x10..0x1FC, printing
// only finite non-zero values — lets us spot the position triplet offline
// even when the validity filter rejects it (lobby origin, odd ranges…).
static void FFFloatLine(FFMemory *mem, uint64_t addr, const char *tag, char *out, size_t outSz) {
    int n = snprintf(out, outSz, "%s:", tag);
    int shown = 0;
    for (int off = 0x10; off <= 0x3FC && n < (int)outSz - 18; off += 4) {
        float v = 0;
        if (![mem read:addr + off to:&v size:4]) continue;
        if (!isfinite(v) || fabsf(v) < 0.0001f || fabsf(v) > 1e7f) continue;
        n += snprintf(out + n, outSz - n, " %X:%.1f", off, v);
        shown++;
    }
    if (shown == 0) snprintf(out, outSz, "%s: (all zero/inf)", tag);
}

// ============================================================
// CALIBRATE — multi-entity distinctness scoring.
// Real player positions DIFFER across entities; static config
// vectors repeat identically. Score every 4-byte offset over the
// player natives collected this tick (_probeNats, attr-filtered)
// + the camera transform. The local player alone is unreliable:
// in the lobby its transform sits at the origin (0,0,0), which
// killed the old local↔camera pairing.
// ============================================================
- (void)calibrate {
    if (_camCalibrated) return;
    CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
    if (_lastCalibAt && nowT - _lastCalibAt < 5.0) return;
    _lastCalibAt = nowT;
    _calibAttempts++;
    BOOL verbose = YES;   // calibrate runs ONLY pre-lock — full diag every try
    FFMemory *mem = [FFMemory shared];

    // Stale persisted offsets from lobby scoring are garbage — clear once.
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"napo.posOff"];

    // --- camera transform native (CameraControllerBase.FFNHBHMNOAP) ---
    uint64_t camNat = 0;
    if (_camMgr) {
        uint64_t arr = 0;
        [mem read:_camMgr + OFF_CAMMGR_CONTROLLERS to:&arr size:8];
        if (arr > 0x100000000ULL && arr < 0x800000000ULL) {
            const int dataOffs[2] = {0x18, 0x20};
            for (int d = 0; d < 2 && !camNat; d++) {
                uint64_t base0 = 0;
                [mem read:arr + dataOffs[d] to:&base0 size:8];
                if (base0 < 0x100000000ULL || base0 > 0x800000000ULL) continue;
                uint64_t cTr = 0;
                [mem read:base0 + OFF_CCB_CAMERA_TRANSFORM to:&cTr size:8];
                if (cTr < 0x100000000ULL || cTr > 0x800000000ULL) continue;
                uint64_t nat = 0;
                [mem read:cTr + OFF_MANAGED_CACHED_PTR to:&nat size:8];
                if (nat > 0x100000000ULL && nat < 0x800000000ULL) camNat = nat;
            }
        }
    }

    if (!camNat) {
        [self log:[NSString stringWithFormat:
            @"CALIB: waiting camera native (try %d)", _calibAttempts]];
        return;
    }

    // --- ensure local's native is among the probe set (dedup) ---
    uint64_t lTr = 0, lNat = 0;
    if (_localPlayer) {
        [mem read:_localPlayer + OFF_ENTITY_TRANSFORM to:&lTr size:8];
        if (lTr > 0x100000000ULL) [mem read:lTr + OFF_MANAGED_CACHED_PTR to:&lNat size:8];
        // NOTE: local is NOT probed — its roster transform has no world
        // position (run77 L flt empty); it only wastes a probe slot that
        // a positioned world-entity backup could use.
    }
    if (_probeNatN == 0) {
        [self log:@"CALIB: no player natives to probe yet"];
        return;   // retry next tick (throttled)
    }

    [self log:[NSString stringWithFormat:
        @"chain: %d natives Ltr=0x%llX Lnat=0x%llX Cnat=0x%llX (try %d)",
        _probeNatN, lTr, lNat, camNat, _calibAttempts]];
    {
        NSMutableString *ps = [NSMutableString stringWithFormat:@"probe:"];
        for (int d = 0; d < _probeNatN; d++) {
            uint64_t k = 0;
            if (_probeEnt[d]) [mem read:_probeEnt[d] to:&k size:8];
            [ps appendFormat:@" [%d]s%d e=0x%llX k=0x%llX",
                d, _probeSrc[d], _probeEnt[d], k];
        }
        [self log:ps];
    }

    if (verbose && lNat) {
        char fl[1200];
        FFFloatLine(mem, lNat, "L flt", fl, sizeof(fl));
        [self log:[NSString stringWithUTF8String:fl]];
        if (_probeNatN > 1) {
            FFFloatLine(mem, _probeNats[0], "E0 flt", fl, sizeof(fl));
            [self log:[NSString stringWithUTF8String:fl]];
        }
        if (_probeNatN > 2) {
            FFFloatLine(mem, _probeNats[1], "E1 flt", fl, sizeof(fl));
            [self log:[NSString stringWithUTF8String:fl]];
        }
        if (camNat) {
            FFFloatLine(mem, camNat, "C flt", fl, sizeof(fl));
            [self log:[NSString stringWithUTF8String:fl]];
        }
    }

    // --- A) entity offset scan — WIDE validity first, camera AFTER:
    // (o,o+4,o+8) on the SAME native must form a plausible world position
    // (|x|,|z|<=5000, y in [-200,2000] for aircraft altitude, spread,
    // big>=2) on >=2 natives with distinct positions. Pointer-bits
    // (~42000 run77) die on the 5000 bound; config vectors on spread.
    int cBestOff = 0, cBestScore = 0, cBestN = 0;
    int rawBestOff = 0, rawBestN = 0;
    char ctop[160]; int ctn = snprintf(ctop, sizeof(ctop), "ctop:");
    for (int off = FF_PROBE_START; off <= 0x3F4; off += FF_PROBE_STEP) {
        int validN = 0, distinctN = 0;
        float sX[6], sZ[6]; int nSeen = 0;
        for (int n = 0; n < _probeNatN; n++) {
            float c3[3];
            if (![mem read:_probeNats[n] + off to:c3 size:12]) continue;
            if (!FFValidTripletW(c3[0], c3[1], c3[2])) continue;
            validN++;
            BOOL dup = NO;
            for (int s = 0; s < nSeen; s++)
                if (fabsf(sX[s] - c3[0]) < 2.f && fabsf(sZ[s] - c3[2]) < 2.f) {
                    dup = YES; break;
                }
            if (!dup && nSeen < 6) {
                sX[nSeen] = c3[0]; sZ[nSeen] = c3[2]; nSeen++; distinctN++;
            }
        }
        if (validN > rawBestN) { rawBestN = validN; rawBestOff = off; }
        if (validN < 2 || distinctN < 2) continue;
        int score = validN * 10 + distinctN * 10;
        if (score > cBestScore) {
            cBestScore = score; cBestOff = off; cBestN = validN;
        }
        if (ctn < 130)
            ctn += snprintf(ctop + ctn, sizeof(ctop) - ctn, " %X=%d", off, score);
    }
    if (verbose) [self log:[NSString stringWithUTF8String:ctop]];

    // run81: was `if (cBestOff > 0)` — with an empty ctop (camera position
    // is unique to the camera native, so validN>=2 never fires) the whole
    // camera block was skipped and calibration waited forever. Resolve the
    // camera whenever camNat exists; the coupled read needs cBestOff, the
    // fallback scan does not.
    if (camNat) {
        // Camera position: SAME offset on the camera transform (same Unity
        // Transform class -> same layout; run77 entity offset 0x58 ==
        // camera position offset 0x58). Coupled read avoids the shifted-
        // window bug (aircraft y=1102 exceeded the old y<=150 cap and the
        // scan grabbed the neighbouring window).
        float cam[3] = {0, 0, 0};
        int camOff = 0;
        if (cBestOff > 0 &&
            [mem read:camNat + (uint64_t)cBestOff to:cam size:12] &&
            FFValidTripletW(cam[0], cam[1], cam[2]) && cam[1] >= 1.f) {
            camOff = cBestOff;
        } else {
            // Fallback: legacy ascending window scan (states where the
            // camera layout differs from the chosen entity offset).
            for (int off = 0x10; off <= 0x3F4 && !camOff; off += 4) {
                float c[3];
                if (![mem read:camNat + (uint64_t)off to:c size:12]) continue;
                // W (spread>=2) + y>=1: rejects config windows like
                // (0.0, 1.0, -0.2) that passed the old inline check.
                if (FFValidTripletW(c[0], c[1], c[2]) && c[1] >= 1.f) {
                    cam[0] = c[0]; cam[1] = c[1]; cam[2] = c[2];
                    camOff = off;
                }
            }
        }
        if (!camOff) {
            [self log:[NSString stringWithFormat:
                @"CALIB wait (try %d): camera window invalid @0x%X",
                _calibAttempts, cBestOff]];
            return;
        }
        [self log:[NSString stringWithFormat:
            @"cam resolved @0x%X (%.1f,%.1f,%.1f)", camOff,
            cam[0], cam[1], cam[2]]];
        // Distance recount vs the TRUE camera (<=2000 — kills leftover
        // pointer triplets, keeps aircraft ground/air entities).
        int validN = 0, distinctN = 0;
        float sX[6], sZ[6]; int nSeen = 0;
        for (int n = 0; n < _probeNatN; n++) {
            float c3[3];
            if (![mem read:_probeNats[n] + cBestOff to:c3 size:12]) continue;
            if (!FFValidTripletW(c3[0], c3[1], c3[2])) continue;
            float dx = c3[0] - cam[0], dy = c3[1] - cam[1], dz = c3[2] - cam[2];
            if (dx * dx + dy * dy + dz * dz > 2000.f * 2000.f) continue;
            validN++;
            BOOL dup = NO;
            for (int s = 0; s < nSeen; s++)
                if (fabsf(sX[s] - c3[0]) < 2.f && fabsf(sZ[s] - c3[2]) < 2.f) {
                    dup = YES; break;
                }
            if (!dup && nSeen < 6) {
                sX[nSeen] = c3[0]; sZ[nSeen] = c3[2]; nSeen++; distinctN++;
            }
        }
        // BOTH camera and entity positions live on native Transforms:
        // readWorldPos chases entity -> Transform -> m_CachedPtr -> native
        // and reads +_posOffset there, while the camera chain ends at the
        // same native Transform class — so the camera's position offset
        // IS the entity position offset. run79: the entity-probe
        // validN>=2 gate never fired (raw entities carry no inline
        // position; only the camera native does) while the camera
        // fallback had already found the true offset — lock on it.
        _posOffset = camOff;
        _posOffY = camOff + 4;
        _posOffZ = camOff + 8;
        _camPos.x = cam[0]; _camPos.y = cam[1]; _camPos.z = cam[2];
        _camNat = camNat;
        _camPosOff = camOff;
        _camCalibrated = YES;
        [self log:[NSString stringWithFormat:
            @"CALIB OK: x=0x%X y=0x%X z=0x%X score=%d validN=%d cam=(%.1f,%.1f,%.1f)@0x%X",
            _posOffset, _posOffY, _posOffZ, cBestScore, validN,
            _camPos.x, _camPos.y, _camPos.z, camOff]];
        return;
    }

    // --- B) scalar scoring — ranks scattered candidates (top: line) ---
    int bestOff = 0, bestScore = 0;
    int zOff = 0, zScore = 0;
    char top[256]; int tn = snprintf(top, sizeof(top), "top:");
    for (int off = FF_PROBE_START; off <= FF_PROBE_END; off += FF_PROBE_STEP) {
        int worldN = 0, distinctN = 0;
        float seen[6]; int nSeen = 0;
        for (int n = 0; n < _probeNatN; n++) {
            float f = 0;
            if (![mem read:_probeNats[n] + off to:&f size:4]) continue;
            if (!isfinite(f) || fabsf(f) < 10.f || fabsf(f) > 20000.f) continue;
            worldN++;
            BOOL dup = NO;
            for (int s = 0; s < nSeen; s++)
                if (fabsf(seen[s] - f) < 2.f) { dup = YES; break; }
            if (!dup && nSeen < 6) { seen[nSeen++] = f; distinctN++; }
        }
        if (worldN < 2 || distinctN < 2) continue;
        int score = worldN * 10 + distinctN * 10;
        if (score > bestScore) {
            zOff = bestOff; zScore = bestScore;
            bestScore = score;
            bestOff = off;
        } else if (score > zScore) {
            zScore = score;
            zOff = off;
        }
        if (tn < 200)
            tn += snprintf(top + tn, sizeof(top) - tn, " %X=%d", off, score);
    }
    if (verbose) [self log:[NSString stringWithUTF8String:top]];

    // Nothing plausible yet (lobby / entities not in world) — RETRY every
    // 5 s. Never permanently give up: entering a match re-triggers this
    // and locks the real class-layout offsets.
    [self log:[NSString stringWithFormat:
        @"CALIB wait (try %d): no camera-plausible triplet (raw=0x%X:%d scalar=0x%X score=%d)",
        _calibAttempts, rawBestOff, rawBestN, bestOff, bestScore]];
}



// ============================================================
// PROJECT — camera-relative perspective (LH view via lookAt,
// no z needed for 2D screen output).
// ============================================================
- (CGPoint)project:(FFVector3)pos {
    CGPoint out = CGPointMake(-9999, -9999);
    if (!_camCalibrated || _posOffset <= 0) return out;
    FFVector3 eye = _camPos;
    // target = local player head (camera always roughly looks at player in TPS)
    FFVector3 tgt = {_localPos[0], _localPos[1], _localPos[2]};
    tgt.y += 1.6f;
    FFVector3 f = {tgt.x - eye.x, tgt.y - eye.y, tgt.z - eye.z};
    float fl = sqrtf(f.x * f.x + f.y * f.y + f.z * f.z);
    if (fl < 0.01f) return out;
    f.x /= fl; f.y /= fl; f.z /= fl;
    FFVector3 up = {0, 1, 0};
    // s = f × up
    FFVector3 s = {f.y * up.z - f.z * up.y,
                   f.z * up.x - f.x * up.z,
                   f.x * up.y - f.y * up.x};
    float sl = sqrtf(s.x * s.x + s.y * s.y + s.z * s.z);
    if (sl < 0.001f) return out;
    s.x /= sl; s.y /= sl; s.z /= sl;
    // u = s × f
    FFVector3 u = {s.y * f.z - s.z * f.y,
                   s.z * f.x - s.x * f.z,
                   s.x * f.y - s.y * f.x};

    float vx = pos.x - eye.x, vy = pos.y - eye.y, vz = pos.z - eye.z;
    float x = vx * s.x + vy * s.y + vz * s.z;   // right
    float y = vx * u.x + vy * u.y + vz * u.z;   // up
    float z = vx * f.x + vy * f.y + vz * f.z;   // depth (must be > 0)
    if (z < 0.5f) return out;                   // behind / too close

    const float fovYDeg = 65.f;
    float tanHalf = tanf(fovYDeg * 3.14159265f / 360.f);
    float aspect = _screenW / _screenH;
    float ndcX = (x / z) / (tanHalf * aspect);
    float ndcY = (y / z) / tanHalf;
    if (ndcX < -3 || ndcX > 3 || ndcY < -3 || ndcY > 3) return out;
    out.x = (ndcX + 1.f) * 0.5f * _screenW;
    out.y = (1.f - ndcY) * 0.5f * _screenH;
    return out;
}

// ============================================================
// UPDATE PLAYERS — read entity list, filter, project.
// Cleanup rules (6r): dead → drop, recycled → drop, no attrs →
// drop (loot/vehicles), empty name → drop, bad pos → drop.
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
            _camCalibrated = NO;
            _camNat = 0;
            _camPosOff = 0;
            _posOffset = 0;
            _posOffY = 0;
            _posOffZ = 0;
            _posProbeLogged = NO;
            _lastCalibAt = 0;
            _calibAttempts = 0;
            _playerKlass = 0;
            _matchObj = 0;
            _srcLogged = NO;
            _resolved = NO;   // re-run (fast: class/static/tdef all cached)
            if (![self resolve]) return players;
        }
    }

    // Per-tick camera refresh — the gameplay camera moves (run77 cam went
    // lobby → aircraft). Read position at the calibrated camera offset.
    if (_camCalibrated && _camNat && _camPosOff > 0) {
        float c[3];
        if ([mem read:_camNat + (uint64_t)_camPosOff to:c size:12] &&
            isfinite(c[0]) && isfinite(c[1]) && isfinite(c[2]) &&
            c[1] >= 1.f && c[1] <= 2000.f &&
            fabsf(c[0]) <= 5000.f && fabsf(c[2]) <= 5000.f) {
            static float sCX = 1e9f, sCY = 1e9f, sCZ = 1e9f;
            static CFAbsoluteTime sCLog = 0;
            if (sCX < 1e8f &&
                (fabsf(sCX - c[0]) > 0.5f || fabsf(sCY - c[1]) > 0.5f ||
                 fabsf(sCZ - c[2]) > 0.5f)) {
                CFAbsoluteTime n2 = CFAbsoluteTimeGetCurrent();
                if (n2 - sCLog > 8.0) {
                    sCLog = n2;
                    [self log:[NSString stringWithFormat:
                        @"cam moved: (%.1f,%.1f,%.1f) → (%.1f,%.1f,%.1f)",
                        sCX, sCY, sCZ, c[0], c[1], c[2]]];
                }
            }
            sCX = c[0]; sCY = c[1]; sCZ = c[2];
            _camPos.x = c[0]; _camPos.y = c[1]; _camPos.z = c[2];
        }
    }

    // Local player may not have been in the dict yet (late join) — retry
    if (_entityList && !_localPlayer) [self resolveLocal];

    if (!_entityList) return players;

    // NOTE: calibrate runs AFTER the entity loops below — it scores
    // position offsets by distinctness across several player natives.

    // Local player position/team (feeds projection lookAt + team check)
    if (_localPlayer) {
        FFVector3 lp = [self readWorldPos:_localPlayer];
        if (lp.x != 0 || lp.y != 0 || lp.z != 0) {
            if (_localPos[0] == 0 && _localPos[1] == 0 && _localPos[2] == 0) {
                [self log:[NSString stringWithFormat:
                    @"local pos=(%.1f,%.1f,%.1f) off=0x%X",
                    lp.x, lp.y, lp.z, _posOffset]];
            }
            _localPos[0] = lp.x; _localPos[1] = lp.y; _localPos[2] = lp.z;
        }
        int32_t lt = 0;
        [[FFMemory shared] read:_localPlayer + OFF_PLAYER_TEAM to:&lt size:4];
        _localTeam = lt;
    }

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
    _probeNatN = 0;   // refill each tick for calibrate
    uint64_t backupNats[6]; int nBackup = 0;  // dict natives — merged AFTER players
    uint64_t backupEnts[6] = {0, 0, 0, 0, 0, 0};

    // ============================================================
    // PLAYER COLLECTION — multi-source (dump-verified JMAGGLCNGIG):
    //   List<Player> @+0x158 / +0x160 / +0x570 and Dictionary<byte,
    //   Player> @+0x148 on the Match object (Match+0x90); entity
    //   Dictionary<uint,ReplicationEntity> as third source. Separate
    //   bounded arrays so a garbage source cannot starve the others;
    //   validation accepts ONLY klass == local player's klass.
    // ============================================================
    uint64_t cList[96];  int nList = 0;   // lists 0x158/0x160/0x570
    uint64_t cEnt[64];   int nEnt = 0;    // entity dict (both strides)
    uint64_t cP148[128]; int nP148 = 0;   // Player dicts @match+0x128..0x150
    int src158 = 0, src160 = 0, src570 = 0;
#define FFPUSH(arr, n, cap, v) do { \
        uint64_t _v = (v); \
        if (_v >= 0x100000000ULL && _v <= 0x800000000ULL && (n) < (cap)) { \
            BOOL _d = NO; \
            for (int _i = 0; _i < (n); _i++) if ((arr)[_i] == _v) { _d = YES; break; } \
            if (!_d) (arr)[(n)++] = _v; \
        } \
    } while (0)

    uint64_t rawL[3] = {0, 0, 0}, rawD148 = 0;
    if (_matchObj) {
        const int listOffs[3] = {0x158, 0x160, 0x570};
        int listCnt[3] = {0, 0, 0};
        for (int li = 0; li < 3; li++) {
            uint64_t listObj = 0;
            [mem read:_matchObj + listOffs[li] to:&listObj size:8];
            rawL[li] = listObj;
            if (listObj < 0x100000000ULL || listObj > 0x800000000ULL) continue;
            uint64_t items = 0; int32_t sz = 0;
            [mem read:listObj + 0x10 to:&items size:8];
            [mem read:listObj + 0x18 to:&sz size:4];
            if (items < 0x100000000ULL || items > 0x800000000ULL || sz <= 0 || sz > 100) continue;
            for (int i = 0; i < sz; i++) {
                uint64_t pl = 0;
                [mem read:items + 0x20 + (uint64_t)i * 8 to:&pl size:8];
                if (pl >= 0x100000000ULL && pl <= 0x800000000ULL) {
                    FFPUSH(cList, nList, 96, pl);
                    listCnt[li]++;
                }
            }
        }
        src158 = listCnt[0]; src160 = listCnt[1]; src570 = listCnt[2];
    }

    // Entity Dictionary<uint, ReplicationEntity> — both strides
    if (isDictionary) {
        for (int es = 24; es >= 20; es -= 4)
            for (int i = 0; i < count; i++) {
                uint64_t pl = 0;
                [mem read:entries + (uint64_t)i * es + (es - 8) to:&pl size:8];
                FFPUSH(cEnt, nEnt, 64, pl);
                // Stash dict-entity natives as BACKUP probes (loot etc.) —
                // player natives get probe slots first (validation loop),
                // then these fill the remainder.
                if (nBackup < 6 && pl >= 0x100000000ULL && pl <= 0x800000000ULL) {
                    uint64_t tr = 0, nat = 0;
                    [mem read:pl + OFF_ENTITY_TRANSFORM to:&tr size:8];
                    if (tr >= 0x100000000ULL && tr <= 0x800000000ULL) {
                        [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8];
                        if (nat >= 0x100000000ULL && nat <= 0x800000000ULL) {
                            BOOL dup = NO;
                            for (int d = 0; d < nBackup; d++)
                                if (backupNats[d] == nat) { dup = YES; break; }
                            if (!dup) {
                            backupEnts[nBackup] = pl;
                            backupNats[nBackup++] = nat;
                        }
                        }
                    }
                }
            }
    }

    // Player dicts on the Match object — dump.cs JMAGGLCNGIG has FIVE
    // Dictionary<id,Player> fields: 0x128, 0x130, 0x140, 0x148, 0x150.
    // Read ALL of them (0x148 was the only one tried before).
    int dcnt[5] = {0, 0, 0, 0, 0};
    if (_matchObj) {
        const int pdOffs[5] = {0x128, 0x130, 0x140, 0x148, 0x150};
        for (int d = 0; d < 5; d++) {
            uint64_t pd = 0;
            [mem read:_matchObj + pdOffs[d] to:&pd size:8];
            if (d == 3) rawD148 = pd;
            if (pd < 0x100000000ULL || pd > 0x800000000ULL) continue;
            uint64_t pe = 0; int32_t pc = 0;
            if ([self readDict:pd entries:&pe count:&pc] && pe && pc > 0 && pc <= 512) {
                dcnt[d] = pc;
                for (int es = 24; es >= 16; es -= 4)
                    for (int i = 0; i < pc; i++) {
                        uint64_t pl = 0;
                        [mem read:pe + (uint64_t)i * es + (es - 8) to:&pl size:8];
                        FFPUSH(cP148, nP148, 128, pl);
                    }
            }
        }
    }

    // Second entity dict: m_LReplicationEntitis @MatchGame+0xC8 — count only
    // (values are LReplicationEntity, not Player klass — diagnostic).
    int c8cnt = 0;
    if (_matchInstance) {
        uint64_t ld = 0;
        [mem read:_matchInstance + 0xC8 to:&ld size:8];
        if (ld >= 0x100000000ULL && ld <= 0x800000000ULL) {
            uint64_t le = 0; int32_t lc = 0;
            if ([self readDict:ld entries:&le count:&lc] && le && lc > 0 && lc <= 1000)
                c8cnt = lc;
        }
    }

    // ---- validate every candidate: klass == Player klass, transform,
    //      recycle, attr; cross-source dupes die on players-array scan ----
    int klassFail = 0, trFail = 0, recycled = 0, noAttr = 0, added = 0;
    int worldAcc = 0;   // accepted via world-name gate (non-Player klass)
    BOOL localSeen = NO;
    uint64_t kfail[4]; int nkf = 0;   // distinct rejected klasses (diag)
    uint64_t ksub[4];  int nks = 0;   // klasses accepted as Player-subclass
    for (int src = 0; src < 3; src++) {
        uint64_t *arr = (src == 0) ? cList : (src == 1) ? cEnt : cP148;
        int n = (src == 0) ? nList : (src == 1) ? nEnt : nP148;
        for (int ci = 0; ci < n; ci++) {
            uint64_t entity = arr[ci];
            BOOL fromWorld = NO;   // accepted via world-name gate (skip attr)
            NSString *worldTag = nil; // klass-name display when no nickname
            if (entity == _localPlayer) { localSeen = YES; continue; }
            BOOL dup = NO;
            for (FFPlayer *q in players) if (q.address == entity) { dup = YES; break; }
            if (dup) continue;
            if (_playerKlass) {
                uint64_t k = 0;
                [mem read:entity to:&k size:8];
                if (k != _playerKlass) {
                    BOOL accepted = NO;
                    for (int t = 0; t < nks; t++) if (ksub[t] == k) { accepted = YES; break; }
                    if (!accepted) {
                        BOOL knownBad = NO;
                        for (int t = 0; t < nkf; t++) if (kfail[t] == k) { knownBad = YES; break; }
                        if (!knownBad) {
                            // new klass: maybe a Player SUBCLASS (run71 kfail
                            // showed 2 unknown klasses among 16 rejects)
                            if (FFIsSubclass(mem, k, _playerKlass)) {
                                if (nks < 4) ksub[nks++] = k;
                                accepted = YES;
                            } else if (nkf < 4 &&
                                       k >= 0x100000000ULL && k <= 0x800000000ULL) {
                                kfail[nkf++] = k;
                            }
                        }
                    }
                    if (!accepted) {
                        // WORLD-ACCEPT: in-match avatars live in the entity
                        // dict under NON-Player klasses (run77 klassFail=22/24
                        // while their transforms carry the real positions at
                        // 0x58). Gate = a real player name on a known offset.
                        uint64_t np = 0;
                        NSString *wn = nil;
                        const int nOffs[5] = {0x498, 0x490, 0x520, 0x460, 0x468};
                        for (int ni = 0; ni < 5 && !wn; ni++) {
                            if ([mem read:entity + (uint64_t)nOffs[ni] to:&np size:8] &&
                                np > 0x100000000ULL && np < 0x800000000ULL) {
                                NSString *s = [mem readIL2CPPString:np];
                                if (s.length >= 2 && s.length <= 64) wn = s;
                            }
                        }
                        if (!wn) {
                            // klass name may reveal a Player subclass the
                            // parent-walk missed (run78 kfn=
                            // Player_TrainingHumanTarget)
                            NSString *kn = FFKlassName(mem, k);
                            if (kn.length && [kn rangeOfString:@"Player"
                                    options:NSCaseInsensitiveSearch].location
                                        != NSNotFound) {
                                wn = kn;
                                worldTag = kn;   // display fallback
                            }
                        }
                        if (wn) { accepted = YES; worldAcc++; fromWorld = YES; }
                        else { klassFail++; continue; }
                    }
                }
            }
            uint64_t tr = 0;
            [mem read:entity + OFF_ENTITY_TRANSFORM to:&tr size:8];
            if (tr < 0x100000000ULL || tr > 0x800000000ULL) { trFail++; continue; }
            uint8_t recycle = 0;
            [mem readU8:entity + OFF_ENTITY_RECYCLE to:&recycle];
            if (recycle) { recycled++; continue; }
            if (!fromWorld) {
                // attr@0x768 is a Player field — meaningless on world klasses
                uint64_t attr = 0;
                [mem read:entity + OFF_PLAYER_ATTR to:&attr size:8];
                if (attr < 0x100000000ULL || attr > 0x800000000ULL) { noAttr++; continue; }
            }
            // Reserve 2 probe slots for backup (world-entity) natives:
            // roster players may have NO world position in-match (run75)
            // while entity-dict transforms do — calibrate needs those.
            if (_probeNatN < 4) {
                uint64_t nat2 = 0;
                [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat2 size:8];
                if (nat2 > 0x100000000ULL && nat2 < 0x800000000ULL) {
                    BOOL ndup = NO;
                    for (int d = 0; d < _probeNatN; d++)
                        if (_probeNats[d] == nat2) { ndup = YES; break; }
                    if (!ndup) {
                        _probeSrc[_probeNatN] = src;
                        _probeEnt[_probeNatN] = entity;
                        _probeNats[_probeNatN++] = nat2;
                    }
                }
            }
            FFPlayer *p = [FFPlayer new];
            [p updateFromAddress:entity];
            if (fromWorld && p.name.length == 0 && worldTag.length)
                p.name = worldTag;   // klass-name display (kfn path)
            if (p.address) { [players addObject:p]; added++; }
        }
    }

    if (!_srcLogged && (nList + nEnt + nP148) > 0) {
        _srcLogged = YES;
        [self log:[NSString stringWithFormat:
            @"psrc: L158=%d L160=%d L570=%d | nList=%d nEnt=%d nP148=%d add=%d klassFail=%d trFail=%d recy=%d noAttr=%d localInSrc=%d klass=0x%llX | raw158=0x%llX raw160=0x%llX raw570=0x%llX raw148=0x%llX | kfail=%llX %llX %llX %llX | kfn=%@/%@",
            src158, src160, src570, nList, nEnt, nP148,
            added, klassFail, trFail, recycled, noAttr, localSeen, _playerKlass,
            rawL[0], rawL[1], rawL[2], rawD148,
            nkf > 0 ? kfail[0] : 0, nkf > 1 ? kfail[1] : 0,
            nkf > 2 ? kfail[2] : 0, nkf > 3 ? kfail[3] : 0,
            nkf > 0 ? (FFKlassName(mem, kfail[0]) ?: @"?") : @"-",
            nkf > 1 ? (FFKlassName(mem, kfail[1]) ?: @"?") : @"-"]];
    }

    // Fill remaining probe slots with backup dict natives (players first)
    for (int b = 0; b < nBackup && _probeNatN < 6; b++) {
        BOOL dup = NO;
        for (int d = 0; d < _probeNatN; d++)
            if (_probeNats[d] == backupNats[b]) { dup = YES; break; }
        if (!dup) {
            _probeSrc[_probeNatN] = 4;
            _probeEnt[_probeNatN] = backupEnts[b];
            _probeNats[_probeNatN++] = backupNats[b];
        }
    }

    // Calibrate AFTER loops: needs _probeNats (multi-entity distinctness)
    if (!_camCalibrated && _probeNatN > 0) [self calibrate];

    // ============================================================
    // CLEANUP + POSITIONS + PROJECTION (6r)
    //   dead → drop, no attrs → drop (loot/vehicles), no name → drop,
    //   bad position → drop; then world→screen for the overlay/aim.
    // ============================================================
    FFConfig *cfg = [FFConfig shared];
    NSMutableArray<FFPlayer *> *final = [NSMutableArray array];
    int skipDead = 0, skipName = 0, skipPos = 0, skipDist = 0;
    static int samples = 0;   // skip-reason budget per 3 s stats window
    for (FFPlayer *p in players) {
        // Dead / despawned → auto-remove from scan list (6r-a)
        if (!p.alive) {
            skipDead++;
            if (samples < 2) { samples++;
                [self log:[NSString stringWithFormat:
                    @"skip dead: hp=%d max=%d name=%@ attr=0x%llX nmp=0x%llX",
                    p.hp, p.maxHp, p.name ?: @"(nil)", p.address,
                    ({ uint64_t _n = 0;
                       [[FFMemory shared] read:p.address + OFF_PLAYER_NAME to:&_n size:8];
                       _n; })]];
                // Raw ints around the HP fields — proves whether hp sits
                // at 0xE4/0xE8 or the offset is wrong (match-time check)
                uint64_t attr = 0;
                [[FFMemory shared] read:p.address + OFF_PLAYER_ATTR to:&attr size:8];
                if (attr > 0x100000000ULL && attr < 0x800000000ULL) {
                    int32_t raw[8] = {0};
                    [[FFMemory shared] read:attr + 0xD8 to:raw size:32];
                    [self log:[NSString stringWithFormat:
                        @"attr+D8: %d %d %d %d | E4: %d %d %d %d",
                        raw[0], raw[1], raw[2], raw[3],
                        raw[4], raw[5], raw[6], raw[7]]];
                }
                // THIS entity's PRI pool vars — in-match one of them = hp
                {
                    FFMemory *mm = [FFMemory shared];
                    uint64_t pool = 0, items = 0;
                    [mm read:p.address + OFF_PRI_POOL to:&pool size:8];
                    if (pool > 0x100000000ULL && pool < 0x800000000ULL)
                        [mm read:pool + OFF_PRI_ITEMS to:&items size:8];
                    if (items > 0x100000000ULL && items < 0x800000000ULL) {
                        int32_t pv[6] = {0};
                        const uint32_t pvi[6] = {PRI_VAR_HP, PRI_VAR_MAXHP, 112, 113, 136, 137};
                        for (int i = 0; i < 6; i++) {
                            uint64_t e = 0, val = 0;
                            [mm read:items + 0x20 + (uint64_t)pvi[i] * 8 to:&e size:8];
                            if (e > 0x100000000ULL && e < 0x800000000ULL)
                                [mm read:e + OFF_REPL_DATA_VALUE to:&val size:8];
                            pv[i] = (int32_t)(val & 0xFFFF);
                        }
                        [self log:[NSString stringWithFormat:
                            @"epool: v23=%d v24=%d v112=%d v113=%d v136=%d v137=%d",
                            pv[0], pv[1], pv[2], pv[3], pv[4], pv[5]]];
                    }
                }
            }
            continue;
        }
        // Not a real player: +0x498 failed IL2CPP string validation
        if (p.name.length == 0 || p.name.length > 64) {
            skipName++;
            if (samples < 2) { samples++;
                [self log:[NSString stringWithFormat:
                    @"skip name: '%@' len=%lu hp=%d",
                    p.name ?: @"(nil)", (unsigned long)p.name.length, p.hp]];
            }
            continue;
        }

        // World position via calibrated native-transform chain
        FFVector3 wp = [self readWorldPos:p.address];
        if (!isfinite(wp.x) || !isfinite(wp.y) || !isfinite(wp.z) ||
            fabsf(wp.x) > 2000.f || fabsf(wp.z) > 2000.f ||
            (fabsf(wp.x) < 0.01f && fabsf(wp.y) < 0.01f && fabsf(wp.z) < 0.01f)) {
            skipPos++;
            if (samples < 2) { samples++;
                [self log:[NSString stringWithFormat:
                    @"skip pos: (%.1f,%.1f,%.1f) off=0x%X", wp.x, wp.y, wp.z, _posOffset]];
            }
            continue;
        }
        p.worldPos = wp;
        // Local avatar = the world entity carrying OUR name (roster local's
        // own transform is empty in-match — run77 L flt had no position).
        if (_localName.length && p.name.length &&
            [p.name isEqualToString:_localName]) {
            _localPos[0] = wp.x; _localPos[1] = wp.y; _localPos[2] = wp.z;
        }
        FFVector3 hp3 = wp; hp3.y = wp.y + 1.6f;
        FFVector3 cp3 = wp; cp3.y = wp.y + 1.15f;
        p.headPos = hp3;
        p.chestPos = cp3;

        // Distance vs local player
        float dx = wp.x - _localPos[0];
        float dy = wp.y - _localPos[1];
        float dz = wp.z - _localPos[2];
        p.distance = sqrtf(dx * dx + dy * dy + dz * dz);
        if (cfg.espMaxDistance > 0 && p.distance > cfg.espMaxDistance) {
            skipDist++;
            continue;
        }

        // Teammate flag
        p.isTeammate = (_localTeam >= 0 && p.team == _localTeam);

        // Project → screen: sets EVERY property the overlay reads
        CGPoint h = [self project:p.headPos];
        CGPoint f = [self project:p.worldPos];
        CGPoint c = [self project:p.chestPos];
        p.headScreenX = h.x; p.headScreenY = h.y;
        p.feetScreenX = f.x; p.feetScreenY = f.y;
        p.chestScreenX = c.x; p.chestScreenY = c.y;
        p.headScreen = h;
        p.feetScreen = f;
        p.center = CGPointMake((h.x + f.x) / 2, (h.y + f.y) / 2);
        p.screenHeight = (float)fabs(h.y - f.y);

        [final addObject:p];
    }

    // Surface cleanup stats to the UI log (throttled — every ~3 s)
    static CFAbsoluteTime sLastStats = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastStats > 3.0) {
        sLastStats = now;
        samples = 0;   // new stats window: allow 2 fresh samples
        // hp-source watch: local pool vars (which one tracks damage?)
        NSString *hpWatch = @"";
        if (_localPlayer) {
            uint64_t wp = 0, wi = 0;
            [mem read:_localPlayer + OFF_PRI_POOL to:&wp size:8];
            if (wp > 0x100000000ULL && wp < 0x800000000ULL)
                [mem read:wp + OFF_PRI_ITEMS to:&wi size:8];
            if (wi > 0x100000000ULL && wi < 0x800000000ULL) {
                int32_t wv[6] = {0, 0, 0, 0, 0, 0};
                const uint32_t widx[6] = {PRI_VAR_HP, PRI_VAR_MAXHP, 112, 113, 136, 137};
                for (int i = 0; i < 6; i++) {
                    uint64_t e = 0, val = 0;
                    [mem read:wi + 0x20 + (uint64_t)widx[i] * 8 to:&e size:8];
                    if (e > 0x100000000ULL && e < 0x800000000ULL)
                        [mem read:e + OFF_REPL_DATA_VALUE to:&val size:8];
                    wv[i] = (int32_t)(val & 0xFFFF);
                }
                hpWatch = [NSString stringWithFormat:
                    @" | v23=%d v24=%d v112=%d v113=%d v136=%d v137=%d",
                    wv[0], wv[1], wv[2], wv[3], wv[4], wv[5]];
            }
        }
        [self log:[NSString stringWithFormat:
            @"→ %lu alive+named / %lu entities (dead=%d name=%d pos=%d dist=%d w=%d) | off=0x%X calib=%d%@ | d128=%d d130=%d d140=%d d148=%d d150=%d C8=%d",
            (unsigned long)final.count, (unsigned long)players.count,
            skipDead, skipName, skipPos, skipDist, worldAcc,
            _posOffset, _camCalibrated, hpWatch,
            dcnt[0], dcnt[1], dcnt[2], dcnt[3], dcnt[4], c8cnt]];
    }
    return final;
}

// ============================================================
// LOCAL PLAYER
// ============================================================
- (FFPlayer *)localPlayer {
    if (!_localPlayer) [self resolve];
    if (!_localPlayer) return nil;

    FFPlayer *p = [FFPlayer new];
    [p updateFromAddress:_localPlayer];
    // Fill positions via the calibrated chain (aim uses lp.headPos as source)
    FFVector3 wp = [self readWorldPos:_localPlayer];
    if (wp.x != 0 || wp.y != 0 || wp.z != 0) {
        p.worldPos = wp;
    } else if (_localPos[0] != 0 || _localPos[1] != 0 || _localPos[2] != 0) {
        // roster transform empty in-match → world avatar position (name match)
        wp.x = _localPos[0]; wp.y = _localPos[1]; wp.z = _localPos[2];
        p.worldPos = wp;
    }
    if (p.worldPos.x != 0 || p.worldPos.y != 0 || p.worldPos.z != 0) {
        FFVector3 h = p.worldPos; h.y = p.worldPos.y + 1.6f;
        FFVector3 c = p.worldPos; c.y = p.worldPos.y + 1.15f;
        p.headPos = h;
        p.chestPos = c;
    }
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
    FFVector3 v = [self readWorldPos:_localPlayer];
    outPos[0] = v.x; outPos[1] = v.y; outPos[2] = v.z;
}

@end
