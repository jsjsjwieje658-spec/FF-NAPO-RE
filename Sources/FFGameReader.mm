#import "FFGameReader.h"
#import "FFGame.h"
#import "FFMemory.h"
#import "FFCore.h"
#import "FFConfig.h"
#import "FFOffsets.h"
#import "FFBone.h"
#import "FFBoneSolver.h"
#import "FFBoneReal.h"
#import "FFManaged.h"
#import <UIKit/UIKit.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <stdarg.h>
#ifndef MIN
#define MIN(a,b) ((a)<(b)?(a):(b))
#endif
#ifndef MAX
#define MAX(a,b) ((a)>(b)?(a):(b))
#endif
#ifndef memmem
extern "C" void *memmem(const void *haystack, size_t haystackLen,
                        const void *needle, size_t needleLen);
#endif

// ============================================================
// FFGameReader — EXTERNAL memory scanner
// Uses IL2CPP metadata parsing + pattern scanning
// ============================================================

// #183 — declared up here so the raw node dump can be called from methods
// that textually precede its definition (all of them live in the single
// implementation below).
@interface FFGameReader (FFDiag183)
- (void)ffNodeDump:(uint64_t)node tag:(NSString *)tag feet:(FFVector3)feet;
- (void)ffGraphHunt:(uint64_t)entity feet:(FFVector3)feet tag:(NSString *)tag;
- (void)ffLockProbe:(uint64_t)entity name:(NSString *)name feet:(FFVector3)feet;
- (BOOL)ffPosePos:(uint64_t)entity feet:(FFVector3)feet out:(FFVector3 *)out;
@end

// #218 — the three diagnostics below have produced NOTHING since #204 and
// cost 19-23 ms a frame (log: perf: up=22.86ms reads=92697/s while up was
// 0.47 ms on the ticks that skipped them). Bone node floats are il2cpp
// metadata (8.473e-07 / 1.401e-45), the 101-117 object graph walk never
// holds a feet+1.0..2.25 triple, and the 160-pointer LEARN sweep has
// hits=0 on every try #48..#120. Deleted from the hot path, kept behind a
// flag so a future session can re-enable one line if it ever needs them.
#define FF_DIAG_BONES 0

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
    BOOL     _camPosFromVP284;    // #284 _camPos is the VP-derived eye
    CFAbsoluteTime _camEyeVPAt284; // #284 freshness stamp of that eye
    // #217 — the eye that `project:` ACTUALLY used this tick (after the
    // stale/frozen fallbacks). The aim must pivot about exactly this point,
    // otherwise the crosshair and the dot are computed from different
    // places and no amount of gain tuning can close the gap.
    FFVector3 _projEye;
    BOOL      _projEyeOK;
    uint64_t _camNat;             // camera transform native (per-tick refresh)
    int      _camPosOff;          // offset where the camera position lives
    NSString *_localName;         // local player's name (world-avatar match)
    BOOL     _camCalibrated;      // per-match calibration done
    BOOL     _posProbeLogged;     // probe dump once per match
    float    _screenW, _screenH;  // app screen (projection target)
    int      _localTeam;          // local player team id
    NSString *_localTeamColor;    // #100 local TeamColorStr (real team test)
    CFAbsoluteTime _lastCalibAt;  // calibrate retry throttle (5 s)
    int      _calibAttempts;      // per-match attempt counter (verbose ≤2, give up at 3)
    uint64_t _probeNats[6];       // native transforms (collected each tick)
    int      _probeSrc[6];        // 0=list 1=entity-dict 2=player-dict 3=local 4=backup(dict)
    uint64_t _probeEnt[6];        // managed entity each probe came from
    int      _probeNatN;
    uint64_t _playerKlass;        // il2CppClass* of local (== Player klass filter)
    uint64_t _matchObj;           // JMAGGLCNGIG (Match+0x90): holds List<Player>s
    BOOL     _srcLogged;          // per-match player-source stats emitted
    uint64_t _camObj;             // managed Camera* (VP probe source)
    uint64_t _vpNat;              // native object holding the VP matrix
    uint32_t _vpOff;              // matrix offset on that native object
    BOOL     _vpOK;               // probe passed → w2s uses Fl0rk formula
    BOOL     _vpStale;            // #103 per-frame matrix went garbage → lookAt this frame
    CFAbsoluteTime _vpStaleAt;    // when the current streak of bad frames began
    CFAbsoluteTime _vpNextProbe;  // lazy probe retry clock (5 s)
    BOOL     _vpFailLogged;       // first-failure log only (no spam)
    uint64_t _vpSeenNat286;       // #286 last GOOD native — survives the 1.5 s drop
    uint32_t _vpSeenOff286;       // #286 last GOOD offset — fast re-acquire slot
    uint64_t _vpRingNat[4];       // #289 recent good VP slots (hip/scope camera pool)
    uint32_t _vpRingOff[4];
    int      _vpRingN;
    // #105: live camera eye — managed transform for posExt WORLD walk,
    // frozen-eye detection, derived axis eye from the local aim quat.
    uint64_t _camTrM;
    BOOL     _camEyeStale;
    BOOL     _eyeFwdOK;
    float    _eyeFwd[3];
    BOOL     _vpD8Logged;        // one-shot Fl0rk-slot rejection diag
    float    _camQ[4];           // #107 composed world rotation of camera transform
    BOOL     _camPoseOK;         // #107 pose valid this frame
    int      _projWhy;           // #127 last w2s failure reason
    CFAbsoluteTime _camQTime;    // #110 last SUCCESSFUL pose — 1.5 s hold
    int      _vpProbeN;           // #102 pass2 full-scan throttle
    float    _vpCur[16];          // per-frame refresh (beginFrameVP)
    // #132 ADS/scope view self-adjustment ("xem local đang nhìn về
    // đâu từ đó tự điều chỉnh vẽ esp")
    BOOL     _adsActive;          // ADS/scope state (beginFrameVP)
    float    _adsZ;               // scope zoom factor for project()
    BOOL     _scopeFocalLive;     // this frame's matrix carried the scoped focal
    float    _tanH;               // #133 live tan-half (hip-fire) for project()
    float    _tanHScope;          // #135 scoped tan-half (measured, not guessed)
    float    _vpHipM5;            // hip-fire row-1-norm (focal) baseline
    // #138 zoom hold + probe bookkeeping — keeps the scope zoom alive
    // through VP re-probe gaps (camera swap) instead of collapsing to
    // 1.0 mid-scope ("bật scope esp bị thu nhỏ").
    float    _scopeZoomHold;      // last measured scoped zoom (>=1.05)
    CFAbsoluteTime _scopeLatchAt; // when the latch was set
    float    _lastScopedZoom;     // persists across sessions — reopen seed
    float    _camEyeY;            // #139 crouch-aware eye/head height for projection
    BOOL     _camEyeBone;          // #150 true head-bone-derived head height (vs fallback)
    BOOL     _camEyeInvalid;      // #150 bone-read gave an impossible head height
    int      _scopeEdges;         // #150 total scope-flag edges this session
    int      _scopeTrueSwaps;     // #150 edges where the camera transform actually swapped
    int      _scopeNoSwaps;       // #150 edges without a camera transform change (telemetry)
    int64_t  _scopeLogAt10s;   // #150 periodic scope-diag throttle state
    BOOL     _pass2Scheduled;     // async pass-2 scan in flight

    // ---- 2026-12-18 bone / stance state ----
    uint64_t _boneKeysLoggedFor;  // entity whose bone dictionary was dumped (once)
    int      _boneDictMisses;     // consecutive scans with no head node
    int      _poseReadOK, _poseReadTotal;   // pose-read health (telemetry)
    CFAbsoluteTime _vpGoodAt;     // last frame the VP matrix validated
}

+ (instancetype)shared {
    static FFGameReader *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [self new];
        inst->_cachedTdIdx = -1;
        CGRect sc = [UIScreen mainScreen].bounds;
        // Free Fire is landscape-only → projection ALWAYS uses landscape dims
        // (portrait launch gave 390x844 → boxes projected/culled off-screen)
        inst->_screenW = sc.size.width > sc.size.height ? sc.size.width : sc.size.height;
        inst->_screenH = sc.size.width > sc.size.height ? sc.size.height : sc.size.width;
        inst->_posOffset = 0;   // stale persisted offsets were lobby garbage
        inst->_posOffZ = 0;
        inst->_posOffY = 0;
        inst->_adsZ = 1.f;       // #135 start hip-fire, never 0
        inst->_scopeZoomHold = 0.f;
        inst->_scopeLatchAt = 0.f;
        inst->_lastScopedZoom = 0.f;
        inst->_camEyeY = 0.f;
        inst->_camEyeBone = NO;
        inst->_camEyeInvalid = NO;
        inst->_scopeEdges = 0;
        inst->_scopeTrueSwaps = 0;
        inst->_scopeNoSwaps = 0;
        inst->_pass2Scheduled = NO;
        inst->_vpGoodAt = 0;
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
    // MatchGame.m_ReplicationEntitis at offset 0xC8
    // Type: Dictionary<uint, ReplicationEntity>
    // Dictionary: header 0x10 + _entries@0x18 + _count@0x20
    // ========================================================
    uint64_t entityDict = 0;
    [mem read:_matchInstance + OFF_ENTITY_DICT to:&entityDict size:8];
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
        [self log:@"m_ReplicationEntitis not at 0xC8, scanning..."];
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
    // Camera controller manager (dump-verified: MatchGame+0xE0)
    // ========================================================
    uint64_t mgr = 0;
    [mem read:_matchInstance + OFF_MATCH_CAMERA_MANAGER to:&mgr size:8];
    if (mgr > 0x100000000ULL && mgr < 0x800000000ULL) {
        _camMgr = mgr;
        uint64_t camObj = 0;
        [mem read:mgr + OFF_CAMMGR_CAMERA to:&camObj size:8];
        _camObj = camObj;
        [self log:[NSString stringWithFormat:@"CameraControllerManager: 0x%llX Camera*: 0x%llX",
                    mgr, camObj]];
        // probeVP runs lazily in beginFrameVP (needs a resolved local pos
        // for the center-of-screen validation — see #93)
    } else {
        _camMgr = 0;
        [self log:@"CameraControllerManager not at Match+0xE0"];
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
    //  1) MatchGame.m_Match (0x90) -> HGLGCJPLLHH + 0xD8 (single protected Player field)
    //  2) entity with MainCameraTransform @0x460 non-null (camera owner = local)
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
        int entrySize = (pass == 0) ? 24 : 20;   // Dictionary (uint key) Entry: try padded then packed
        // NOTE: entity-dict is Dictionary<uint, ReplicationEntity> — uint key, NOT 40-byte.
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
                [mem read:entity + OFF_PLAYER_CAMERA_TRANSFORM to:&cam size:8];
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
            k &= ~7ULL;   // #109: tag bits (log Lklass=0x102F8DA21 vs …20)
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
        // Name proof: Player.OriginalNickName@0x510 must be an IL2CPP string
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
        // #99: PRI variable dump is resolve-time diagnostic — gate to the
        // first 2 resolves (match changes re-ran it → ~15 huge lines each
        // time → log flood while playing).
        static int sPriDumpN = 0;
        BOOL sPriDo = (sPriDumpN < 2);
        if (sPriDo) sPriDumpN++;
        if (pool > 0x100000000ULL && pool < 0x800000000ULL) {
            uint64_t items = 0;
            int32_t maxVar = 0;
            [mem read:pool + 0x10 to:&items size:8];
            [mem read:pool + 0x18 to:&maxVar size:4];
            int32_t alen = 0;
            if (items > 0x100000000ULL && items < 0x800000000ULL)
                [mem read:items + 0x18 to:&alen size:4];
            if (sPriDo) [self log:[NSString stringWithFormat:
                @"PRI: pool=0x%llX items=0x%llX maxVar=%d arrLen=%d",
                pool, items, maxVar, alen]];
            if (sPriDo && items > 0x100000000ULL && items < 0x800000000ULL && alen > 0 && alen <= 300) {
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
        } else if (sPriDo) {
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
static void FFFloatLine(FFMemory *mem, uint64_t addr, const char *tag,
                        char *out, size_t outSz);

// ============================================================
// Fl0rk getPositionExt (UnityMath.mm) — hierarchy walk: the flat
// read at native+off returns (0,0,0) on root transforms because the
// world position lives in the matrix_list/indices structure and must
// be composed up the parent chain (TRS). Layout probed once.
// ============================================================
// #107: posExt + composed WORLD rotation (camera pose). Same hierarchy
// walk as posExt — plus quaternion composition: each ancestor's local
// rotation multiplies on the LEFT (world = P × ... × node). The camera
// transform's local quat is FROZEN (C flt 48/4C/50/54 identical across
// matches) while its parent rotates live — the composition yields the
// LIVE camera orientation. outQ = zeros on rotation failure.

// ============================================================
// #272 — THE BULK WALK (user: "toc do read nhanh hon, tang toc do xu
// ly"). The 48-byte TRS entries live in ONE contiguous array (`list`)
// and the parent links in ONE int array (`idxs`) — but the pre-272
// walk issued TWO vm_read syscalls PER HOP (up to ~40 per call; the
// #126 comment itself called this "the single biggest CPU cost in the
// ESP path"). Two changes, ZERO math changes:
//   1) every resolve reads the idxs block ONCE and the list block
//      ONCE (2 syscalls) instead of per-hop;
//   2) the resolved TOPOLOGY (list/idxs pointers + the parent-index
//      chain, stable per living transform) is cached 1 s, so a warm
//      walk is a SINGLE vm_read of the list block.
// Every composed result still passes ALL the original guards (quat
// norms, finite, |x|/|z| <= 2000, y band) — a stale or torn cache can
// only FAIL them and fall back to the full re-resolve below, never
// produce a wrong serve. sPwcLock: the ESP queue and the aim queue
// both walk transforms concurrently; a torn slot must never compose
// another entity's chain.
// ============================================================
typedef struct {
    uint64_t tr, nat, list, idxs;
    int mo, idx, nChain;
    int32_t chain[40];
    CFAbsoluteTime at;
} FFPosWalkCache;
static FFPosWalkCache sPwc[24];
static atomic_flag sPwcLock;   // #272: static storage = zero-init = clear (C11 7.17.8)

// compose a world position (+ optional world rotation) from a list
// buffer and a parent chain. chain[0] = the node's own entry, then each
// parent. Math is byte-identical to the pre-272 per-hop loop.
static BOOL ffPosComposeBuf(const float *lb, int lbN, const int32_t *chain,
                            int nChain, FFVector3 *outPos, float *outQ) {
    FFVector3 bad = {0, 0, 0};
    if (outPos) *outPos = bad;
    if (nChain < 1 || chain[0] < 0 || chain[0] >= lbN) return NO;
    const float *e0 = lb + (size_t)chain[0] * 12;
    FFVector3 result = {e0[0], e0[1], e0[2]};
    float wq[4] = {0, 0, 0, 1};
    BOOL rotOK = (outQ != NULL);
    if (rotOK) {
        const float *nq = e0 + 4;
        float n2 = nq[0]*nq[0] + nq[1]*nq[1] + nq[2]*nq[2] + nq[3]*nq[3];
        if (!(n2 > 0.5f && n2 < 1.5f)) rotOK = NO;
        else { wq[0] = nq[0]; wq[1] = nq[1]; wq[2] = nq[2]; wq[3] = nq[3]; }
    }
    for (int k = 1; k < nChain; k++) {
        int32_t ti = chain[k];
        if (ti < 0 || ti >= lbN) return NO;
        const float *m48 = lb + (size_t)ti * 12;
        float px = m48[0], py = m48[1], pz = m48[2];
        float rx = m48[4], ry = m48[5], rz = m48[6], rw = m48[7];
        float sx = m48[8], sy = m48[9], sz = m48[10];
        float qn = rx * rx + ry * ry + rz * rz + rw * rw;
        if (!(qn > 0.5f && qn < 1.5f)) return NO;  // wrong offset guard
        if (rotOK) {
            float x1 = rx, y1 = ry, z1 = rz, w1 = rw;
            float x2 = wq[0], y2 = wq[1], z2 = wq[2], w2 = wq[3];
            wq[0] = w1*x2 + x1*w2 + y1*z2 - z1*y2;
            wq[1] = w1*y2 - x1*z2 + y1*w2 + z1*x2;
            wq[2] = w1*z2 + x1*y2 - y1*x2 + z1*w2;
            wq[3] = w1*w2 - x1*x2 - y1*y2 - z1*z2;
        }
        float scaleX = result.x * sx;
        float scaleY = result.y * sy;
        float scaleZ = result.z * sz;
        result.x = px + scaleX +
            (scaleX * ((ry * ry * -2.0f) - (rz * rz * 2.0f))) +
            (scaleY * ((rw * rz * -2.0f) - (ry * rx * -2.0f))) +
            (scaleZ * ((rz * rx * 2.0f) - (rw * ry * -2.0f)));
        result.y = py + scaleY +
            (scaleX * ((rx * ry * 2.0f) - (rw * rz * -2.0f))) +
            (scaleY * ((rz * rz * 2.0f) - (rx * rx * 2.0f))) +
            (scaleZ * ((rw * ry * -2.0f) - (rz * rx * 2.0f)));
        result.z = pz + scaleZ +
            (scaleX * ((rw * rz * 2.0f) - (ry * rx * -2.0f))) +
            (scaleY * ((rw * ry * -2.0f) - (rz * rx * 2.0f))) +
            (scaleZ * ((rx * rx * -2.0f) - (ry * ry * 2.0f)));
    }
    if (!isfinite(result.x) || !isfinite(result.y) || !isfinite(result.z)) return NO;
    if (fabsf(result.x) > 2000.f || fabsf(result.z) > 2000.f) return NO;
    if (result.y < -50.f || result.y > 300.f) return NO;   // #273: 2000→300 (map y 28-42; 652 garbage passed)
    if (outQ && rotOK) {
        float n2 = wq[0]*wq[0] + wq[1]*wq[1] + wq[2]*wq[2] + wq[3]*wq[3];
        if (n2 > 0.25f && n2 < 4.f) {
            outQ[0] = wq[0]; outQ[1] = wq[1]; outQ[2] = wq[2]; outQ[3] = wq[3];
        }
    }
    if (outPos) *outPos = result;
    return YES;
}

- (BOOL)posExtIdx:(uint64_t)transManaged index:(int)forceIdx pos:(FFVector3 *)outPos rot:(float *)outQ {
    FFVector3 bad = {0, 0, 0};
    if (outPos) *outPos = bad;
    if (outQ) { outQ[0] = outQ[1] = outQ[2] = outQ[3] = 0; }
    FFMemory *mem = [FFMemory shared];

    // ---- #272 WARM WALK: cached topology → ONE vm_read of the list ----
    if (forceIdx < 0 && transManaged) {
        FFPosWalkCache hc; BOOL have = NO;
        while (atomic_flag_test_and_set(&sPwcLock)) { /* spin */ }
        for (int i = 0; i < 24; i++) {
            if (sPwc[i].tr == transManaged) { hc = sPwc[i]; have = YES; break; }
        }
        atomic_flag_clear(&sPwcLock);
        if (have) {
            CFAbsoluteTime nowW = CFAbsoluteTimeGetCurrent();
            BOOL cOK = (nowW - hc.at <= 1.0) && hc.list && hc.idxs &&
                       hc.idx >= 0 && hc.idx < 64 &&
                       hc.nChain >= 1 && hc.nChain <= 40;
            int32_t chain2[40];
            int maxI = hc.idx;
            chain2[0] = hc.idx;
            for (int k = 1; cOK && k < hc.nChain; k++) {
                chain2[k] = hc.chain[k];
                if (chain2[k] > maxI) maxI = chain2[k];
            }
            if (cOK && maxI < 64) {
                float lb[64 * 12];
                if ([mem read:hc.list to:lb size:sizeof(lb)] &&
                    ffPosComposeBuf(lb, 64, chain2, hc.nChain, outPos, outQ))
                    return YES;
            }
            while (atomic_flag_test_and_set(&sPwcLock)) { /* spin */ }
            for (int i = 0; i < 24; i++)
                if (sPwc[i].tr == transManaged) { sPwc[i].tr = 0; break; }
            atomic_flag_clear(&sPwcLock);
        }
    }

    static int sMOff = -1;                    // probed native layout (global)
    uint64_t nat = 0;
    [mem read:transManaged + OFF_MANAGED_CACHED_PTR to:&nat size:8];
    if (nat < 0x100000000ULL || nat > 0x800000000ULL) return NO;

    int cand[6] = {0x38, 0x40, 0x30, 0x48, 0x50, 0x28};   // Fl0rk first
    int nCand = (sMOff > 0) ? 1 : 6;
    for (int ci = -1; ci < nCand; ci++) {
        int mo = (ci < 0) ? sMOff : cand[ci];
        if (mo <= 0) continue;
        int io = mo + 8;
        uint64_t matrix = 0, list = 0, idxs = 0;
        uint32_t index = 0;
        [mem read:nat + (uint64_t)mo to:&matrix size:8];
        [mem read:nat + (uint64_t)io to:&index size:4];
        if (matrix < 0x100000000ULL || matrix > 0x800000000ULL) continue;
        if (forceIdx >= 0) index = (uint32_t)forceIdx;
        else if (index > 100000) continue;
        [mem read:matrix + 0x18 to:&list size:8];
        [mem read:matrix + 0x20 to:&idxs size:8];
        if (list  < 0x100000000ULL || list  > 0x800000000ULL) continue;
        if (idxs  < 0x100000000ULL || idxs  > 0x800000000ULL) continue;

        // #272 — BULK WALK: parent chain from ONE idxs-block read, then
        // compose from ONE list-block read (was 2 syscalls PER HOP).
        // Any index >= 64, failed read or failed guard falls straight
        // into the ORIGINAL per-hop loop below, unchanged.
        {
            int32_t chain[40]; int nChain = 0; BOOL bulkOK = NO;
            chain[nChain++] = (int32_t)index;
            if (index < 64) {
                int32_t ib[64];
                if ([mem read:idxs to:ib size:sizeof(ib)]) {
                    int32_t ti = ib[index]; int hops = 0;
                    bulkOK = YES;
                    while (ti >= 0 && hops++ < 32) {
                        if (ti >= 64 || nChain >= 40) { bulkOK = NO; break; }
                        chain[nChain++] = ti;
                        ti = ib[ti];
                    }
                    if (ti >= 0) bulkOK = NO;
                }
            }
            if (bulkOK) {
                int maxI = chain[0];
                for (int k = 1; k < nChain; k++) if (chain[k] > maxI) maxI = chain[k];
                float lb[64 * 12];
                if (maxI >= 64 || ![mem read:list to:lb size:sizeof(lb)]) bulkOK = NO;
                else {
                    BOOL fqOK = YES;
                    if (forceIdx >= 0) {   // forced entry: quat guard so
                        const float *sq = lb + (size_t)index * 12 + 4;  // unused/garbage
                        float qn0 = sq[0]*sq[0] + sq[1]*sq[1] + sq[2]*sq[2] + sq[3]*sq[3];
                        if (!(qn0 > 0.5f && qn0 < 1.5f)) fqOK = NO;
                    }
                    FFVector3 rr; float rq[4] = {0, 0, 0, 0};
                    if (fqOK && ffPosComposeBuf(lb, 64, chain, nChain, &rr, outQ ? rq : NULL)) {
                        if (outQ) { outQ[0] = rq[0]; outQ[1] = rq[1]; outQ[2] = rq[2]; outQ[3] = rq[3]; }
                        if (sMOff != mo) {
                            sMOff = mo;
                            [self log:[NSString stringWithFormat:
                                @"posExt layout: nat+0x%X/+0x%X OK (%.1f,%.1f,%.1f)",
                                mo, io, rr.x, rr.y, rr.z]];
                        }
                        if (forceIdx < 0) {   // warm-cache this topology
                            while (atomic_flag_test_and_set(&sPwcLock)) { /* spin */ }
                            int slot = 0; CFAbsoluteTime oldA = sPwc[0].at;
                            for (int i = 0; i < 24; i++) {
                                if (sPwc[i].tr == transManaged) { slot = i; break; }
                                if (sPwc[i].at < oldA) { oldA = sPwc[i].at; slot = i; }
                            }
                            FFPosWalkCache *cc = &sPwc[slot];
                            cc->tr = transManaged; cc->nat = nat; cc->list = list;
                            cc->idxs = idxs; cc->mo = mo; cc->idx = (int)index;
                            cc->nChain = nChain;
                            for (int k = 0; k < nChain && k < 40; k++) cc->chain[k] = chain[k];
                            cc->at = CFAbsoluteTimeGetCurrent();
                            atomic_flag_clear(&sPwcLock);
                        }
                        if (outPos) *outPos = rr;
                        return YES;
                    }
                }
            }
        }

        float p4[4] = {0, 0, 0, 0};
        if (![mem read:list + (uint64_t)48 * index to:p4 size:16]) continue;
        if (forceIdx >= 0) {                 // forced entry: quat guard so
            float sq[4];                     // unused/garbage slots cannot
            if (![mem read:list + (uint64_t)48 * index + 16 to:sq size:16]) continue;
            float qn0 = sq[0]*sq[0] + sq[1]*sq[1] + sq[2]*sq[2] + sq[3]*sq[3];
            if (!(qn0 > 0.5f && qn0 < 1.5f)) continue;
        }
        FFVector3 result = {p4[0], p4[1], p4[2]};
        int32_t ti = 0;
        if (![mem read:idxs + (uint64_t)4 * index to:&ti size:4]) continue;

        // node's own local rotation (quat at +16 of the 48-byte entry)
        float wq[4] = {0, 0, 0, 1};
        BOOL rotOK = (outQ != NULL);
        if (rotOK) {
            float nq[4];
            if (![mem read:list + (uint64_t)48 * index + 16 to:nq size:16]) rotOK = NO;
            else {
                float n2 = nq[0]*nq[0] + nq[1]*nq[1] + nq[2]*nq[2] + nq[3]*nq[3];
                if (!(n2 > 0.5f && n2 < 1.5f)) rotOK = NO;
                else { wq[0] = nq[0]; wq[1] = nq[1]; wq[2] = nq[2]; wq[3] = nq[3]; }
            }
        }

        BOOL ok = YES;
        int hops = 0;
        while (ti >= 0 && hops++ < 32) {
            if (ti > 100000) { ok = NO; break; }
            float m48[12];
            if (![mem read:list + (uint64_t)48 * ti to:m48 size:48]) { ok = NO; break; }
            float px = m48[0], py = m48[1], pz = m48[2];
            float rx = m48[4], ry = m48[5], rz = m48[6], rw = m48[7];
            float sx = m48[8], sy = m48[9], sz = m48[10];
            float qn = rx * rx + ry * ry + rz * rz + rw * rw;
            if (!(qn > 0.5f && qn < 1.5f)) { ok = NO; break; }  // wrong offset guard

            // #107 rotation compose: wq = parent × wq
            if (rotOK) {
                float x1 = rx, y1 = ry, z1 = rz, w1 = rw;
                float x2 = wq[0], y2 = wq[1], z2 = wq[2], w2 = wq[3];
                wq[0] = w1*x2 + x1*w2 + y1*z2 - z1*y2;
                wq[1] = w1*y2 - x1*z2 + y1*w2 + z1*x2;
                wq[2] = w1*z2 + x1*y2 - y1*x2 + z1*w2;
                wq[3] = w1*w2 - x1*x2 - y1*y2 - z1*z2;
            }

            float scaleX = result.x * sx;
            float scaleY = result.y * sy;
            float scaleZ = result.z * sz;

            result.x = px + scaleX +
                (scaleX * ((ry * ry * -2.0f) - (rz * rz * 2.0f))) +
                (scaleY * ((rw * rz * -2.0f) - (ry * rx * -2.0f))) +
                (scaleZ * ((rz * rx * 2.0f) - (rw * ry * -2.0f)));
            result.y = py + scaleY +
                (scaleX * ((rx * ry * 2.0f) - (rw * rz * -2.0f))) +
                (scaleY * ((rz * rz * -2.0f) - (rx * rx * 2.0f))) +
                (scaleZ * ((rw * ry * -2.0f) - (rz * rx * 2.0f)));
            result.z = pz + scaleZ +
                (scaleX * ((rw * rz * 2.0f) - (ry * rx * -2.0f))) +
                (scaleY * ((rw * ry * -2.0f) - (rz * rx * 2.0f))) +
                (scaleZ * ((rx * rx * -2.0f) - (ry * ry * 2.0f)));

            int32_t nti = 0;
            if (![mem read:idxs + (uint64_t)4 * ti to:&nti size:4]) { ok = NO; break; }
            ti = nti;
        }
        if (!ok) continue;
        if (!isfinite(result.x) || !isfinite(result.y) || !isfinite(result.z)) continue;
        if (fabsf(result.x) > 2000.f || fabsf(result.z) > 2000.f) continue;
        if (result.y < -50.f || result.y > 300.f) continue;   // #273

        if (outQ && rotOK) {
            float n2 = wq[0]*wq[0] + wq[1]*wq[1] + wq[2]*wq[2] + wq[3]*wq[3];
            if (n2 > 0.25f && n2 < 4.f) {
                outQ[0] = wq[0]; outQ[1] = wq[1]; outQ[2] = wq[2]; outQ[3] = wq[3];
            }
        }
        if (sMOff != mo) {
            sMOff = mo;
            [self log:[NSString stringWithFormat:
                @"posExt layout: nat+0x%X/+0x%X OK (%.1f,%.1f,%.1f)",
                mo, io, result.x, result.y, result.z]];
        }
        if (outPos) *outPos = result;
        return YES;
    }
    return NO;
}

- (BOOL)posExtFull:(uint64_t)transManaged pos:(FFVector3 *)outPos rot:(float *)outQ {
    return [self posExtIdx:transManaged index:-1 pos:outPos rot:outQ];
}

- (FFVector3)posExt:(uint64_t)transManaged {
    FFVector3 v = {0, 0, 0};
    [self posExtFull:transManaged pos:&v rot:NULL];
    return v;
}

- (FFVector3)readWorldPos:(uint64_t)entity {
    return [self readWorldPosC:entity cache:NULL];
}

- (FFVector3)readWorldPosC:(uint64_t)entity cache:(FFPosCache *)c {
    FFVector3 v = {0, 0, 0};
    if (!entity) return v;
    FFMemory *mem = [FFMemory shared];
    // #126 fast paths — reuse the resolve from a previous frame. The
    // full logic below ends in window SCANS (84 + 248 vm_reads) that
    // must never run at 60 Hz; they were the ESP lag.
    if (c && c->ent == entity && c->path != 0) {
        if (c->path == -1) return v;   // failed this player's life
        if (c->path == 1) {
            uint64_t tr = 0;
            if ([mem read:entity + OFF_ENTITY_TRANSFORM to:&tr size:8] &&
                tr >= 0x100000000ULL && tr <= 0x800000000ULL) {
                FFVector3 w = [self posExt:tr];
                if (!(w.x == 0.f && w.y == 0.f && w.z == 0.f) &&
                    isfinite(w.x) && isfinite(w.y) && isfinite(w.z))
                    return w;
            }
            c->path = 0;   // structure changed → full resolve
        } else if (c->path == 2) {
            uint64_t tr = 0, nat = 0;
            if ([mem read:entity + OFF_ENTITY_TRANSFORM to:&tr size:8] &&
                tr >= 0x100000000ULL && tr <= 0x800000000ULL &&
                [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8] &&
                nat == c->nat) {
                float c3[3] = {0, 0, 0};
                if ([mem read:nat + (uint64_t)c->off to:c3 size:12] &&
                    isfinite(c3[0]) && isfinite(c3[1]) && isfinite(c3[2]) &&
                    !(c3[0] == 0.f && c3[1] == 0.f && c3[2] == 0.f)) {
                    float fy = c3[1];
                    if (fy < -50.f || fy > 300.f) fy = 0.f;   // #273
                    if (FFValidTripletW(c3[0], fy, c3[2])) {
                        BOOL okD = YES;
                        if (_camCalibrated) {
                            float dx = c3[0] - _camPos.x,
                                  dy = fy - _camPos.y,
                                  dz = c3[2] - _camPos.z;
                            okD = (dx * dx + dy * dy + dz * dz) <=
                                  2000.f * 2000.f;
                        }
                        if (okD) {
                            v.x = c3[0]; v.y = fy; v.z = c3[2];
                            return v;
                        }
                    }
                }
            }
            c->path = 0;
        } else if (c->path == 3) {
            float c3[3] = {0, 0, 0};
            if ([mem read:entity + (uint64_t)c->off to:c3 size:12] &&
                isfinite(c3[0]) && isfinite(c3[1]) && isfinite(c3[2]) &&
                !(c3[0] == 0.f && c3[1] == 0.f && c3[2] == 0.f)) {
                float fy = c3[1];
                if (fy < -50.f || fy > 300.f) fy = 0.f;   // #273
                if (FFValidTripletW(c3[0], fy, c3[2])) {
                    BOOL okD = YES;
                    if (_camCalibrated) {
                        float dx = c3[0] - _camPos.x,
                              dy = fy - _camPos.y,
                              dz = c3[2] - _camPos.z;
                        okD = (dx * dx + dy * dy + dz * dz) <=
                              2000.f * 2000.f;
                    }
                    if (okD) {
                        v.x = c3[0]; v.y = fy; v.z = c3[2];
                        return v;
                    }
                }
            }
            c->path = 0;
        }
    }
    uint64_t tr0 = 0, nat0 = 0;
    float raw0[3] = {0, 0, 0};
    int rd0 = 0;
    // Once calibrated, a candidate more than 2 km from the camera is
    // junk (velocity/scale triplets etc.) — same bound the calibrate
    // distance recount uses.
    auto distOK = [&](float x, float y, float z) -> bool {
        if (!_camCalibrated) return true;
        float dx = x - _camPos.x, dy = y - _camPos.y, dz = z - _camPos.z;
        return dx * dx + dy * dy + dz * dz <= 2000.f * 2000.f;
    };
    // Path 0 (Fl0rk): hierarchy walk via the transform's matrix list —
    // ground truth. Flat reads below return (0,0,0) on root transforms.
    {
        uint64_t trP0 = 0;
        [mem read:entity + OFF_ENTITY_TRANSFORM to:&trP0 size:8];
        if (trP0 >= 0x100000000ULL && trP0 <= 0x800000000ULL) {
            FFVector3 w = [self posExt:trP0];
            if (!(w.x == 0.f && w.y == 0.f && w.z == 0.f) &&
                isfinite(w.x) && isfinite(w.y) && isfinite(w.z) &&
                distOK(w.x, w.y, w.z)) {
                if (c) {
                    c->ent = entity; c->path = 1;
                    c->nat = 0; c->off = 0;
                }
                return w;
            }
        }
    }
    // Path 1 (world entities): chase Transform -> m_CachedPtr -> native.
    // run87: entity native position lives at 0xD0/D4/D8 (chase#2
    // (17.0,12.6,75.5), chase#3 (67.9,11.5,17.0) — W-valid ~120 m from
    // the camera) while 0x58 — the CAMERA object's offset — reads
    // (0,0,0) on entity natives. Order: D0 first, locked camera offset
    // second, then a bounded native-window scan.
    {
        uint64_t tr = 0, nat = 0;
        [mem read:entity + OFF_ENTITY_TRANSFORM to:&tr size:8];
        if (tr >= 0x100000000ULL && tr <= 0x800000000ULL) {
            [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8];
            tr0 = tr; nat0 = nat;
            if (nat >= 0x100000000ULL && nat <= 0x800000000ULL) {
                int tryOff[3] = {0xD0, _posOffset, 0};  // 0 -> scan marker
                for (int ti = 0; ti < 3; ti++) {
                    int lo = (ti < 2) ? tryOff[ti] : 0x10;
                    int hi = (ti < 2) ? tryOff[ti] : 0x160;
                    if (ti == 1 && tryOff[1] == tryOff[0]) continue;
                    for (int off = lo; off <= hi; off += 4) {
                        if (ti == 2 && (off == 0xD0 || off == _posOffset))
                            continue;
                        float c3[3] = {0, 0, 0};
                        BOOL rd = [mem read:nat + (uint64_t)off to:c3 size:12];
                        if (ti == 0) {
                            rd0 = rd ? 1 : 0;
                            raw0[0] = c3[0]; raw0[1] = c3[1]; raw0[2] = c3[2];
                        }
                        if (!rd) continue;
                        if (!isfinite(c3[0]) || !isfinite(c3[1]) ||
                            !isfinite(c3[2])) continue;
                        float fy = c3[1];
                        if (fy < -50.f || fy > 300.f) fy = 0.f;   // #273
                        // W gate: reject (0,0,0)/config/pointer junk —
                        // callers skip pos=0 instead of drawing origin
                        // boxes (run78 origin-boxes).
                        if (FFValidTripletW(c3[0], fy, c3[2]) &&
                            distOK(c3[0], fy, c3[2])) {
                            v.x = c3[0]; v.y = fy; v.z = c3[2];
                            if (c) {
                                c->ent = entity; c->path = 2;
                                c->nat = nat; c->off = off;
                            }
                            return v;
                        }
                    }
                }
            }
        }
    }
    // run86 diagnostics: dump BOTH windows the first times Path1 fails
    // post-calibration — shows where the entity position actually lives
    // (run85: tr/nat both valid pointers but nat+0x58 read (0,0,0)).
    static int chaseDiag = 0;
    if (FFDiagVerbose() && chaseDiag < 3 && _posOffset > 0) {   // #272 — kills chase#/TR-flt/NAT-flt
        chaseDiag++;
        [self log:[NSString stringWithFormat:
            @"chase#%d: e=0x%llX tr=0x%llX nat=0x%llX off=0x%X rd=%d raw=(%.1f,%.1f,%.1f)",
            chaseDiag, entity, tr0, nat0, _posOffset, rd0,
            raw0[0], raw0[1], raw0[2]]];
        if (tr0) {
            char fl1[384];
            FFFloatLine(mem, tr0, "TR flt", fl1, sizeof(fl1));
            [self log:[NSString stringWithUTF8String:fl1]];
        }
        if (nat0) {
            char fl2[384];
            FFFloatLine(mem, nat0, "NAT flt", fl2, sizeof(fl2));
            [self log:[NSString stringWithUTF8String:fl2]];
        }
    }
    // Path 2 (raw object): the LOCAL player's transform pointer is
    // empty (run85 chase#1 tr=0x0) so Path1 never runs for it — its
    // position sits inline on the raw object (run87 L flt 1A0:68.0
    // 1A4:11.4 1A8:15.9; run81 showed the same values at 0xD0).
    // Scan the raw window; W + distance gates reject junk.
    for (int off = 0x10; off <= 0x3F4; off += 4) {
        float c3[3] = {0, 0, 0};
        if (![mem read:entity + (uint64_t)off to:c3 size:12]) continue;
        if (!isfinite(c3[0]) || !isfinite(c3[1]) || !isfinite(c3[2]))
            continue;
        float fy = c3[1];
        if (fy < -50.f || fy > 300.f) fy = 0.f;   // #273
        if (FFValidTripletW(c3[0], fy, c3[2]) && distOK(c3[0], fy, c3[2])) {
            v.x = c3[0]; v.y = fy; v.z = c3[2];
            if (c) {
                c->ent = entity; c->path = 3;
                c->nat = 0; c->off = off;
            }
            return v;
        }
    }
    if (c) { c->ent = entity; c->path = -1; c->nat = 0; c->off = 0; }
    return v;
}

// Best-effort runtime klass name: Il2CppClass.name is a plain C string
// (char* into metadata), NOT an il2cpp String — run77 kfn=?/? came from
// reading it as readIL2CPPString. Probe pointer slots +0x10..+0x30, then
// validate as an identifier-ish C string.
// #109: placeholder / class-style strings are NOT real nicknames — the
// user's matches showed "PlayerNetwork" everywhere (klass-tag or junk
// fields, never a real name).
static BOOL FFNameFake(NSString *s) {
    if (!s.length) return NO;
    if ([s caseInsensitiveCompare:@"PlayerNetwork"] == NSOrderedSame) return YES;
    if ([s caseInsensitiveCompare:@"Player"] == NSOrderedSame) return YES;
    if ([s rangeOfString:@"Training"
                 options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    if ([s rangeOfString:@"Player_"].location != NSNotFound) return YES;
    return NO;
}

static NSString *FFKlassName(FFMemory *mem, uint64_t k) {
    k &= ~7ULL;   // #109: klass ptrs carry tag bits (Lklass=…21)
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
    k &= ~7ULL; base &= ~7ULL;   // #109 tag bits on klass pointers
    if (k == base) return YES;   // #110: same klass IS its own subclass —
                                 // without this, exact-match entities fell
                                 // to the name-match branch (worldTag=
                                 // "PlayerNetwork" on every Player).
    if (!k || k < 0x100000000ULL || k > 0x800000000ULL) return NO;
    for (int hop = 0; hop < 5; hop++) {
        uint64_t nxt = 0;
        for (int po = 0; po < 4; po++) {
            uint64_t q = 0;
            [mem read:k + 0x40 + (uint64_t)po * 8 to:&q size:8];
            q &= ~7ULL;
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
    if (y < -50.f || y > 300.f) return NO;   // #273
    float mn = x < y ? (x < z ? x : z) : (y < z ? y : z);
    float mx = x > y ? (x > z ? x : z) : (y > z ? y : z);
    // spread >= 2 (was 0.5): run78 locked config (1.0,1.0,0.0) at 0x128 —
    // real world positions are metres apart, config vectors are not.
    if (mx - mn < 2.f) return NO;
    int big = (fabsf(x) >= 1.f) + (fabsf(y) >= 1.f) + (fabsf(z) >= 1.f);
    if (big < 2) return NO;
    return YES;
}

// run84: Transform layout has m_LocalRotation (unit quaternion, 16 B)
// immediately BEFORE m_LocalPosition — a candidate position offset is
// real iff the 4 floats behind it look like a unit quaternion. run83
// ctop tied 54/58/5C/60 (sliding windows over the same camera data)
// and the coupled read picked 0x54: cam=(0.7,138.8,1102.8) — shifted
// one float; true camera @0x58=(138.8,1102.8,16.4). Quat@0x48 for the
// real offset = (0.7,<1e-4,<1e-4,0.7) -> |q|^2=0.98 PASS; quat behind
// 0x54/0x5C/0x60 contain 138.8/1102.8 -> FAIL.
static BOOL FFQuatBehind(FFMemory *mem, uint64_t base, int off) {
    if (off < 0x10) return NO;
    float q[4];
    if (![mem read:base + (uint64_t)(off - 0x10) to:q size:16]) return NO;
    float s = 0;
    for (int i = 0; i < 4; i++) {
        if (!isfinite(q[i]) || fabsf(q[i]) > 1.01f) return NO;
        s += q[i] * q[i];
    }
    return s >= 0.8f && s <= 1.2f;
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
// #275 — FROZEN-CAMERA SELF-HEAL. The aim's eye-pivot gate calls this
// when the camera position read has been frozen far from a LIVE body (the
// 22:34 log sat on `camera 118.3,5.1,119.9 … camMoves=0` for 216 s while
// the user was alive and firing — the camera OBJECT had been destroyed /
// recreated by a death+respawn and nothing re-ran calibrate because
// _camCalibrated stayed YES). Clearing the camera subset makes the next
// refresh tick re-calibrate; the VP matrix is dropped too (its offset
// moved 0x100 → 0x30C mid-match in the same log).
- (void)forceCameraReprobe {
    // #285 — SELF-THROROTTLE. The 16:26 log called this EVERY TICK (the
    // garbage VP eye tripped the aim's frozen-camera detector 40x in 12 s)
    // and each call reset _camMgr/_calibAttempts/_lastCalibAt, so the
    // "CALIB: waiting camera native (try 1)" + "CameraControllerManager
    // late-resolved" pair spammed ~1/s all match. One re-probe per 2 s is
    // plenty — the thing being re-probed cannot change faster.
    static CFAbsoluteTime sReprobeAt285 = 0;
    CFAbsoluteTime tR285 = CFAbsoluteTimeGetCurrent();
    if (sReprobeAt285 > 0 && tR285 - sReprobeAt285 < 2.0) return;
    sReprobeAt285 = tR285;
    _camCalibrated = NO;
    _camNat = 0;
    _camPosOff = 0;
    _camTrM = 0;
    _camMgr = 0;   // #283 — re-walk the whole chain, not just the native
    _camObj = 0;
    _camPoseOK = NO;
    _camEyeStale = NO;
    _eyeFwdOK = NO;
    _lastCalibAt = 0;
    _calibAttempts = 0;
    // #285 — NEVER NUKE A HEALTHY VP. The old unconditional `_vpOK = NO;
    // _vpNat = 0` turned every re-probe request into an ESP blackout
    // (16:26 log: `espDraw: … drawn=0 … vp=0/0/1 … vpNat=0x0` then a
    // re-found matrix 1 s later, forever — user: "esp cũng bật dật dật
    // ẩn hiện"). The VP has its OWN per-frame validation and its own
    // frozen detection (below) — clear it only when it is already
    // missing or stale, i.e. when clearing it costs nothing.
    BOOL vpHealthy285 = (_vpOK && !_vpStale);
    if (!vpHealthy285) {
        _vpOK = NO;
        _vpNat = 0;
        _vpStale = NO;
    }
    [self log:[NSString stringWithFormat:
        @"cam re-probe requested (frozen camera read) — recalibrating %@",
        vpHealthy285 ? @"camera (VP kept: matrix healthy)"
                     : @"camera + VP"]];
}

- (void)calibrate {
    static int sGoodOff282 = 0;   // #282 last accepted camera-position offset (class layout constant)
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
            // #112: broaden — match4 waited camera native ×20 with mgr
            // already resolved (off=0x0 calib=0 for 100 s).
            const int dataOffs[5] = {0x10, 0x18, 0x20, 0x28, 0x30};
            for (int d = 0; d < 5 && !camNat; d++) {
                uint64_t base0 = 0;
                [mem read:arr + dataOffs[d] to:&base0 size:8];
                if (base0 < 0x100000000ULL || base0 > 0x800000000ULL) continue;
                uint64_t cTr = 0;
                [mem read:base0 + OFF_CCB_CAMERA_TRANSFORM to:&cTr size:8];
                if (cTr < 0x100000000ULL || cTr > 0x800000000ULL) continue;
                uint64_t nat = 0;
                [mem read:cTr + OFF_MANAGED_CACHED_PTR to:&nat size:8];
                if (nat > 0x100000000ULL && nat < 0x800000000ULL) {
                    // #283 — A NATIVE WHOSE POSITION IS OFF THE LIVE BODY
                    // IS NOT THE CAMERA. The chain walk used to accept the
                    // first plausible pointer — after a match change that
                    // was the previous match's FREED camera native (16:26
                    // log: Cnat=0x285F3DA10, position frozen 118 m from the
                    // body). Prove the candidate against the live body
                    // before accepting it: one 12-byte read at the known
                    // class-layout offset. A native that fails is skipped
                    // and the next controller candidate is tried; when the
                    // body is unknown or the read fails, behavior is
                    // unchanged.
                    BOOL natOK283 = YES;
                    int chkOff283 = (sGoodOff282 > 0) ? sGoodOff282 : 0x58;
                    if (_localPlayer) {
                        FFVector3 lbN283 = [self readWorldPos:_localPlayer];
                        if (isfinite(lbN283.x) && isfinite(lbN283.y) &&
                            isfinite(lbN283.z) &&
                            !(lbN283.x == 0 && lbN283.y == 0 && lbN283.z == 0)) {
                            float pc283[3] = {0, 0, 0};
                            if ([mem read:nat + (uint64_t)chkOff283
                                       to:pc283 size:12] &&
                                FFValidTripletW(pc283[0], pc283[1], pc283[2])) {
                                float nx = pc283[0] - lbN283.x,
                                      ny = pc283[1] - lbN283.y,
                                      nz = pc283[2] - lbN283.z;
                                if (sqrtf(nx*nx + ny*ny + nz*nz) > 25.f)
                                    natOK283 = NO;   // dead/freed camera object
                            }
                        }
                    }
                    if (natOK283) {
                        camNat = nat;
                        _camTrM = cTr;   // #105: posExt walk → WORLD eye
                    }
                }
            }
        }
    }

    if (!camNat) {
        // #112: log WHERE the chain dies (mgr → arr → base0 → cTr → nat)
        // — match4: "waiting camera native" ×20 while mgr resolved.
        static int sCNDiag = 0;
        if (sCNDiag < 3) {
            sCNDiag++;
            uint64_t mgr2d = _camMgr, arr2 = 0, b2 = 0, t2 = 0, n2 = 0;
            if (mgr2d > 0x100000000ULL && mgr2d < 0x800000000ULL)
                [mem read:mgr2d + OFF_CAMMGR_CONTROLLERS to:&arr2 size:8];
            if (arr2 > 0x100000000ULL && arr2 < 0x800000000ULL) {
                [mem read:arr2 + 0x10 to:&b2 size:8];
                if (b2 > 0x100000000ULL && b2 < 0x800000000ULL)
                    [mem read:b2 + OFF_CCB_CAMERA_TRANSFORM to:&t2 size:8];
                if (t2 > 0x100000000ULL && t2 < 0x800000000ULL)
                    [mem read:t2 + OFF_MANAGED_CACHED_PTR to:&n2 size:8];
            }
            [self log:[NSString stringWithFormat:
                @"camNatDiag: mgr=0x%llX arr=0x%llX b10=0x%llX cTr=0x%llX nat=0x%llX",
                mgr2d, arr2, b2, t2, n2]];
        }
        // #101: the CameraControllerManager (and its controllers) may be
        // created AFTER resolve while the match loads — retry the read on
        // every calib attempt instead of staying stuck forever (log saw
        // "not at Match+0xE0" then try1..try9 with camMgr=0 all session).
        if (!_camMgr && _matchInstance) {
            uint64_t mgr2 = 0;
            [mem read:_matchInstance + OFF_MATCH_CAMERA_MANAGER
                     to:&mgr2 size:8];
            if (mgr2 > 0x100000000ULL && mgr2 < 0x800000000ULL) {
                _camMgr = mgr2;
                uint64_t co2 = 0;
                [mem read:mgr2 + OFF_CAMMGR_CAMERA to:&co2 size:8];
                _camObj = co2;
                [self log:[NSString stringWithFormat:
                    @"CameraControllerManager late-resolved: 0x%llX", mgr2]];
            }
        } else if (_camMgr) {
            uint64_t co2 = 0;
            [mem read:_camMgr + OFF_CAMMGR_CAMERA to:&co2 size:8];
            if (co2 > 0x100000000ULL && co2 < 0x800000000ULL) _camObj = co2;
        }
        // #284 — WITH A LIVE VP THERE IS NOTHING TO SPIN FOR. The
        // 16:53 log ran "CALIB: waiting camera native (try 42..53)" every
        // 5 s all match, each try a wide offset scan, while the camera
        // OBJECT was alive the whole time (VP matrix @camMain+0x100 read
        // and validated per frame). When the VP-derived eye validates,
        // the module already has everything the transform chain would
        // have provided — the retry slows to ~30 s and the log to once
        // per 30 s instead of burning a scan burst every 5 s forever.
        float vpe284w[3];
        BOOL vpLive284 = [self vpCameraEye:vpe284w];
        static CFAbsoluteTime sWaitLog284 = 0;
        CFAbsoluteTime tW284 = CFAbsoluteTimeGetCurrent();
        if (!vpLive284 || tW284 - sWaitLog284 > 30.0) {
            if (vpLive284) sWaitLog284 = tW284;
            [self log:[NSString stringWithFormat:
                @"CALIB: waiting camera native (try %d)%s", _calibAttempts,
                vpLive284 ? " — VP eye live, retry slowed to 30 s" : ""]];
        }
        if (vpLive284) _lastCalibAt = tW284 + 25.0;   // gate: <5 s → skips ~30 s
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
    int cCands[8]; int cCandN = 0;   // all best-score offsets (run84)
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
            cCandN = 0; cCands[cCandN++] = off;
        } else if (score == cBestScore && score > 0 && cCandN < 8) {
            cCands[cCandN++] = off;   // keep ties for quat disambiguation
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
        // #282 — INSTANT RECALIBRATION FROM THE LAST GOOD LAYOUT. The
        // position offsets are CLASS-LAYOUT constants (0x58/0x5C/0x60 all
        // session); a new match recreates the camera OBJECT, not the
        // class. Trying the cached offset on the fresh native is one
        // 12-byte read + the body-distance proof — the module is live the
        // moment the match is ("vao tran la san sang luon khong phai doi
        // quet dich"). Only when that fails does the slow window scan
        // below run.
        {
            if (sGoodOff282 > 0 &&
                [mem read:camNat + (uint64_t)sGoodOff282 to:cam size:12] &&
                FFValidTripletW(cam[0], cam[1], cam[2]) && cam[1] >= 1.f) {
                BOOL nearBody282 = NO;
                if (_localPlayer) {
                    FFVector3 lb282 = [self readWorldPos:_localPlayer];
                    if (isfinite(lb282.x) && isfinite(lb282.y) && isfinite(lb282.z) &&
                        !(lb282.x == 0 && lb282.y == 0 && lb282.z == 0)) {
                        float dx2 = cam[0] - lb282.x, dy2 = cam[1] - lb282.y,
                              dz2 = cam[2] - lb282.z;
                        nearBody282 = (sqrtf(dx2*dx2 + dy2*dy2 + dz2*dz2) <= 20.f);
                    }
                }
                if (nearBody282) camOff = sGoodOff282;
            }
        }
        // run84: ctop ties (54/58/5C/60 all=40) — prefer the offset that
        // sits behind a unit quaternion (m_LocalRotation @ off-0x10);
        // the shifted windows fail the quat check.
        int cPick = cBestOff;
        for (int i = 0; i < cCandN; i++) {
            if (FFQuatBehind(mem, camNat, cCands[i])) { cPick = cCands[i]; break; }
        }
        if (cPick > 0 &&
            [mem read:camNat + (uint64_t)cPick to:cam size:12] &&
            FFValidTripletW(cam[0], cam[1], cam[2]) && cam[1] >= 1.f) {
            camOff = cPick;
        } else {
            // Fallback: ascending window scan — pass 0 requires the quat
            // (true Transform position), pass 1 accepts any W+y>=1
            // window (layout variants where rotation isn't at off-0x10).
            for (int pass = 0; pass < 2 && !camOff; pass++) {
                for (int off = 0x10; off <= 0x3F4 && !camOff; off += 4) {
                    float c[3];
                    if (![mem read:camNat + (uint64_t)off to:c size:12]) continue;
                    if (!FFValidTripletW(c[0], c[1], c[2]) || c[1] < 1.f) continue;
                    if (pass == 0 && !FFQuatBehind(mem, camNat, off)) continue;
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
        // #282 — A CALIBRATION THAT LANDS OFF THE LIVE BODY IS GARBAGE.
        // The 16:01:01 new-match log ACCEPTED `CALIB OK … cam=(-49.5,
        // 18.9,-11.9)` with validN=0 while the live local body sat ~70 m
        // away — aim + ESP then stayed dead until the user toggled the
        // module off/on ("chuyen sang tran moi co luc loi khong he hoat
        // dong phai tat di bat lai"). A third-person camera NEVER sits more
        // than 20 m from its own live body: refuse the calibration, keep
        // the previous one, and retry on the very next refresh. (A wrong
        // serve is worse than no serve.)
        if (_localPlayer) {
            FFVector3 lb282b = [self readWorldPos:_localPlayer];
            if (isfinite(lb282b.x) && isfinite(lb282b.y) && isfinite(lb282b.z) &&
                !(lb282b.x == 0 && lb282b.y == 0 && lb282b.z == 0)) {
                float dx3 = cam[0] - lb282b.x, dy3 = cam[1] - lb282b.y,
                      dz3 = cam[2] - lb282b.z;
                float dcb282b = sqrtf(dx3*dx3 + dy3*dy3 + dz3*dz3);
                if (dcb282b > 20.f) {
                    // #283 — THE REJECTION MUST RE-RESOLVE THE CAMERA, NOT
                    // RETRY THE SAME DEAD CHAIN. The 16:26 log ran try
                    // 302..341 in 12 s — every one re-resolving the same
                    // freed Cnat=0x285F3DA10 and reading the previous
                    // match's frozen camera position (-49.5,18.9,-11.9) —
                    // while `off=0x0 calib=0` left every position read and
                    // the aim eye dead. A camera native whose position is
                    // off the live body is NOT the camera: drop the WHOLE
                    // chain (manager/object/transform/native) so the next
                    // calibrate re-walks it from the live match, retry at a
                    // bounded 0.5 s instead of every call (the old
                    // retry-at-once burned a full scan per frame), and log
                    // at most once per 2 s.
                    _camMgr = 0; _camObj = 0; _camTrM = 0; _camNat = 0;
                    _camPosOff = 0;
                    static CFAbsoluteTime sRejLogAt283 = 0;
                    CFAbsoluteTime tRej283 = CFAbsoluteTimeGetCurrent();
                    if (tRej283 - sRejLogAt283 > 2.0) {
                        sRejLogAt283 = tRej283;
                        [self log:[NSString stringWithFormat:
                            @"CALIB REJECTED: cam=(%.1f,%.1f,%.1f) is %.1fm "
                            @"from the live body — camera chain dropped, "
                            @"re-resolving (%s)",
                            cam[0], cam[1], cam[2], dcb282b,
                            _camCalibrated ? "previous kept"
                                           : "no previous — aim pivots on body"]];
                    }
                    _lastCalibAt = tRej283 - 4.5;   // next try in 0.5 s
                    return;
                }
            }
        }
        // Distance recount vs the TRUE camera (<=2000 — kills leftover
        // pointer triplets, keeps aircraft ground/air entities).
        int validN = 0, distinctN = 0;
        float sX[6], sZ[6]; int nSeen = 0;
        for (int n = 0; n < _probeNatN; n++) {
            float c3[3];
            if (![mem read:_probeNats[n] + camOff to:c3 size:12]) continue;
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
        {   // #282 — remember the layout for the instant match-entry recalib
            static int *unused282 = NULL; (void)unused282;
        }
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
// #110: pose-hold — transient pose drops (eye=fwd axis frames) made all
// boxes jump off-screen → "ESP blank" flicker. Reuse the last good quat
// for 1.5 s before falling back to lookAt.
- (BOOL)poseUsable {
    return _camPoseOK ||
           (_camQTime > 0 && CFAbsoluteTimeGetCurrent() - _camQTime < 1.5);
}

- (CGPoint)project:(FFVector3)pos {
    CGPoint out = CGPointMake(-9999, -9999);
    // #284 — A VALID VP-DERIVED EYE IS AS GOOD AS A CALIBRATION. The old
    // guard (`!_camCalibrated || _posOffset <= 0`) was a proxy for "the
    // eye cannot be trusted" — but when vpCameraEye produced a body-
    // validated camera position within the last second, the eye IS the
    // game's own and the aim-quat forward is live: project from it. This
    // closes the last `ESP blank: … vpStale=1 why=1` window (a stale VP
    // fell back to project(), which returned why=1 while uncalibrated).
    BOOL vpEye284 = _camPosFromVP284 &&
        (CFAbsoluteTimeGetCurrent() - _camEyeVPAt284) < 1.0;
    if ((!_camCalibrated || _posOffset <= 0) && !vpEye284) {
        _projWhy = 1; return out;
    }
    FFVector3 eye = _camPos;
    FFVector3 f = {0, 0, 0}, sv = {0, 0, 0}, u = {0, 0, 0};
    // #143: the _camPos built by refreshCamPos may still be the frozen
    // m_LocalPosition of the camera transform (a value frozen across
    // matches, e.g. (-49.5,18.9,-11.9)) — OR simply a stale eye from a
    // camera-walk failure. An eye that is far from the local player
    // produces garbage everywhere (boxes on the wrong spot, why=2
    // blanks, aim-quats pointing the wrong way). Never trust it: use
    // the pose path only when the eye is actually consistent with the
    // local player — otherwise the axis-derived eye takes over below.
    float lDist = sqrtf(
        (_localPos[0] - eye.x) * (_localPos[0] - eye.x) +
        (_localPos[1] - eye.y) * (_localPos[1] - eye.y) +
        (_localPos[2] - eye.z) * (_localPos[2] - eye.z));
    // #157: a frozen walk-derived eye must never be projected from
    // (the log line already promised "→ derived eye (axis)" but the
    // code kept using the frozen _camPos). Stale + derived below.
    BOOL usePose = [self poseUsable] && (lDist <= 15.f) && !_camEyeStale;
    // #157: in the fallback, prefer the walk-derived _camPos when it is
    // near the local player (the 8 m-back approximation is wrong for
    // prone/crouched cameras, where the real eye is close to the ground
    // and NOT 8 m behind the head). Fall back to the approximation only
    // when the walk eye is stale or far away.
    BOOL keepRealEye = (!_camEyeStale && lDist <= 20.f);
    // The hip pose path stays valid while scoping (the camera
    // transform itself is not replaced); the SCOPE ZOOM is applied
    // afterwards via _adsZ, which project() derives from the measured
    // scoped focal. Falling back to the hip pose while scoped keeps
    // the boxes glued to the aim-quat direction instead of freezing.
    if (usePose) {
        // #107 PRIMARY: full camera pose — basis from the camera
        // transform's world rotation composed up its hierarchy (the
        // local quat is FROZEN; the parent rotates live). No
        // lookAt-to-head: when aiming, the camera points at the
        // CROSSHAIR, not at the player's head — that angular gap was
        // the massive constant offset ("lệch siêu nặng").
        float qx = _camQ[0], qy = _camQ[1], qz = _camQ[2], qw = _camQ[3];
        f.x = 2.f * (qw * qy + qx * qz);
        f.y = 2.f * (qy * qz - qw * qx);
        f.z = 1.f - 2.f * (qx * qx + qy * qy);
        sv.x = 1.f - 2.f * (qy * qy + qz * qz);
        sv.y = 2.f * (qx * qy + qw * qz);
        sv.z = 2.f * (qx * qz - qw * qy);
        u.x = 2.f * (qx * qy - qw * qz);
        u.y = 1.f - 2.f * (qx * qx + qz * qz);
        u.z = 2.f * (qw * qx + qy * qz);
        // #127: reject wrong-quat windows — the local head must land
        // near the screen center (same 35% rule probeVP uses to accept
        // a matrix). Wrong pose → aim-quat fallback below THIS frame
        // instead of mass-failing w2s for every player (blank
        // w2s=15 off=0 — near players "not drawn").
        // #133 div guard (viewDiag): the 16:52 log showed pose/quat
        // divergence spikes to 73° right when blanks (why=2) hit —
        // the crosshair (aim quat) is the truth; a pose that far off
        // must not project this frame.
        if (_eyeFwdOK) {
            float d2 = f.x * _eyeFwd[0] + f.y * _eyeFwd[1] + f.z * _eyeFwd[2];
            if (d2 > 1.f) d2 = 1.f;
            if (d2 < -1.f) d2 = -1.f;
            if (acosf(d2) * 57.2958f > 25.f) { usePose = NO; _projWhy = 7; }
        }
        BOOL centerOK = NO;
        float lz = 0.f;
        {
            float headY = (_camEyeY > 0.f ? _camEyeY : (_localPos[1] + FFBoneHeadHeightForPose(POSE_STANDING)));
            // (head − eye)·f — the local head's depth in camera space.
            lz = (_localPos[0] - eye.x) * f.x +
                 (headY - eye.y) * f.y +
                 (_localPos[2] - eye.z) * f.z;
            if (lz >= 0.5f) {
                float sw = _screenW * 0.5f, sh = _screenH * 0.5f;
                float sx = sw + ((_localPos[0] - eye.x) * sv.x +
                    (headY - eye.y) * sv.y +
                    (_localPos[2] - eye.z) * sv.z) / lz * sw;
                float sy = sh - ((_localPos[0] - eye.x) * u.x +
                    (headY - eye.y) * u.y +
                    (_localPos[2] - eye.z) * u.z) / lz * sh;
                centerOK = isfinite(sx) && isfinite(sy) &&
                    fabsf(sx - sw) < sw * 0.35f &&
                    fabsf(sy - sh) < sh * 0.35f;
            } else if (lz > 0.f) {
                // #152: the head is at/behind the camera (lying down,
                // prone, close TPS) — the 35% center gate is impossible.
                // Trust the pose (the pose-walk is already validated via
                // poseUsable + the 25° quat guard above); the gate only
                // exists to reject wrong-quat windows when the head is clearly
                // in front of the camera. Falling back to the axis eye here
                // is what blanked ESP entirely while the player is prone.
                centerOK = YES;
            }
        }
        if (!centerOK && lz >= 0.5f) { usePose = NO; _projWhy = 7; }
    }
    if (!usePose) {
    // Fallback: aim-quat forward (#127). Targeting the local HEAD made
    // f degenerate when looking straight down (up×f ≈ 0) and pointed
    // f AWAY from the field when localPos glitched → z<0.5 for EVERY
    // player → blank w2s=15 off=0 with near players "missing". The
    // aim quat IS the camera/crosshair direction — use it directly.
    if (_eyeFwdOK) {
        // #157: keep the real walk-derived eye when it is valid and
        // near the local player (prone/crouched TPS cams are NOT 8 m
        // behind the head — the 8 m-back approximation is the bug that
        // made ESP slide off screen when lying down).
        if (keepRealEye) {
            eye.x = _camPos.x; eye.y = _camPos.y; eye.z = _camPos.z;
        } else {
            // #276 — 8 m → 2.5 m behind the head. The derived eye exists to
            // approximate the third-person camera, and the camera orbits at
            // 1.5-3.5 m; at 8 m every enemy closer than 8 m projected BEHIND
            // the eye → z<0.5 → why=2 → blank ESP. The 07:21 lobby/training
            // log blanked constantly with everyone at 2-20 m. 2.5 m keeps
            // close enemies in front of the eye.
            eye.x = _localPos[0] - _eyeFwd[0] * 2.5f;
            eye.y = (_camEyeY > 0.f ? _camEyeY : (_localPos[1] + FFBoneHeadHeightForPose(POSE_STANDING))) - _eyeFwd[1] * 2.5f;
            eye.z = _localPos[2] - _eyeFwd[2] * 2.5f;
        }
        static BOOL sFwdLog = NO;
        if (!sFwdLog) {
            sFwdLog = YES;
            [self log:[NSString stringWithFormat:
                @"eye=fwd axis (f=(%.2f,%.2f,%.2f) from aim quat)",
                _eyeFwd[0], _eyeFwd[1], _eyeFwd[2]]];
        }
        f.x = _eyeFwd[0]; f.y = _eyeFwd[1]; f.z = _eyeFwd[2];
        float flf = sqrtf(f.x * f.x + f.y * f.y + f.z * f.z);
        if (flf < 0.01f) { _projWhy = 4; return out; }
        f.x /= flf; f.y /= flf; f.z /= flf;
        FFVector3 upf = {0, 1, 0};
        sv.x = upf.y * f.z - upf.z * f.y;
        sv.y = upf.z * f.x - upf.x * f.z;
        sv.z = upf.x * f.y - upf.y * f.x;
        float slf = sqrtf(sv.x * sv.x + sv.y * sv.y + sv.z * sv.z);
        if (slf < 0.001f) {          // looking straight down/up
            sv.x = 1; sv.y = 0; sv.z = 0;
        } else {
            sv.x /= slf; sv.y /= slf; sv.z /= slf;
        }
        u.x = f.y * sv.z - f.z * sv.y;
        u.y = f.z * sv.x - f.x * sv.z;
        u.z = f.x * sv.y - f.y * sv.x;
    } else {
    FFVector3 tgt = {_localPos[0], _localPos[1], _localPos[2]};
    tgt.y += FFBoneHeadHeightForPose(POSE_STANDING);
    f.x = tgt.x - eye.x; f.y = tgt.y - eye.y; f.z = tgt.z - eye.z;
    float fl = sqrtf(f.x * f.x + f.y * f.y + f.z * f.z);
    if (fl < 0.01f) { _projWhy = 4; return out; }
    f.x /= fl; f.y /= fl; f.z /= fl;
    FFVector3 up = {0, 1, 0};
    // #107: s = up × f — Unity is LEFT-handed; the old f × up produced
    // a LEFT-pointing "right" axis → screen X mirrored ("ESP bị ngược")
    sv.x = up.y * f.z - up.z * f.y;
    sv.y = up.z * f.x - up.x * f.z;
    sv.z = up.x * f.y - up.y * f.x;
    float sl = sqrtf(sv.x * sv.x + sv.y * sv.y + sv.z * sv.z);
    if (sl < 0.001f) { _projWhy = 3; return out; }
    sv.x /= sl; sv.y /= sl; sv.z /= sl;
    // u = f × s (keeps up pointing UP with the corrected right axis)
    u.x = f.y * sv.z - f.z * sv.y;
    u.y = f.z * sv.x - f.x * sv.z;
    u.z = f.x * sv.y - f.y * sv.x;
    }
    }

    _projEye = eye; _projEyeOK = YES;      // #217 — publish the eye in use
    float vx = pos.x - eye.x, vy = pos.y - eye.y, vz = pos.z - eye.z;
    float x = vx * sv.x + vy * sv.y + vz * sv.z;   // right
    float y = vx * u.x + vy * u.y + vz * u.z;   // up
    float z = vx * f.x + vy * f.y + vz * f.z;   // depth (must be > 0)
    if (z < 0.5f) { _projWhy = 2; return out; }  // behind / too close

    // #133 live focal from the accepted matrix (beginFrameVP);
    // the fixed 65° guess only until the first good matrix.
    float tanHalf = (_tanH > 0.35f && _tanH < 0.85f) ? _tanH
                    : tanf(65.f * 3.14159265f / 360.f);
    float aspect = _screenW / _screenH;
    float ndcX = (x / z) / (tanHalf * aspect);
    float ndcY = (y / z) / tanHalf;
    // 2026-12-18: NO zoom multiplier here. The scope magnification is
    // already baked into the VP matrix (m0/m5 are the focal, and the
    // focal grows with the scope), and the VP path is the primary
    // projection. Multiplying this lookAt fallback by _adsZ was exactly
    // the "ESP lúc được lúc không khi bật scope": whichever path won the
    // frame decided whether the zoom got applied, so the boxes jumped
    // between two magnifications. The fallback now draws hip-framing
    // only, and is used only while no matrix exists at all.
    float ndcXs = ndcX, ndcYs = ndcY;
    if (ndcXs < -3.f || ndcXs > 3.f || ndcYs < -3.f || ndcYs > 3.f) {
        _projWhy = 8;
        return out;
    }
    out.x = (ndcXs + 1.f) * 0.5f * _screenW;
    out.y = (1.f - ndcYs) * 0.5f * _screenH;
    return out;
}

// #95: projection target follows the OVERLAY view bounds (portrait when
// our own app is front, landscape over Free Fire) — the init-time
// max/min values were always-landscape and broke portrait rebuilds.
- (void)setScreenW:(float)w h:(float)h {
    if (w > 1.f && h > 1.f) { _screenW = w; _screenH = h; }
}

// ============================================================
// Fl0rk VP-matrix W2S (esp/Core/GameLogic GetViewMatrix/WorldToScreen)
// ============================================================
// VP validation v2 (#93): v1 (m11≈±1, m15≈0) matched the PROJECTION
// matrix P (row3=(0,0,-1,0), m5=f=1.73 — identical every session) and
// rejected the real VP → w=-z_world<0.5 → every entity culled → boxes=0.
// Real VP: row3 = -viewZ = unit backward INCLUDING translation (m15≠0);
// row1 = f·viewRow → |m5|>1.05 proves the focal length is baked in.
static BOOL FFVPish(const float *m) {
    float r3 = m[3] * m[3] + m[7] * m[7] + m[11] * m[11];
    if (r3 < 0.8f || r3 > 1.2f) return NO;                  // unit backward row
    if (!(fabsf(m[15]) > 0.01f || fabsf(m[12]) > 0.01f ||
          fabsf(m[13]) > 0.01f)) return NO;                 // pure P has none
    if (!(fabsf(m[0]) > 0.05f && fabsf(m[0]) < 10.f &&
          fabsf(m[5]) > 0.05f && fabsf(m[5]) < 10.f)) return NO;
    if (!(fabsf(m[5]) > 1.05f || fabsf(m[0]) > 1.05f)) return NO;  // focal proof
    // #131: y-focal must be POSITIVE — the 12:06:15
    // log saw a TRANSPOSED slot read (m0=1.73 m5=-1.00) pass fabs and
    // feed vertically-flipped/misaligned boxes during scope. Real
    // camera matrices in the log all had m5=1.4..1.7, |m0|≤1.0.
    if (m[5] < 0.35f) return NO;
    // #144: the x-focal is a SEPARATE sanity bound, but it used to be
    // hip-only (|m0| ≤ 1.5). The scope scales the x-focal the same way
    // the y-focal scales (r1 = sqrt(m1²+m5²+m9²)), so a scoped matrix
    // at r1≈6-7 fails a hip-only bound → per-frame validation rejects
    // the correct matrix → _vpStale → ESP blank. Keep a strict
    // shape-ratio check instead (hip m0≈0.9, m5≈1.7; scope m0≈4-5,
    // m5≈6-7 → ratio 0.5–0.75; wildly off → reject).
    if (fabsf(m[0]) > fabsf(m[5]) * 1.8f) return NO;
    return YES;
}

- (BOOL)vpOK { return _vpOK; }
- (float)tanH { return _tanH; }
- (float)screenW { return _screenW; }
- (BOOL)vpFocalRowsR0:(float *)r0 r1:(float *)r1 {
    if (!_vpOK || _vpStale) return NO;
    float a = sqrtf(_vpCur[0]*_vpCur[0] + _vpCur[4]*_vpCur[4] + _vpCur[8]*_vpCur[8]);
    float b = sqrtf(_vpCur[1]*_vpCur[1] + _vpCur[5]*_vpCur[5] + _vpCur[9]*_vpCur[9]);
    if (!(a > 0.02f) || !(b > 0.02f)) return NO;
    if (r0) *r0 = a;
    if (r1) *r1 = b;
    return YES;
}
- (float)screenH { return _screenH; }
- (uint64_t)vpNat { return _vpNat; }
- (uint32_t)vpOff { return _vpOff; }
- (BOOL)vpIsStale { return _vpStale; }
- (uint64_t)currentMatchInstance { return _matchInstance; }   // #289

// #138 — applied from the background pass-2 scan. Must only RUN when
// the current _vpOK is still NO (nobody else beat us with pass1) —
// otherwise this is a stale/duplicate scan that must not clobber a
// fresher matrix. Brief unsynchronized read/write is benign on
// aligned 64-bit fields (and this is the same pattern the hot path uses).
- (void)_applyAsyncVP:(uint64_t)nat off:(uint32_t)off tag:(const char *)tag m:(const float *)m {
    if (_vpOK) return;
    // #150: the scan ran seconds ago on a low-priority queue — re-read the
    // matrix NOW and re-validate, otherwise a stale/junk slot gets pinned.
    FFMemory *mem = [FFMemory shared];
    if (nat < 0x100000000ULL || nat > 0x800000000ULL || off > 0x1000) return;
    float m2[16];
    BOOL ok2 = YES;
    for (int i = 0; i < 16; i++) {
        if (![mem readFloat:nat + off + (uint64_t)i * 4 to:&m2[i]]) { ok2 = NO; break; }
    }
    if (!ok2 || !FFVPish(m2)) return;
    float r12 = sqrtf(m2[1]*m2[1] + m2[5]*m2[5] + m2[9]*m2[9]);
    if (!(r12 >= 1.30f && r12 <= 9.5f)) return;       // junk focal
    if (fabsf(m2[15]) < 1.5f) return;                  // junk translation
    _vpNat = nat;
    _vpOff = off;
    _vpOK = YES;
    [self log:[NSString stringWithFormat:
        @"VP matrix @%s+0x%X (m0=%.2f m5=%.2f m11=%.2f m15=%.2f) [async pass2]",
        tag, off, m2[0], m2[5], m2[11], m2[15]]];
}

- (void)probeVP {
    _vpOK = NO; _vpNat = 0;
    _vpStale = NO; _vpStaleAt = 0;
    _vpProbeN++;
    FFMemory *mem = [FFMemory shared];

    // Empirical check: the TPS camera frames the local player, so a real
    // VP must project the local head near the screen center. This alone
    // rejects P (w<0.5 → off-screen) and view-only matrices.
    // #150: crouch/prone — the live bone-derived head height (_camEyeY),
    // NEVER the hardcoded 1.6 m fallback (which is what skewed ESP while
    // the player is crouched/prone).
    float ly = (_camEyeY > 0.f ? _camEyeY : (_localPos[1] + FFBoneHeadHeightForPose(POSE_STANDING)));
    float lx = _localPos[0], lz = _localPos[2];
    auto usable = [&](const float *m) -> BOOL {
        if (!FFVPish(m)) return NO;
        // #150: scope mode is derived from the matrix's OBSERVED focal —
        // the only honest scope signal. A hip matrix (r1<1.95) must never
        // be "scoped-valid", and junk matrices must never pass at all.
        float r1 = sqrtf(m[1]*m[1] + m[5]*m[5] + m[9]*m[9]);
        if (!(r1 >= 1.30f && r1 <= 9.5f)) return NO;                  // junk focal
        if (fabsf(m[15]) < 1.5f) return NO;                           // junk translation
        BOOL scoped = (r1 >= 1.95f);
        if (scoped) {
            // #142: at scope validate via at least one enemy projecting
            // in front of the scope camera (the local head is behind it).
            for (FFPlayer *pp in [FFGame shared].players) {
                if (!pp.alive || pp.isTeammate) continue;
                FFVector3 wp = pp.worldPos;
                if (wp.x == 0 && wp.y == 0 && wp.z == 0) continue;
                float pw = m[3]*wp.x + m[7]*wp.y + m[11]*wp.z + m[15];
                if (pw < 0.5f) continue;
                float px = _screenW * 0.5f +
                    (m[0]*wp.x + m[4]*wp.y + m[8]*wp.z + m[12]) / pw * (_screenW * 0.5f);
                float py = _screenH * 0.5f -
                    (m[1]*wp.x + m[5]*wp.y + m[9]*wp.z + m[13]) / pw * (_screenH * 0.5f);
                if (isfinite(px) && isfinite(py)) return YES;
            }
            // #144/#286: no alive enemy projects in front YET — the
            // scope camera swap window, a lobby, or the enemies simply
            // standing elsewhere in the frame. Accept the matrix
            // structurally (FFVPish + focal band + non-junk
            // translation), exactly as the per-frame validation does,
            // instead of dead-ending the probe and leaving the matrix
            // unprobeable for ~2 s (285 log: "no usable matrix yet").
            // A structurally-sound scoped matrix IS the scoped matrix —
            // the enemy test is an extra confirmation, not a gate.
            float tl = m[12]*m[12] + m[13]*m[13] + m[15]*m[15];
            return (tl < 1e12f);
        }
        float w = m[3] * lx + m[7] * ly + m[11] * lz + m[15];
        // #150/#151: the local head at/behind the camera (lying down,
        // prone), or off-center (hard aim at a low target) must NOT hard-
        // reject — fall through to the multi-point agreement check below,
        // which is the real "matrix is trustworthy" test. Only reject when
        // the local head projection is wildly off-screen — not a viable head.
        if (w >= 0.5f) {
            float sx = _screenW * 0.5f +
                       (m[0]*lx + m[4]*ly + m[8]*lz + m[12]) / w * (_screenW * 0.5f);
            float sy = _screenH * 0.5f -
                       (m[1]*lx + m[5]*ly + m[9]*lz + m[13]) / w * (_screenH * 0.5f);
            if (!isfinite(sx) || !isfinite(sy) ||
                fabsf(sx - _screenW * 0.5f) >= _screenW * 1.5f ||
                fabsf(sy - _screenH * 0.5f) >= _screenH * 1.5f)
                return NO;
        }
        // #102: a wrong/secondary camera STILL frames the local player
        // (center-check passes) but scatters everyone else offscreen —
        // require ≥50% of up to4 known world positions on screen.
        int tot = 0, good = 0;
        for (FFPlayer *pp in [FFGame shared].players) {
            if (!pp.alive || pp.isTeammate) continue;
            FFVector3 wp = pp.worldPos;
            if (wp.x == 0 && wp.y == 0 && wp.z == 0) continue;
            if (tot >= 4) break;
            tot++;
            float pw = m[3]*wp.x + m[7]*wp.y + m[11]*wp.z + m[15];
            if (pw < 0.5f) continue;
            float px = _screenW * 0.5f +
                (m[0]*wp.x + m[4]*wp.y + m[8]*wp.z + m[12]) / pw * (_screenW * 0.5f);
            float py = _screenH * 0.5f -
                (m[1]*wp.x + m[5]*wp.y + m[9]*wp.z + m[13]) / pw * (_screenH * 0.5f);
            // #103: also require real box HEIGHT (feet→head ≥2px) — a
            // wrong-SCALE matrix keeps everyone on-screen but compresses
            // boxes to bh<2 → update_data culls ALL of them (the 2 s
            // accept→blank→drop cycle in the 11:46 log).
            float hy = wp.y + FFBoneHeadHeightForPose(POSE_STANDING);
            float hw = m[3]*wp.x + m[7]*hy + m[11]*wp.z + m[15];
            BOOL hOK = NO;
            if (hw >= 0.5f) {
                float hyS = _screenH*0.5f -
                    (m[1]*wp.x + m[5]*hy + m[9]*wp.z + m[13])/hw*(_screenH*0.5f);
                hOK = isfinite(hyS) && fabsf(hyS - py) >= 2.f &&
                      fabsf(hyS - py) <= 500.f;
            }
            if (isfinite(px) && isfinite(py) && hOK &&
                px > -_screenW * 0.3f && px < _screenW * 1.3f &&
                py > -_screenH * 0.3f && py < _screenH * 1.3f) good++;
        }
        if (tot >= 2 && good * 2 < tot) return NO;
        if (tot == 1 && good == 0) return NO;
        return YES;
    };
    // Candidate natives: (A) dump-verified CameraControllerManager
    // EKIPKGNKILM (Camera) at _camMgr+0x20 → +0x10 (m_CachedPtr),
    // (B) already-resolved managed Camera* → +0x10 (m_CachedPtr)
    uint64_t natA = 0, natB = 0;
    if (_camMgr >= 0x100000000ULL && _camMgr <= 0x800000000ULL) {
        uint64_t camMain = 0;
        [mem read:_camMgr + OFF_CAMMGR_CAMERA to:&camMain size:8];
        if (camMain >= 0x100000000ULL && camMain <= 0x800000000ULL)
            [mem read:camMain + 0x10 to:&natA size:8];
    }
    if (_camObj >= 0x100000000ULL && _camObj <= 0x800000000ULL)
        [mem read:_camObj + 0x10 to:&natB size:8];

    uint64_t nats[2] = {natA, natB};
    const char *tags[2] = {"camMain", "cam"};
    // #150: 0x30C is empirically where the scoped matrix lives in this
    // build — probe it eagerly instead of waiting for the async pass-2
    // (slow, low-priority scan) to find it.
    uint32_t pref[] = {0xD8, 0xC0, 0x100, 0x110, 0x118, 0x120,
                       0x128, 0x130, 0x140, 0x150, 0x160, 0x180, 0x30C};

    // #286 — FAST KNOWN-SLOT RE-ACQUISITION. On a scope camera swap
    // the native object can be re-created at the SAME slot with the
    // SAME offset (285 log: `VP matrix @camMain+0x100` every time) —
    // but the full usable() gauntlet (center-framing + enemy
    // agreement + box heights) rejects the true matrix for ~2 s
    // ("VP probe: no usable matrix yet") and the ESP is dark for
    // exactly that long. If the last known slot still holds a
    // structurally sound matrix, take it back immediately — the
    // per-frame validation then owns it again. This runs BEFORE the
    // slow preferred-offset pass, so a swap is repaired in ~1 frame.
    {
        // #286 — the remembered slot (survives the 1.5 s drop that zeroes
        // _vpOff): the swap re-creates the camera object at the SAME
        // address+offset, so read THAT slot first.
        // #289 — SLOT RING first: the hip and scope cameras live in a
        // small pool of native objects; a swap re-creates one of them, so
        // trying every remembered good slot repairs the swap in ≤1 probe
        // (0.25 s) instead of the multi-second usable() gauntlet.
        uint64_t ringNat_[5]; uint32_t ringOff_[5]; int ringN_ = 0;
        for (int ri_ = 0; ri_ < _vpRingN && ringN_ < 5; ri_++) { ringNat_[ringN_] = _vpRingNat[ri_]; ringOff_[ringN_] = _vpRingOff[ri_]; ringN_++; }
        if (_vpSeenNat286 && ringN_ < 5) { ringNat_[ringN_] = _vpSeenNat286; ringOff_[ringN_] = _vpSeenOff286 ? _vpSeenOff286 : _vpOff; ringN_++; }
        for (int rSlot_ = 0; rSlot_ < ringN_; rSlot_++) {
        uint64_t fNat = ringNat_[rSlot_];
        uint32_t fOff = ringOff_[rSlot_];
        if (fNat >= 0x100000000ULL && fNat <= 0x800000000ULL &&
            fOff != 0 && fOff < 0x1000) {
            float mk[16];
            BOOL okk = YES;
            for (int i = 0; i < 16; i++) {
                if (![mem readFloat:fNat + fOff + (uint64_t)i * 4
                                 to:&mk[i]]) { okk = NO; break; }
            }
            if (okk && FFVPish(mk)) {
                float r1k = sqrtf(mk[1]*mk[1] + mk[5]*mk[5] + mk[9]*mk[9]);
                BOOL shapeOKk = (r1k >= 1.30f && r1k <= 9.5f &&
                                 fabsf(mk[15]) >= 1.5f &&
                                 isfinite(mk[12]) && isfinite(mk[13]) &&
                                 isfinite(mk[15]));
                if (shapeOKk) {
                    _vpNat = fNat;
                    _vpOff = fOff;
                    _vpOK = YES;
                    _vpSeenNat286 = fNat; { uint64_t rn_ = _vpNat; uint32_t ro_ = _vpOff; BOOL dup_ = NO; for (int ri_ = 0; ri_ < _vpRingN; ri_++) if (_vpRingNat[ri_] == rn_ && _vpRingOff[ri_] == ro_) { dup_ = YES; break; } if (!dup_) { if (_vpRingN < 4) { _vpRingNat[_vpRingN] = rn_; _vpRingOff[_vpRingN] = ro_; _vpRingN++; } else { memmove(&_vpRingNat[0], &_vpRingNat[1], 3 * sizeof(uint64_t)); memmove(&_vpRingOff[0], &_vpRingOff[1], 3 * sizeof(uint32_t)); _vpRingNat[3] = rn_; _vpRingOff[3] = ro_; } } }   // #289 ring push
                    _vpSeenOff286 = fOff;
                    [self log:[NSString stringWithFormat:
                        @"VP matrix @0x%llX+0x%X (m0=%.2f m5=%.2f m11=%.2f m15=%.2f) [fast re-acquire]",
                        (unsigned long long)fNat, fOff, mk[0], mk[5], mk[11], mk[15]]];
                    return;
                }
            }
        }
        }   // #289 ring loop exhausted — fall through to the offset pass
    }
    if (!_vpD8Logged && (nats[0] < 0x100000000ULL || nats[0] > 0x800000000ULL)) {
        _vpD8Logged = YES;
        [self log:@"VP p1: natA invalid (camMgr+0x18→+0x10 chain)"];
    }
    for (int ni = 0; ni < 2; ni++) {
        if (nats[ni] < 0x100000000ULL || nats[ni] > 0x800000000ULL) continue;
        // pass1: preferred offsets (Fl0rk exact +0xD8 first)
        for (int pi = 0; pi < (int)(sizeof(pref) / sizeof(pref[0])); pi++) {
            float m[16];
            BOOL ok = YES;
            for (int i = 0; i < 16; i++) {
                if (![mem readFloat:nats[ni] + pref[pi] + (uint64_t)i * 4
                                 to:&m[i]]) { ok = NO; break; }
            }
            // #105 one-shot: WHY did the Fl0rk slot (camMain+0xD8) fail?
            if (ok && ni == 0 && pref[pi] == 0xD8 && !_vpD8Logged) {
                _vpD8Logged = YES;
                BOOL vpish = FFVPish(m);
                float lx = _localPos[0], ly = (_camEyeY > 0.f ? _camEyeY : (_localPos[1] + FFBoneHeadHeightForPose(POSE_STANDING))), lz = _localPos[2];
                float w8 = m[3]*lx + m[7]*ly + m[11]*lz + m[15];
                float sx8 = 0, sy8 = 0;
                if (w8 >= 0.5f) {
                    sx8 = _screenW*0.5f + (m[0]*lx+m[4]*ly+m[8]*lz+m[12])/w8*(_screenW*0.5f);
                    sy8 = _screenH*0.5f - (m[1]*lx+m[5]*ly+m[9]*lz+m[13])/w8*(_screenH*0.5f);
                }
                [self log:[NSString stringWithFormat:
                    @"VP p1 camMain+0xD8: vpish=%d w=%.1f s=(%.0f,%.0f) m=(%.2f,%.2f,%.2f,%.2f)",
                    vpish, w8, sx8, sy8, m[0], m[5], m[11], m[15]]];
            }
            if (ok && usable(m)) {
                _vpNat = nats[ni];
                _vpOff = pref[pi];
                _vpOK = YES;
                _vpSeenNat286 = nats[ni]; { uint64_t rn_ = _vpNat; uint32_t ro_ = _vpOff; BOOL dup_ = NO; for (int ri_ = 0; ri_ < _vpRingN; ri_++) if (_vpRingNat[ri_] == rn_ && _vpRingOff[ri_] == ro_) { dup_ = YES; break; } if (!dup_) { if (_vpRingN < 4) { _vpRingNat[_vpRingN] = rn_; _vpRingOff[_vpRingN] = ro_; _vpRingN++; } else { memmove(&_vpRingNat[0], &_vpRingNat[1], 3 * sizeof(uint64_t)); memmove(&_vpRingOff[0], &_vpRingOff[1], 3 * sizeof(uint32_t)); _vpRingNat[3] = rn_; _vpRingOff[3] = ro_; } } }   // #289 ring push
                _vpSeenOff286 = pref[pi];
                [self log:[NSString stringWithFormat:
                    @"VP matrix @%s+0x%X (m0=%.2f m5=%.2f m11=%.2f m15=%.2f)",
                    tags[ni], pref[pi], m[0], m[5], m[11], m[15]]];
                return;
            }
        }
        // pass2: full bounded scan (~8k vm reads) — #138 run it OFF the
        // main ESP thread. Without this, a cold-start probe blocks the
        // projection thread for half a second (boxes freeze) right when
        // the scope camera swaps and the matrix must be found fastest.
        if (!_pass2Scheduled && _vpProbeN >= 1) {
            _pass2Scheduled = YES;
            // #140: __block forces heap storage — the async block captures
            // these by reference, but probeVP's stack frame is gone by the
            // time the low-priority queue runs the block (this was the
            // SIGSEGV crash at 0x80000002c0: dangling stack-local lambdas
            // bl/usable captured by default [&] reference).
            __block FFGameReader *r = self;
            __block uint64_t nat2 = nats[ni];
            __block const char *tag2 = tags[ni];
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                [r _asyncVPScan:nat2 tag:tag2];
            });
        }
    }
    if (!_vpFailLogged) {
        _vpFailLogged = YES;
        [self log:@"VP probe: no usable matrix yet (lookAt fallback, will retry)"];
    }
}

- (void)_asyncVPScan:(uint64_t)nat2 tag:(const char *)tag2 {
    // #140: runs on the low-priority queue. Re-reads state fresh — NO
    // captured stack-local lambdas/values (those were the dangling refs
    // crash). Reads self ivars and self->screenW/H safe from self (kept
    // alive by the __block strong ref in the dispatching block).
    FFMemory *mem = [FFMemory shared];
    float lx = _localPos[0];
    float ly = (_camEyeY > 0.f ? _camEyeY : (_localPos[1] + FFBoneHeadHeightForPose(POSE_STANDING)));
    float lz = _localPos[2];
    auto usable = [&](const float *m) -> BOOL {
        if (!FFVPish(m)) return NO;
        // #150: scope mode is derived from the matrix's OBSERVED focal —
        // the only honest scope signal. A hip matrix (r1<1.95) must never
        // be "scoped-valid", and junk matrices must never pass at all.
        float r1 = sqrtf(m[1]*m[1] + m[5]*m[5] + m[9]*m[9]);
        if (!(r1 >= 1.30f && r1 <= 9.5f)) return NO;                  // junk focal
        if (fabsf(m[15]) < 1.5f) return NO;                           // junk translation
        BOOL scoped = (r1 >= 1.95f);
        if (scoped) {
            // #142: at scope validate via at least one enemy projecting
            // in front of the scope camera (the local head is behind it).
            for (FFPlayer *pp in [FFGame shared].players) {
                if (!pp.alive || pp.isTeammate) continue;
                FFVector3 wp = pp.worldPos;
                if (wp.x == 0 && wp.y == 0 && wp.z == 0) continue;
                float pw = m[3]*wp.x + m[7]*wp.y + m[11]*wp.z + m[15];
                if (pw < 0.5f) continue;
                float px = _screenW * 0.5f +
                    (m[0]*wp.x + m[4]*wp.y + m[8]*wp.z + m[12]) / pw * (_screenW * 0.5f);
                float py = _screenH * 0.5f -
                    (m[1]*wp.x + m[5]*wp.y + m[9]*wp.z + m[13]) / pw * (_screenH * 0.5f);
                if (isfinite(px) && isfinite(py)) return YES;
            }
            // #144: lobby/empty edge — accept structurally instead of
            // dead-ending the async probe (ESP blank).
            float tl = m[12]*m[12] + m[13]*m[13] + m[15]*m[15];
            return (tl < 1e12f);
        }
        float w = m[3] * lx + m[7] * ly + m[11] * lz + m[15];
        // #150/#151: the local head at/behind the camera (lying down,
        // prone), or off-center (hard aim at a low target) must NOT hard-
        // reject — fall through to the multi-point agreement check below,
        // which is the real "matrix is trustworthy" test. Only reject when
        // the local head projection is wildly off-screen — not a viable head.
        if (w >= 0.5f) {
            float sx = _screenW * 0.5f +
                       (m[0]*lx + m[4]*ly + m[8]*lz + m[12]) / w * (_screenW * 0.5f);
            float sy = _screenH * 0.5f -
                       (m[1]*lx + m[5]*ly + m[9]*lz + m[13]) / w * (_screenH * 0.5f);
            if (!isfinite(sx) || !isfinite(sy) ||
                fabsf(sx - _screenW * 0.5f) >= _screenW * 1.5f ||
                fabsf(sy - _screenH * 0.5f) >= _screenH * 1.5f)
                return NO;
        }
        int tot = 0, good = 0;
        for (FFPlayer *pp in [FFGame shared].players) {
            if (!pp.alive || pp.isTeammate) continue;
            FFVector3 wp = pp.worldPos;
            if (wp.x == 0 && wp.y == 0 && wp.z == 0) continue;
            if (tot >= 4) break;
            tot++;
            float pw = m[3]*wp.x + m[7]*wp.y + m[11]*wp.z + m[15];
            if (pw < 0.5f) continue;
            float px = _screenW * 0.5f +
                (m[0]*wp.x + m[4]*wp.y + m[8]*wp.z + m[12]) / pw * (_screenW * 0.5f);
            float py = _screenH * 0.5f -
                (m[1]*wp.x + m[5]*wp.y + m[9]*wp.z + m[13]) / pw * (_screenH * 0.5f);
            float hy = wp.y + FFBoneHeadHeightForPose(POSE_STANDING);
            float hw = m[3]*wp.x + m[7]*hy + m[11]*wp.z + m[15];
            BOOL hOK = NO;
            if (hw >= 0.5f) {
                float hyS = _screenH*0.5f -
                    (m[1]*wp.x + m[5]*hy + m[9]*wp.z + m[13])/hw*(_screenH*0.5f);
                hOK = isfinite(hyS) && fabsf(hyS - py) >= 2.f &&
                      fabsf(hyS - py) <= 500.f;
            }
            if (isfinite(px) && isfinite(py) && hOK &&
                px > -_screenW * 0.3f && px < _screenW * 1.3f &&
                py > -_screenH * 0.3f && py < _screenH * 1.3f) good++;
        }
        if (tot >= 2 && good * 2 < tot) return NO;
        if (tot == 1 && good == 0) return NO;
        return YES;
    };
    BOOL found = NO;
    for (uint32_t off = 0x10; off <= 0x3F4; off += 4) {
        float m[16];
        BOOL ok = YES;
        for (int i = 0; i < 16; i++) {
            if (![mem readFloat:nat2 + off + (uint64_t)i * 4 to:&m[i]]) { ok = NO; break; }
        }
        if (ok && usable(m)) {
            [self _applyAsyncVP:nat2 off:off tag:tag2 m:m];
            found = YES;
            break;
        }
    }
    _pass2Scheduled = NO;
    // If nothing found, leave _vpOK=NO; beginFrameVP re-probes on throttle.
    (void)found;
}

- (void)beginFrameVP {
    // #138 — scope zoom + pose robustness for ADS/scope sessions.
    //
    // Root causes fixed here:
    //  1) _scopeFocalLive was cleared every frame AND the scoped zoom
    //     was allowed to decay back to hip (1.0) whenever the matrix
    //     could not be read — e.g. the 1-frame probe gap right after an
    //     ADS edge. That is why ESP shrank/drifted right on scope open.
    //     The zoom is now HELD in _scopeZoomHold and only released when
    //     the hip band re-measures (or the ADS flag closes).
    //  2) The fire/ADS flag is edge-sampled at ~10 Hz (every 6th
    //     beginFrameVP) instead of ~20 Hz, and the camera/pose reset +
    //     immediate VP re-probe now happens ON the edge — the old path
    //     waited up to one 0.5 s lazy-probe throttle, leaving a stale
    //     hip matrix (boxes frozen/misaligned) for the whole ADS ramp.
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    // #292 — CAMERA PIVOT JUMP (>5 m between frames = teleport /
    // respawn / camera swap): the held matrix belongs to the OLD
    // camera. Expire the 0.60 s hold immediately so we never keep
    // projecting through the pre-jump matrix (291: mass why=2 blanks
    // right after `pivot jumped >5m` steer-holds).
    {
        static float sPrevCam292[3] = {0.f, 0.f, 0.f};
        static BOOL sHasPrev292 = NO;
        if (sHasPrev292 && _vpOK && _vpGoodAt > 0) {
            float jx = _camPos.x - sPrevCam292[0];
            float jy = _camPos.y - sPrevCam292[1];
            float jz = _camPos.z - sPrevCam292[2];
            if (jx * jx + jy * jy + jz * jz > 25.f) {
                _vpGoodAt = 0;              // hold expired: junk -> stale now
                _vpStale = YES;
                if (_vpStaleAt == 0) _vpStaleAt = now;
            }
        }
        sPrevCam292[0] = _camPos.x; sPrevCam292[1] = _camPos.y; sPrevCam292[2] = _camPos.z;
        sHasPrev292 = (fabsf(_camPos.x) > 0.01f || fabsf(_camPos.z) > 0.01f);
    }

    // #139: crouch-aware eye height for the center check + lookAt. Read the
    // local player's ACTUAL head bone transform (crouch lowers it) so the
    // projected head stays centred instead of drifting off-screen ("ngồi bị
    // lệch"). Falls back to the dump-derived pose-height table when unreadable.
    {
        // #155: the fallback eye height is prone-aware — a lying-down /
        // prone local player really does sit ~0.55 m above their feet, not
        // the 1.6 m standing approx. The bone read stays authoritative when
        // it works (it lowers the eye even when standing-normal); when it
        // is dead we must NOT feed a 1.6 m eye into projection (that was
        // the single source of "ESP lệch khi nằm xuống").
        int localPose = _localPlayer ? [self poseFor:_localPlayer] : -1;
        float fallbackEyeH = FFBoneHeadHeightForPose(localPose);
        float eyeY = (_localPos[1] + fallbackEyeH);
        _camEyeBone = NO;
        _camEyeInvalid = NO;
        // 2026-12-18: the eye/head height now comes from the LOCAL
        // player's live Head bone (resolved by name out of
        // Entity.m_cachedTransformNodeDic @0x48). The old path read
        // Player+0x6D0 — which is a `bool` in this build — and then
        // two legacy transform offsets, so it either failed (1.6 m
        // fallback while crouched/prone → "ESP lệch khi nằm") or fed
        // junk. The bone tracks every stance automatically.
        FFPlayer *lpSelf = [self localPlayer];
        if (lpSelf && lpSelf.headBoneOK && lpSelf.headHeight > 0.15f) {
            eyeY = _localPos[1] + lpSelf.headHeight;
            _camEyeBone = YES;
        } else if (lpSelf && lpSelf.pose >= 0) {
            eyeY = _localPos[1] + FFBoneHeadHeightForPose(lpSelf.pose);
        } else {
            _camEyeInvalid = (localPose < 0);
        }
        // #177 — an eye that is not within a human head height of the
        // local player's OWN feet is not an eye. The 12:02 log alternated
        // "eye: y=13.06 / 10.84 / 69.70" from frame to frame; a projection
        // origin 50 m in the air skews every box AND every aim solve that
        // reads it, so reject it and use the stance height instead.
        if (_localPos[1] > 0.f) {
            float eyeDy = eyeY - _localPos[1];
            if (!(eyeDy > 0.25f && eyeDy < 2.30f)) {
                eyeY = _localPos[1] + fallbackEyeH;
                _camEyeInvalid = YES;
            }
        }
        // #273 — LAST-GOOD-EYE HOLD. When the local body read is torn
        // (death / round transition — the 21:47 log stuck at
        // `eye: y=652.66 … eyeOK=0` forever) the eye math must NOT
        // follow the garbage: keep the last sane eye, replace it only
        // with a sane one.
        static float sGoodEyeY = 0.f;
        if (!_camEyeInvalid && isfinite(eyeY) && eyeY > -50.f && eyeY < 300.f) {
            sGoodEyeY = eyeY;
            _camEyeY = eyeY;
        } else if (sGoodEyeY > 0.f) {
            _camEyeY = sGoodEyeY;
        } else {
            _camEyeY = eyeY;
        }
        static CFAbsoluteTime sEyeWarn = 0;
        CFAbsoluteTime tEye = CFAbsoluteTimeGetCurrent();
        if (tEye - sEyeWarn > (_camEyeBone ? 30.0f : 12.0f) && _localPos[1] > 0.f) {   // #273: was 8/2 s
            sEyeWarn = tEye;
            [self log:[NSString stringWithFormat:
                @"eye: y=%.2f src=%@ pose=%d h=%.2f (fallback %.2f)",
                _camEyeY, _camEyeBone ? @"bone" : @"pose",
                lpSelf ? lpSelf.pose : -1,
                lpSelf ? lpSelf.headHeight : 0.f, fallbackEyeH]];
        }
    }

    // ---- ADS/edge tracking (cheap: ~10 Hz) ----
    // #152: raw ADS edges are CONFIRMED only after the flag holds stable
    // for ~120 ms. The raw flag flaps on every recoil/semi-auto shot, and
    // the old code dispatched the zoom-latch / camera-swap reset on every
    // unconfirmed flap (30+ "edges" per session, 0 swaps — the latch
    // noise the user saw, and the flash of hip-size ESP at scope open).
    int adsNow = _adsActive ? 1 : 0;
    static int sAdsTick = 0;
    if ((sAdsTick++ % 6) == 0) [self readFireState:&adsNow];
    {
        static int sAdsRawVal = -1;
        static CFAbsoluteTime sAdsRawSince = 0;
        int want = adsNow ? 1 : 0;
        if (want != sAdsRawVal) { sAdsRawVal = want; sAdsRawSince = CFAbsoluteTimeGetCurrent(); }
        if (want != (_adsActive ? 1 : 0) &&
            (CFAbsoluteTimeGetCurrent() - sAdsRawSince) >= 0.12f) {
            int adsOld = _adsActive ? 1 : 0;
            _adsActive = (want == 1);
            _scopeEdges++;
            _vpHipM5 = 0;
        if (_adsActive) {
            // scope OPENING — seed the latch from the persistent last
            // scoped zoom (if any) so the zoom never collapses in the
            // transition window; then let adsEdgeTick detect the real
            // camera transform swap. On a swap it resets the camera
            // pose + VP for the new scope camera. If the flag flaps
            // without a transform change (semi-auto fire telemetry),
            // adsEdgeTick deliberately touches NOTHING — the current
            // matrix is still valid and must NOT be re-probed every shot.
            if (_scopeZoomHold <= 1.02f && _lastScopedZoom > 1.02f) {
                _scopeZoomHold = _lastScopedZoom;
                _scopeLatchAt = now;
            }
            [self adsEdgeTick:YES];
        } else {
            // scope CLOSED — release the zoom latch so the hip band
            // re-measures; keep the (valid) matrix alone. No forced
            // re-probe: a close with camera still up = no camera swap.
            _scopeZoomHold = 0.f;
            _scopeLatchAt = 0.f;
            _vpStaleAt = 0;
            _vpStale = NO;
        }
            [self log:[NSString stringWithFormat:
                @"ads edge: %d → %d (vpOK=%d stale=%d; matrix left to per-frame validation)",
                adsOld, _adsActive ? 1 : 0, _vpOK ? 1 : 0, _vpStale ? 1 : 0]];
        }
    }

    // ---- lazy probe, shortened throttle ----
    if (!_vpOK) {
        if (now >= _vpNextProbe) {
            _vpNextProbe = now + 0.25;
            if (fabsf(_localPos[0]) > 0.01f || fabsf(_localPos[2]) > 0.01f)
                [self probeVP];
        }
        if (!_vpOK) {
            // #152: probe gap — NO matrix is alive. When a scope zoom
            // latch is alive (just-opened scope / camera swap), KEEP the
            // latched zoom instead of collapsing to hip: the scoped
            // matrix re-validates within the next few frames, and the
            // hip-collapse flash is exactly the "ESP during scope
            // momentarily mis-sizes" the user reports. When hip-fire or
            // fully idle, hold zoom at 1.0 (lookAt fallback).
            _scopeFocalLive = NO;
            float holdZ = 1.f;
            BOOL scopeLatched = (_adsActive || (now - _scopeLatchAt) < 2.5f);
            if (scopeLatched && _scopeZoomHold > 1.02f) holdZ = _scopeZoomHold;
            if (_adsZ > 1.004f) _adsZ += (holdZ - _adsZ) * 0.22f;
            else _adsZ = 1.f;
            if (fabsf(_adsZ - 1.f) < 0.004f && holdZ <= 1.02f) _adsZ = 1.f;
            return;
        }
    }
    FFMemory *mem = [FFMemory shared];
    float m[16];
    BOOL ok = YES;
    for (int i = 0; i < 16; i++) {
        if (![mem readFloat:_vpNat + _vpOff + (uint64_t)i * 4 to:&m[i]]) { ok = NO; break; }
    }
    // #286 — SEQLOCK: read the matrix TWICE back to back. The game
    // rewrites these 16 floats EVERY frame; a single read can straddle
    // that write (half old, half new) and produce a matrix that passes
    // every per-element check but projects garbage — boxes drawn metres
    // off the enemy then normal again next frame ("vẽ lệch hẳn khỏi
    // ng địch xong lại bth"), or boxes collapsing to zero height for a
    // frame ("ẩn hiện dật dật"). Two identical reads prove the matrix
    // was not being written mid-read; a difference means it was — keep
    // the last good matrix instead (the !ok path below holds it).
    if (ok) {
        float mB286[16];
        BOOL okB286 = YES;
        for (int i = 0; i < 16; i++) {
            if (![mem readFloat:_vpNat + _vpOff + (uint64_t)i * 4 to:&mB286[i]]) { okB286 = NO; break; }
        }
        if (!okB286) {
            ok = NO;
        } else {
            for (int i = 0; i < 16; i++) {
                if (m[i] != mB286[i]) { ok = NO; break; }   // torn read
            }
        }
    }
    if (!ok) {
        // #152: transient read fail → same zoom treatment as the probe-gap
        // branch (scoped keeps the latched zoom, not hip).
        _scopeFocalLive = NO;
        float holdZ = 1.f;
        BOOL scopeLatched = (_adsActive || (now - _scopeLatchAt) < 2.5f);
        if (scopeLatched && _scopeZoomHold > 1.02f) holdZ = _scopeZoomHold;
        if (_adsZ > 1.004f) _adsZ += (holdZ - _adsZ) * 0.22f;
        else _adsZ = 1.f;
        if (fabsf(_adsZ - 1.f) < 0.004f && holdZ <= 1.02f) _adsZ = 1.f;
        // #292 — a DEAD slot must not project its frozen matrix
        // forever: this early return used to leave _vpStale=NO with a
        // stale _vpCur while reads kept failing (boxes frozen, then
        // mass behind-camera sentinels). After 0.60 s without a good
        // matrix the frame is stale and w2sX falls back to pose.
        if (_vpGoodAt > 0 && now - _vpGoodAt > 0.60f) {
            _vpStale = YES;
            if (_vpStaleAt == 0) _vpStaleAt = now;
        }
        return;
    }
    // ---- focal tracking ----
    float r1 = sqrtf(m[1] * m[1] + m[5] * m[5] + m[9] * m[9]);
    // #286 — a torn frame must not poison the scope/zoom learning
    // below: a garbage-but-plausible r1 taught _tanH/_tanHScope wrong
    // values mid-transition (the ring/box scale wandered for seconds).
    // Focal tracking runs only on a structurally sane focal.
    BOOL r1Sane286 = (isfinite(r1) && r1 > 0.9f && r1 < 13.f);
    float wantZ = 1.f;   // Zoom derived from the matrix; latched for gaps.
    if (r1Sane286) {
    _scopeFocalLive = NO;
    if (r1 > 1.35f && r1 < 1.95f) {
        _vpHipM5 = r1;
        float th = 1.f / r1;
        if (th < 0.42f) th = 0.42f;
        if (th > 0.80f) th = 0.80f;
        if (_tanH <= 0.f) _tanH = th;
        else _tanH += (th - _tanH) * 0.25f;
        // #155: Hip matrix seen → scope is CLOSED. Release the zoom latch
        // so the zoom eases back to 1 even if the ADS flag lags the camera —
        // BUT only when the ADS flag itself is OFF. A transient hip read
        // while the scope is open (flag on) must NOT collapse the hold,
        // or ESP flickers hip-sized for a frame every x4 open.
        if (r1 < 1.95f && !_adsActive) {
            _scopeZoomHold = 0.f;
            _scopeLatchAt = 0.f;
        }
    } else if (r1 >= 1.95f) {
        // #139: ANY focal above the hip band is a scoped (zoomed) frame.
        // Derive the zoom DIRECTLY from the focal ratio r1/_tanH so it works
        // for 2x..8x scopes — real Free Fire scope focal reaches ~7.6 (8x),
        // far above the old 4.5 cap that silently dropped ADS → ESP shrink
        // ("bật scope esp bị thu nhỏ"). Purely matrix-derived: no dependency
        // on readFireState / classScan / the lagging ADS flag.
        if (_tanH > 0.05f) {
            float z = r1 / _tanH;
            if (z < 1.05f) z = 1.05f;
            if (z > 8.f)   z = 8.f;
            _tanHScope += (1.f / r1 - _tanHScope) * 0.25f;
            _scopeFocalLive = YES;
            wantZ = z;
            _scopeZoomHold = z;
            _lastScopedZoom = z;   // survive across sessions (reopen)
            _scopeLatchAt = now;
        }
    }
    // #155: while the ADS flag is on the latch stays alive indefinitely
    // (the x4 matrix-read gap between scoped frames would otherwise expire
    // the latch and collapse _adsZ to hip mid-scope).
    if (!_scopeFocalLive && (_adsActive || (now - _scopeLatchAt) < 2.5)) {
        if (_scopeZoomHold > 1.02f) wantZ = _scopeZoomHold;
    }
    float k = (wantZ > _adsZ) ? 0.45f : 0.22f;
    _adsZ += (wantZ - _adsZ) * k;
    if (fabsf(_adsZ - 1.f) < 0.004f) _adsZ = 1.f;
    }   // #286 r1Sane286 — end of focal tracking
    // #150: 10 s heartbeat — a state dump that answers "where is the aim
    // steered and how is ESP drawn" at a glance. Throttled by object state
    // (not a static) so the log cadence is honest even if frames drop.
    int64_t t10 = (int64_t)(CFAbsoluteTimeGetCurrent() * 10.f);
    if (t10 - _scopeLogAt10s >= 100) {
        _scopeLogAt10s = t10;
        [self scopeDiag];
    }
    static BOOL sZoomLogged = NO;
    static CFAbsoluteTime sZoomLogAt = 0;
    BOOL zoomed = wantZ > 1.02f;
    if (zoomed != sZoomLogged) {
        // Hysteresis: flappy focal content must not spam "on/off" per frame.
        CFAbsoluteTime tLog = CFAbsoluteTimeGetCurrent();
        if (tLog - sZoomLogAt < 0.4) {
            // Not yet the new steady state — keep the previous state.
            zoomed = sZoomLogged;
        } else {
            sZoomLogAt = tLog;
            sZoomLogged = zoomed;
            [self log:[NSString stringWithFormat:
                @"scope zoom %s: Z=%.2f want=%.2f tanH=%.2f tanHScope=%.2f",
                zoomed ? "on" : "off", _adsZ, wantZ, _tanH, _tanHScope]];
        }
    }
    // ============================================================
    // PER-FRAME MATRIX VALIDATION — rewritten 2026-12-18
    // ============================================================
    // What the previous version did, and why the ESP was unstable
    // exactly while scoping:
    //   * it validated the matrix by agreeing with project() — the
    //     lookAt fallback, which uses the HIP focal. The instant a scope
    //     opens the two legitimately disagree, so the CORRECT scoped
    //     matrix was judged stale;
    //   * a stale matrix used to enter a 60 s blacklist, so the fast
    //     and async probes could reject the valid scoped VP repeatedly.
    //     That accept/reject cycle caused "bật scope lúc được lúc không".
    //
    // Validation is now INTERNAL to the matrix (no circular comparison)
    // and a good matrix is never dropped while reads keep succeeding:
    //   FFVPish shape + focal in [1.0, 12] + finite translation.
    // A junk frame (camera swap, transient bad read) HOLDS the previous
    // matrix for 400 ms; only after that is the frame marked stale, and
    // the projection then uses the camera-pose fallback.
    BOOL vpShapeOK = FFVPish(m);
    float r1v = sqrtf(m[1]*m[1] + m[5]*m[5] + m[9]*m[9]);
    // #282 — A TORN FOCAL IN STEADY HIP IS A BAD MATRIX, NOT A ZOOM.
    // The 16:00 complaint: "esp va head pos co luc loi tu phinh to ra loi
    // lech nhung chi trong khoang khac lai tro ve binh thuong". The VP
    // read occasionally returns a SCOPED focal while the view is hip
    // (16:01:30 log: ads=0 zoom=5.11 … m=[0.20,2.75,…]) — the old band
    // accepted every focal in [1.0, 12.0], so the whole projection jumped
    // to 2-5x scale for a frame or two and every box visibly inflated and
    // offset. In steady hip (no ADS, no scope latch for 0.6 s) a focal
    // above the hip band is a TORN READ: treat it as junk so the last good
    // matrix is held (the existing 400 ms hold path). One high read is
    // rejected; if the NEXT read is still high it is a real scope open
    // with a lagging ADS flag and is accepted (at most one hip-sized frame
    // on scope open — the #155 rule stays intact).
    static float sR1Prev282 = 0.f;
    static int sR1HighRun282 = 0;
    static int sHipRun286 = 0;   // consecutive hip-band reads (scope CLOSE)
    BOOL hipSteady282 = (!_adsActive && !(now - _scopeLatchAt < 0.6f));
    BOOL focalTorn282 = NO;
    if (!vpShapeOK || !(r1v > 0.f)) {
        focalTorn282 = NO;
    } else if (hipSteady282 && r1v > 2.05f &&
               sR1Prev282 > 0.5f && sR1Prev282 <= 2.05f) {
        sR1HighRun282++;
        if (sR1HighRun282 <= 1) focalTorn282 = YES;
    } else if (r1v <= 2.05f) {
        sR1HighRun282 = 0;
    }
    // #286 — while the VP is STALE a high focal is a scope transition,
    // not a torn read: the guard must not reject the re-acquisition
    // (log 285: `staleWhy=2` all through scope flips). A healthy VP
    // keeps the #282 behaviour exactly.
    if (_vpStale) focalTorn282 = NO;
    // #286 — SCOPE-CLOSE TOLERANT ACCEPTANCE. The mirror of the #282
    // guard: the 285 log flipped zoom off/on constantly (Z=3.32 want=
    // 1.00 …) and the old code accepted any focal in [1,12] the instant
    // one frame looked right — a single mid-transition read re-anchored
    // the projection for a frame ("vẽ lệch"). While the scope is (or
    // just was) active, the matrix must show the HIP BAND for two
    // consecutive reads before it is adopted as hip — one transitional
    // hip-looking read is treated as junk (the hold path below keeps
    // the scoped matrix for that frame).
    // #286 — judged from the FOCAL HISTORY only, never the ADS flag:
    // the 285 log proved the flag sticks at ads=1 while the view is hip
    // ("adsEdge: ads=1 … unchanged (no camera swap)" every few
    // seconds) — gating on it would blank a healthy hip matrix. The
    // focal history is pure measurement: previous accepted focal in
    // the scoped band + a hip-band read now = scope CLOSE in progress.
    BOOL hipTrans286 = NO;
    if (vpShapeOK && r1v >= 0.98f && r1v <= 2.05f) {
        if (sR1Prev282 > 2.05f) {
            // focal just dropped out of the scoped band — require 2
            // consecutive hip reads before adopting (scope CLOSE)
            sHipRun286++;
            if (sHipRun286 <= 1) hipTrans286 = YES;
        } else {
            sHipRun286 = 0;   // steady hip (or flag-only flap): accept
        }
    } else {
        sHipRun286 = 0;
    }
    // #285 — A FROZEN-BUT-WELL-FORMED MATRIX IS DEAD, NOT HEALTHY.
    // Clearing the VP on every camera re-probe is gone now (it blanked
    // the ESP on every false alarm), so a genuinely frozen matrix — the
    // leftover of a destroyed camera object — must be caught here
    // instead. Real play rewrites this matrix EVERY frame (16:26 log:
    // m15 changed on every single sample); only a dead object returns
    // bit-identical floats for seconds. The test is honest on both
    // sides: the matrix must be identical for >2 s WHILE the live local
    // body moved >2 m in that window — a standing player with a still
    // camera is legitimately static and is never flagged.
    static float sVPLast285[16];
    static BOOL sVPHasLast285 = NO;
    static CFAbsoluteTime sVPChangedAt285 = 0;
    static float sVPLB285[3] = {0, 0, 0};
    BOOL vpFrozen285 = NO;
    {
        BOOL changed = !sVPHasLast285;
        if (!changed) {
            for (int i = 0; i < 16; i++) {
                if (fabsf(m[i] - sVPLast285[i]) > 1e-7f) { changed = YES; break; }
            }
        }
        if (changed) {
            memcpy(sVPLast285, m, sizeof(sVPLast285));
            sVPHasLast285 = YES;
            sVPChangedAt285 = now;
            sVPLB285[0] = _localPos[0];
            sVPLB285[1] = _localPos[1];
            sVPLB285[2] = _localPos[2];
        } else if (sVPChangedAt285 > 0 && (now - sVPChangedAt285) > 0.6 /* #292 was 2.0: two seconds of frozen-matrix projection = the 291 freeze */) {
            float ldxF = _localPos[0] - sVPLB285[0],
                  ldyF = _localPos[1] - sVPLB285[1],
                  ldzF = _localPos[2] - sVPLB285[2];
            BOOL bodyMoved285 =
                (_localPos[0] == _localPos[0] && _localPos[1] == _localPos[1] &&
                 _localPos[2] == _localPos[2]) &&
                (sqrtf(ldxF*ldxF + ldyF*ldyF + ldzF*ldzF) > 1.0f);
            if (bodyMoved285) {
                vpFrozen285 = YES;
                static CFAbsoluteTime sFrzLog285 = 0;
                if (now - sFrzLog285 > 5.0) {
                    sFrzLog285 = now;
                    [self log:@"VP matrix frozen >0.6 s while the body moved "
                              @"— treating as stale, re-probing"];
                }
            }
        }
    }
    // #293 — CROSS-CHECK vs the aim-quat forward (ground truth — the
    // aim works): a fresh-but-wrong matrix (wrong ring slot / transposed
    // copy) passes every shape+focal test yet projects the whole room
    // behind (292 log: oob=14 grace=0 with vpFresh true). Row3 forward
    // vs _eyeFwd >35 deg = junk -> hold/fallback/re-probe.
    BOOL vpFwdBad293 = NO;
    if (_eyeFwdOK && vpShapeOK) {
        float mfx = m[3], mfy = m[7], mfz = m[11];
        float mfl = sqrtf(mfx * mfx + mfy * mfy + mfz * mfz);
        float efl = sqrtf(_eyeFwd[0] * _eyeFwd[0] + _eyeFwd[1] * _eyeFwd[1] +
                          _eyeFwd[2] * _eyeFwd[2]);
        if (mfl > 0.01f && efl > 0.01f) {
            float fd293 = (mfx * _eyeFwd[0] + mfy * _eyeFwd[1] +
                           mfz * _eyeFwd[2]) / (mfl * efl);
            if (fd293 < 0.8192f) vpFwdBad293 = YES;   // >35 deg
        }
    }
    BOOL vpJunk = (!vpShapeOK || vpFwdBad293 || r1v < 1.00f || r1v > 12.0f || focalTorn282 ||
                   hipTrans286 || vpFrozen285 ||
                   !isfinite(m[12]) || !isfinite(m[13]) || !isfinite(m[15]) ||
                   fabsf(m[12]) > 1e6f || fabsf(m[13]) > 1e6f);
    // #286 — ACQUIRE-WHILE-STALE: when the VP is already stale (a
    // scope camera swap) the strict "transition" guards above would
    // reject the REAL new matrix for a frame or two — the 285 log
    // showed `VP probe: no usable matrix yet` for ~2 s after every
    // flip, and the ESP was dark the whole time. While stale, accept
    // any structurally sound matrix immediately (shape + finite + focal
    // band) — the per-frame rules take back over on the next frame.
    BOOL acquire286 = NO;
    if (vpJunk && _vpStale && vpShapeOK && !vpFrozen285 &&
        r1v >= 1.00f && r1v <= 12.0f &&
        isfinite(m[12]) && isfinite(m[13]) && isfinite(m[15]) &&
        fabsf(m[12]) < 1e6f && fabsf(m[13]) < 1e6f) {
        acquire286 = YES;
    }
    if (!vpJunk) sR1Prev282 = r1v;
    if (!vpJunk || acquire286) {
        memcpy(_vpCur, m, sizeof(_vpCur));
        _vpStale = NO;
        _vpStaleAt = 0;
        _vpGoodAt = now;
        _vpSeenNat286 = _vpNat;      // #286 — remember the live slot
        _vpSeenOff286 = _vpOff; { uint64_t rn_ = _vpNat; uint32_t ro_ = _vpOff; BOOL dup_ = NO; for (int ri_ = 0; ri_ < _vpRingN; ri_++) if (_vpRingNat[ri_] == rn_ && _vpRingOff[ri_] == ro_) { dup_ = YES; break; } if (!dup_) { if (_vpRingN < 4) { _vpRingNat[_vpRingN] = rn_; _vpRingOff[_vpRingN] = ro_; _vpRingN++; } else { memmove(&_vpRingNat[0], &_vpRingNat[1], 3 * sizeof(uint64_t)); memmove(&_vpRingOff[0], &_vpRingOff[1], 3 * sizeof(uint32_t)); _vpRingNat[3] = rn_; _vpRingOff[3] = ro_; } } }   // #289 ring push
        if (acquire286) {
            static CFAbsoluteTime sAcqLog286 = 0;
            if (now - sAcqLog286 > 3.0) {
                sAcqLog286 = now;
                [self log:@"VP re-acquired (scope transition) — boxes back"];
            }
        }
        return;
    }
    if (_vpGoodAt > 0 && now - _vpGoodAt < 0.60 /* #289 was 1.00: ring re-acquire is fast now; a long hold mostly served a wrong (pre-swap) matrix = offset boxes */) {
        // #286 — hold the last good matrix for 1.0 s (was 0.40 s):
        // a scope camera swap junked the read for 0.4-1.5 s and the
        // old window expired INSIDE the swap, flipping every box to
        // the dead projection ("ẩn hiện dật dật"). The held matrix
        // keeps the boxes drawn at their true place until the new
        // camera's matrix is acquired (acquire286 above — usually
        // within 1-2 frames now).
        _vpStale = NO;
        return;
    }
    _vpStale = YES;
    if (_vpStaleAt == 0) _vpStaleAt = now;
    // After 1.5 s of genuinely bad frames the slot is worthless: clear
    // the offset so the probe re-acquires (but do NOT blacklist — the
    // camera may simply be swapping).
    if (now - _vpStaleAt > 1.5 && _vpOK) {
        _vpOK = NO;
        _vpNat = 0;
        _vpOff = 0;
        _vpNextProbe = now + 0.05;
        [self log:@"VP: matrix lost for 1.5 s → re-probing"];
    }
}

// #129 VP projection extracted so w2sX can try BOTH sources per point.
- (CGPoint)vpProjectX:(float)x y:(float)y z:(float)z {
    if (!_vpOK || _vpStale) return CGPointMake(-9999, -9999);
    float *m = _vpCur;
    float w = m[3] * x + m[7] * y + m[11] * z + m[15];
    if (w < 0.5f) { _projWhy = 5; return CGPointMake(-9999, -9999); }
    float sx = _screenW * 0.5f +
               (m[0] * x + m[4] * y + m[8] * z + m[12]) / w * (_screenW * 0.5f);
    float sy = _screenH * 0.5f -
               (m[1] * x + m[5] * y + m[9] * z + m[13]) / w * (_screenH * 0.5f);
    if (!isfinite(sx) || !isfinite(sy)) {
        _projWhy = 6;
        return CGPointMake(-9999, -9999);
    }
    return CGPointMake(sx, sy);
}

- (CGPoint)w2sX:(float)x y:(float)y z:(float)z {
    // 2026-12-18 — ONE projection.
    // The VP matrix is the exact transform the game itself uses: camera
    // position, camera rotation, FOV and scope magnification are all
    // baked into it. It is therefore the primary source in EVERY state
    // (hip, ADS, scope, prone, airborne).
    // The old code picked the source per frame (VP when "zoomed",
    // lookAt otherwise, each rescuing the other) — and because the
    // lookAt path cannot know the scope focal, the two disagreed by
    // design the moment a scope opened. That produced boxes that
    // tracked the scope on some frames and not on others.
    // Now: VP whenever it validates, camera-pose lookAt only while no
    // matrix has been acquired yet (cold start / camera swap window).
    if (_vpOK && !_vpStale) {
        CGPoint v = [self vpProjectX:x y:y z:z];
        if (v.x > -9990.f) return v;
    }
    FFVector3 p = {x, y, z};
    return [self project:p];
}

// ---- scoped-view helpers (2026-12-18) --------------------------------
- (float)hipTanHalf {
    // tan(half-FOV) of the hip camera, learned from hip matrices only
    // (r1 = |row1| = 1/tan(halfFOV) for the accepted matrix band).
    return (_tanH > 0.05f && _tanH < 2.0f) ? _tanH : 0.f;
}

- (float)effectiveZoom {
    // 2026-12-18: the magnification is read straight off the matrix.
    // r1 (= |row1| of the VP) is the FOCAL: it grows exactly with the
    // scope. Dividing by the hip focal gives the true zoom. No latch,
    // no ADS flag, no guessing — so it can never disagree with what is
    // actually drawn on screen.
    if (_vpOK && !_vpStale) {
        float th = [self hipTanHalf];
        float r1 = sqrtf(_vpCur[1]*_vpCur[1] + _vpCur[5]*_vpCur[5] + _vpCur[9]*_vpCur[9]);
        if (th > 0.f && r1 > 0.f) {
            float z = r1 * th;                 // r1 / (1/tanHalf)
            if (z > 8.f) z = 8.f;
            if (z > 1.02f) return z;
        }
    }
    return (_adsZ > 1.02f) ? _adsZ : 1.f;      // pre-acquisition only
}

- (BOOL)scopedViewActive {
    return ([self effectiveZoom] > 1.02f);
}

// ADS flag (scope/aim state) — for logic that must know the scope is
// open without conflating it with the (removed) ESP zoom.
- (BOOL)adsActive { return _adsActive; }

// #150: detailed scope/aim/ESP state dump — ONE line that answers
// "where is the aim steered and how is ESP drawn" for the log panel.
// Called on scope swap edges + every ~10 s (throttled by caller).
- (void)scopeDiag {
    float q0 = _tanH, q1 = _tanHScope;
    float m0 = 0.f, m5 = 0.f, m11 = 0.f, m15 = 0.f;
    FFMemory *mem = [FFMemory shared];
    if (_vpOK && _vpNat > 0x100000000ULL && _vpOff < 0x1000) {
        [mem readFloat:_vpNat + _vpOff + 0 * 4 to:&m0];
        [mem readFloat:_vpNat + _vpOff + 5 * 4 to:&m5];
        [mem readFloat:_vpNat + _vpOff + 11 * 4 to:&m11];
        [mem readFloat:_vpNat + _vpOff + 15 * 4 to:&m15];
    }
    [self log:[NSString stringWithFormat:
        @"scopeDiag(150): ads=%d zoom=%.2f hold=%.2f last=%.2f tanH=%.2f tanHScope=%.2f focalLive=%d vpOK=%d stale=%d nat=0x%llX off=0x%X m=[%.2f,%.2f,%.2f,%.2f] ff(%.2f,%.2f,%.2f) bone=%d eyeY=%.2f edges=%d trueSwaps=%d noSwaps=%d staleWhy=%d eyeOK=%d",
        _adsActive ? 1 : 0, _adsZ, _scopeZoomHold, _lastScopedZoom,
        q0, q1, _scopeFocalLive ? 1 : 0,
        _vpOK ? 1 : 0, _vpStale ? 1 : 0,
        _vpNat, _vpOff, m0, m5, m11, m15,
        _eyeFwdOK ? _eyeFwd[0] : 0.f, _eyeFwdOK ? _eyeFwd[1] : 0.f, _eyeFwdOK ? _eyeFwd[2] : 0.f,
        _camEyeBone ? 1 : 0, _camEyeY,
        _scopeEdges, _scopeTrueSwaps, _scopeNoSwaps,
        _projWhy, _eyeFwdOK ? 1 : 0]];
}

- (float)camEyeY { return _camEyeY; }
- (BOOL)camEyeBoneSource { return _camEyeBone; }
- (int)adsEdgesThisSession { return _scopeEdges; }
- (int)scopeSwapsThisSession { return _scopeTrueSwaps; }
- (int)scopeNoSwapsThisSession { return _scopeNoSwaps; }

- (BOOL)viewForward:(float *)out {
    if (!out) return NO;
    if (!_vpOK || _vpStale) return NO;
    // #181 — 12:22 log, every single sample:
    //   aimChk: wrote=(-73.5,5.1) readback=(-73.5,5.1) cam=(105.3,5.2) dView=178.8
    //   aimChk: wrote=(-149.8,-8.2) readback=(...)     cam=(30.2,-7.8) dView=180.0
    // A constant 180.0 is not a tracking error, it is a SIGN ERROR here.
    //
    // Unity stores Matrix4x4 column-major, so _vpCur[3]/[7]/[11] is the m3x
    // triplet of the w-row of P·V. For the standard projection that row is
    // (0,0,-1,0), hence row3(P·V) = -(row2(V)) = +cameraForward. The old
    // code NEGATED it and therefore returned the camera's BACKWARD vector —
    // which is exactly why the aim quat (verified against the target
    // geometry) and this reader disagreed by 180° on every sample, and why
    // camRotTick rejected every real yaw field here ("keepYaw=0 … rescan").
    float fx = _vpCur[3], fy = _vpCur[7], fz = _vpCur[11];
    float l = sqrtf(fx * fx + fy * fy + fz * fz);
    if (!(l > 1e-3f) || !isfinite(l)) return NO;
    fx /= l; fy /= l; fz /= l;
    // Sign is settled by the camera POSE quaternion when it is live: two
    // independent sources must not disagree by more than 90°.
    if (_camPoseOK) {
        float q0 = _camQ[0], q1 = _camQ[1], q2 = _camQ[2], q3 = _camQ[3];
        float pf[3] = { 2.f * (q3 * q1 + q0 * q2),
                        2.f * (q1 * q2 - q3 * q0),
                        1.f - 2.f * (q0 * q0 + q1 * q1) };
        if (fx * pf[0] + fy * pf[1] + fz * pf[2] < 0.f) {
            fx = -fx; fy = -fy; fz = -fz;
        }
    }
    out[0] = fx; out[1] = fy; out[2] = fz;
    return YES;
}

// Aim cone radius in screen pixels. The cone is an ANGLE, so when the
// view is magnified by zs the same angle covers zs× more pixels — the
// circle drawn on the overlay and the lock test must use the same
// number or the aimbot fires outside the drawn circle.
- (float)aimRadiusPxForFov:(float)fovDeg width:(float)w height:(float)h {
    // #273 — THE FOV RING NEVER CHANGES DURING PLAY (user: "fix fov
    // không bao giờ bị biến đổi trong quá trình chơi"). The pre-273
    // version divided the LIVE focal by the LIVE effectiveZoom on every
    // call — every VP blip, every ADS/scope transition and the slow
    // scopeZoomHold decay visibly SHRANK the ring and then let it creep
    // back ("tự nhỏ lại", "mở scope thì nhỏ xong từ từ hồi lại"). Now the
    // HIP focal is LATCHED the first time a valid, unscoped read exists
    // and reused forever (the latch only re-forms if the screen
    // resolution itself changes). The same constant feeds the drawn ring
    // (FFOverlay) AND the aim lock cone (FFCheat fovPx), so what the
    // user sees is exactly what the aimbot gates on.
    // #286 — THE LATCH IS VALIDATED AND THEN IMMUTABLE FOR THE MATCH.
    // The 285 log shrank the ring MID-FIGHT: "Aim scan … fov=100px"
    // (17:51:13) → "fov=63px" (17:51:18) — the first latch had formed
    // from a SCOPED read (fy≈568 ⇒ r≈100px) and later re-formed at the
    // true hip focal (fy≈358 ⇒ r≈63px), a 37 % visible ring collapse
    // in the middle of play (user: "fix fov không bao giờ bị biến
    // đổi trong quá trình chơi"). Now a latch forms ONLY from a read
    // that (a) the matrix itself calls HIP (effectiveZoom ≤ 1.02) and
    // (b) has hip square-pixel geometry — r1 inside the hip band
    // [1.35,1.95] AND fx ≈ fy (hip log: r0=0.97 → 357px, r1=1.73 →
    // 358px; a scoped matrix scales r1 far more than r0 and fails
    // both). Once formed it NEVER changes again in this match — a
    // resolution re-form requires the new bounds to hold >2 s (a
    // one-frame layout blip during a scope swap no longer re-opens
    // the latch). The latched value persists across matches (file
    // statics), so match 2+ starts with the correct radius on frame 0.
    static float sHipFy = 0.f, sHipW = 0.f, sHipH = 0.f;
    static CFAbsoluteTime sResChangedAt = 0;
    if (sHipW <= 0.f) { sHipW = w; sHipH = h; }   // first call: adopt the resolution
    BOOL resChanged286 = (fabsf(w - sHipW) > 1.f || fabsf(h - sHipH) > 1.f);
    if (resChanged286) {
        if (sResChangedAt == 0) sResChangedAt = CFAbsoluteTimeGetCurrent();
        if (CFAbsoluteTimeGetCurrent() - sResChangedAt > 2.0) {
            // a REAL, sustained resolution change → re-latch once
            sHipFy = 0.f; sHipW = w; sHipH = h; sResChangedAt = 0;
        }
    } else {
        sResChangedAt = 0;
    }
    if (sHipFy <= 1.f) {
        float fx = 0.f, fy = 0.f;
        BOOL hipNow286 = (_vpOK && !_vpStale && [self effectiveZoom] <= 1.02f);
        if (hipNow286 && [self cameraFocalX:&fx y:&fy] && fy > 1.f && fx > 1.f) {
            float r1h = (h > 1.f) ? (fy * 2.f / h) : 0.f;   // implied |row1|
            BOOL hipGeo = (r1h > 1.35f && r1h < 1.95f) &&
                          fabsf(fx - fy) < 0.25f * MIN(fx, fy);
            if (hipGeo) sHipFy = fy;   // validated hip read → latch, once
        }
    }
    if (sHipFy > 1.f) {
        float r = sHipFy * tanf(MAX(fovDeg, 1.f) * 0.5f * 3.14159265f / 180.f);
        float cap = MIN(w, h) * 0.49f;
        return (r > cap) ? cap : r;
    }
    float shortSide = MIN(w, h);
    float r = MAX(fovDeg, 1.f) * shortSide / 90.f;
    float cap = shortSide * 0.49f;
    return (r > cap) ? cap : r;
}

// ============================================================
// #105 LIVE CAMERA EYE — best source first:
//  (1) posExt WORLD walk of the managed camera transform (the native
//      m_LocalPosition@0x58 is frozen across matches — the transform
//      is parent-driven; only the hierarchy walk yields a live world
//      position);
//  (2) fallback: native +_camPosOff read (old behavior).
// Detects a frozen eye (player moves ≥4 m in 2 s while the eye does
// not) so project() switches to the axis-derived eye.
// ============================================================
// #217 — the projection's own eye (see _projEye).
- (BOOL)projEye:(float *)xyz ageS:(float *)age {
    if (!_projEyeOK) return NO;
    if (xyz) { xyz[0] = _projEye.x; xyz[1] = _projEye.y; xyz[2] = _projEye.z; }
    if (age) *age = 0.f;
    return YES;
}

- (void)camEye:(float *)xyz {
    if (xyz) { xyz[0] = _camPos.x; xyz[1] = _camPos.y; xyz[2] = _camPos.z; }
}

// #150 — read-only camera-pose validity. Used by the aimbot to pick the
// honest "aim from the camera" source instead of worldPos+1.6 fallback.
// Strict: the pose walk must be valid AND the eye must be consistent
// with the live local-player position (a frozen/stale eye must never
// feed the aim direction).
- (BOOL)camPoseValid {
    if (![self poseUsable]) return NO;
    if (_camPos.y < 0.5f) return NO;    // uninitialized eye
    float lx = _localPos[0], ly = _localPos[1], lz = _localPos[2];
    bool hasLocal = (fabsf(lx) > 0.01f || fabsf(lz) > 0.01f || fabsf(ly) > 0.01f);
    if (!hasLocal) return NO;
    float ldx = lx - _camPos.x, ldy = ly - _camPos.y, ldz = lz - _camPos.z;
    float lDist = sqrtf(ldx*ldx + ldy*ldy + ldz*ldz);
    return lDist <= 20.f;
}

- (int)projWhy { return _projWhy; }

// #128 fire/ADS trigger — the aimbot engages only while this is live.
// UIInGameScene instance via UIBaseScene statics (same route as the
// roster), then m_FireController -> IsButtonDown (fire held) and
// m_SightCtrl -> m_bSighting (scope open) + IsButtonDown (aim button
// held). Crosshair m_IsFiring is a backup fire signal. Resolved once,
// 3 reads per call.
// #134 shared UIBaseScene klass — rosterEnsure resolves it via
// classScan (proven: rosterDiag k/sf/sc valid every match);
// readFireState must use the SAME pointer, not a private copy.
static _Atomic(uint64_t) sUIBKlass = 0;

// ============================================================
// #176 — Il2CppClass.static_fields resolution
// ============================================================
// Device log 12:02:35 (build b8b72a4):
//
//   fireDiag: sf=0x0 bad (klass=0x10B7A7430)
//
// classScan did find UIBaseScene (the klass address is real), but reading
// static_fields at the hardcoded 0xB8 gave 0 — so the fire button, the ADS
// flag and the crosshair state were ALL unreadable, which kills fast fire,
// auto fire and the ADS/scope camera swap. 0xB8 is the common IL2CPP
// layout, not a law: builds differ. So resolve it instead of trusting it:
// try the documented candidates and accept the first one whose Instance
// slot (+0x20) really points at an object whose klass says "UIBaseScene".
// A wrong candidate cannot pass that name check.
static BOOL ffr_cstrEq(FFMemory *mem, uint64_t ptr, const char *want) {
    if (!ptr || !want) return NO;
    size_t n = strlen(want);
    if (n == 0 || n > 63) return NO;
    char buf[64] = { 0 };
    if (![mem read:ptr to:buf size:n + 1]) return NO;
    return memcmp(buf, want, n + 1) == 0;
}

static int sSfOff = -1;            // -1 = unprobed, 0 = failed, else offset
static int sSfBadN = 0;           // #276 consecutive bad reads at the cached offset

static uint64_t FFStaticFieldsOfClass(uint64_t klass, const char *expectName) {
    if (!klass) return 0;
    FFMemory *mem = [FFMemory shared];
    if (sSfOff > 0) {
        uint64_t sf = 0;
        if ([mem read:klass + (uint64_t)sSfOff to:&sf size:8] &&
            sf > 0x100000000ULL && sf < 0x800000000ULL) {
            sSfBadN = 0;
            return sf;
        }
        // #276 — ONE transient bad read must not destroy a working offset.
        // The 07:21 log lost the whole fire/ADS chain every 2 s because a
        // single bad read reset sSfOff → the Instance check then failed
        // (UIBaseScene.Instance is NULL outside a match) → klass wiped →
        // rescan → loop. Three consecutive failures → re-probe.
        if (++sSfBadN < 3) return 0;
        sSfBadN = 0;
        sSfOff = -1;               // build/layout changed → re-probe
    }
    static const int kCand[] = { 0xB8, 0xB0, 0xC0, 0xA8, 0xC8, 0xD0,
                                 0xA0, 0xD8, 0x98, 0xE0 };
    for (unsigned i = 0; i < sizeof(kCand) / sizeof(kCand[0]); i++) {
        uint64_t sf = 0;
        if (![mem read:klass + (uint64_t)kCand[i] to:&sf size:8]) continue;
        if (sf < 0x100000000ULL || sf >= 0x800000000ULL) continue;
        uint64_t inst = 0;
        if (![mem read:sf + OFF_UIBASE_INSTANCE to:&inst size:8]) continue;
        if (inst < 0x100000000ULL || inst >= 0x800000000ULL) continue;
        uint64_t ik = 0, namePtr = 0;
        if (![mem read:inst to:&ik size:8]) continue;
        if (ik < 0x100000000ULL || ik >= 0x800000000ULL) continue;
        if (![mem read:ik + 0x10 to:&namePtr size:8]) continue;
        if (!ffr_cstrEq(mem, namePtr, expectName)) continue;
        sSfOff = kCand[i];
        return sf;
    }
    return 0;
}

void FFDiagLog(NSString *fmt, ...) {
    if (!fmt) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    void (^h)(NSString *) = [FFGameReader shared].logHandler;
    if (h) h(line);
}

- (BOOL)readFireState:(int *)aimType {
    if (aimType) *aimType = 0;
    static _Atomic(uint64_t) sFbKlass = 0;
    static CFAbsoluteTime sFbLast = 0;
    // #134 share the roster-proven klass + UNLIMITED 2 s classScan
    // retry. The old 3-strike cap + FFClassByName (dead end — can
    // return non-null garbage) latched a bad/zero klass at startup
    // → return NO forever → NO fireDiag, NO adsEdge, aimbot dead the
    // whole match ("aim bot ko có tác dụng").
    if (!atomic_load(&sFbKlass)) atomic_store(&sFbKlass, atomic_load(&sUIBKlass));
    static _Atomic(BOOL) sScanning = 0;
    if (!atomic_load(&sFbKlass) && !atomic_load(&sScanning)) {
        CFAbsoluteTime tN = CFAbsoluteTimeGetCurrent();
        // #139: scan OFF the ESP/aim serial queue. A synchronous ~28 GB
        // classScan previously blocked update_data every 2 s, freezing the
        // ESP ("ESP dừng refresh khi bắn semi-auto"). Run it on a low-priority
        // background queue and only update the cached klass when it returns.
        if (tN - sFbLast > 8.0) {
            sFbLast = tN;
            atomic_store(&sScanning, 1);
            __block FFGameReader *r = self;
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                uint64_t k = [r classScan:"UIBaseScene" ns:"GCommon"];
                if (k) { atomic_store(&sFbKlass, k); atomic_store(&sUIBKlass, k); }
                atomic_store(&sScanning, 0);
            });
        }
    }
    uint64_t sFbKlassV = atomic_load(&sFbKlass);
    if (!sFbKlassV) {
        static CFAbsoluteTime sFdK = 0;
        CFAbsoluteTime tK = CFAbsoluteTimeGetCurrent();
        if (tK - sFdK > 5.0) {
            sFdK = tK;
            [self log:@"fireDiag: klass=0 (classScan retrying 2s) — fire/ADS undetectable, scope engage stays active"];
        }
        return NO;
    }
    FFMemory *mem = [FFMemory shared];
    uint64_t sf = 0, scene = 0;
    sf = FFStaticFieldsOfClass(sFbKlassV, "UIBaseScene");
    if (!sf)
        [mem read:sFbKlassV + OFF_KLASS_STATIC_FIELDS to:&sf size:8];
    if (sf < 0x100000000ULL || sf >= 0x800000000ULL) {
        // #276 — VALIDATE THE KLASS BY ITS OWN NAME BEFORE DESTROYING IT.
        // The 07:21 log looped `sf=0x0 bad (klass=0x1287BDCA8, sfOff=-1) —
        // re-resolving` every 2 s for the entire session: the klass is REAL
        // (its own name says UIBaseScene) but UIBaseScene.Instance is NULL
        // outside a match (lobby / training ground), so the Instance-based
        // sf check can never pass, the klass was wiped each round and the
        // roster's shared klass died with it (rosterDiag k=0x0). A valid
        // klass is KEPT — the sf resolves itself the moment the Instance
        // appears. Only a klass whose own name is NOT UIBaseScene is a
        // stale/false pointer → wipe + rescan.
        int kNameOK = 0;   // 1 = verified UIBaseScene, -1 = wrong, 0 = unreadable
        {
            uint64_t namePtr = 0, anyPtr = 0;
            for (int offK = 8; offK <= 0x38 && kNameOK == 0; offK += 8) {
                if (![mem read:sFbKlassV + (uint64_t)offK to:&namePtr size:8]) continue;
                if (namePtr < 0x100000000ULL || namePtr >= 0x800000000ULL) continue;
                anyPtr = namePtr;
                if (ffr_cstrEq(mem, namePtr, "UIBaseScene")) kNameOK = 1;
            }
            if (kNameOK == 0 && anyPtr) kNameOK = -1;   // readable, but not the name
        }
        if (kNameOK >= 0) {
            static CFAbsoluteTime sFdL = 0;
            CFAbsoluteTime tL = CFAbsoluteTimeGetCurrent();
            if (tL - sFdL > 15.0) {
                sFdL = tL;
                [self log:[NSString stringWithFormat:
                    @"fireDiag: UIBaseScene.Instance/static not ready (klass=0x%llX kept, sfOff=%d) — lobby/training? fire waits for the match, scope engage stays active",
                    sFbKlassV, sSfOff]];
            }
            return NO;
        }
        // genuinely wrong/stale klass → drop it so classScan re-resolves
        atomic_store(&sFbKlass, 0);
        atomic_store(&sUIBKlass, 0);
        sSfOff = -1;
        sFbLast = 0;
        static CFAbsoluteTime sFdS = 0;
        CFAbsoluteTime tS = CFAbsoluteTimeGetCurrent();
        if (tS - sFdS > 5.0) {
            sFdS = tS;
            [self log:[NSString stringWithFormat:
                @"fireDiag: sf=0x%llX bad (klass=0x%llX name!=UIBaseScene, sfOff=%d) — re-resolving",
                sf, sFbKlassV, sSfOff]];
        }
        return NO;
    }
    [mem read:sf + OFF_UIBASE_INSTANCE to:&scene size:8];
    if (scene < 0x100000000ULL || scene >= 0x800000000ULL) {
        // #276 — scene == NULL IS THE LOBBY/TRAINING GAP, NOT A DEAD KLASS.
        // UIBaseScene.Instance only exists inside a match; wiping the klass
        // here destroyed the (correct) shared klass every 2 s and starved
        // the roster with it (rosterDiag k=0x0). Keep klass + sfOff and
        // simply wait — the reads recover on the first frame of the match.
        if (scene == 0) {
            static CFAbsoluteTime sFdN = 0;
            CFAbsoluteTime tN2 = CFAbsoluteTimeGetCurrent();
            if (tN2 - sFdN > 15.0) {
                sFdN = tN2;
                [self log:[NSString stringWithFormat:
                    @"fireDiag: UIBaseScene.Instance NULL (sf=0x%llX, sfOff=%d) — lobby/training gap, keeping klass, fire waits for the match", sf, sSfOff]];
            }
            return NO;
        }
        // non-NULL garbage — genuinely torn down → re-resolve
        atomic_store(&sFbKlass, 0);
        atomic_store(&sUIBKlass, 0);
        sSfOff = -1;
        sFbLast = 0;
        static CFAbsoluteTime sFdC = 0;
        CFAbsoluteTime tC = CFAbsoluteTimeGetCurrent();
        if (tC - sFdC > 5.0) {
            sFdC = tC;
            [self log:[NSString stringWithFormat:
                @"fireDiag: scene=0x%llX bad (sf=0x%llX) — re-resolving", scene, sf]];
        }
        return NO;
    }
    // #129 EXACT trigger buttons: UIInGameScene.m_FireController →
    // IsButtonDown (fire held) and m_SightCtrl → m_bSighting (ADS,
    // scope open) + its IsButtonDown (aim button held pre-scope).
    // Crosshair m_IsFiring stays as a backup fire signal.
    uint64_t fire = 0, sight = 0, cross = 0;
    uint8_t fb = 0, sb = 0, sab = 0, cb = 0;
    [mem read:scene + OFF_UIGAME_FIRE to:&fire size:8];
    if (fire > 0x100000000ULL && fire < 0x800000000ULL)
        [mem readU8:fire + OFF_BUTTON_ISBUTTONDOWN to:&fb];
    [mem read:scene + OFF_UIGAME_SIGHT to:&sight size:8];
    if (sight > 0x100000000ULL && sight < 0x800000000ULL) {
        [mem readU8:sight + OFF_SIGHT_BSIGHTING to:&sb];   // m_bSighting = ADS active
        [mem readU8:sight + OFF_BUTTON_ISBUTTONDOWN to:&sab];   // aim button held
    }
    [mem read:scene + OFF_UIGAME_CROSSHAIR to:&cross size:8];
    if (cross > 0x100000000ULL && cross < 0x800000000ULL)
        [mem readU8:cross + OFF_CROSS_ISFIRING to:&cb];   // m_IsFiring backup
    // (sb || sab): m_bSighting can lag the press by a frame, so an
    // aim-button-held sample also counts as "aiming". Both flip back to
    // 0 as soon as the shot is over — see adsEdgeTick for why the flag
    // alone must never be treated as a camera swap.
    if (aimType) *aimType = (sb || sab) ? 1 : 0;
    BOOL fired = (fb || cb) ? YES : NO;
    // #133 raw trigger sources (5 s) — the 16:52 log had ZERO aim
    // lock / adsEdge lines for 3.5 min; next log must show whether
    // the game reports ANY button state when the user actually
    // shoots (distinguishes "never fired" from "detection dead").
    static CFAbsoluteTime sFdAt = 0;
    CFAbsoluteTime tFd = CFAbsoluteTimeGetCurrent();
    if (tFd - sFdAt > 5.0) {
        sFdAt = tFd;
        [self log:[NSString stringWithFormat:
            @"fireDiag: fb=%d sb=%d sab=%d cb=%d → fire=%d ads=%d",
            fb, sb, sab, cb, fired ? 1 : 0, (sb || sab) ? 1 : 0]];
    }
    return fired;
}

// #131 ADS/scope edge — the game can swap the CAMERA TRANSFORM when
// the scope opens; the ESP then projected with the PRE-scope camera
// ("bật scope esp bị lock ở lúc chưa bật scope ... xoay tầm nhìn trong
// scope bị lệch"). Re-walk mgr→controllers→transform on every
// aim/ADS edge; on change, reset VP so the matrix re-probes (0.5 s).
- (void)adsEdgeTick:(BOOL)bypassConfirm {
    static int sLastAds = -1;
    // #132 telemetry: count flips and whether the camera transform really
    // swaps with them. A flip WITHOUT a transform change is telemetry,
    // not a scope swap.
    static int sFlips = 0, sSwaps = 0, sNoSwap = 0;
    static CFAbsoluteTime sWinAt = 0;
    static CFAbsoluteTime sUnchgAt = 0;
    int ads = 0;
    [self readFireState:&ads];
    if (!bypassConfirm) {
        // #152: raw flag flaps during semi-auto fire / recoil (32+ no-op
        // edges per session). Confirm stability first — at most one real
        // edge per 120 ms STABLE window. Raw value changes reset the window.
        static int sConfirmRaw = -1;
        static CFAbsoluteTime sConfirmAt = 0;
        if (ads != sConfirmRaw) {
            sConfirmRaw = ads;
            sConfirmAt = CFAbsoluteTimeGetCurrent();
            if (ads == sLastAds) return;   // raw differs but the CONFIRMED
                                           // state is unchanged — nothing to do.
        }
        if (ads == sLastAds) return;
        if (CFAbsoluteTimeGetCurrent() - sConfirmAt < 0.12f) return;
    }
    if (ads == sLastAds) return;
    BOOL first = (sLastAds < 0);
    sLastAds = ads;
    if (first) return;
    CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
    if (sWinAt == 0) sWinAt = nowT;
    sFlips++;
    if (nowT - sWinAt > 15.0) {
        [self log:[NSString stringWithFormat:
            @"adsEdge summary: %d flip(s) in %.0fs — %d camera swap(s), %d with no transform change",
            sFlips, nowT - sWinAt, sSwaps, sNoSwap]];
        sFlips = 0; sSwaps = 0; sNoSwap = 0; sWinAt = nowT;
    }
    FFMemory *mem = [FFMemory shared];
    uint64_t newTr = 0, newNat = 0;
    if (_camMgr > 0x100000000ULL && _camMgr < 0x800000000ULL) {
        uint64_t arr = 0;
        [mem read:_camMgr + OFF_CAMMGR_CONTROLLERS to:&arr size:8];
        if (arr > 0x100000000ULL && arr < 0x800000000ULL) {
            const int dataOffs[5] = {0x10, 0x18, 0x20, 0x28, 0x30};
            for (int d = 0; d < 5 && !newTr; d++) {
                uint64_t base0 = 0;
                [mem read:arr + dataOffs[d] to:&base0 size:8];
                if (base0 < 0x100000000ULL || base0 > 0x800000000ULL) continue;
                uint64_t cTr = 0;
                [mem read:base0 + OFF_CCB_CAMERA_TRANSFORM to:&cTr size:8];
                if (cTr < 0x100000000ULL || cTr > 0x800000000ULL) continue;
                if (cTr == _camTrM) continue;   // same cam — no swap
                uint64_t nat = 0;
                [mem read:cTr + OFF_MANAGED_CACHED_PTR to:&nat size:8];
                if (nat > 0x100000000ULL && nat < 0x800000000ULL) {
                    newTr = cTr; newNat = nat;
                }
            }
        }
    }
    if (!newTr) {
        // Flag flipped but the camera transform did not — telemetry,
        // not a scope swap. Keep everything untouched (current frame
        // state stays valid).
        sNoSwap++;
        _scopeNoSwaps++;
        if (nowT - sUnchgAt > 10.0) {
            sUnchgAt = nowT;
            [self log:[NSString stringWithFormat:
                @"adsEdge: ads=%d trM=0x%llX unchanged (no camera swap)", ads, _camTrM]];
        }
        return;
    }
    // SCOPE CAMERA SWAP — the ESP must track the NEW camera immediately:
    //  - reset the pose every-frame guard + pose hold (the next
    //    refreshCamPos walk must produce a fresh scope pose, not the
    //    stale hip pose it would otherwise reuse for 1.5 s);
    //  - clear the per-frame staleness and force the next frame to
    //    re-probe VP without the 0.5 s throttle (the old throttle was
    //    exactly the freeze/freeze-around-edge case);
    //  - keep the latched zoom — the matrix will re-confirm it on the
    //    very next frame.
    _camTrM = newTr;
    _camNat = newNat;
    _camPoseOK = NO;
    _camQTime = 0.f;
    _camQ[0] = _camQ[1] = _camQ[2] = _camQ[3] = 0.f;
    _eyeFwdOK = NO;             // rebuild axis eye from fresh aim quat
    _vpOK = NO; _vpNat = 0;     // re-probe VP on the new camera now
    _vpStale = NO; _vpStaleAt = 0;
    _vpNextProbe = 0;
    sSwaps++;
    _scopeTrueSwaps++;
    [self log:[NSString stringWithFormat:
        @"adsEdge: ads=%d trM→0x%llX nat=0x%llX vp reset (immediate probe; zoom held)",
        ads, newTr, newNat]];
    _scopeLogAt10s = (int64_t)(CFAbsoluteTimeGetCurrent() * 10.f);
    [self scopeDiag];
}




// ============================================================
// 2026-12-18 — BONE RESOLUTION (replaces the "bones unsupported"
// stub that shipped with #144/#157)
// ============================================================
// What the old code did: it assumed head@Player+0x6D0, chest@0x6E0,
// body@0x6D8, neck@0x6E8 and, when those read garbage, gave up and
// used worldPos + 1.6 m. Audited against dump.cs (Player, line
// 1336190 of the dump in dump.7z):
//
//   0x6D0  bool            PFAJCJCHMDM      ← not a bone
//   0x6D8  HashSet<int>    MJKODBGPJLM      ← not a bone
//   0x6E0  EAimAssist      AEMKEONCNGA      ← not a bone
//   0x6E8  LLKDKHNLKLC     KANGNIAELKN      ← not a bone
//
// So every bone read returned a pointer that happened to look like a
// heap address, nodeWorld() then walked random memory and produced
// positions that were "sometimes" close to the head. That is the
// literal origin of "aim lúc được lúc không" and of the aim landing
// below/above the head by an amount that tracked the elevation
// difference: the aim target was a *constant offset* from the feet,
// never the head.
//
// The real, dump-verified source:
//
//   Entity.m_cachedTransformNodeDic (Entity+0x48)
//       = Dictionary<string, ITransformNode>
//
// i.e. every entity carries its own bone-name → node map; it is the
// exact map the game's own Entity.GetTransformNode(string) consults
// (see the `Dictionary<string, ITransformNode> m_cachedTransformNodeDic`
// field in dump.cs and GetTransformNode(string) on TransformNode /
// ADMNGLOGIDL). Because the value is the LIVE animated Transform, the
// head position automatically follows crouch, crawl, sitting, prone,
// knockdown and jumping — no stance constants needed.
//
// Read path: Player+0x48 → dict; dict+0x20 = _count, dict+0x18 =
// _entries (Entry<string,ITransformNode>[]); entry i lives at
// entries+0x20 + i*0x18, its key (an IL2CPP string) at +0x08 and its
// value (the ITransformNode) at +0x10; node+0x10 = managed Transform;
// posExtFull() walks the transform hierarchy to the world position
// (the same walk the body position already uses).
//
// 2026-12-18 correction: this used to index dict+0x38/+0x40 as if they
// were the key/value ARRAYS. In the mscorlib of this build those two
// fields are the KeyCollection/ValueCollection OBJECTS (and they are
// lazily created, so usually NULL) — the walk therefore returned
// nothing and every head read fell back to the pose height table.

#define FF_BONE_LOG_KEYS_MAX 48

// Stance-aware height for one player. p.headHeight is written by
// refreshHeadFor() every frame (bone >= 0.10 m above the feet); when it
// is not there yet the pose table answers instead.
float FFPlayerHeadHeight(FFPlayer *p) {
    if (!p) return HH_STANDING;
    if (p.headHeight > 0.10f) return p.headHeight;
    int pose = (p.pose >= 0) ? p.pose : (p.knocked ? POSE_KNOCKDOWN : POSE_STANDING);
    return FFBoneHeadHeightForPose(pose);
}
float FFPlayerChestHeight(FFPlayer *p) {
    if (!p) return CH_STANDING;
    int pose = (p.pose >= 0) ? p.pose : (p.knocked ? POSE_KNOCKDOWN : POSE_STANDING);
    return FFBoneChestHeightForPose(pose);
}

// Per-entity bone cache. FFPlayer objects are rebuilt on every 2 Hz
// scan, so the resolved ITransformNode pointers must live outside them —
// otherwise every scan would re-walk the whole bone dictionary for every
// player (82+ reads × 20 players × 2 Hz).
typedef struct {
    uint64_t ent;
    uint64_t head;
    uint64_t chest;
    CFAbsoluteTime at;
} FFBoneSlot;
static FFBoneSlot sBoneSlots[64];

static FFBoneSlot *FFBoneSlotFor(uint64_t ent, BOOL create) {
    FFBoneSlot *freeSlot = NULL;
    for (int i = 0; i < 64; i++) {
        if (sBoneSlots[i].ent == ent) return &sBoneSlots[i];
        if (!sBoneSlots[i].ent && !freeSlot) freeSlot = &sBoneSlots[i];
    }
    if (!create) return NULL;
    if (freeSlot) { freeSlot->ent = ent; freeSlot->head = 0; freeSlot->chest = 0;
                    freeSlot->at = 0; return freeSlot; }
    // full: evict the oldest
    FFBoneSlot *old = &sBoneSlots[0];
    for (int i = 1; i < 64; i++)
        if (sBoneSlots[i].at < old->at) old = &sBoneSlots[i];
    old->ent = ent; old->head = 0; old->chest = 0; old->at = 0;
    return old;
}

// One pass over Dictionary<string, ITransformNode>: pull out the head,
// chest and neck nodes, and (once) hand back the key list for the log.
- (void)ffScanBoneDict:(uint64_t)dict
                  head:(uint64_t *)outHead
                 chest:(uint64_t *)outChest
                  neck:(uint64_t *)outNeck
                  keys:(NSMutableArray<NSString *> *)outKeys {
    if (outHead)  *outHead = 0;
    if (outChest) *outChest = 0;
    if (outNeck)  *outNeck = 0;
    if (dict < 0x100000000ULL || dict > 0x800000000ULL) return;
    FFMemory *mem = [FFMemory shared];
    int32_t count = 0;
    if (![mem read:dict + OFF_DICT_COUNT to:&count size:4]) return;
    if (count <= 0 || count > 512) return;                 // sanity
    // 2026-12-18: walk _entries, NOT _keys/_values. Those two fields
    // hold KeyCollection/ValueCollection OBJECTS (mscorlib in this
    // dump), so the old `keys[i]`/`values[i]` reads indexed a
    // 0x10-byte wrapper and returned nothing on every frame.
    uint64_t entries = 0;
    if (![mem read:dict + OFF_DICT_ENTRIES to:&entries size:8]) return;
    if (entries < 0x100000000ULL || entries > 0x800000000ULL) return;
    int32_t alen = 0;
    if (![mem read:entries + OFF_ARRAY_LENGTH to:&alen size:4]) return;
    if (alen <= 0 || alen > 512) alen = count;
    if (alen > 512) alen = 512;

    int taken = 0;
    for (int i = 0; i < alen; i++) {
        uint64_t k = 0, v = 0;
        uint64_t e = entries + OFF_ARRAY_DATA +
                     (uint64_t)i * OFF_DICT_ENTRY_STRIDE;
        if (![mem read:e + OFF_DICT_ENTRY_KEY to:&k size:8]) continue;
        if (![mem read:e + OFF_DICT_ENTRY_VALUE to:&v size:8]) continue;
        if (k < 0x100000000ULL || k > 0x800000000ULL) continue;
        if (v < 0x100000000ULL || v > 0x800000000ULL) continue;
        NSString *s = [mem readIL2CPPString:k];
        if (s.length == 0 || s.length > 64) continue;
        if (outKeys && outKeys.count < FF_BONE_LOG_KEYS_MAX) [outKeys addObject:s];
        const char *cs = s.UTF8String;
        if (!cs) continue;
        if (outHead && *outHead == 0 && FFBoneNameIsHead(cs)) {
            *outHead = v; taken++;
        } else if (outNeck && *outNeck == 0 && FFBoneNameIsNeck(cs)) {
            *outNeck = v; taken++;
        } else if (outChest && *outChest == 0 && FFBoneNameIsChest(cs)) {
            *outChest = v; taken++;
        }
        if (taken >= 3) break;
    }
}

// 2026-12-18 — SKELETON AUTO-DISCOVERY.
// The user's log killed every hard-coded bone path we had:
//   Entity+0x48 dict            → 0 (NULL) for every avatar
//   Player+0x2580..+0x25C0      → produced no head either
//   Player+0xB8  UMAData        → 0 (NULL)
//   AvatarPropManager+0xB0      → nothing
// instead of guessing a fifth time, the reader now WALKS the Player
// object once, looking for the two shapes a rig can take in this build:
//   A) UMAData-like : ptr+0x138 → skeleton, skeleton+0x28 → Dictionary
//      <int, BoneData>, BoneData+0x18 UMATransform, +0x38 = name string
//   B) a name-keyed Dictionary<string, ITransformNode> hanging directly
//      off the entity (any offset, not just the dump's 0x48)
// and logs every candidate with its real offset + the bone names it
// found. The offset is then latched and used by every later read, so a
// wrong dump offset costs nothing at runtime.
static uint64_t sUmaSkelOff = OFF_PLAYER_UMADATA;   // latched UMAData field
static uint64_t sBoneDictOff = OFF_ENTITY_BONE_DICT; // latched dict field
// latched GEOMETRIC head node (see ffStepHeadResolveFor): entity + off →
// an ITransformNode whose world position is 1.30…2.00 m above the entity's
// own feet for at least two different players.
static uint64_t sHeadNodeOff = 0;
static uint64_t sHeadScanNext = 0x10;
typedef struct { uint64_t addr; FFVector3 feet; } FFHeadRef;
static FFHeadRef sHeadRef[3];
static int sHeadRefN = 0;
static int  sSkelScanTries = 0;   // a wet avatar may scan as empty; retry a few times
static BOOL sSkelScanLocked = NO;  // stop scanning once an offset was found

- (int)ffDictBoneNames:(uint64_t)dict
               intKeys:(BOOL)intKeys
                 names:(NSMutableArray<NSString *> *)names {
    FFMemory *mem = [FFMemory shared];
    int32_t cnt = 0, alen = 0;
    uint64_t entries = 0;
    if (![mem read:dict + OFF_DICT_COUNT to:&cnt size:4]) return 0;
    if (cnt <= 0 || cnt > 512) return 0;
    if (![mem read:dict + OFF_DICT_ENTRIES to:&entries size:8]) return 0;
    if (entries < 0x100000000ULL || entries > 0x800000000ULL) return 0;
    if (![mem read:entries + OFF_ARRAY_LENGTH to:&alen size:4]) return 0;
    if (alen <= 0 || alen > 512) alen = cnt;
    if (alen > 160) alen = 160;
    int hits = 0, scanned = 0;
    for (int i = 0; i < alen && scanned < 48; i++) {
        uint64_t e = entries + OFF_ARRAY_DATA +
                     (uint64_t)i * OFF_DICT_ENTRY_STRIDE;
        uint64_t k = 0, v = 0;
        if (![mem read:e + OFF_DICT_ENTRY_KEY to:&k size:8]) continue;
        if (![mem read:e + OFF_DICT_ENTRY_VALUE to:&v size:8]) continue;
        if (v < 0x100000000ULL || v > 0x800000000ULL) continue;
        NSString *nm = nil;
        if (intKeys) {
            uint64_t ut = 0, sp = 0;
            if ([mem read:v + OFF_BONEDATA_UMATRANSFORM to:&ut size:8] &&
                ut > 0x100000000ULL && ut < 0x800000000ULL &&
                [mem read:ut + OFF_UMATRANSFORM_NAME to:&sp size:8] &&
                sp > 0x100000000ULL && sp < 0x800000000ULL)
                nm = [mem readIL2CPPString:sp];
        } else {
            if (k < 0x100000000ULL || k > 0x800000000ULL) continue;
            nm = [mem readIL2CPPString:k];
        }
        if (nm.length == 0 || nm.length > 64) continue;
        scanned++;
        const char *cs = nm.UTF8String;
        if (!cs) continue;
        if (FFBoneNameIsHead(cs) || FFBoneNameIsNeck(cs) || FFBoneNameIsChest(cs)) {
            hits++;
            if (names && names.count < 24) [names addObject:nm];
        }
    }
    return hits;
}

- (void)ffSkeletonScan:(uint64_t)player {
    if (!player || sSkelScanLocked || sSkelScanTries >= 4) return;
    sSkelScanTries++;
    FFMemory *mem = [FFMemory shared];
    uint64_t offA = 0, dictA = 0, offB = 0, dictB = 0;
    int hitsA = 0, hitsB = 0;
    NSMutableArray<NSString *> *namesA = [NSMutableArray array];
    NSMutableArray<NSString *> *namesB = [NSMutableArray array];
    for (uint64_t off = 0x10; off <= 0x2900; off += 8) {
        if (offA && offB) break;
        uint64_t p1 = 0;
        if (![mem read:player + off to:&p1 size:8]) continue;
        if (p1 < 0x100000000ULL || p1 > 0x800000000ULL) continue;
        if (!offA) {   // shape A: UMAData → skeleton → Dictionary<int,BoneData>
            uint64_t skel = 0, dict = 0;
            if ([mem read:p1 + OFF_UMADATA_SKELETON to:&skel size:8] &&
                skel > 0x100000000ULL && skel < 0x800000000ULL &&
                [mem read:skel + OFF_UMASKELETON_LOOKUP to:&dict size:8] &&
                dict > 0x100000000ULL && dict < 0x800000000ULL) {
                int h = [self ffDictBoneNames:dict intKeys:YES names:namesA];
                if (h > 0) { offA = off; dictA = dict; hitsA = h; }
            }
        }
        if (!offB) {   // shape B: the object IS a bone dictionary of strings
            int h = [self ffDictBoneNames:p1 intKeys:NO names:namesB];
            if (h > 0) { offB = off; dictB = p1; hitsB = h; }
        }
    }
    if (offA) sUmaSkelOff = offA;
    if (offB) sBoneDictOff = offB;
    if (offA || offB) sSkelScanLocked = YES;
    NSString *nA = [namesA componentsJoinedByString:@","];
    NSString *nB = [namesB componentsJoinedByString:@","];
    if (nA.length > 300) nA = [nA substringToIndex:300];
    if (nB.length > 300) nB = [nB substringToIndex:300];
    [self log:[NSString stringWithFormat:
        @"skelScan @0x%llX: A(UMAData path)=off 0x%llX dict 0x%llX hits=%d [%@] | "
        @"B(string bone dict)=off 0x%llX dict 0x%llX hits=%d [%@]",
        (unsigned long long)player, (unsigned long long)offA,
        (unsigned long long)dictA, hitsA, nA,
        (unsigned long long)offB, (unsigned long long)dictB, hitsB, nB]];
}

- (uint64_t)ffBoneDictAddr:(uint64_t)player {
    if (!player) return 0;
    uint64_t d = 0;
    if ([[FFMemory shared] read:player + sBoneDictOff to:&d size:8] &&
        d > 0x100000000ULL && d < 0x800000000ULL)
        return d;
    if (sBoneDictOff != OFF_ENTITY_BONE_DICT) {
        d = 0;
        if ([[FFMemory shared] read:player + OFF_ENTITY_BONE_DICT to:&d size:8] &&
            d > 0x100000000ULL && d < 0x800000000ULL)
            return d;
    }
    return 0;
}

// ITransformNode → managed Transform → world position.
- (BOOL)ffNodeWorld:(uint64_t)node out:(FFVector3 *)out {
    if (!out) return NO;
    if (node < 0x100000000ULL || node > 0x800000000ULL) return NO;
    FFMemory *mem = [FFMemory shared];
    uint64_t tr = 0;
    if (![mem read:node + OFF_NODE_TRANSFORM to:&tr size:8]) return NO;
    if (tr < 0x100000000ULL || tr > 0x800000000ULL) return NO;
    FFVector3 p = {0, 0, 0};
    if (![self posExtFull:tr pos:&p rot:NULL]) return NO;
    if (!isfinite(p.x) || !isfinite(p.y) || !isfinite(p.z)) return NO;
    if (fabsf(p.x) > 2000.f || fabsf(p.z) > 2000.f) return NO;
    if (p.y < -50.f || p.y > 300.f) return NO;   // #273
    if (p.x == 0.f && p.y == 0.f && p.z == 0.f) return NO;
    *out = p;
    return YES;
}

// #166 — BONE world position. The posExtFull tree walk lands on the
// avatar ROOT for every bone transform (device log #165: dy=0.00,
// dx≈0.00 for ALL entities — bone natives are not entries of that
// matrix tree). The native Transform DOES carry a direct position
// field — the same layout the entity/camera paths already use
// (_posOffset = 0x58 in this build, run77/run86) — so read it and
// validate against the FEET: only a bone-height result is accepted,
// which also discriminates world (dy≈1.6) from local (dy≈-8) fields.
// Tries both node shapes: ITransformNode (+0x10 managed Transform →
// native) and a raw managed Transform (→ native directly).
- (BOOL)ffBoneWorld:(uint64_t)node feet:(FFVector3)feet out:(FFVector3 *)out {
    if (!out || node < 0x100000000ULL || node > 0x800000000ULL) return NO;
    FFMemory *mem = [FFMemory shared];
    // #167: LEARNED field offset — the fixed candidate list (0x58 etc.)
    // failed for every bone (#173 dropped the FAIL log — the whole
    // bone-world question is closed), so mirror
    // the entity path's window scan: once one offset yields a bone-height
    // result, latch it globally (same native Transform layout for all).
    static int sBonePosOff = 0;
    int offs[160]; int nOff = 0;
    if (sBonePosOff) offs[nOff++] = sBonePosOff;
    if (_posOffset > 0 && _posOffset < 0x1000) offs[nOff++] = _posOffset;
    static const int kMore[6] = {0x58, 0xD0, 0x4C, 0x50, 0x54, 0x60};
    for (int i = 0; i < 6 && nOff < 160; i++) offs[nOff++] = kMore[i];
    int explicitN = nOff;                   // wide sweep only on the
    // #187 — the wide sweep used to run on EVERY call for EVERY node while
    // nothing was latched. The 13:22 log shows what that costs:
    //   perf: up=232.54ms reads=307801/s   (then 260ms / 331k, 300ms / 355k)
    // and it stopped the moment a (wrong) offset got latched
    //   bonePos: learned off=0xD0 … dy=0.10
    // i.e. 2500 reads per bone call bought a FOOT-level field and made the
    // whole update loop take 300 ms. The wide sweep is now globally
    // rate-limited and the accept band is a real BONE height (dy ≥ 0.90),
    // so a root/feet field can never latch again.
    static CFAbsoluteTime sWideAt = 0;
    CFAbsoluteTime nowB = CFAbsoluteTimeGetCurrent();
    BOOL allowWide = (nowB - sWideAt > 0.40);
    if (allowWide) sWideAt = nowB;
    (void)allowWide;
    // #189 — the wide sweep is OFF. It never produced a bone in any build
    // (13:33: `native TRS sweep finished (448 combinations, 0 in the head
    // band)` and the object only carries identity quaternions), while it
    // cost 232–300 ms per update when active. The eight explicit offsets
    // below are still tried — they are free.
    // never on managed-as-native
    uint64_t x = 0;
    if (![mem read:node + OFF_NODE_TRANSFORM to:&x size:8]) return NO;
    if (x < 0x100000000ULL || x > 0x800000000ULL) return NO;
    uint64_t nats[2] = {0, 0};
    uint64_t n1 = 0;                       // interpretation A: x = Transform
    if ([mem read:x + OFF_MANAGED_CACHED_PTR to:&n1 size:8] &&
        n1 > 0x100000000ULL && n1 < 0x800000000ULL)
        nats[0] = n1;
    nats[1] = x;                           // interpretation B: x = native
    for (int ni = 0; ni < 2; ni++) {
        uint64_t nat = nats[ni];
        if (!nat) continue;
        int lim = (ni == 1) ? explicitN : nOff;
        for (int oi = 0; oi < lim; oi++) {
            int o = offs[oi];
            float f3[3] = {0, 0, 0};
            if (![mem read:nat + (uint64_t)o to:f3 size:12]) continue;
            if (!isfinite(f3[0]) || !isfinite(f3[1]) || !isfinite(f3[2])) continue;
            if (fabsf(f3[0]) > 2000.f || fabsf(f3[2]) > 2000.f) continue;
            if (f3[1] < -100.f || f3[1] > 2000.f) continue;
            if (f3[0] == 0.f && f3[1] == 0.f && f3[2] == 0.f) continue;
            float dy = f3[1] - feet.y;
            float dx = f3[0] - feet.x, dz = f3[2] - feet.z;
            // #187 — a bone we care about (chest 1.2 m, head 1.5–1.7 m)
            // never sits below 0.90 m, and it sits over the feet, not a
            // metre and a half to the side. dy>0.10 accepted the avatar
            // ROOT (dy=0.10, CONSTANT for every avatar) — the exact false
            // positive #169/#170 already documented.
            if (dy > 0.90f && dy < 2.35f &&
                fabsf(dx) < 1.00f && fabsf(dz) < 1.00f) {
                if (sBonePosOff != o) {
                    sBonePosOff = o;
                    [self log:[NSString stringWithFormat:
                        @"bonePos: learned off=0x%X nat=0x%llX = (%.2f,%.2f,%.2f) dy=%.2f",
                        o, (unsigned long long)nat, f3[0], f3[1], f3[2], dy]];
                }
                *out = (FFVector3){f3[0], f3[1], f3[2]};
                return YES;
            }
        }
    }
    // #170: SKELETON SCAN — throttled hard after #169's perf blow-up
    // (8-slot cache thrashed across ~56 nodes → full 48-entry scans on
    // nearly EVERY call → up=973…1407 ms, aim went stale and drifted
    // off target). Now: direct-mapped 256-slot cache (fresh miss = two
    // compares, ZERO reads), one full scan per 300 ms GLOBALLY, and a
    // head-band accept only (dy 1.05…2.15): #169's foot-level results
    // (dy=0.32, CONSTANT across avatars → the idxs parent chain
    // collapses to feet+0.32) leaked through the 0.30 envelope into
    // headPos (tgtHeadH=0.45 — aim hit the ground). #170–#172 then
    // closed the question for good: idxs = real parent tree but
    // entry.pos ≈ 0 for every non-root bone (STATIC bind skeleton),
    // the matrix header/entries/arrays +00…+38 are zeros/counters (a
    // full entry compose sweep returned dy=0.00 for EVERY index), the
    // native cached world is zeros/identity-scale, and the FFEX g718
    // node+0x20 raw read is (0,0,0) on 1.135.2 — the skeleton has no
    // world positions (#173 removed the probes; this block now carries
    // only the cache + throttled compose as a cheap selfIdx fallback).
    // THE HEAD SOURCE IS THE POSE TABLE — FFPlayerHeadHeight (stand
    // 1.62 / crouch 1.10), live-proven on device: pose=1 h=1.10 →
    // aim tgtHeadH=1.10 (#172 log).
    {
        static struct { uint64_t node; CFAbsoluteTime t; int32_t idx; } sSkl[256];
        CFAbsoluteTime tSk = CFAbsoluteTimeGetCurrent();
        int slot = (int)((node >> 4) & 255u);
        if (sSkl[slot].node == node && tSk - sSkl[slot].t < 0.50) {
            if (sSkl[slot].idx >= 0) {
                FFVector3 w = {0, 0, 0};
                if ([self posExtIdx:x index:sSkl[slot].idx pos:&w rot:NULL]) {
                    float dy = w.y - feet.y;
                    float dx = w.x - feet.x, dz = w.z - feet.z;
                    if (dy > 1.05f && dy < 2.15f &&
                        fabsf(dx) < 1.0f && fabsf(dz) < 1.0f) {
                        *out = w;
                        return YES;
                    }
                }
                sSkl[slot].t = tSk;
                sSkl[slot].idx = -1;
            }
            return NO;                       // fresh known-miss: no reads
        }
        static CFAbsoluteTime sSkLast = 0;   // global full-scan budget
        if (tSk - sSkLast < 0.30) return NO; // retry next call, uncached
        sSkLast = tSk;
        // #172: the node knows its OWN skeleton index — native+0x40,
        // the same io field posExtIdx composes with. The #169/#170
        // sweep over all 48 entries could only ever surface foot-level
        // bind results; composing THIS node's index is both cheaper
        // and the right bone (head node → head entry, chest → chest).
        sSkl[slot].node = node; sSkl[slot].t = tSk; sSkl[slot].idx = -1;
        int32_t selfIdx = -1;
        if (nats[0])
            [mem read:nats[0] + 0x40 to:&selfIdx size:4];
        if (selfIdx >= 0 && selfIdx < 128) {
            FFVector3 w = {0, 0, 0};
            if ([self posExtIdx:x index:selfIdx pos:&w rot:NULL]) {
                float dy = w.y - feet.y;
                float dx = w.x - feet.x, dz = w.z - feet.z;
                if (dy > 1.05f && dy < 2.15f &&
                    fabsf(dx) < 1.0f && fabsf(dz) < 1.0f) {
                    sSkl[slot].idx = selfIdx;
                    static CFAbsoluteTime sSkLg = 0;
                    if (tSk - sSkLg > 10.0) {
                        sSkLg = tSk;
                        [self log:[NSString stringWithFormat:
                            @"boneSkel: self=%d w=(%.2f,%.2f,%.2f) dy=%.2f node=0x%llX",
                            selfIdx, w.x, w.y, w.z, dy,
                            (unsigned long long)node]];
                    }
                    *out = w;
                    return YES;
                }
            }
        }
    }
    return NO;
}

// ============================================================================
// 2026-12-18 — HEAD-NODE AUTO-RESOLVER.
// The user asked for this explicitly: if no bone offset is known, the source
// must find it. Every hard-coded path is NULL in 1.135.2 (Entity+0x48,
// Player+0x2580 nodes, Player+0xB8 UMAData, AvatarPropManager+0xB0) — so the
// resolver uses GEOMETRY as the oracle instead of a name:
//   * a standing avatar's head sits 1.45…2.05 m above its own feet and
//     within 0.70 m horizontally (any posture, any map) — #163 raised
//     the floor above the shoulder line (1.30…1.45 m) so a shoulder
//     node can never be latched as "the head";
//   * walk the entity's pointer fields 0x10…0x2900 in batches of 96 per call
//     (each test is 1 pointer read + a transform walk, so a full sweep costs
//     ~1 s spread over many frames — no hitch);
//   * an offset is accepted only when it satisfies that test for TWO
//     different players at once, which no decoy field passes by accident.
// Once latched, headPos comes from the real node for every entity, so the
// aim follows crouch / crawl / knock-down by construction.
- (int)ffNodesFoundFor:(uint64_t)off
                   ent:(uint64_t)e
                  feet:(FFVector3)feet
                  dyOut:(float *)dyOut {
    uint64_t node = 0;
    if (![[FFMemory shared] read:e + off to:&node size:8]) return 0;
    if (node < 0x100000000ULL || node > 0x800000000ULL) return 0;
    FFVector3 bp;
    // #166: bone conversion (tree walk returns the root for bones)
    if (![self ffBoneWorld:node feet:feet out:&bp]) return 0;
    float h = bp.y - feet.y;
    float dx = bp.x - feet.x, dz = bp.z - feet.z;
    float dxz = sqrtf(dx * dx + dz * dz);
    if (dyOut) *dyOut = h;
    // #163: a standing SHOULDER/neck sits at 1.30…1.45 m — inside the
    // old 1.30…2.00 window, so the scanner could latch a shoulder field
    // and pin every aim at one body spot. A real standing head (with the
    // skull base) starts at ~1.48 m; the ceiling moves to 2.05 so a hat
    // node still qualifies but an overhead weapon does not.
    if (h < 1.45f || h > 2.05f) return 0;
    if (dxz > 0.70f) return 0;
    return 1;
}

// called from refreshBones for every entity that has no bone yet
- (void)ffStepHeadResolveFor:(FFPlayer *)p {
    if (sHeadNodeOff) return;
    if (!p || !p.address) return;
    FFVector3 feet = p.worldPos;
    if (!isfinite(feet.x) || fabsf(feet.x) > 2000.f ||
        (feet.x == 0.f && feet.y == 0.f && feet.z == 0.f)) return;
    // Keep two STABLE reference entities (they provide the 2-entity
    // confirmation) plus one rotating slot, and refresh their feet on every
    // call — a walking target must not invalidate the geometry test.
    int idx = -1;
    for (int i = 0; i < sHeadRefN; i++)
        if (sHeadRef[i].addr == p.address) { idx = i; break; }
    if (idx < 0) {
        if (sHeadRefN < 3) idx = sHeadRefN++;
        else               idx = 2;      // rotating slot; slots 0/1 stay fixed
    }
    sHeadRef[idx].addr = p.address;
    sHeadRef[idx].feet = feet;
    if (sHeadRefN < 2) return;
    if (sHeadRef[0].addr == sHeadRef[1].addr) return;
    for (int k = 0; k < 96 && sHeadScanNext <= 0x2900; k++, sHeadScanNext += 8) {
        float dy1 = 0.f, dy2 = 0.f;
        int a = [self ffNodesFoundFor:sHeadScanNext ent:sHeadRef[0].addr
                                 feet:sHeadRef[0].feet dyOut:&dy1];
        if (!a) continue;
        int b = [self ffNodesFoundFor:sHeadScanNext ent:sHeadRef[1].addr
                                 feet:sHeadRef[1].feet dyOut:&dy2];
        if (!b) continue;
        sHeadNodeOff = sHeadScanNext;
        [self log:[NSString stringWithFormat:
            @"headResolve OK: off=0x%llX dyA=%.2f dyB=%.2f (entA=0x%llX entB=0x%llX)",
            (unsigned long long)sHeadNodeOff, dy1, dy2,
            (unsigned long long)sHeadRef[0].addr,
            (unsigned long long)sHeadRef[1].addr]];
        return;
    }
    // progress heartbeat: without it a resolver that silently matches
    // nothing looks identical to a resolver that never ran (log 16:59).
    {
        static CFAbsoluteTime sHeadLogAt = 0;
        CFAbsoluteTime hn = CFAbsoluteTimeGetCurrent();
        if (hn - sHeadLogAt > 6.0) {
            sHeadLogAt = hn;
            [self log:[NSString stringWithFormat:
                @"headResolve: cursor=0x%llX refs=%d latch=0x%llX (no match yet)",
                (unsigned long long)sHeadScanNext, sHeadRefN,
                (unsigned long long)sHeadNodeOff]];
        }
    }
    if (sHeadScanNext > 0x2900) {
        sHeadScanNext = 0x10;   // wrap: retry with fresher references
        static int sWrapN = 0;
        if (++sWrapN <= 3) {
            [self log:[NSString stringWithFormat:
                @"headResolve: full sweep %d found nothing above the feet — pose fallback stays",
                sWrapN]];
        }
    }
}


// ============================================================================
// 2026-12-18 (#161) — CAMERA YAW/PITCH AUTO-RESOLVER.
//
// Evidence (log 16:59–17:01): the quaternion we write to
// Player.m_CurrentAimRotation is CORRECT — `err` converges 12° → 4° → 0.0°
// and the target sits exactly on (368,207) — yet the shot never follows and
// the crosshair still lives wherever the user put it. `wrote=1 stuck=1` on
// every single tick says why: the game recomputes that field from the CAMERA
// at the top of every frame, before the fire path reads it, so an outside
// process can never win that race. `m_CurrentRotateDirection` and the
// CallSetAimRotationCount bump are inert too (0x890 is a counter, not a
// trigger — bumping it does not call SetAimRotation).
//
// The only state the game itself reads and we can write is the camera's
// yaw/pitch. Its offset is not in the dump under a usable name, so it is
// RESOLVED FROM BEHAVIOUR here: find the float that tracks the camera yaw we
// read out of the LIVE view matrix (the matrix the ESP already trusts),
// confirm it on a second, different orientation, then drive it.
static float ffWrapDegF(float d) {
    while (d > 180.f) d -= 360.f;
    while (d < -180.f) d += 360.f;
    return d;
}
static float ffWrapRadF(float r) {
    while (r > 3.14159265f) r -= 6.283185307f;
    while (r < -3.14159265f) r += 6.283185307f;
    return r;
}

static uint64_t sCamRotObj = 0;
static int sCamHuntRetired = 0;          // #184: quat proven → stop sweeping
static uint64_t sCamYawOff = 0, sCamPitchOff = 0;
static int sCamYawMode = 0, sCamPitchMode = 0;     // 0 = degrees, 1 = radians
static int sCamYawSign = 1, sCamPitchSign = 1;
static int sCamRotVer = 0;                          // 1 = resolved + confirmed
static int sCamRotObjIdx = 0;                       // 0 = local player, 1+ = cameras
static uint64_t sCamScanOff = 0x10;
static uint64_t sCamYawCand[16];  static int sCamYawCandMode[16];
static int sCamYawCandN = 0;
static uint64_t sCamPitchCand[16]; static int sCamPitchCandMode[16];
static int sCamPitchCandN = 0;
static float sCamYawRef = 0.f, sCamPitchRef = 0.f;
static int sCamSawRef = 0;
// test-write verification: a candidate is only usable after a probe write
// actually MOVED the camera. Without this, a float that happens to match the
// yaw twice freezes the view at one angle — the exact "aim về 1 vị trí cố
// định" the user reports after #161.
static uint64_t sCamBlack[8];
static int sCamBlackN = 0;
static int sCamTestStage = 0;                 // 1 = probe written, waiting
static CFAbsoluteTime sCamTestAt = 0;
static float sCamTestYaw = 0.f;
static float sCamTestPitch = 0.f;
static float sCamOrigYaw = 0.f, sCamOrigPitch = 0.f;
// #163 — pitch-only continuation state (yaw already latched)
static uint64_t sCamPitchScanOff = 0x10;       // independent pitch cursor
static int sCamPitchSawRef = 0;
static uint64_t sCamPitchProbeOff = 0;         // stage-3 probe target
static int sCamPitchProbeMode = 0;

static BOOL ffIsBlacklisted(uint64_t off) {
    for (int i = 0; i < sCamBlackN; i++) if (sCamBlack[i] == off) return YES;
    return NO;
}
static CFAbsoluteTime sCamLastScan = 0, sCamLogAt = 0;

- (BOOL)camYawPitchYaw:(float *)yaw pitch:(float *)pitch {
    float f[3];
    if (![self viewForward:f]) return NO;
    float l = sqrtf(f[0] * f[0] + f[1] * f[1] + f[2] * f[2]);
    if (!(l > 1e-4f) || !isfinite(l)) return NO;
    float y = f[1] / l;
    if (y > 1.f) y = 1.f;
    if (y < -1.f) y = -1.f;
    if (pitch) *pitch = asinf(y);                       // radians, + = up
    if (yaw)   *yaw   = atan2f(f[0] / l, f[2] / l);     // radians, 0 = +Z
    return YES;
}

- (BOOL)camRotReady { return NO; }   // #194: disabled — see camRotTick
- (uint64_t)camYawOffResolved { return sCamYawOff; }
- (uint64_t)camPitchOffResolved { return sCamPitchOff; }

// the object we are allowed to scan: 0 = local player, 1.. = camera controllers
- (uint64_t)camRotObjFor:(int)idx {
    if (idx <= 0) return _localPlayer;
    FFMemory *mem = [FFMemory shared];
    if (!_camMgr) return 0;
    uint64_t arr = 0;
    if (![mem readU64:_camMgr + 0x40 to:&arr] || arr < 0x100000000ULL) return 0;
    uint64_t data = 0;
    int32_t len = 0;
    uint32_t l32 = 0;
    if (![mem readU32:arr + 0x18 to:&l32]) return 0;
    len = (int)l32;
    if (len <= 0 || len > 16) return 0;
    if (![mem readU64:arr + 0x20 to:&data] || data < 0x100000000ULL) return 0;
    int want = idx - 1;
    if (want >= len) return 0;
    uint64_t obj = 0;
    if (![mem readU64:data + (uint64_t)want * 8 to:&obj]) return 0;
    if (obj < 0x100000000ULL || obj > 0x800000000ULL) return 0;
    return obj;
}

// #184 — the camRot hunt can be RETIRED once the aim quat is proven to be
// the real channel. Evidence (12:45 log): on 10 consecutive aimChk samples
// the camera's own yaw tracked the written yaw to within a degree
// (dView 0.2 … 2.7) and its pitch matched with the opposite sign
// (cam p -16.9 vs wrote +16.8), i.e. the game already derives the view from
// Player.m_CurrentAimRotation. Meanwhile the hunt is still sweeping 1297
// offsets of obj#0 (the LOCAL PLAYER — a known dead end) at 20 sweeps/s and
// logging `confirm keepYaw=0 … rescan` forever: that sweep is the bulk of
// the ~110k reads/s and it keeps writing ±14° probes into a live aim.
- (void)retireCamRotHunt {
    if (sCamHuntRetired) return;
    sCamHuntRetired = 1;
    [self log:@"camRot: hunt retired — the aim quat drives the view "
              @"(no more offset sweeps, no more ±14° probes)"];
}

- (void)camRotTick {
    // ================================================================
    // #194 — DEAD STOP. This hunt wrote float yaw/pitch pairs into
    // Player+0x7F8 and CRASHED THE GAME. Proof from the .ips the user
    // captured at 16:47:52 (incident 5F803E93…):
    //
    //   EXC_BAD_ACCESS  SIGSEGV  KERN_INVALID_ADDRESS at 0xbe0f5c293f24718c
    //   faulting thread: com.apple.main-thread
    //   UnityFramework → QuartzCore CA::DisplayLink::dispatch_items
    //   vmRegionInfo: "0xbe0f5c293f24718c is not in any region"
    //
    // Split that "address" into its two 32-bit halves and it is not an
    // address at all — it is two floats:
    //   0x3f24718c =  0.642358   (+36.8°)
    //   0xbe0f5c29 = -0.140000   ( -8.0°)
    // i.e. exactly a yaw/pitch pair in radians. The game read those 8
    // bytes at Player+0x7F8, treated them as a POINTER and dereferenced
    // it. One second earlier this hunt had "confirmed" that field:
    //
    //   camRot OK(probe): obj=0x140C81000 yawOff=0x7F8 rad sign=-1
    //            — probe moved the view 21.8 deg
    //   aim: camLoop active=1 (off=0x7F8/0x0)
    //
    // The probe was lying: writing garbage into a live pointer also
    // "moves the view" (it breaks the frame). A write-probe cannot tell
    // "I found the yaw field" from "I just corrupted the player object".
    // The aim quat channel (Player+0x1C94) has been proven correct for
    // dozens of builds — this legacy sweep adds nothing but risk, so it
    // is now permanently off, not "retired for this session".
    static int sCamOffLogged = 0;
    if (!sCamOffLogged) {
        sCamOffLogged = 1;
        [self log:@"camRot: DISABLED for good — the 0x7F8 write crashed the "
                  @"game (SIGSEGV on a float pair read as a pointer); the aim "
                  @"quat at Player+0x1C94 is the only rotation channel"];
    }
    return;
    if (sCamHuntRetired) return;
    // #163: yaw-only is NOT the finish line. The old top-level
    // `if (sCamRotVer == 2) return;` froze the resolver the moment a
    // yaw field latched — and when no pitch candidate had been collected
    // (the player looked level while scanning → |pitch| under the
    // collection threshold), the build stayed "yaw-only drive" FOREVER.
    // With no pitch channel the aim could never move the crosshair
    // vertically: it stopped wherever the game's body-lock held it
    // ("aimbot dừng ở thân, không di chuyển tâm đến đầu"). Keep hunting
    // the pitch field after the yaw is verified.
    BOOL yawDone = (sCamRotVer == 2 && sCamYawOff != 0);
    if (yawDone && sCamPitchOff) return;   // both channels resolved — done
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    // #177 — PROBE BACKOFF. Every unverified candidate costs a +14° yaw
    // write to the real camera: when the write channel does not answer in
    // this build (12:02 log: "probe moved the view 0.00 deg — BLACKLISTED"
    // over and over) the resolver keeps firing those writes while the aim
    // is trying to hold the crosshair on a head — the view gets kicked
    // sideways, the aim re-corrects, and it reads as "aimbot stops aiming".
    // Keep hunting, but back off exponentially per blacklist, so a build
    // that cannot verify stops being disturbed.
    static CFAbsoluteTime sCamCooldownAt = 0;
    static int sCamBlackSeen = 0;
    if (sCamBlackN < sCamBlackSeen) sCamBlackSeen = sCamBlackN;   // match reset
    if (sCamBlackN > sCamBlackSeen) {
        sCamBlackSeen = sCamBlackN;
        sCamCooldownAt = now + 20.0 * (double)sCamBlackSeen;      // 20s,40s,…
    }
    if (now < sCamCooldownAt) return;

    // ---- probe result: did our test write actually move the camera? ----
    if (!yawDone && sCamTestStage == 1) {
        if (now - sCamTestAt < 0.09) return;      // give the game a frame or two
        float yawNow = 0.f, pitchNow = 0.f;
        BOOL okNow = [self camYawPitchYaw:&yawNow pitch:&pitchNow];
        float moved = okNow ? fabsf(ffWrapRadF(yawNow - sCamTestYaw)) : 0.f;
        FFMemory *m2 = [FFMemory shared];
        if (moved > 0.07f) {                      // > 4°: this offset drives the view
            // VERIFIED — put the view back where the player left it
            // (the probe wrote +14°; without the restore the camera
            // stayed kicked sideways after calibration).
            if (sCamYawOff)
                [m2 writeFloat:sCamRotObj + sCamYawOff val:sCamOrigYaw];
            // yaw probes fine — now probe PITCH as well, because a wrong
            // pitch is what pins the aim to one height ("không vào đầu").
            if (sCamPitchOff) {
                sCamTestPitch = pitchNow;
                sCamTestAt = now;
                sCamTestStage = 2;
                float probeY = sCamOrigPitch +
                    ((sCamPitchMode == 0) ? 8.0f * (float)sCamPitchSign : 0.14f * (float)sCamPitchSign);
                [m2 writeFloat:sCamRotObj + sCamPitchOff val:probeY];
                [self log:[NSString stringWithFormat:
                    @"camRot: yaw 0x%llX moved %.1f deg — probing pitch 0x%llX",
                    (unsigned long long)sCamYawOff, moved * 57.29578f,
                    (unsigned long long)sCamPitchOff]];
                return;
            }
            sCamRotVer = 2;
            sCamTestStage = 0;
            [self log:[NSString stringWithFormat:
                @"camRot OK(probe): obj=0x%llX yawOff=0x%llX %@ sign=%d pitchOff=0 (none) "
                @"— probe moved the view %.1f deg — pitch hunt continues",
                (unsigned long long)sCamRotObj,
                (unsigned long long)sCamYawOff, sCamYawMode ? @"rad" : @"deg", sCamYawSign,
                moved * 57.29578f]];
        } else {
            // revert immediately, blacklist, and start a fresh sweep
            if (sCamYawOff)
                [m2 writeFloat:sCamRotObj + sCamYawOff val:sCamOrigYaw];
            if (sCamPitchOff)
                [m2 writeFloat:sCamRotObj + sCamPitchOff val:sCamOrigPitch];
            if (sCamBlackN < 8) sCamBlack[sCamBlackN++] = sCamYawOff;
            [self log:[NSString stringWithFormat:
                @"camRot: probe on 0x%llX moved the view %.2f deg — BLACKLISTED, rescan "
                @"(black=%d)", (unsigned long long)sCamYawOff, moved * 57.29578f, sCamBlackN]];
            sCamYawOff = 0; sCamPitchOff = 0;
            sCamRotVer = 0; sCamTestStage = 0;
            sCamScanOff = 0x10;
            sCamYawCandN = 0; sCamPitchCandN = 0; sCamSawRef = 0;
        }
        return;
    }
    if (now - sCamLastScan < 0.05) return;      // throttle: 20 sweeps/s max
    sCamLastScan = now;

    float yawRad = 0.f, pitchRad = 0.f;
    if (![self camYawPitchYaw:&yawRad pitch:&pitchRad]) return;

    uint64_t obj = [self camRotObjFor:sCamRotObjIdx];
    if (!obj) {
        // nothing to scan at this index; give up quietly after the player
        if (sCamRotObjIdx == 0) return;
        sCamRotObjIdx = 0;
        return;
    }
    if (sCamRotObj != obj) {
        sCamRotObj = obj;
        sCamScanOff = 0x10;
        sCamYawCandN = 0;
        sCamPitchCandN = 0;
        sCamSawRef = 0;
        // #163: the pitch hunt follows the object too — a stale
        // reference from the previous object would never confirm.
        sCamPitchScanOff = 0x10;
        sCamPitchSawRef = 0;
    }

    FFMemory *mem = [FFMemory shared];
    float yawDeg = yawRad * 57.29578f;
    float pitchDeg = pitchRad * 57.29578f;

    // ---- pitch probe result (attached to the yaw probe) ---------------
    if (!yawDone && sCamTestStage == 2) {
        if (now - sCamTestAt < 0.09) return;
        float yawNow2 = 0.f, pitchNow2 = 0.f;
        BOOL ok2 = [self camYawPitchYaw:&yawNow2 pitch:&pitchNow2];
        float movedP = ok2 ? fabsf(pitchNow2 - sCamTestPitch) : 0.f;
        FFMemory *m3 = [FFMemory shared];
        // VERIFIED — restore the view (the probe wrote +8°) so calibration
        // never leaves the camera pitched away from the player's aim.
        [m3 writeFloat:sCamRotObj + sCamPitchOff val:sCamOrigPitch];
        if (movedP > 0.045f) {                    // > 2.6°
            sCamRotVer = 2;
            sCamTestStage = 0;
            [self log:[NSString stringWithFormat:
                @"camRot OK(probe): obj=0x%llX yawOff=0x%llX %@ sign=%d "
                @"pitchOff=0x%llX %@ sign=%d — yaw+pitch both move the view",
                (unsigned long long)sCamRotObj,
                (unsigned long long)sCamYawOff, sCamYawMode ? @"rad" : @"deg", sCamYawSign,
                (unsigned long long)sCamPitchOff, sCamPitchMode ? @"rad" : @"deg", sCamPitchSign]];
        } else {
            if (sCamBlackN < 8) sCamBlack[sCamBlackN++] = sCamPitchOff;
            [self log:[NSString stringWithFormat:
                @"camRot: pitch 0x%llX did NOT move the view (%.2f deg) — blacklisted, "
                @"pitch hunt continues", (unsigned long long)sCamPitchOff,
                movedP * 57.29578f]];
            sCamPitchOff = 0;
            sCamRotVer = 2;
            sCamTestStage = 0;
        }
        return;
    }

    // ---- #163 stage 3: PITCH-ONLY probe result (yaw already latched) --
    if (yawDone && sCamTestStage == 3) {
        if (now - sCamTestAt < 0.09) return;
        float pitchNow3 = 0.f;
        BOOL ok3 = [self camYawPitchYaw:NULL pitch:&pitchNow3];
        float moved3 = ok3 ? fabsf(ffWrapRadF(pitchNow3 - sCamTestPitch)) : 0.f;
        FFMemory *m4 = [FFMemory shared];
        [m4 writeFloat:sCamRotObj + sCamPitchProbeOff val:sCamOrigPitch]; // restore view
        if (moved3 > 0.045f) {                    // > 2.6° — the field drives pitch
            sCamPitchOff = sCamPitchProbeOff;
            sCamPitchMode = sCamPitchProbeMode % 2;
            sCamPitchSign = (sCamPitchProbeMode >= 2) ? -1 : 1;
            sCamTestStage = 0;
            [self log:[NSString stringWithFormat:
                @"camRot OK(pitch-only): pitchOff=0x%llX %@ sign=%d — vertical aim channel LIVE "
                @"(moved %.1f deg)",
                (unsigned long long)sCamPitchOff, sCamPitchMode ? @"rad" : @"deg",
                sCamPitchSign, moved3 * 57.29578f]];
        } else {
            if (sCamBlackN < 8) sCamBlack[sCamBlackN++] = sCamPitchProbeOff;
            sCamTestStage = 0;
            sCamPitchCandN = 0;
            sCamPitchSawRef = 0;
            sCamPitchScanOff = 0x10;
            [self log:[NSString stringWithFormat:
                @"camRot: pitch-only probe 0x%llX moved %.2f deg — BLACKLISTED, rescan "
                @"(black=%d)", (unsigned long long)sCamPitchProbeOff,
                moved3 * 57.29578f, sCamBlackN]];
        }
        return;
    }

    // ---- #182 PITCH = NEIGHBOUR OF THE VERIFIED YAW FIELD -------------
    // 12:34 log: the yaw channel finally verified —
    //   camRot: candidate 0x3C0 (rad sign=-1) matched twice — probing
    //   camRot: yaw 0x3C0 moved 4.9 deg — probing pitch 0x5C8
    //   camRot: pitch 0x5C8 did NOT move the view — blacklisted
    //   aim: camLoop active=1 (off=0x3C0/0x0)        ← yaw drives, pitch does not
    // and every camLoop line after that is horizontal-only (dPitch written to
    // offset 0x0). Without a pitch channel the crosshair can NEVER climb to a
    // head — that is the one thing the aim still cannot do.
    //
    // The value-matching pitch hunt needs the player to be looking up or down
    // by >3° to have anything to match, so on a level view it collects junk
    // (cands=16) and never verifies. A camera yaw/pitch pair is almost always
    // two adjacent floats, so probe the yaw field's own neighbourhood with the
    // same ±14° write-and-watch test that verified the yaw.
    if (yawDone && !sCamPitchOff) {
        static const int kNb[] = { 4, -4, 8, -8, 0x10, -0x10 };
        static int sNbIdx = 0;
        static int sNbStage = 0;
        static uint64_t sNbOff = 0;
        static float sNbBase = 0.f;
        static CFAbsoluteTime sNbAt = 0;
        static CFAbsoluteTime sNbLastTry = 0;
        static int sNbRounds = 0;
        static CFAbsoluteTime sNbCoolAt = 0;
        FFMemory *nbMem = [FFMemory shared];
        if (sNbStage == 0) {
            if (now < sNbCoolAt) return;
            if (now - sNbLastTry < 2.0) return;          // one attempt per 2 s
            if (sNbIdx >= (int)(sizeof(kNb) / sizeof(kNb[0]))) {
                sNbIdx = 0;
                // Three full rounds of ±8° probes is enough to disturb the
                // view for a while: if nothing answered, wait 30 s. The yaw
                // channel keeps driving meanwhile.
                if (++sNbRounds >= 3) {
                    sNbRounds = 0;
                    sNbCoolAt = now + 30.0;
                    [self log:@"camRot: no pitch neighbour of the yaw field "
                              @"answered — cooling down 30 s (yaw only)"];
                    return;
                }
            }
            int off = (int)sCamYawOff + kNb[sNbIdx++];
            sNbLastTry = now;
            if (off <= 0 || ffIsBlacklisted(off)) return;
            float cur = 0.f;
            if (![nbMem readFloat:sCamRotObj + off to:&cur]) return;
            if (!isfinite(cur) || fabsf(cur) > 1.70f) return;   // radians only
            float pitchNow = 0.f;
            if (![self camYawPitchYaw:NULL pitch:&pitchNow]) return;
            sNbOff = off;
            sNbBase = cur;
            sCamTestPitch = pitchNow;
            float probeV = cur + ((sCamYawSign > 0) ? 0.14f : -0.14f);
            if (![nbMem writeFloat:sCamRotObj + off val:probeV]) return;
            sNbAt = now;
            sNbStage = 1;
            return;
        }
        if (now - sNbAt < 0.09) return;                  // give the game a frame
        [nbMem writeFloat:sCamRotObj + sNbOff val:sNbBase];          // restore
        float pitchNow2 = 0.f;
        BOOL okNb = [self camYawPitchYaw:NULL pitch:&pitchNow2];
        float movedNb = okNb ? fabsf(ffWrapRadF(pitchNow2 - sCamTestPitch)) : 0.f;
        sNbStage = 0;
        if (movedNb > 0.045f) {                          // > 2.6°: real pitch
            sCamPitchOff = sNbOff;
            sCamPitchMode = 1;                            // radians
            sCamPitchSign = sCamYawSign;
            sCamRotVer = 2;
            [self log:[NSString stringWithFormat:
                @"camRot OK(neighbour): pitch=0x%llX (yaw 0x%llX +0x%llX) moved "
                @"%.1f deg — VERTICAL aim channel LIVE",
                (unsigned long long)sNbOff, (unsigned long long)sCamYawOff,
                (unsigned long long)sNbOff - (unsigned long long)sCamYawOff,
                movedNb * 57.29578f]];
        }
        return;
    }

    // ---- #163 PITCH-ONLY continuation (yaw latched, pitch missing) ----
    if (yawDone) {
        // stay on the object the yaw was found on — the pitch field of
        // the same camera controller is what we are after.
        uint64_t pobj = sCamRotObj;
        if (!pobj || pobj < 0x100000000ULL || pobj > 0x800000000ULL) return;
        // collect pitch candidates with an INDEPENDENT cursor so the
        // finished yaw sweep is never re-run. Wrap on exhaustion: the
        // player's pitch differs on the next pass, so a re-sweep can
        // still produce candidates (a one-shot sweep that found nothing
        // while the view was level would otherwise never retry).
        if (sCamPitchCandN == 0 && sCamPitchScanOff >= 0x2600)
            sCamPitchScanOff = 0x10;
        if (sCamPitchCandN == 0 && sCamPitchScanOff < 0x2600) {
            for (int k = 0; k < 64 && sCamPitchScanOff < 0x2600; k++, sCamPitchScanOff += 4) {
                float v = 0.f;
                if (ffIsBlacklisted(sCamPitchScanOff)) continue;
                if (![mem readFloat:pobj + sCamPitchScanOff to:&v]) continue;
                if (!isfinite(v)) continue;
                if (sCamPitchCandN < 16 && fabsf(v) <= 400.f && fabsf(pitchDeg) > 2.f &&
                    (fabsf(v - pitchDeg) < 3.0f || fabsf(v + pitchDeg) < 3.0f ||
                     fabsf(ffWrapDegF(v - pitchDeg)) < 3.0f ||
                     fabsf(ffWrapDegF(v + pitchDeg)) < 3.0f)) {
                    sCamPitchCand[sCamPitchCandN] = sCamPitchScanOff;
                    sCamPitchCandMode[sCamPitchCandN] =
                        (fabsf(v - pitchDeg) < 3.0f) ? 0 : 2;
                    sCamPitchCandN++;
                } else if (sCamPitchCandN < 16 && fabsf(v) <= 7.f &&
                           fabsf(pitchRad) > 0.035f &&
                           (fabsf(v - pitchRad) < 0.06f ||
                            fabsf(v + pitchRad) < 0.06f)) {
                    sCamPitchCand[sCamPitchCandN] = sCamPitchScanOff;
                    sCamPitchCandMode[sCamPitchCandN] =
                        (fabsf(v - pitchRad) < 0.06f) ? 1 : 3;
                    sCamPitchCandN++;
                }
            }
            if (now - sCamLogAt > 5.0) {
                sCamLogAt = now;
                [self log:[NSString stringWithFormat:
                    @"camRot: pitch-only scan obj=0x%llX off=0x%llX pitch=%.1f cands=%d",
                    (unsigned long long)pobj,
                    (unsigned long long)sCamPitchScanOff, pitchDeg,
                    sCamPitchCandN]];
            }
        }
        if (sCamPitchCandN > 0) {
            // confirm on a DIFFERENT pitch orientation, then probe-write
            if (!sCamPitchSawRef) {
                sCamPitchRef = pitchRad;
                sCamPitchSawRef = 1;
                return;
            }
            float dP = ffWrapRadF(pitchRad - sCamPitchRef);
            if (fabsf(dP) < 0.10f) return;   // < 5.7°: not enough separation
            int keep = 0;
            uint64_t pOff = 0;
            int pMode = 0;
            for (int i = 0; i < sCamPitchCandN; i++) {
                float v = 0.f;
                if (![mem readFloat:pobj + sCamPitchCand[i] to:&v] || !isfinite(v)) continue;
                int mode = sCamPitchCandMode[i] % 2;
                float want = (mode == 0) ? pitchDeg : pitchRad;
                float tol = (mode == 0) ? 4.0f : 0.10f;
                float d1 = (mode == 0) ? ffWrapDegF(v - want) : ffWrapRadF(v - want);
                float d2 = (mode == 0) ? ffWrapDegF(v + want) : ffWrapRadF(v + want);
                if (fabsf(d1) < tol || fabsf(d2) < tol) {
                    keep++;
                    pOff = sCamPitchCand[i];
                    pMode = sCamPitchCandMode[i];
                }
            }
            if (keep == 1 && !ffIsBlacklisted(pOff)) {
                float origP = 0.f;
                [mem readFloat:pobj + pOff to:&origP];
                sCamOrigPitch = origP;
                int pSign = (pMode >= 2) ? -1 : 1;
                float probeP = origP +
                    ((pMode % 2 == 0) ? 8.0f * (float)pSign : 0.14f * (float)pSign);
                if ([mem writeFloat:pobj + pOff val:probeP]) {
                    sCamPitchProbeOff = pOff;
                    sCamPitchProbeMode = pMode;
                    sCamTestPitch = pitchRad;
                    sCamTestAt = now;
                    sCamTestStage = 3;
                    [self log:[NSString stringWithFormat:
                        @"camRot: pitch candidate 0x%llX matched twice — probing %+.0f deg, "
                        @"waiting 90 ms", (unsigned long long)pOff,
                        (pMode % 2 == 0) ? 8.0f : 8.0f]];
                    return;
                }
                if (sCamBlackN < 8) sCamBlack[sCamBlackN++] = pOff;
            }
            // ambiguous → fresh reference and re-collect
            sCamPitchSawRef = 0;
            sCamPitchRef = pitchRad;
            sCamPitchCandN = 0;
            sCamPitchScanOff = 0x10;
        }
        return;
    }

    // ---- pass 1: collect candidate offsets by absolute match ----------
    if (sCamYawCandN == 0 || sCamPitchCandN == 0) {
        for (int k = 0; k < 64 && sCamScanOff < 0x2600; k++, sCamScanOff += 4) {
            float v = 0.f;
            if (ffIsBlacklisted(sCamScanOff)) continue;
            if (![mem readFloat:obj + sCamScanOff to:&v]) continue;
            if (!isfinite(v)) continue;
            if (sCamYawCandN < 16 && fabsf(v) <= 400.f &&
                (fabsf(ffWrapDegF(v - yawDeg)) < 2.0f ||
                 fabsf(ffWrapDegF(v + yawDeg)) < 2.0f)) {
                int sign = (fabsf(ffWrapDegF(v - yawDeg)) < 2.0f) ? 1 : -1;
                if (fabsf(yawDeg) > 5.f) {          // yaw 0 is ambiguous
                    sCamYawCand[sCamYawCandN] = sCamScanOff;
                    sCamYawCandMode[sCamYawCandN] = 0;
                    if (sign < 0) sCamYawCandMode[sCamYawCandN] = 2;   // 2 = deg, negated
                    sCamYawCandN++;
                }
            } else if (sCamYawCandN < 16 && fabsf(v) <= 7.f &&
                       (fabsf(ffWrapRadF(v - yawRad)) < 0.06f ||
                        fabsf(ffWrapRadF(v + yawRad)) < 0.06f)) {
                int sign = (fabsf(ffWrapRadF(v - yawRad)) < 0.06f) ? 1 : -1;
                if (fabsf(yawRad) > 0.09f) {
                    sCamYawCand[sCamYawCandN] = sCamScanOff;
                    sCamYawCandMode[sCamYawCandN] = (sign > 0) ? 1 : 3; // 1 = rad, 3 = rad negated
                    sCamYawCandN++;
                }
            }
            if (sCamPitchCandN < 16 && fabsf(v) <= 400.f && fabsf(pitchDeg) > 2.f &&
                (fabsf(v - pitchDeg) < 3.0f || fabsf(v + pitchDeg) < 3.0f ||
                 fabsf(ffWrapDegF(v - pitchDeg)) < 3.0f ||
                 fabsf(ffWrapDegF(v + pitchDeg)) < 3.0f)) {
                sCamPitchCand[sCamPitchCandN] = sCamScanOff;
                sCamPitchCandMode[sCamPitchCandN] = (fabsf(v - pitchDeg) < 3.0f) ? 0 : 2;
                sCamPitchCandN++;
            } else if (sCamPitchCandN < 16 && fabsf(v) <= 7.f && fabsf(pitchRad) > 0.035f &&
                       (fabsf(v - pitchRad) < 0.06f || fabsf(v + pitchRad) < 0.06f)) {
                sCamPitchCand[sCamPitchCandN] = sCamScanOff;
                sCamPitchCandMode[sCamPitchCandN] = (fabsf(v - pitchRad) < 0.06f) ? 1 : 3;
                sCamPitchCandN++;
            }
        }
        if (sCamScanOff >= 0x2600) {
            // full sweep of this object done — move on to the next one
            sCamRotObjIdx++;
            sCamScanOff = 0x10;
            sCamYawCandN = 0;
            sCamPitchCandN = 0;
            sCamSawRef = 0;
            sCamRotObj = 0;
            if (sCamRotObjIdx > 3) sCamRotObjIdx = 0;
        }
        if (now - sCamLogAt > 5.0) {
            sCamLogAt = now;
            [self log:[NSString stringWithFormat:
                @"camRot: scanning obj#%d=0x%llX off=0x%llX yaw=%.1f pitch=%.1f cands=%d/%d",
                sCamRotObjIdx, (unsigned long long)obj,
                (unsigned long long)sCamScanOff, yawDeg, pitchDeg,
                sCamYawCandN, sCamPitchCandN]];
        }
    }

    // ---- pass 2: confirm the candidates on a DIFFERENT orientation ----
    if (sCamYawCandN > 0) {
        if (!sCamSawRef) {
            sCamYawRef = yawRad;
            sCamPitchRef = pitchRad;
            sCamSawRef = 1;
            return;
        }
        float dYaw = ffWrapRadF(yawRad - sCamYawRef);
        if (fabsf(dYaw) < 0.14f) return;    // < 8°: not enough separation yet
        int keepYaw = 0, keepPitch = 0;
        uint64_t yawOff = 0, pitchOff = 0;
        int yawMode = 0, pitchMode = 0;
        for (int i = 0; i < sCamYawCandN; i++) {
            float v = 0.f;
            if (![mem readFloat:obj + sCamYawCand[i] to:&v] || !isfinite(v)) continue;
            int mode = sCamYawCandMode[i] % 2;
            float got = (mode == 0) ? v * 57.29578f : v;
            float want = (mode == 0) ? yawDeg : yawRad;
            float tol = (mode == 0) ? 3.0f : 0.09f;
            float d1 = (mode == 0) ? ffWrapDegF(got - want) : ffWrapRadF(got - want);
            float d2 = (mode == 0) ? ffWrapDegF(got + want) : ffWrapRadF(got + want);
            if (fabsf(d1) < tol || fabsf(d2) < tol) {
                keepYaw++;
                yawOff = sCamYawCand[i];
                yawMode = sCamYawCandMode[i];
            }
        }
        for (int i = 0; i < sCamPitchCandN; i++) {
            float v = 0.f;
            if (![mem readFloat:obj + sCamPitchCand[i] to:&v] || !isfinite(v)) continue;
            int mode = sCamPitchCandMode[i] % 2;
            float got = (mode == 0) ? v : v;
            float want = (mode == 0) ? pitchDeg : pitchRad;
            float tol = (mode == 0) ? 4.0f : 0.10f;
            if (fabsf(got - want) < tol || fabsf(got + want) < tol) {
                keepPitch++;
                pitchOff = sCamPitchCand[i];
                pitchMode = sCamPitchCandMode[i];
            }
        }
        if (keepYaw == 1 && keepPitch <= 1 && !ffIsBlacklisted(yawOff)) {
            sCamYawOff = yawOff;
            sCamPitchOff = (keepPitch == 1) ? pitchOff : 0;
            sCamYawMode = yawMode % 2;
            sCamPitchMode = pitchMode % 2;
            sCamYawSign = (yawMode >= 2) ? -1 : 1;
            sCamPitchSign = (pitchMode >= 2) ? -1 : 1;
            // ---- probe: write yaw+14° and see whether the view follows ----
            float origYaw = 0.f, origPitch = 0.f;
            [mem readFloat:obj + sCamYawOff to:&origYaw];
            if (sCamPitchOff) [mem readFloat:obj + sCamPitchOff to:&origPitch];
            sCamOrigYaw = origYaw;
            sCamOrigPitch = origPitch;
            float probe = origYaw +
                ((sCamYawMode == 0) ? 14.0f * (float)sCamYawSign : 0.245f * (float)sCamYawSign);
            if (![mem writeFloat:obj + sCamYawOff val:probe]) {
                if (sCamBlackN < 8) sCamBlack[sCamBlackN++] = sCamYawOff;
                sCamYawOff = 0; sCamPitchOff = 0;
                sCamScanOff = 0x10; sCamYawCandN = 0; sCamPitchCandN = 0; sCamSawRef = 0;
                return;
            }
            sCamTestYaw = yawRad;
            sCamTestAt = now;
            sCamTestStage = 1;
            [self log:[NSString stringWithFormat:
                @"camRot: candidate 0x%llX (%@ sign=%d, pitch 0x%llX) matched twice — "
                @"probing yaw%+.0f deg, waiting 90 ms",
                (unsigned long long)sCamYawOff, sCamYawMode ? @"rad" : @"deg", sCamYawSign,
                (unsigned long long)sCamPitchOff,
                (sCamYawMode == 0) ? 14.0f : 14.0f]];
            return;
        } else {
            // ambiguous → restart the sweep with the fresher reference
            sCamSawRef = 0;
            sCamYawRef = yawRad;
            sCamPitchRef = pitchRad;
            if (now - sCamLogAt > 5.0) {
                sCamLogAt = now;
                [self log:[NSString stringWithFormat:
                    @"camRot: confirm keepYaw=%d keepPitch=%d (need exactly 1 yaw) — rescan",
                    keepYaw, keepPitch]];
            }
            sCamYawCandN = 0;
            sCamPitchCandN = 0;
            sCamScanOff = 0x10;
        }
    }
}

// drive the camera (radians in; mode/sign handled here). This is the channel
// the game itself reads when it builds the shot, so the shot follows.
- (BOOL)camRotDriveYaw:(float)yawRad pitch:(float)pitchRad {
    // #194 — NEVER WRITE. This is the call that put floats over the
    // pointer at Player+0x7F8 and killed the process (see camRotTick).
    // The aim quat write (Player+0x1C94) is the only rotation channel
    // the cheat is allowed to touch from now on.
    return NO;
    if (!sCamRotVer || !sCamRotObj) return NO;
    FFMemory *mem = [FFMemory shared];
    BOOL any = NO;
    if (sCamYawOff) {
        float v = (sCamYawMode == 0) ? (yawRad * 57.29578f) : yawRad;
        if ([mem writeFloat:sCamRotObj + sCamYawOff val:v * (float)sCamYawSign]) any = YES;
    }
    if (sCamPitchOff) {
        float v = (sCamPitchMode == 0) ? (pitchRad * 57.29578f) : pitchRad;
        if ([mem writeFloat:sCamRotObj + sCamPitchOff val:v * (float)sCamPitchSign]) any = YES;
    }
    return any;
}

- (BOOL)boneNodeFor:(uint64_t)player
               name:(NSString * (^)(NSString *key))match
                out:(uint64_t *)outNode {
    if (outNode) *outNode = 0;
    if (!player || !match) return NO;
    FFMemory *mem = [FFMemory shared];
    uint64_t dict = [self ffBoneDictAddr:player];
    if (!dict) return NO;
    int32_t count = 0;
    if (![mem read:dict + OFF_DICT_COUNT to:&count size:4] || count <= 0 || count > 512)
        return NO;
    // Same correction as ffScanBoneDict: entries array, not the
    // KeyCollection/ValueCollection wrappers.
    uint64_t entries = 0;
    if (![mem read:dict + OFF_DICT_ENTRIES to:&entries size:8]) return NO;
    if (entries < 0x100000000ULL || entries > 0x800000000ULL) return NO;
    int32_t alen = 0;
    if (![mem read:entries + OFF_ARRAY_LENGTH to:&alen size:4]) return NO;
    if (alen <= 0 || alen > 512) alen = count;
    if (alen > 512) alen = 512;
    for (int i = 0; i < alen; i++) {
        uint64_t k = 0, v = 0;
        uint64_t e = entries + OFF_ARRAY_DATA +
                     (uint64_t)i * OFF_DICT_ENTRY_STRIDE;
        if (![mem read:e + OFF_DICT_ENTRY_KEY to:&k size:8]) continue;
        if (![mem read:e + OFF_DICT_ENTRY_VALUE to:&v size:8]) continue;
        if (k < 0x100000000ULL || k > 0x800000000ULL) continue;
        if (v < 0x100000000ULL || v > 0x800000000ULL) continue;
        NSString *s = [mem readIL2CPPString:k];
        if (!s.length) continue;
        NSString *r = match(s);
        if (r) { if (outNode) *outNode = v; return YES; }
    }
    return NO;
}

- (int)poseFor:(uint64_t)player {
    if (!player) return -1;
    FFMemory *mem = [FFMemory shared];
    int32_t v = -1;
    _poseReadTotal++;
    // 1) the direct field — non-zero means it really is a stance
    if ([mem read:player + OFF_PLAYER_POSE to:&v size:4] &&
        FFBonePoseValid(v) && v != 0) {
        _poseReadOK++;
        return (int)v;
    }
    // 2) 2026-12-18: THE answer. PlayerNetwork.DHPGHCHDMGA@0x2A58 reads 0
    // for every remote avatar (the user's logs: pose=0 even for a corpse),
    // because the posture the game RENDERS comes from the replication
    // shadow state: PlayerNetwork.m_ShadowState@0x2908 → FNIOKOCMLBN, pose
    // at +0x80, movement state at +0x7C (both dump-verified). This is what
    // makes the aim height follow crouch / crawl / sit / knockdown.
    uint64_t sh = 0;
    if ([mem read:player + OFF_PLAYER_SHADOW_STATE to:&sh size:8] &&
        sh > 0x100000000ULL && sh < 0x800000000ULL) {
        int32_t s = -1;
        if ([mem read:sh + OFF_SHADOW_POSE to:&s size:4] && FFBonePoseValid(s)) {
            _poseReadOK++;
            return (int)s;
        }
    }
    // 3) a valid 0 from the direct field is still a legal answer (standing)
    if (FFBonePoseValid(v)) { _poseReadOK++; return (int)v; }
    return -1;
}

- (void)refreshBones:(FFPlayer *)p {
    if (!p || !p.address) return;
    FFMemory *mem = [FFMemory shared];

    // ---- fast path: a node resolved for this entity within 30 s and
    // still walking to a plausible world position is authoritative.
    {
        FFBoneSlot *slot = FFBoneSlotFor(p.address, NO);
        if (slot && slot->head &&
            CFAbsoluteTimeGetCurrent() - slot->at < 30.0) {
            p.pose = [self poseFor:p.address];
            p.stanceDown = (p.pose >= 0) ? (FFBonePoseIsDown(p.pose) ? YES : NO)
                                         : p.knocked;
            p.headNode = slot->head;
            p.chestNode = slot->chest;
            // bones is a struct-typed property → the getter returns an
            // rvalue; write through a local copy (this file failed to
            // compile on `p.bones.ok[i] = …`, "expression is not
            // assignable", errors 3041/3042/3096-3098).
            FFBoneCache bc = p.bones;
            bc.ok[0] = 1;
            bc.ok[1] = slot->chest ? 1 : 0;
            p.bones = bc;
            return;
        }
    }

    // 1) stance first — it drives the fallback heights and the ESP colour
    p.pose = [self poseFor:p.address];
    p.stanceDown = (p.pose >= 0) ? (FFBonePoseIsDown(p.pose) ? YES : NO) : p.knocked;

    // 2) the bone dictionary (authoritative)
    uint64_t dict = 0, head = 0, chest = 0, neck = 0;
    BOOL haveDict = NO;
    dict = [self ffBoneDictAddr:p.address];          // latched offset (see ffSkeletonScan)
    if (dict) haveDict = YES;

    if (haveDict) {
        NSMutableArray<NSString *> *keys = nil;
        if (_boneKeysLoggedFor != p.address) keys = [NSMutableArray array];
        [self ffScanBoneDict:dict head:&head chest:&chest neck:&neck keys:keys];
        if (keys.count) {
            _boneKeysLoggedFor = p.address;
            NSString *joined = [keys componentsJoinedByString:@","];
            if (joined.length > 400) joined = [joined substringToIndex:400];
            [self log:[NSString stringWithFormat:
                @"bones: dict@0x%llX count=%lu keys=[%@] head=0x%llX chest=0x%llX neck=0x%llX",
                (unsigned long long)dict, (unsigned long)keys.count, joined,
                (unsigned long long)head, (unsigned long long)chest,
                (unsigned long long)neck]];
        }
    }

    // 2b) prop-manager fallback: AvatarPropManager.m_ParentHead is the
    // very node the game hangs hats/masks on.
    if (!head) {
        uint64_t apm = 0;
        if ([mem read:p.address + OFF_PLAYER_AVATARPROP to:&apm size:8] &&
            apm > 0x100000000ULL && apm < 0x800000000ULL) {
            uint64_t node = 0;
            if ([mem read:apm + OFF_APM_PARENT_HEAD to:&node size:8] &&
                node > 0x100000000ULL && node < 0x800000000ULL)
                head = node;
        }
    }
    // 2c) #164 — Player's OWN GetTransformNode helper (dump-verified):
    // Player.EODMMLFFFEK : JOACEPLLDFP @0x16B8, its Dictionary<string,
    // Player.ADMNGLOGIDL> @+0x10. The game fills it through
    // GetTransformNode(name) while resolving hit/prop bones, so REMOTE
    // avatars carry "Head"/"Chest" entries here even though Entity+0x48,
    // UMAData@0xB8 and AvatarPropManager+0xB0 are all NULL in 1.135.2
    // (every device log: dict=0, uma=0x0, node=0x0). Values are
    // ADMNGLOGIDL — Transform @0x10, the same layout ffScanBoneDict
    // already understands.
    if (!head) {
        uint64_t helper = 0, dict2 = 0;
        if ([mem read:p.address + OFF_PLAYER_BONE_HELPER to:&helper size:8] &&
            helper > 0x100000000ULL && helper < 0x800000000ULL &&
            [mem read:helper + OFF_BONE_HELPER_DICT to:&dict2 size:8] &&
            dict2 > 0x100000000ULL && dict2 < 0x800000000ULL) {
            NSMutableArray<NSString *> *keys2 = nil;
            if (_boneKeysLoggedFor != p.address) keys2 = [NSMutableArray array];
            // ffScanBoneDict zeroes its outputs first — keep anything the
            // earlier Entity-dict pass already found if this one is empty.
            uint64_t chestSave = chest, neckSave = neck;
            [self ffScanBoneDict:dict2 head:&head chest:&chest neck:&neck keys:keys2];
            if (!head) { chest = chestSave; neck = neckSave; }
            if (keys2.count) {
                _boneKeysLoggedFor = p.address;
                // #173: global 30 s gate — the per-entity guard alone still
                // fired once per entity on every refresh cycle (log spam).
                static CFAbsoluteTime sNkAt = 0;
                CFAbsoluteTime tNk = CFAbsoluteTimeGetCurrent();
                if (FFDiagVerbose() && tNk - sNkAt > 60.0) {   // #273 — nodeDict dump
                    sNkAt = tNk;
                    NSString *joined2 = [keys2 componentsJoinedByString:@","];
                    if (joined2.length > 400) joined2 = [joined2 substringToIndex:400];
                    [self log:[NSString stringWithFormat:
                        @"bones: nodeDict via Player+0x16B8 dict=0x%llX count=%lu keys=[%@] "
                        @"head=0x%llX chest=0x%llX neck=0x%llX",
                        (unsigned long long)dict2, (unsigned long)keys2.count, joined2,
                        (unsigned long long)head, (unsigned long long)chest,
                        (unsigned long long)neck]];
                    // #183 — the LOCAL head node, whose ground truth we
                    // know exactly (it must sit ≈1.6 m above p.worldPos).
                    // #186 — repeat with the 30 s nodeDict line. A one-shot
                    // dump was already spent before the 12:56 paste began,
                    // so it never reached the log.
                    if (head)
                        [self ffNodeDump:head tag:@"local-head" feet:p.worldPos];
                    // #189 — the one-hop graph hunt, same 60 s cadence.
                    [self ffGraphHunt:p.address feet:p.worldPos
                                  tag:@"local"];
                }
            }
        }
    }
    p.headNode = head;
    p.chestNode = chest ? chest : neck;
    {
        FFBoneSlot *slot = FFBoneSlotFor(p.address, YES);
        if (slot) {
            slot->head = head;
            slot->chest = p.chestNode;
            slot->at = CFAbsoluteTimeGetCurrent();
        }
    }
    {
        FFBoneCache bc = p.bones;
        bc.ok[0] = head ? 1 : 0;
        bc.ok[1] = chest ? 1 : 0;
        bc.ok[2] = neck ? 1 : 0;
        p.bones = bc;
    }
    if (!head) {
        // one-shot: find the rig for real instead of guessing again
        [self ffSkeletonScan:p.address];
        // and keep advancing the geometric head-node resolver
        [self ffStepHeadResolveFor:p];
        _boneDictMisses++;
        // 2026-12-18: this fired on every refresh (hundreds of lines per
        // second, burying every other diagnostic). One line / 10 s.
        // #228: dropped the `_boneDictMisses == 1` fast-path — with
        // entities interleaving (one finds its head, the next misses)
        // the counter reset to 1 constantly and defeated the 10 s gate
        // (build-227 printed this line every second). Strict 10 s now.
        static CFAbsoluteTime sMissLogAt = 0;
        CFAbsoluteTime tMiss = CFAbsoluteTimeGetCurrent();
        if (tMiss - sMissLogAt > 10.0) {
            sMissLogAt = tMiss;
            [self log:[NSString stringWithFormat:
                @"bones: no head node @0x%llX (dict=%d) — using pose fallback %.2fm (poses ok %d/%d)",
                (unsigned long long)p.address, haveDict ? 1 : 0,
                FFBoneHeadHeightForPose(p.pose), _poseReadOK, _poseReadTotal]];
        }
    } else {
        _boneDictMisses = 0;
    }
}

// 2026-12-18 — bone source #3: the UMA skeleton (name-keyed).
//
// The user's log after build #156 proves the first two sources are dead in
// this build: every entity reports "dict=0" (Entity+0x48 is NULL) and the
// Player ITransformNode slots at +0x2580 either are NULL as well or never
// point at a live Transform (no "head from Player nodes" line was ever
// printed). What a live avatar DOES always carry is its UMA rig:
//
//   Player+0xB8  UMAData  →  +0x138 UMASkeleton
//   UMASkeleton+0x28  Dictionary<int, BoneData>
//   Entry<int,BoneData>: hash 0x00, next 0x04, key 0x08, value 0x10 (stride 0x18)
//   BoneData+0x10  Transform   (boneTransform — world-usable)
//   BoneData+0x18  UMATransform
//   UMATransform+0x38  string name    ← "Head" / "Bip01 Head" / "Neck" …
//
// That is a real name-keyed bone map, so head/neck/chest can be matched by
// name (same matchers the dictionary path uses) and the aim finally has a
// genuine head point for standing, crouching, crawling, sitting and
// knocked-down poses. Transform pointers are cached per entity (the rig is
// rebuilt on respawn), positions are read live on every call.
- (BOOL)ffUMABonesFor:(FFPlayer *)p
                 head:(FFVector3 *)outHead
                chest:(FFVector3 *)outChest
                 neck:(FFVector3 *)outNeck {
    if (!p || !p.address) return NO;
    typedef struct { uint64_t ent; CFAbsoluteTime at; uint64_t h, c, n; int ok; } FFUMAHit;
    static FFUMAHit sU[64];
    static int sUn = 0;
    CFAbsoluteTime tNow = CFAbsoluteTimeGetCurrent();
    FFUMAHit *hit = NULL;
    for (int i = 0; i < sUn; i++) if (sU[i].ent == p.address) { hit = &sU[i]; break; }
    if (!hit) {
        if (sUn < 64) hit = &sU[sUn++];
        else hit = &sU[(int)(p.address & 63)];
        hit->ent = p.address; hit->at = 0; hit->ok = 0;
        hit->h = hit->c = hit->n = 0;
    }
    // rescan when the rig is unknown (retry 2 s) or old (10 s)
    BOOL needScan = (hit->at == 0) ||
                    (hit->ok == 0 && tNow - hit->at > 2.0) ||
                    (tNow - hit->at > 10.0);
    if (needScan) {
        hit->at = tNow;
        hit->ok = 0; hit->h = hit->c = hit->n = 0;
        FFMemory *mem = [FFMemory shared];
        uint64_t uma = 0, skel = 0, dict = 0;
        BOOL chainOK =
            [mem read:p.address + sUmaSkelOff to:&uma size:8] &&
            uma > 0x100000000ULL && uma < 0x800000000ULL &&
            [mem read:uma + OFF_UMADATA_SKELETON to:&skel size:8] &&
            skel > 0x100000000ULL && skel < 0x800000000ULL &&
            [mem read:skel + OFF_UMASKELETON_LOOKUP to:&dict size:8] &&
            dict > 0x100000000ULL && dict < 0x800000000ULL;
        int32_t cnt = 0, alen = 0;
        uint64_t entries = 0;
        if (chainOK) {
            [mem read:dict + OFF_DICT_COUNT to:&cnt size:4];
            if (!([mem read:dict + OFF_DICT_ENTRIES to:&entries size:8] &&
                  entries > 0x100000000ULL && entries < 0x800000000ULL &&
                  [mem read:entries + OFF_ARRAY_LENGTH to:&alen size:4] &&
                  cnt > 0 && cnt <= 512 && alen > 0 && alen <= 512))
                chainOK = NO;
        }
        if (chainOK) {
            NSMutableArray<NSString *> *names = nil;
            if (_boneKeysLoggedFor != p.address) names = [NSMutableArray array];
            int found = 0;
            for (int i = 0; i < alen; i++) {
                uint64_t e = entries + OFF_ARRAY_DATA +
                             (uint64_t)i * OFF_DICT_ENTRY_STRIDE;
                uint64_t bd = 0;
                if (![mem read:e + OFF_DICT_ENTRY_VALUE to:&bd size:8]) continue;
                if (bd < 0x100000000ULL || bd > 0x800000000ULL) continue;
                uint64_t ut = 0, tr = 0;
                if (![mem read:bd + OFF_BONEDATA_UMATRANSFORM to:&ut size:8]) continue;
                if (![mem read:bd + OFF_BONEDATA_TRANSFORM to:&tr size:8]) continue;
                if (tr < 0x100000000ULL || tr > 0x800000000ULL) continue;
                NSString *nm = nil;
                if (ut > 0x100000000ULL && ut < 0x800000000ULL) {
                    uint64_t sp = 0;
                    if ([mem read:ut + OFF_UMATRANSFORM_NAME to:&sp size:8] &&
                        sp > 0x100000000ULL && sp < 0x800000000ULL)
                        nm = [mem readIL2CPPString:sp];
                }
                if (nm.length == 0 || nm.length > 64) continue;
                if (names && names.count < 32) [names addObject:nm];
                const char *cs = nm.UTF8String;
                if (!cs) continue;
                if (hit->h == 0 && FFBoneNameIsHead(cs))            { hit->h = tr; found++; }
                else if (hit->c == 0 && FFBoneNameIsChest(cs))      { hit->c = tr; found++; }
                else if (hit->n == 0 && FFBoneNameIsNeck(cs))       { hit->n = tr; found++; }
            }
            hit->ok = (hit->h != 0) ? 1 : 0;
            if (names.count) {
                _boneKeysLoggedFor = p.address;
                NSString *joined = [names componentsJoinedByString:@","];
                if (joined.length > 420) joined = [joined substringToIndex:420];
                [self log:[NSString stringWithFormat:
                    @"bones: UMA rig @0x%llX n=%d head=0x%llX chest=0x%llX neck=0x%llX names=[%@]",
                    (unsigned long long)p.address, (int)alen,
                    (unsigned long long)hit->h, (unsigned long long)hit->c,
                    (unsigned long long)hit->n, joined]];
            }
        } else {
            // #191: this build's UMA rig is a static bind pose and the
            // head no longer comes from it, so the line is only useful as
            // a once-a-minute note instead of a 6×/min scare.
            static CFAbsoluteTime sUMAMissAt = 0;
            if (tNow - sUMAMissAt > 60.0) {
                sUMAMissAt = tNow;
                [self log:[NSString stringWithFormat:
                    @"bones: UMA rig static (uma=0x%llX skel=0x%llX dict=0x%llX) @0x%llX — head comes from Player+0x710 (+0x104)",
                    (unsigned long long)uma, (unsigned long long)skel,
                    (unsigned long long)dict, (unsigned long long)p.address]];
            }
        }
    }
    if (!hit->ok) return NO;

    FFVector3 wp = p.worldPos;
    BOOL got = NO;
    if (hit->h) {
        FFVector3 bp;
        if ([self posExtFull:hit->h pos:&bp rot:NULL]) {
            float dy = bp.y - wp.y;
            // #163: name-keyed head, but the sanity window still had to
            // tighten — −0.80…2.80 m / 1.80 m column also swallowed a
            // stale transform from a previous avatar ("aim 1 chỗ cố
            // định"). #170: min 0.30→1.05 — skeleton results land at
            // feet+0.32 and must never become a "head".
            if (dy > 1.05f && dy < 2.15f &&
                fabsf(bp.x - wp.x) < 1.30f && fabsf(bp.z - wp.z) < 1.30f) {
                bp.y += 0.10f;              // skull base → hit centre
                if (outHead) *outHead = bp;
                got = YES;
            }
        }
    }
    if (!got) return NO;
    if (outChest) {
        FFVector3 cp;
        if (hit->c && [self posExtFull:hit->c pos:&cp rot:NULL] &&
            (cp.y - wp.y) > 0.15f && (cp.y - wp.y) < 1.80f &&
            fabsf(cp.x - wp.x) < 1.30f && fabsf(cp.z - wp.z) < 1.30f) {
            *outChest = cp;
        } else {
            float hh = (outHead ? outHead->y : wp.y) - wp.y;
            *outChest = (FFVector3){wp.x, wp.y + hh * 0.72f, wp.z};
        }
    }
    if (outNeck) {
        FFVector3 np;
        if (hit->n && [self posExtFull:hit->n pos:&np rot:NULL] &&
            (np.y - wp.y) > 0.30f && (np.y - wp.y) < 1.95f &&
            fabsf(np.x - wp.x) < 1.30f && fabsf(np.z - wp.z) < 1.30f) *outNeck = np;
    }
    return YES;
}

// 2026-12-18 — bone fallback #2 (the one that actually exists in 1.135.2).
// Entity+0x48 (m_cachedTransformNodeDic) is NULL for every remote avatar
// in the user's matches (log: "bones: no head node @0x14C0DDE60 (dict=0)"
// on 3-4 fixed addresses, every frame), so the name-keyed dictionary path
// can never fire. Player however keeps 11 ITransformNode pointers of its
// own at +0x2580..+0x25C0 (dump COW.GamePlay.Player). Taking the HIGHEST
// node that sits inside the body envelope gives the head for standing,
// crouching, sitting and knocked-down alike — the pose table is not
// involved, which is what the user needs ("địch nằm/ngồi aim vẫn 1 chỗ").
- (BOOL)ffHeadFromPlayerNodes:(FFPlayer *)p
                      outHead:(FFVector3 *)outHead
                     outChest:(FFVector3 *)outChest
                       slots:(int *)slotsOut {
    if (slotsOut) *slotsOut = 0;
    if (!p || !p.address) return NO;
    // 20 Hz per-entity cache: refreshBones/refreshHeadFor run for every
    // candidate on every frame, and 11 node + 11 transform walks × 16
    // players × 60 Hz would burn the reader. A stance change takes ~0.3 s,
    // so 50 ms is invisible while the read cost drops 3×.
    typedef struct { uint64_t ent; CFAbsoluteTime at; FFVector3 h, c; int ok, slots; } FFNodeHit;
    static FFNodeHit sNH[64];
    static int sNHn = 0;
    CFAbsoluteTime tNow = CFAbsoluteTimeGetCurrent();
    for (int i = 0; i < sNHn; i++) {
        if (sNH[i].ent == p.address && tNow - sNH[i].at < 0.05) {
            if (!sNH[i].ok) return NO;
            if (outHead)  *outHead  = sNH[i].h;
            if (outChest) *outChest = sNH[i].c;
            if (slotsOut) *slotsOut = sNH[i].slots;
            return YES;
        }
    }
    FFMemory *mem = [FFMemory shared];
    FFVector3 wp = p.worldPos;
    FFVector3 best = {0, 0, 0}, second = {0, 0, 0};
    float bestY = -1e9f, secondY = -1e9f;
    int good = 0, nonNull = 0;
    // #163: collect every node inside the body COLUMN first, then run a
    // TWO-PASS height envelope over them. The old single envelope
    // (−0.70…2.60 m) accepted shoulders, hips AND knees as "head"
    // candidates whenever the real head node was missing — the resolver
    // then locked onto one body spot per enemy and never moved
    // ("aimbot cứ aim về một chỗ cố định với mỗi ng địch", "aim dừng ở
    // thân"). Pass 1 = standing-height nodes only [1.25, 2.15]; pass 2
    // runs only when pass 1 is empty (the target is crouching / down)
    // and accepts [0.35, 1.45] so a prone or kneeling head is still
    // found — never a standing knee, never a hat/weapon node above the
    // skull. The 1.30 m horizontal column rejects sideways weapon tips
    // in both passes.
    // #164: TWO node groups — the legacy 0x2580 slots AND the dump-found
    // named group 0x718..0x7B0 (FFEX's Head/Chest/Body/Neck run; see
    // FFOffsets.h). A slot may hold a TransformNode (→ ffNodeWorld reads
    // Transform @0x10) or a raw Unity Transform (0x780 leg/root → try
    // posExtFull on the pointer itself); both are attempted.
    FFVector3 cand[32];
    float candDy[32];
    int candN = 0;
    static const uint64_t kNodeGroupBases[2] = { OFF_PLAYER_BONE_NODE0,
                                                 OFF_PLAYER_NODE_GROUP0 };
    static const int kNodeGroupCounts[2] = { OFF_PLAYER_BONE_NODE_COUNT,
                                             OFF_PLAYER_NODE_GROUP_COUNT };
    for (int g = 0; g < 2; g++) {
        for (int i = 0; i < kNodeGroupCounts[g]; i++) {
            uint64_t node = 0;
            if (![mem read:p.address + kNodeGroupBases[g] + (uint64_t)i * 8
                        to:&node size:8]) continue;
            if (node < 0x100000000ULL || node > 0x800000000ULL) continue;
            nonNull++;
            FFVector3 bp;
            // #166: bone conversion only — ffNodeWorld/posExtFull returns
            // the avatar root for every bone (log #165), which never
            // satisfies the height envelope below.
            if (![self ffBoneWorld:node feet:wp out:&bp]) continue;
            float dy = bp.y - wp.y;
            if (fabsf(bp.x - wp.x) > 1.30f || fabsf(bp.z - wp.z) > 1.30f) continue;
            if (candN < 32) {
                cand[candN] = bp;
                candDy[candN] = dy;
                candN++;
            }
        }
    }
    // pass 1: standing-height window
    for (int c = 0; c < candN; c++) {
        float dy = candDy[c];
        if (dy < 1.25f || dy > 2.15f) continue;
        good++;
        if (cand[c].y > bestY) { secondY = bestY; second = best; bestY = cand[c].y; best = cand[c]; }
        else if (cand[c].y > secondY) { secondY = cand[c].y; second = cand[c]; }
    }
    // pass 2: crouch / knocked-down window (only when pass 1 found none)
    if (good == 0) {
        for (int c = 0; c < candN; c++) {
            float dy = candDy[c];
            if (dy < 0.35f || dy > 1.45f) continue;
            good++;
            if (cand[c].y > bestY) { secondY = bestY; second = best; bestY = cand[c].y; best = cand[c]; }
            else if (cand[c].y > secondY) { secondY = cand[c].y; second = cand[c]; }
        }
    }
    if (slotsOut) *slotsOut = nonNull;
    BOOL ok = (good >= 2 && (bestY - wp.y) >= 0.25f);   // something above the knees
    FFVector3 head = best, chest = wp;
    if (ok) {
        head.y += 0.10f;                      // skull base → hit centre
        // chest = 72 % of the measured head height above the feet: this
        // follows a crouch/prone body without needing a second bone. A
        // second node wins only when it is genuinely between the two.
        float hh = bestY - wp.y;
        chest.y = wp.y + hh * 0.72f;
        if (secondY - wp.y > 0.20f && (bestY - secondY) < 0.60f &&
            fabsf(second.x - wp.x) < 1.30f && fabsf(second.z - wp.z) < 1.30f)
            chest = second;
    }
    {   // cache store (misses included — a NULL slot set is worth caching)
        int idx = -1;
        for (int i = 0; i < sNHn; i++) if (sNH[i].ent == p.address) { idx = i; break; }
        if (idx < 0) {
            if (sNHn < 64) idx = sNHn++;
            else idx = (int)(p.address & 63);
        }
        if (idx >= 0) {
            sNH[idx].ent = p.address;
            sNH[idx].at = tNow;
            sNH[idx].slots = nonNull;
            sNH[idx].ok = ok ? 1 : 0;
            sNH[idx].h = head;
            sNH[idx].c = chest;
        }
    }
    if (!ok) return NO;
    if (outHead) *outHead = head;
    if (outChest) *outChest = chest;
    return YES;
}

// ============================================================
// #204 — DEDICATED 60 Hz HEAD TRACKER
// ============================================================
// Requested directly: "tách phần check vị trí head point ra để tần suất
// check head point lên 60hz và để aimbot cứng chắc hơn".
//
// The 21:06 log proves the two things this has to fix:
//
//  (1) THE READ LAGS THE FEET. `k14chandimn` at 21:07:22 sat at
//      feet=(6.93,9.21,25.81) and the proven pair +0x710>+0x104 answered
//      with dy=1.34 (a real head height) but lat=8.27 — so the old
//      lateral gate threw it away as "wrong object". One second later the
//      same body's own feet were (13.2,9.2,26.2): the rejected point was
//      exactly where the body HAD BEEN. The chain is not wrong, it is
//      LATE — and a late-but-correct head is worth far more than the
//      1.34 m table constant we fell back to (`hOK=0` on every line).
//
//  (2) THE HEAD CHECK RAN AT POSE-REFRESH RATE, NOT AIM RATE. Only
//      3433 of 8866 entity ticks got a head (39 %); the other 61 % of
//      aim ticks used `feet + table`, which is the "aim not attached to
//      the head" the user keeps reporting.
//
// So: a per-body ring of 96 feet samples (≈1.6 s at 60 Hz), and every
// tick we take each candidate head, find WHICH FEET SAMPLE IT BELONGS TO
// (nearest XZ within 0.45 m), and convert it into a body-frame offset
// (head − feet). The offset is a property of the stance, not of the
// moment, so it survives the lag; the head is then planted on the
// CURRENT feet — glued to the body column, following it at 60 Hz.
// A read that is fresh (matched to the newest sample) is used verbatim,
// so this is still a measured point, never a table height.
// ============================================================
#define FF_TRK_SLOTS 32
#define FF_TRK_RING  240      // #205: 4.0 s at 60 Hz — the pose slot
                              // of a remote body can be seconds stale

typedef struct {
    uint64_t       ent;
    FFVector3      feet[FF_TRK_RING];
    CFAbsoluteTime at[FF_TRK_RING];
    int            head, n;
    FFVector3      off;            // measured head − feet (body frame)
    CFAbsoluteTime offAt;
    int            offOK;
    int            offPose;        // #219: stance id when `off` was latched
    float          lastLagS;
    int            okN, missN, carryN;
    // #205 — the ONE head the aim and the ESP dot both use.
    FFVector3      lastHead;
    CFAbsoluteTime lastAt;
    int            lastSrc;        // 1 measured, 2 held, 0 none
    // #243 — confirm-snap pending dy (see ffTrkLatch)
    float          pendDy;
    CFAbsoluteTime pendAt;
    int            pendOK;
    // #259 — two-strike teleport detection (see ffTrkAppendFeet): the
    // first divergent feet sample is SKIPPED, a second sample agreeing
    // with the jump confirms a real recycle and kills the latch.
    FFVector3      pendJump;
    CFAbsoluteTime pendJumpAt;
} FFHeadTrk;

static FFHeadTrk sTrk[FF_TRK_SLOTS];

static FFHeadTrk *ffTrkFor(uint64_t e) {
    FFHeadTrk *freeS = NULL, *oldest = NULL;
    for (int i = 0; i < FF_TRK_SLOTS; i++) {
        if (sTrk[i].ent == e) return &sTrk[i];
        if (sTrk[i].ent == 0) { if (!freeS) freeS = &sTrk[i]; }
        else if (!oldest || sTrk[i].offAt < oldest->offAt) oldest = &sTrk[i];
    }
    FFHeadTrk *s = freeS ? freeS : oldest;
    memset(s, 0, sizeof(*s));
    s->ent = e;
    return s;
}

- (void)ffHeadTrackReset {
    memset(sTrk, 0, sizeof(sTrk));
}

- (int)ffHeadTrackStat:(float *)freshPct outLagMs:(float *)lagMs {
    int ok = 0, miss = 0, carry = 0;
    float lag = 0.f; int lagN = 0;
    for (int i = 0; i < FF_TRK_SLOTS; i++) {
        if (!sTrk[i].ent) continue;
        ok += sTrk[i].okN; miss += sTrk[i].missN; carry += sTrk[i].carryN;
        if (sTrk[i].offOK) { lag += sTrk[i].lastLagS; lagN++; }
    }
    int tot = ok + miss;
    if (freshPct) *freshPct = tot ? (100.f * (float)ok / (float)tot) : 0.f;
    if (lagMs) *lagMs = lagN ? 1000.f * lag / (float)lagN : 0.f;
    return carry;
}

// #257 — per-TARGET tracker stat. The line above aggregates EVERY
// body, so `fresh=94% target=X` flattered a target whose own latch was
// empty (06:17 log: fresh=94% globally while the lock's rung-1 said
// trk=0 and the aim held 96 ticks). Same shape, one slot.
- (int)ffHeadTrackStatEnt:(uint64_t)ent freshPct:(float *)freshPct
               outLagMs:(float *)lagMs {
    int ok = 0, miss = 0, carry = 0;
    float lag = 0.f; int lagN = 0;
    for (int i = 0; i < FF_TRK_SLOTS; i++) {
        if (sTrk[i].ent != ent) continue;
        ok += sTrk[i].okN; miss += sTrk[i].missN; carry += sTrk[i].carryN;
        if (sTrk[i].offOK) { lag += sTrk[i].lastLagS; lagN++; }
    }
    int tot = ok + miss;
    if (freshPct) *freshPct = tot ? (100.f * (float)ok / (float)tot) : 0.f;
    if (lagMs) *lagMs = lagN ? 1000.f * lag / (float)lagN : 0.f;
    return carry;
}

// ============================================================
// #220 — SHARED TRACKER PLUMBING
// ============================================================

// THE ONE PLACE a measured head offset enters the latch. Shared by
// ffHeadTrackTick (chain reads, ring-matched) and ffHeadObserve (same-
// tick pairs from the ESP pump). Maths unchanged from #219: EMA 0.40
// per tick for small deltas, snap on a stance-sized step (>0.60 m),
// lag/pose recorded so the carry path can prefer fresh reads and swap
// heights when the stance changes.
// #221 — returns NO when the read was REJECTED by the plausibility
// gate below, so ffHeadObserve can hold lastHead at the last
// plausible read instead of publishing a phantom to aim + dot.
static BOOL ffTrkLatch(FFHeadTrk *s, const FFVector3 *acc, float lagS,
                       int pose, CFAbsoluteTime now) {
    if (!s || !acc) return NO;

    // ============================================================
    // #221 — THE LATCH MUST NOT STEP ON A PHANTOM HEAD.
    // acc is the measured (head - feet) offset. A single out-of-
    // family read (the build-220 log caught dy=1.71 while every
    // other STAND read is 1.28-1.44) steps the aim point 37 cm in
    // one tick — and the lead then throws that step at a STANDING
    // enemy for 0.3 s. Reject a read only when it is far from BOTH
    // the current latch AND the height this pose should measure
    // (rigid table or the #201 learned value, which only exists
    // when its samples agree to 25 cm). A real stance change flips
    // the pose, so its expected height moves with it and the read
    // stays in family; a bad first read recovers as soon as a
    // plausible one arrives (it is close to the expected height).
    // ============================================================
    if (s->offOK) {
        float step = acc->y - s->off.y;
        if (fabsf(step) > 0.25f) {
            float expH = FFBoneHeadHeightForPose(pose);
            BOOL nearExp = (expH > 0.2f && fabsf(acc->y - expH) <= 0.25f);
            if (!nearExp) {
                // #243 — CONFIRM-SNAP. A REAL stance change (sit/jump/
                // shoot pose) whose pose id has not flipped yet reads
                // out-of-family and the old gate held the latch at the
                // old stance for SECONDS ("đa số hành động head pos bị
                // lệch"). One spike is still rejected; TWO agreeing
                // reads within 1 s snap the latch outright.
                if (s->pendOK && now - s->pendAt < 1.0 &&
                    fabsf(acc->y - s->pendDy) <= 0.15f) {
                    s->off = *acc;
                    s->offOK = YES; s->offAt = now; s->offPose = pose;
                    s->lastLagS = lagS; s->okN++; s->pendOK = NO;
                    return YES;
                }
                s->pendDy = acc->y; s->pendAt = now; s->pendOK = YES;
                return NO; // neither close to latch nor pose height — hold
                           // (pending confirmation above)
            }
        }
    }
    s->pendOK = NO;
    if (s->offOK) {
        float dx = acc->x - s->off.x, dy2 = acc->y - s->off.y,
              dz = acc->z - s->off.z;
        float d = sqrtf(dx * dx + dy2 * dy2 + dz * dz);
        float k = (d < 0.60f) ? 0.60f : 1.0f;   // #243 (was 0.40: at the ~15 Hz pump the latch trailed real motion by ~0.2 s)
        s->off.x += (acc->x - s->off.x) * k;
        s->off.y += (acc->y - s->off.y) * k;
        s->off.z += (acc->z - s->off.z) * k;
    } else {
        s->off = *acc;
    }
    s->offOK = YES;
    s->offAt = now;
    s->offPose = pose;              // #219: stance this offset belongs to
    s->lastLagS = lagS;
    s->okN++;
    return YES;
}

// Shared feet-ring append (ffHeadTrackTick + ffPosePos). The ring used
// to fill only for the aim's CURRENT candidate, so a newly locked body
// had no history and every late read was rejected as "wrong object" →
// hSrc=table (build-219: latRej=11889 of 15082 entity ticks). The pump
// now warms the ring for every body it touches at 30 Hz; the 2 ms dedup
// keeps the double append (pump + aim on the same body) out, and the
// >25 m jump guard drops a latched offset that belongs to a previous
// life (respawn / address reuse).
static void ffTrkAppendFeet(FFHeadTrk *s, const FFVector3 *feet,
                            CFAbsoluteTime now) {
    if (!s || !feet) return;
    int last = (s->head + FF_TRK_RING - 1) % FF_TRK_RING;
    if (!(s->n == 0 || now - s->at[last] > 0.002)) return;
    if (s->n > 0 && (now - s->at[last]) < 2.0) {
        float tx = feet->x - s->feet[last].x;
        float ty = feet->y - s->feet[last].y;
        float tz = feet->z - s->feet[last].z;
        // #259 — TWO-STRIKE TELEPORT. The ring is fed by THREE
        // appenders (the aim's 60 Hz refresh, the round-robin seed, the
        // ESP pump) and one garbage sample from a slow feeder used to
        // kill the latch of a healthy body — the 12:18 log: the pump's
        // feet for 0x1459C2000 read y=17.4 / 50 m off while the aim
        // read them fine, and every pump append tripped the old >25 m
        // guard (`offOK=0 lastSrc=0`), starving the aim's held rung
        // (hold[none] 651). A real recycle/teleport is CONFIRMED by a
        // second sample agreeing with the jumped position; the first
        // divergent sample is skipped entirely — it never enters the
        // ring and never touches the latch. (A y jump > 4 m between
        // consecutive samples is as impossible as a 25 m xz jump.)
        if ((tx * tx + tz * tz > 25.0f * 25.0f) || fabsf(ty) > 4.0f) {
            if (s->pendJumpAt > 0 && now - s->pendJumpAt < 1.0 &&
                fabsf(feet->x - s->pendJump.x) < 3.f &&
                fabsf(feet->y - s->pendJump.y) < 2.f &&
                fabsf(feet->z - s->pendJump.z) < 3.f) {
                s->offOK = 0;
                s->lastSrc = 0;
                s->missN++;
                s->pendJumpAt = 0;
            } else {
                s->pendJump = *feet;
                s->pendJumpAt = now;
                return;                 // skip the suspect sample
            }
        } else {
            s->pendJumpAt = 0;
        }
    }
    s->feet[s->head] = *feet;
    s->at[s->head]   = now;
    s->head = (s->head + 1) % FF_TRK_RING;
    if (s->n < FF_TRK_RING) s->n++;
}

// Ring-match a LATE position read against this entity's own feet
// history: the chain answered with a spot the body VISITED within the
// last ~3.9 s (LOD / pooled pose update), which is "late but correct"
// — the #205 evidence, now applied on the PUMP side too. A pooled
// read belonging to ANOTHER body (the build-219 latRej lines with lat
// 16–79 m) matches no sample of this entity's ring and still fails.
// On success the head is planted on the CURRENT feet — X/Z follow the
// body at pump rate, only the measured offset comes from history.
static BOOL ffTrkLateMatch(FFHeadTrk *s, const float v[3],
                           const FFVector3 *feetNow, CFAbsoluteTime now,
                           FFVector3 *outHead, FFVector3 *outOff) {
    if (!s || s->n <= 0) return NO;
    int bi = -1;
    float bd2 = 1e9f;
    for (int i = 0; i < s->n; i++) {
        int idx = (s->head + FF_TRK_RING - 1 - i) % FF_TRK_RING;
        float rx = v[0] - s->feet[idx].x, rz = v[2] - s->feet[idx].z;
        float d2 = rx * rx + rz * rz;
        if (d2 < bd2) { bd2 = d2; bi = idx; }
    }
    if (bi < 0 || bd2 > 0.45f * 0.45f) return NO;
    float rdy = v[1] - s->feet[bi].y;
    float rlag = (float)(now - s->at[bi]);
    if (!(rdy > 0.30f && rdy < 2.25f)) return NO;
    if (rlag < 0.f || rlag > 3.90f) return NO;
    FFVector3 off = (FFVector3){ v[0] - s->feet[bi].x, rdy,
                                 v[2] - s->feet[bi].z };
    if (outOff) *outOff = off;
    if (outHead) *outHead = (FFVector3){ feetNow->x + off.x,
                                         feetNow->y + off.y,
                                         feetNow->z + off.z };
    return YES;
}

- (BOOL)ffHeadTrackTick:(FFPlayer *)p outHead:(FFVector3 *)head
                 outVel:(FFVector3 *)vel outLagS:(float *)lagS {
    if (!p || !p.address) return NO;
    uint64_t ent = p.address;
    if (ent < 0x100000000ULL || ent > 0x800000000ULL) return NO;
    FFVector3 feet = p.worldPos;
    if (!isfinite(feet.x) || !isfinite(feet.y) || !isfinite(feet.z)) return NO;
    if (fabsf(feet.x) > 2000.f || fabsf(feet.z) > 2000.f) return NO;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    FFHeadTrk *s = ffTrkFor(ent);

    // ---- (1) feet sample, EVERY tick -------------------------------
    // The ring is the whole point: without 60 Hz feet there is no way to
    // tell a lagged head from a wrong one. (#220: the append — with the
    // >25 m teleport/respawn guard of #219 — now lives in the shared
    // ffTrkAppendFeet, because ffPosePos warms the same ring from the
    // pump side.)
    ffTrkAppendFeet(s, &feet, now);

    // ---- (2) feet velocity, measured over the last 5 ticks ----------
    FFVector3 fv = (FFVector3){0.f, 0.f, 0.f};
    if (s->n >= 6) {
        int a = (s->head + FF_TRK_RING - 1) % FF_TRK_RING;
        int b = (s->head + FF_TRK_RING - 6) % FF_TRK_RING;
        float dt = (float)(s->at[a] - s->at[b]);
        if (dt > 0.02f && dt < 0.30f) {
            fv.x = (s->feet[a].x - s->feet[b].x) / dt;
            fv.y = (s->feet[a].y - s->feet[b].y) / dt;
            fv.z = (s->feet[a].z - s->feet[b].z) / dt;
            float m = sqrtf(fv.x * fv.x + fv.y * fv.y + fv.z * fv.z);
            if (!isfinite(m) || m > 12.f) fv = (FFVector3){0.f, 0.f, 0.f};
        }
    }

    // ---- (3) read the known head chains ----------------------------
    static const uint64_t kP[8] = {0x710, 0x710, 0xBB8, 0xBB8, 0xF18, 0xF20, 0xF18, 0xF18};
    static const uint64_t kI[8] = {0x104, 0x114, 0x18C, 0x1B4, 0x04C, 0x04C, 0x18C, 0x1B4};
    FFMemory *mem = [FFMemory shared];
    FFVector3 acc = (FFVector3){0.f, 0.f, 0.f};
    BOOL haveAcc = NO;
    float accLag = 1e9f;
    for (int c = 0; c < 8; c++) {
        uint64_t obj = 0;
        if (![mem read:ent + kP[c] to:&obj size:8]) continue;
        if (obj < 0x100000000ULL || obj > 0x800000000ULL) continue;
        float v[3] = {0.f, 0.f, 0.f};
        if (![mem read:obj + kI[c] to:v size:12]) continue;
        if (!isfinite(v[0]) || !isfinite(v[1]) || !isfinite(v[2])) continue;
        if (fabsf(v[0]) < 0.01f && fabsf(v[1]) < 0.01f && fabsf(v[2]) < 0.01f) continue;
        if (fabsf(v[0]) > 2000.f || fabsf(v[2]) > 2000.f) continue;
        // WHICH feet sample does this head belong to?
        int bestIdx = -1; float bestD2 = 1e9f;
        for (int i = 0; i < s->n; i++) {
            int idx = (s->head + FF_TRK_RING - 1 - i) % FF_TRK_RING;
            float dx = v[0] - s->feet[idx].x, dz = v[2] - s->feet[idx].z;
            float d2 = dx * dx + dz * dz;
            if (d2 < bestD2) { bestD2 = d2; bestIdx = idx; }
        }
        if (bestIdx < 0) continue;
        // #205 — 0.45 m was loose enough to accept a NEIGHBOUR standing
        // beside the body, which is the other half of "the point is not
        // on the real head". A head node is on its own column: every
        // verified hit in the device logs is dx 0.00–0.09, dz 0.00–0.02.
        // #260 — 0.28 was TOO tight and threw away every "late but
        // correct" read of a MOVING body: the 13:49 log had
        // `+0x710>+0x104 dy=1.32 lat=2.28` for a_chau11 (its own head,
        // ~0.9 s late) and `fresh=0% carried=0` on every target while
        // the 12:17 session (fresh chains, lat 0.09) ran at fresh=88%.
        // The match is against the feet sample the head BELONGS to —
        // there the residual is just the lean (0.2–0.3 m) plus sample
        // drift (≤0.15 m at 60 Hz) = 0.45 m. Neighbours beside the body
        // sit ≥ 0.9 m from OUR feet samples and still fail; the #221
        // phantom gate downstream keeps the latch clean.
        if (bestD2 > 0.45f * 0.45f) continue;
        float dy = v[1] - s->feet[bestIdx].y;
        if (!isfinite(dy) || dy < 0.30f || dy > 2.25f) continue;
        float lag = (float)(now - s->at[bestIdx]);
        // #205 — the 21:17 log ran `lat=4.07 / 4.93 / 16.6 / 21.2` with
        // `dy=1.28–1.34`, i.e. a head node that is SECONDS stale, not a
        // wrong node. The ring is 4 s now, so allow the match.
        if (lag < 0.f || lag > 3.90f) continue;
        // prefer the READ THAT BELONGS TO THE MOST RECENT MOMENT
        if (lag < accLag) {
            accLag = lag;
            acc = (FFVector3){ v[0] - s->feet[bestIdx].x,
                               v[1] - s->feet[bestIdx].y,
                               v[2] - s->feet[bestIdx].z };
            haveAcc = YES;
        }
    }

    if (haveAcc) {
        // #220: the latch maths moved into the shared ffTrkLatch (same
        // EMA/snap/pose rules) so ffHeadObserve feeds the identical
        // state machine from the ESP pump side.
        ffTrkLatch(s, &acc, accLag, p.pose, now);
    } else if (s->offOK && now - s->offAt < 15.00) {
        // #219 — THE CALIBRATED OFFSET IS KEPT FOR 15 s, NOT 3 s.
        // This is H2 from the hand-off: a measured (head − feet) offset
        // is a property of THAT body (lean, build, stance), and the
        // remote chains answer with garbage LATERALLY (lat 33–75 m) once
        // the body is far — so without this latch every distant enemy
        // fell through to `hSrc=table` (feet + a constant standing
        // height) within 3 seconds, which is exactly "aim cứ aim ở vị
        // trí đầu lúc địch đứng yên". The offset is re-attached to the
        // feet read THIS tick, so x/z/y all follow the body at 60 Hz —
        // running, strafing, jumping — while the latch only supplies the
        // body-frame delta. Dropped on teleport (>25 m, guard above) and
        // refreshed the moment any clean read comes back.
        s->carryN++;
    } else {
        s->offOK = NO;
        s->missN++;
        s->lastSrc = 0;
        return NO;
    }

    FFVector3 h;
    if (s->lastLagS < 0.034f && haveAcc) {
        // fresh read: use the measured point verbatim
        h = (FFVector3){ feet.x + acc.x, feet.y + acc.y, feet.z + acc.z };
    } else {
        // lagged/carried read: the OFFSET is measured, the FEET are now.
        // #219 — if the stance changed since the latch (stand → crouch /
        // knocked while the chains were dead), the latched HEIGHT is the
        // OLD stance's; the pose id is read live every tick, so take the
        // height from the CURRENT stance and keep only the latched x/z
        // (the lean). The aim then tracks the crouch instead of hovering
        // at the standing head height.
        float dyUse = s->off.y;
        if (p.pose >= 0 && s->offPose >= 0 && p.pose != s->offPose)
            dyUse = FFBoneHeadHeightForPose(p.pose);
        h = (FFVector3){ feet.x + s->off.x, feet.y + dyUse, feet.z + s->off.z };
    }
    s->lastHead = h;
    s->lastAt   = now;
    s->lastSrc  = haveAcc ? 1 : 2;
    if (head) *head = h;
    if (vel)  *vel  = fv;
    if (lagS) *lagS = s->lastLagS;
    return YES;
}

// ============================================================
// #220 — THE ESP PUMP FEEDS THE LATCH (ffHeadObserve)
// ============================================================
// refreshHeadFor() resolves a measured head for a body at 30 Hz — far
// more often than the aim's own chain polls, which only ever run for
// the CURRENT candidate and restart every time the lock switches
// (#211: "fresh=0% on every line"). The clean pump reads never reached
// this table (build-219: posePos fresh=3193 while hSrc stayed
// table/none), so the 15 s carry never got to start and every lock
// began from the stance height. Head and feet here are a same-tick
// pair from ONE read, so the offset needs no ring matching; the same
// envelope and the shared ffTrkLatch (EMA/snap/pose) apply, and the
// publish below keeps the ESP dot on the freshest head too.
// ============================================================
- (void)ffHeadObserve:(uint64_t)ent head:(FFVector3)h feet:(FFVector3)f
                 pose:(int)pose {
    if (!ent || ent < 0x100000000ULL || ent > 0x800000000ULL) return;
    if (!isfinite(h.x) || !isfinite(h.y) || !isfinite(h.z)) return;
    if (!isfinite(f.x) || !isfinite(f.y) || !isfinite(f.z)) return;
    // #260 — CO-LOCATED CREDIT GUARD. A freshly spawned entity whose
    // posExt still reads the LOCAL player's position made the 13:50 log
    // credit OUR OWN head to Hahn9S9u8L4u 49 times (its "feet" were our
    // feet, so the local head sat perfectly on its column and dy=0.94
    // passed the band). A real body never stands inside 0.6 m of ours —
    // skip the observe entirely.
    if (ent != _localPlayer &&
        fabsf(f.x - _localPos[0]) < 0.6f && fabsf(f.z - _localPos[2]) < 0.6f &&
        fabsf(f.y - _localPos[1]) < 1.5f)
        return;
    float dx = h.x - f.x, dy = h.y - f.y, dz = h.z - f.z;
    if (!(dy > 0.30f && dy < 2.25f)) return;        // latch band
    if (dx * dx + dz * dz > 0.50f * 0.50f) return;  // on the body's column
    FFHeadTrk *s = ffTrkFor(ent);
    if (!s) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    FFVector3 acc = (FFVector3){ dx, dy, dz };
    // #221 — only a PASSED read moves the published head: a rejected
    // out-of-family dy keeps lastHead at the last plausible position
    // (ffAimLockHead feeds BOTH the aim and the overlay dot from it),
    // while lastAt/lastSrc still refresh — the body is fresh, only
    // the head position is held.
    if (ffTrkLatch(s, &acc, 0.f, pose, now)) {
        s->lastHead = (FFVector3){ f.x + dx, f.y + dy, f.z + dz };
    }
    s->lastAt   = now;
    s->lastSrc  = 1;
}

// ============================================================
// #205 — AIM LOCK PUBLISHING
// ============================================================
// "head point vẫn dính với esp ko hề dính vào đầu thật": the dot was
// drawn from p.headPos, and p.headPos is rewritten by the 60 Hz ESP
// refresh from the pose TABLE. So the dot was a function of the box.
// The tracker's measured head is now published here, and BOTH the aim
// and the overlay dot read it — one number, one source.
static uint64_t sAimLockAddr = 0;

- (void)ffSetAimLock:(uint64_t)addr { sAimLockAddr = addr; }
- (uint64_t)ffAimLockAddr { return sAimLockAddr; }

- (BOOL)ffAimLockHead:(FFVector3 *)out ageS:(float *)ageS {
    if (!sAimLockAddr) return NO;
    for (int i = 0; i < FF_TRK_SLOTS; i++) {
        if (sTrk[i].ent != sAimLockAddr) continue;
        if (sTrk[i].lastSrc == 0) return NO;      // never a table height
        if (out)   *out   = sTrk[i].lastHead;
        if (ageS)  *ageS  = (float)(CFAbsoluteTimeGetCurrent() - sTrk[i].lastAt);
        return YES;
    }
    return NO;
}

// #251 — LAST MEASURED HEAD COORDINATE FOR ANY BODY (the ESP dot).
// The overlay's head marker must show the head the GAME produced —
// "head pos cứ ở giữa box esp" was the estimate dot sitting at the
// stance height on the body column. Every measured path (posePos #P/#R,
// hitbox PATH A, the aim's rungs) funnels through ffHeadObserve, so this
// returns the freshest true coordinate for any entity; callers decide
// how stale is still worth drawing (and draw NOTHING when there is none).
- (BOOL)ffLastHeadFor:(uint64_t)addr head:(FFVector3 *)out ageS:(float *)age {
    if (!addr) return NO;
    for (int i = 0; i < FF_TRK_SLOTS; i++) {
        if (sTrk[i].ent != addr) continue;
        if (sTrk[i].lastSrc == 0) return NO;
        if (out)  *out  = sTrk[i].lastHead;
        if (age)  *age  = (float)(CFAbsoluteTimeGetCurrent() - sTrk[i].lastAt);
        return YES;
    }
    return NO;
}

// #292 — HEAD FOR THE BOX/DOT, PLANTED ON THE LIVE FEET. The stored
// lastHead is an ABSOLUTE point from measure time; a sprinting or
// jumping body walks away from it within ~0.1 s, so the overlay's
// column gate rejected the point and the dot flashed on/off ("head
// pos nhấp nháy khi địch nhảy / không theo kịp tốc độ địch"). The
// MEASURED offset (head-feet, latched by ffTrkLatch) re-anchored on
// the live feet read is the same rigid-body identity rung 8 (#278)
// uses for the aim cache: real measured entries only, composed at
// read time — the dot then tracks the body between measurements
// instead of expiring with the frozen coordinate. Aim paths keep
// ffLastHeadFor (raw coordinate as-is, #250 untouched).
- (BOOL)ffHeadDotFor:(uint64_t)addr feetNow:(FFVector3)feet
                head:(FFVector3 *)out ageS:(float *)age {
    if (!addr) return NO;
    for (int i = 0; i < FF_TRK_SLOTS; i++) {
        if (sTrk[i].ent != addr) continue;
        if (sTrk[i].lastSrc == 0) return NO;
        if (out) {
            if (sTrk[i].offOK && isfinite(feet.x) && isfinite(feet.y) &&
                isfinite(feet.z) && (feet.x != 0.f || feet.z != 0.f)) {
                *out = (FFVector3){ feet.x + sTrk[i].off.x,
                                     feet.y + sTrk[i].off.y,
                                     feet.z + sTrk[i].off.z };
            } else {
                *out = sTrk[i].lastHead;
            }
        }
        if (age) *age = (float)(CFAbsoluteTimeGetCurrent() - sTrk[i].lastAt);
        return YES;
    }
    return NO;
}

// #292 — VP FRESHNESS for the overlay's instant-clear decision. The
// junk-hold window keeps _vpStale=NO for 0.60 s while _vpCur is the
// PRE-SWAP matrix; "healthy" must mean ACCEPTED JUST NOW.
- (BOOL)vpFresh292 {
    if (!_vpOK || _vpStale || _vpGoodAt <= 0) return NO;
    return (CFAbsoluteTimeGetCurrent() - _vpGoodAt) < 0.20f;
}

- (float)vpGoodAge292 {
    if (_vpGoodAt <= 0) return 999.f;
    float a = (float)(CFAbsoluteTimeGetCurrent() - _vpGoodAt);
    return a < 0.f ? 0.f : a;
}

// #293 — WRITE an entity's world position by raw memory: adjust the
// hierarchy-list ENTRY that posExt composes from (list + idx*48, pos
// triplet at +0). This app is an external reader (task_for_pid), so
// managed set_position calls are impossible (#237); the list write +
// verified read-back is the only move available. Delta-applied to the
// entry so a non-identity parent still lands the body on `dest`.
- (BOOL)ffWriteEntityWorldPos:(uint64_t)ent pos:(FFVector3)dest {
    if (!ent) return NO;
    if (!isfinite(dest.x) || !isfinite(dest.y) || !isfinite(dest.z)) return NO;
    if (fabsf(dest.x) > 5000.f || fabsf(dest.z) > 5000.f ||
        dest.y < -200.f || dest.y > 1000.f) return NO;   // #294 void-write guard
    FFMemory *mem = [FFMemory shared];
    uint64_t tr = 0;
    if (![mem read:ent + OFF_ENTITY_TRANSFORM to:&tr size:8] ||
        tr < 0x100000000ULL || tr > 0x800000000ULL) return NO;
    FFVector3 cur = [self readWorldPos:ent];
    if ((cur.x == 0.f && cur.y == 0.f && cur.z == 0.f) ||
        !isfinite(cur.x + cur.y + cur.z)) return NO;
    float dx = dest.x - cur.x, dy = dest.y - cur.y, dz = dest.z - cur.z;
    if (fabsf(dx) + fabsf(dy) + fabsf(dz) < 0.001f) return YES;
    uint64_t nat = 0;
    if (![mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8] ||
        nat < 0x100000000ULL || nat > 0x800000000ULL) return NO;
    static int sWriteMo293 = -1;
    static uint64_t sWriteEnt293 = 0;
    if (ent != sWriteEnt293) { sWriteEnt293 = ent; sWriteMo293 = -1; }   // #294 recycled entity: re-resolve, never stale-list write
    int cand293[6] = {0x38, 0x40, 0x30, 0x48, 0x50, 0x28};
    int tries293 = (sWriteMo293 > 0) ? 1 : 6;
    for (int ci = -1; ci < tries293; ci++) {
        int mo = (ci < 0) ? sWriteMo293 : cand293[ci];
        if (mo <= 0) continue;
        uint64_t matrix = 0, list = 0;
        uint32_t index = 0;
        if (![mem read:nat + (uint64_t)mo to:&matrix size:8]) continue;
        if (matrix < 0x100000000ULL || matrix > 0x800000000ULL) continue;
        if (![mem read:nat + (uint64_t)(mo + 8) to:&index size:4]) continue;
        if (index >= 64) continue;
        if (![mem read:matrix + 0x18 to:&list size:8]) continue;
        if (list < 0x100000000ULL || list > 0x800000000ULL) continue;
        float e3[3] = {0.f, 0.f, 0.f};
        uint64_t ea = list + (uint64_t)index * 48ULL;
        if (![mem read:ea to:e3 size:12]) continue;
        float w3[3] = { e3[0] + dx, e3[1] + dy, e3[2] + dz };
        if (!isfinite(w3[0]) || !isfinite(w3[1]) || !isfinite(w3[2])) continue;
        if (![mem write:ea from:w3 size:12]) continue;
        FFVector3 now2 = [self readWorldPos:ent];
        float ex = now2.x - dest.x, ey = now2.y - dest.y, ez = now2.z - dest.z;
        if (sqrtf(ex * ex + ey * ey + ez * ez) < 1.0f) {
            if (sWriteMo293 != mo) {
                sWriteMo293 = mo;
                [self log:[NSString stringWithFormat:
                    @"ffWritePos layout nat+0x%X idx=%u verified", mo, index]];
            }
            return YES;
        }
        [mem write:ea from:e3 size:12];   // wrong candidate list: put it back
    }
    return NO;
}

// #293 — per-frame feature mover (độn thổ + kéo địch), called from the
// overlay pump. Underground pins the local root y at -60 (xz free —
// the controller keeps moving you under the map; home restored on
// off). Pull drags the crosshair enemy to eye + forward*3 m while
// firing: aim up = enemy rises, aim level = enemy out in front.
- (void)ffTickTweaksUnderground:(BOOL)under pullEnemy:(BOOL)pull
                        players:(NSArray<FFPlayer *> *)players {
    FFPlayer *lp = [self localPlayer];
    if (!lp || !lp.address) return;
    static BOOL sUnder293 = NO;
    static FFVector3 sUnderHome293 = {0.f, 0.f, 0.f};
    // #294 — SHALLOW độn thổ: 1.0 m under the surface line captured
    // at enable (293 pinned an absolute y=-60: void falls + an
    // absolute-home restore that crashed across respawn). Guards:
    // entity-address keyed (a recycled entity drops the flag with NO
    // write), rise-back is relative at the CURRENT xz.
    static uint64_t sUnderEnt293 = 0;
    if (under && lp.alive) {
        if (sUnder293 && lp.address != sUnderEnt293) sUnder293 = NO;   // recycled: abandon silently
        FFVector3 cur = [self readWorldPos:lp.address];
        if (!sUnder293 &&
            isfinite(cur.x + cur.y + cur.z) &&
            (cur.x != 0.f || cur.z != 0.f) && cur.y > -50.f) {
            sUnderHome293 = cur; sUnderEnt293 = lp.address; sUnder293 = YES;
            [self log:[NSString stringWithFormat:
                @"underground ON @ (%.1f,%.1f,%.1f) — sinking 1.0m (độn thổ nông)",
                cur.x, cur.y, cur.z]];
        }
        if (sUnder293 && isfinite(cur.x) && (cur.x != 0.f || cur.z != 0.f)) {
            FFVector3 dest = { cur.x, sUnderHome293.y - 1.0f, cur.z };
            [self ffWriteEntityWorldPos:lp.address pos:dest];
        }
    } else if (sUnder293) {
        sUnder293 = NO;
        if (lp.address == sUnderEnt293) {
            FFVector3 cur = [self readWorldPos:lp.address];
            if (isfinite(cur.x) && (cur.x != 0.f || cur.z != 0.f)) {
                FFVector3 dest = { cur.x, sUnderHome293.y, cur.z };
                [self ffWriteEntityWorldPos:lp.address pos:dest];
            }
        }
        sUnderEnt293 = 0;
        [self log:@"underground OFF — rose back to surface line"];
    }
    if (!pull || !players.count) return;
    int at293 = 0;
    BOOL firing293 = [self readFireState:&at293];
    if (!firing293 && !at293) return;   // kéo only while shooting / aiming
    if (!_eyeFwdOK) return;
    float cx = _screenW * 0.5f, cy = _screenH * 0.5f;
    FFPlayer *best293 = nil;
    float bestD293 = 1e9f;
    for (FFPlayer *p in players) {
        if (!p.alive || p.isTeammate || !p.address || p.address == lp.address) continue;
        FFVector3 hp = p.headPos;
        if (!isfinite(hp.x + hp.y + hp.z) || (hp.x == 0.f && hp.z == 0.f)) continue;
        CGPoint sp = [self w2sX:hp.x y:hp.y z:hp.z];
        if (!isfinite(sp.x) || !isfinite(sp.y) || sp.x <= -9990.f) continue;
        float dd = sqrtf((sp.x - cx) * (sp.x - cx) + (sp.y - cy) * (sp.y - cy));
        if (dd < bestD293) { bestD293 = dd; best293 = p; }
    }
    if (!best293 || bestD293 > 180.f) return;
    // #294 — SAME-DISTANCE pull (user: displace the enemy, never
    // change its distance to me): rotate the enemy's offset-from-eye
    // toward the crosshair direction on the sphere around the eye.
    // Aim up = enemy rises, aim down = enemy sinks, bearing follows
    // the crosshair azimuth. Floor-clamped 4 m under its ground line.
    FFVector3 eFeet294 = best293.worldPos;
    float ex294 = eFeet294.x - _camPos.x, ey294 = eFeet294.y - _camPos.y,
          ez294 = eFeet294.z - _camPos.z;
    float distE294 = sqrtf(ex294 * ex294 + ey294 * ey294 + ez294 * ez294);
    if (distE294 < 0.5f) return;
    float fx = _eyeFwd[0], fy = _eyeFwd[1], fz = _eyeFwd[2];
    float fl = sqrtf(fx * fx + fy * fy + fz * fz);
    if (fl < 0.01f) return;
    fx /= fl; fy /= fl; fz /= fl;
    float rx = fz, rz = -fx;                       // right = up x f (reader convention)
    float rl294 = sqrtf(rx * rx + rz * rz);
    if (rl294 < 0.01f) return;                     // looking straight up/down
    rx /= rl294; rz /= rl294;
    float ry = 0.f;
    float ux = fy * rz - fz * ry, uy = fz * rx - fx * rz, uz = fx * ry - fy * rx;  // u = f x r
    float xc294 = ex294 * rx + ey294 * ry + ez294 * rz;
    float yc294 = ex294 * ux + ey294 * uy + ez294 * uz;
    float zc294 = ex294 * fx + ey294 * fy + ez294 * fz;
    if (zc294 <= 0.f) return;                      // behind the crosshair plane
    float pitchA294 = asinf(fy < -1.f ? -1.f : (fy > 1.f ? 1.f : fy));
    float yawSin294 = fz * ex294 - fx * ez294;
    float yawCos294 = fx * ex294 + fz * ez294;
    float yawA294 = atan2f(yawSin294, yawCos294);
    float nx294 = xc294 + zc294 * tanf(yawA294);
    float ny294 = yc294 + zc294 * tanf(pitchA294);
    float nz294 = zc294;
    float nl294 = sqrtf(nx294 * nx294 + ny294 * ny294 + nz294 * nz294);
    if (nl294 < 0.01f) return;
    float sc294 = distE294 / nl294;                // distance preserved exactly
    nx294 *= sc294; ny294 *= sc294; nz294 *= sc294;
    FFVector3 dest293 = { _camPos.x + nx294 * rx + ny294 * ux + nz294 * fx,
                          _camPos.y + nx294 * ry + ny294 * uy + nz294 * fy,
                          _camPos.z + nx294 * rz + ny294 * uz + nz294 * fz };
    float floorY294 = eFeet294.y - 4.f;
    if (dest293.y < floorY294) dest293.y = floorY294;
    if ([self ffWriteEntityWorldPos:best293.address pos:dest293]) {
        static CFAbsoluteTime sPullLog293 = 0;
        CFAbsoluteTime tP293 = CFAbsoluteTimeGetCurrent();
        if (tP293 - sPullLog293 > 3.0) {
            sPullLog293 = tP293;
            [self log:[NSString stringWithFormat:
                @"pull: %@ -> (%.1f,%.1f,%.1f) (same-dist %.0fm, crosshair %.0fpx)",
                best293.name.length ? best293.name : @"?",
                dest293.x, dest293.y, dest293.z, (double)distE294, (double)bestD293]];
        }
    }
}

// #293 — mass sentinel/oob spike = the ACCEPTED matrix is wrong (the
// 292 blanks persisted with vpFresh=YES). Drop the slot so the next
// beginFrameVP re-probes with per-slot validation vs the local head.
- (void)ffForceVPReprobe292 {
    static CFAbsoluteTime sLastForce293 = 0;
    CFAbsoluteTime nowF = CFAbsoluteTimeGetCurrent();
    if (nowF - sLastForce293 < 2.0) return;
    sLastForce293 = nowF;
    if (!_vpOK) return;
    _vpOK = NO; _vpNat = 0; _vpOff = 0;
    _vpStale = NO; _vpStaleAt = 0; _vpGoodAt = 0;
    _vpNextProbe = nowF;
    [self log:@"VP: mass sentinel/oob spike — forcing re-probe (wrong-slot suspect)"];
}

// ============================================================
// #254 — FOREIGN-HEAD CREDIT RING. ffPosePos rejects an off-column
// read ("latRej") even when the point IS a real head — just another
// body's: the pooled pose buffer answers with whoever the animator
// last processed (04:31 session: 3666 rejected reads while only 4 of
// 14 bodies ever got a measurement). A rejected read is offered to the
// body it IS over (unique column match ≤ 0.50 m — the same envelope
// ffHeadObserve enforces). Real coordinates only; the credit never
// synthesises a point, and an ambiguous column (two bodies) drops it.
typedef struct { FFVector3 head; uint64_t from; CFAbsoluteTime at; } FFForeignHead;
static FFForeignHead sForeign[12];
static int sForeignNext = 0;
static int sPoseCreditN = 0, sPoseForeignN = 0;

// ============================================================
// #254 — FOREIGN-HEAD CREDIT: "chỉ 4/14 địch có đầu đo được" while
// latRej threw away 3666 real reads per minute. A pooled pose buffer
// answers with ANOTHER body's head; the column gates correctly refuse
// to attribute it to the wrapper's owner — but the coordinate is still
// a real head the game produced and it belongs to the body it sits
// over. Offer it there: UNIQUE column match (≤ 0.50 m, the same
// envelope ffHeadObserve enforces), plausible dy, alive enemy. Two
// bodies sharing the column → drop (ambiguous), never guess.
- (void)ffCreditForeignHeads:(NSArray<FFPlayer *> *)players {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    for (int i = 0; i < 12; i++) {
        FFForeignHead *f = &sForeign[i];
        if (f->at <= 0) continue;
        if ((now - f->at) > 1.0) { f->at = 0; continue; }
        f->at = 0;
        FFPlayer *match = nil;
        int nMatch = 0;
        for (FFPlayer *b in players) {
            if (!b.alive || b.isTeammate) continue;
            float dx = f->head.x - b.worldPos.x;
            float dz = f->head.z - b.worldPos.z;
            if (dx * dx + dz * dz > 0.50f * 0.50f) continue;
            float dy = f->head.y - b.worldPos.y;
            if (dy <= 0.30f || dy >= 2.25f) continue;
            nMatch++;
            match = b;
        }
        if (nMatch != 1 || !match) {
            // #292 — ring-match fallback: a lagged pooled read belongs
            // to a body whose CURRENT column it has already left (the
            // 291 log: foreign=7386, credited=139 — movers/jumpers
            // never matched the live column). ffTrkLateMatch accepts
            // the point against the body's own feet HISTORY and plants
            // it on the live feet; require a UNIQUE owner.
            FFPlayer *rm292 = nil;
            int nRm292 = 0;
            float v3_292[3] = { f->head.x, f->head.y, f->head.z };
            for (FFPlayer *b in players) {
                if (!b.alive || b.isTeammate) continue;
                FFHeadTrk *st292 = ffTrkFor(b.address);
                if (!st292 || !st292->offOK) continue;
                FFVector3 rh292;
                FFVector3 bw292 = b.worldPos;   // struct property: copy out for the address
                if (ffTrkLateMatch(st292, v3_292, &bw292, now, &rh292, NULL)) {
                    nRm292++; rm292 = b;
                }
            }
            if (nRm292 == 1 && rm292) {
                FFVector3 rh292;
                FFVector3 rw292 = rm292.worldPos;
                if (ffTrkLateMatch(ffTrkFor(rm292.address), v3_292,
                                   &rw292, now, &rh292, NULL)) {
                    [self ffHeadObserve:rm292.address head:rh292
                                    feet:rm292.worldPos pose:rm292.pose];
                    sPoseCreditN++;
                }
            }
            continue;
        }
        [self ffHeadObserve:match.address head:f->head
                      feet:match.worldPos pose:match.pose];
        sPoseCreditN++;
        static CFAbsoluteTime sCrLogAt = 0;
        if (now - sCrLogAt > 2.0) {
            sCrLogAt = now;
            void (^hc)(NSString *) = self.logHandler;
            if (hc) hc([NSString stringWithFormat:
                @"posePos: CREDIT head=(%.2f,%.2f,%.2f) → %@ dy=%.2f "
                @"(credited=%d foreign=%d)",
                (double)f->head.x, (double)f->head.y, (double)f->head.z,
                match.name.length ? match.name : @"?",
                (double)(f->head.y - match.worldPos.y),
                sPoseCreditN, sPoseForeignN]);
        }
    }
}

// ============================================================
// #211 — SEEDED HEAD OFFSET FOR ANY BODY.
// The 22:42 log shows the rig path DOES return a remote head
// (`posePos: TrìnhqanwHai +0x710 head=(6.58,13.60,82.96) dy=1.34 dx=0.00
// dz=0.00` — dx/dz 0.00 = the point sits on the body's own column), but the
// tracker only ever polls the LOCKED body (`headTrk: fresh=0%` on every
// line, `hSrc=table` on every lock: the lock changes target every 1-2 s and
// the new body has no history). This accessor exposes the offset already
// measured for ANY body, so the aim can start from a real head instantly.
// ============================================================
- (BOOL)ffHeadOffFor:(uint64_t)addr off:(FFVector3 *)out ageS:(float *)age {
    if (!addr) return NO;
    for (int i = 0; i < FF_TRK_SLOTS; i++) {
        if (sTrk[i].ent != addr) continue;
        if (!sTrk[i].offOK) return NO;
        float a = (float)(CFAbsoluteTimeGetCurrent() - sTrk[i].offAt);
        // #219 — matches the tracker's 15 s carry (was 2.5 s): a body
        // whose chains only answer when it is close still gets its own
        // measured head offset re-attached to the live feet while far,
        // instead of dropping to the standing-height table.
        if (a < 0.f || a > 15.0f) return NO;
        if (out) *out = sTrk[i].off;
        if (age) *age = a;
        return YES;
    }
    return NO;
}

- (const char *)ffHeadSrcName {
    if (!sAimLockAddr) return "none";
    for (int i = 0; i < FF_TRK_SLOTS; i++) {
        if (sTrk[i].ent != sAimLockAddr) continue;
        if (sTrk[i].lastSrc == 0)
            return (CFAbsoluteTimeGetCurrent() - sTrk[i].lastAt < 3.0) ? "held" : "none";
        return (sTrk[i].lastSrc == 1) ? "meas" : "held";
    }
    return "none";
}

// ================================================================
// #239 — natBox239 PROBE: every hitbox candidate's native +0x80
// triple (centre hypothesis) + the next Vector3 @+0x8C (extent
// hypothesis), for the unresolved entity (`ent`) and the local
// player (`LOC`, head posePos-verified) as same-session reference.
// One line / 10 s per tag. This is the audit trail for PATH D:
// if LOC's winning candidate reads y ≈ posePos head dy (stand
// 1.34 → capsule centre ~1.4–1.55) the frame is body-root; if every
// triple is ~0.1 or ~25 the rung stays silent and we learn why.
// ================================================================
// #240 — PATH D height calibration: capsule CENTRE (raw +0x80 y, stand
// ≈1.60) minus head POINT (posePos dy, stand 1.34) ≈ +0.26. Learned live
// from the local player (both truths available there) by the probe below;
// applied to every body's PATH D height. 0 until first learned.
static float sPathDCal = 0.f;

// #244 — the (ptr,in) pair that won the last ffPosePos FRESH read, so the
// posePos log can name the chain that actually answered. Until now the
// line hard-coded "+0x710" whatever won, hiding that different bodies
// answer on different chains (FollowCamera +0x104/+0x114 vs the
// JNHPMNJDKEN wrappers +0xBB8/+0xF18/+0xF20).
static int sPoseWinPtr = 0x710, sPoseWinIn = 0x104;
static BOOL sPoseWinLate = NO;   // #245: last win was a ring-match replant

// #241 — pose-measured head heights per entity (ffPosePos records every
// FRESH success only — #242: the carry path used to re-record every tick,
// keeping a stale stance dy "fresh" forever and poisoning calibration).
// PATH D learns sPathDCal from the SAME body when
// both sources have answered recently: delta = poseDy − rawCentreY.
// (The #240 LOC route could never learn: the local player's candidate
// list has no single-capsule 1.60 entry — natBox239 LOC shows only
// bone-local ≈0.18 triples, so winY stayed −999 and cal stayed 0.00.)
static struct { uint64_t ent; float dy; CFAbsoluteTime at; } sPoseDyMap[16];
static int sPoseDyNext = 0;
static void ffPoseDyRecord(uint64_t ent, float dy) {
    if (!ent || !(dy > 0.20f && dy < 2.40f)) return;
    CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
    for (int i = 0; i < 16; i++)
        if (sPoseDyMap[i].ent == ent) {
            sPoseDyMap[i].dy = dy; sPoseDyMap[i].at = t; return;
        }
    int s = sPoseDyNext; sPoseDyNext = (sPoseDyNext + 1) & 15;
    sPoseDyMap[s].ent = ent; sPoseDyMap[s].dy = dy; sPoseDyMap[s].at = t;
}
static BOOL ffPoseDyLookup(uint64_t ent, float *dy) {
    for (int i = 0; i < 16; i++)
        if (sPoseDyMap[i].ent == ent &&
            CFAbsoluteTimeGetCurrent() - sPoseDyMap[i].at < 5.0) {
            if (dy) *dy = sPoseDyMap[i].dy;
            return YES;
        }
    return NO;
}

- (void)ffNatBoxProbe:(uint64_t)ent tag:(const char *)tag {
    if (!FFDiagVerbose()) return;   // #272 — natBox239 probe: served its purpose
    int slot = (tag && tag[0] == 'L') ? 1 : 0;   // separate throttle per tag
    static CFAbsoluteTime sNatAt[2] = {0, 0};
    CFAbsoluteTime tN = CFAbsoluteTimeGetCurrent();
    if (tN - sNatAt[slot] < 10.0) return;
    sNatAt[slot] = tN;
    if (!ent) return;
    FFMemory *mem = [FFMemory shared];
    uint64_t cands[10]; int cn = 0;
    uint64_t m1 = 0;
    if ([mem read:ent + OFF_PLAYER_HITBOX_SINGLE to:&m1 size:8] &&
        m1 > 0x100000000ULL && m1 < 0x800000000ULL) cands[cn++] = m1;
    uint64_t lst = 0;
    if ([mem read:ent + OFF_PLAYER_HITBOX_LIST to:&lst size:8] &&
        lst > 0x100000000ULL && lst < 0x800000000ULL) {
        uint64_t items = 0; int32_t sz = 0;
        if ([mem read:lst + 0x10 to:&items size:8] &&
            [mem read:lst + 0x18 to:&sz size:4] &&
            items > 0x100000000ULL && items < 0x800000000ULL &&
            sz > 0 && sz <= 32) {
            for (int i = 0; i < sz && cn < 10; i++) {
                uint64_t e = 0;
                if ([mem read:items + 0x20 + (uint64_t)i * 8 to:&e size:8] &&
                    e > 0x100000000ULL && e < 0x800000000ULL)
                    cands[cn++] = e;
            }
        }
    }
    NSMutableString *ms = [NSMutableString stringWithFormat:
        @"natBox239 %s e=0x%llX cands=%d ", tag, (unsigned long long)ent, cn];
    for (int ci = 0; ci < cn; ci++) {
        uint64_t nat = 0;
        if (![mem read:cands[ci] + OFF_MANAGED_CACHED_PTR to:&nat size:8] ||
            nat < 0x100000000ULL || nat > 0x800000000ULL) {
            [ms appendFormat:@"C%d:null ", ci];
            continue;
        }
        float b6[6] = {0.f, 0.f, 0.f, 0.f, 0.f, 0.f};
        [mem read:nat + 0x80 to:b6 size:24];   // +0x80 centre? + +0x8C extent?
        [ms appendFormat:@"C%d:(%.2f,%.2f,%.2f|%.2f,%.2f,%.2f) ",
                        ci, (double)b6[0], (double)b6[1], (double)b6[2],
                            (double)b6[3], (double)b6[4], (double)b6[5]];
    }
    void (^hn)(NSString *) = self.logHandler;
    if (hn) hn(ms);
}

// ============================================================================
// #257/#258 — THE ANIMATED HEAD HITBOX (dump.cs 1337059 + 1495229 + 1336283).
// Player+0x10D8 PEKMILBONFD : DanceGroupHitbox — two CapsuleColliders
// (+0x28 IMDNCALKGBP / +0x30 AAAEIOPIKLM), one of them THE head capsule
// (get_HeadCollider()), re-placed on the animated skeleton every frame.
// #258 — the 11:44 device log went SILENT on this path with no way to
// tell "dance object null" from "capsule null", and the dump's own
// hitbox colliders (0xBD8 BNEBOGAOHLN / 0xC00 List<CapsuleCollider>)
// proved ALIVE (natBox239 C1 reads a head-sized extent 0.07,0.18).
// So: (1) a probe line prints the WHOLE pointer chain every 60 s even
// when nothing resolves; (2) the scan also covers the 0xBD8/0xC00
// natives; (3) pointer hops go two deep (physx actor chains); (4) the
// candidate sweep stops after 6 empty passes instead of burning CPU
// forever. Serving rules are unchanged: a candidate proves itself only
// by moving with the feet across >= 3 ticks and (agreeing <= 0.30 m
// with a measured head >= once, or sitting unambiguously above the
// torso band dy >= 0.95 when nothing is measured).
// ============================================================================
typedef struct { int kind; int sub; uint64_t nat; } FFDanceSrc;
typedef struct {
    int      kind, sub;
    uint32_t off;
    int      hopN;
    uint32_t path[2];
    FFVector3 last;
    FFVector3 lastFeet;
    int      agree, measAgree;
    CFAbsoluteTime at;
} FFDanceCand;
static FFDanceCand sDc[12];
static int sDcN = 0;
static int sDcKind = -1, sDcSub = -1, sDcHopN = -1;
static uint32_t sDcOff = 0, sDcPath[2] = {0, 0};
static CFAbsoluteTime sDcSweepAt = 0, sDcDumpAt = 0, sDcLogAt = 0;
static int sDcSweepTry = 0;

static int ffDanceSrcs(FFMemory *mem, uint64_t ent, FFDanceSrc *out, int max) {
    int n = 0;
    uint64_t hb = 0;
    if ([mem read:ent + OFF_PLAYER_DANCE_HB to:&hb size:8] &&
        hb > 0x100000000ULL && hb < 0x800000000ULL) {
        for (int f = 0; f < 2 && n < max; f++) {
            uint64_t c = 0, nat = 0;
            if ([mem read:hb + (uint64_t)(f ? OFF_DANCE_CAP_B : OFF_DANCE_CAP_A)
                       to:&c size:8] &&
                c > 0x100000000ULL && c < 0x800000000ULL)
                [mem read:c + OFF_MANAGED_CACHED_PTR to:&nat size:8];
            if (nat > 0x100000000ULL && nat < 0x800000000ULL) {
                out[n].kind = 0; out[n].sub = f; out[n].nat = nat; n++;
            }
        }
    }
    uint64_t c0 = 0, nat0 = 0;
    if ([mem read:ent + OFF_PLAYER_HITBOX_SINGLE to:&c0 size:8] &&
        c0 > 0x100000000ULL && c0 < 0x800000000ULL)
        [mem read:c0 + OFF_MANAGED_CACHED_PTR to:&nat0 size:8];
    if (nat0 > 0x100000000ULL && nat0 < 0x800000000ULL) {
        out[n].kind = 1; out[n].sub = 0; out[n].nat = nat0; n++;
    }
    uint64_t lst = 0;
    if ([mem read:ent + OFF_PLAYER_HITBOX_LIST to:&lst size:8] &&
        lst > 0x100000000ULL && lst < 0x800000000ULL) {
        uint64_t items = 0; int32_t sz = 0;
        if ([mem read:lst + 0x10 to:&items size:8] &&
            [mem read:lst + 0x18 to:&sz size:4] &&
            items > 0x100000000ULL && items < 0x800000000ULL &&
            sz > 0 && sz <= 32) {
            for (int i = 0; i < sz && n < max; i++) {
                uint64_t e = 0, nat = 0;
                if ([mem read:items + 0x20 + (uint64_t)i * 8 to:&e size:8] &&
                    e > 0x100000000ULL && e < 0x800000000ULL)
                    [mem read:e + OFF_MANAGED_CACHED_PTR to:&nat size:8];
                if (nat > 0x100000000ULL && nat < 0x800000000ULL) {
                    out[n].kind = 2; out[n].sub = i; out[n].nat = nat; n++;
                }
            }
        }
    }
    return n;
}

static uint64_t ffDanceBase(FFMemory *mem, uint64_t nat, const uint32_t *path,
                            int hopN) {
    uint64_t base = nat;
    for (int h = 0; h < hopN; h++) {
        uint64_t t = 0;
        if (![mem read:base + path[h] to:&t size:8]) return 0;
        if (t < 0x100000000ULL || t > 0x800000000ULL) return 0;
        base = t;
    }
    return base;
}

// Scan one window for feet-anchored world triples (the candidate band).
static void ffDanceScanWin(const uint8_t *buf, int len,
                           FFDanceSrc s, int hopN, const uint32_t *path,
                           FFVector3 feet, CFAbsoluteTime now) {
    for (int o = 0; o + 12 <= len && sDcN < 12; o += 4) {
        float a, b, d;
        memcpy(&a, buf + o, 4); memcpy(&b, buf + o + 4, 4);
        memcpy(&d, buf + o + 8, 4);
        if (!isfinite(a) || !isfinite(b) || !isfinite(d)) continue;
        if (fabsf(a) < 0.01f && fabsf(b) < 0.01f && fabsf(d) < 0.01f) continue;
        if (fabsf(a) > 2000.f || fabsf(d) > 2000.f) continue;
        if (b < -100.f || b > 2000.f) continue;
        float dy = b - feet.y;
        float dx = a - feet.x, dz = d - feet.z;
        if (dy < 0.35f || dy > 2.35f) continue;
        if (dx * dx + dz * dz > 0.50f * 0.50f) continue;
        FFDanceCand *cc = &sDc[sDcN++];
        memset(cc, 0, sizeof(*cc));
        cc->kind = s.kind; cc->sub = s.sub;
        cc->off = (uint32_t)o; cc->hopN = hopN;
        for (int h = 0; h < hopN && h < 2; h++) cc->path[h] = path[h];
        cc->last = (FFVector3){ a, b, d };
        cc->lastFeet = feet; cc->at = now;
    }
}

// ============================================================================
// #261-#265 — THE HEAD-BONE MATRIX READ (user-verified transform
// offsets). 264 samp VERDICT (15:48:23 log):
//   matrixIndices[42] = 41 (remap REAL); entry tri (12,28,44) =
//   (0.00, 0.97, 0.00) — NOT world: LOCAL body-space offset. x/z ~ 0.
//   Compose check: feet(68.8,11.4,16.0) + (0,0.97,0) = (68.8,12.37,16)
//   vs measured head (68.83,12.78,15.96) — x/z within 3 cm! The
//   missing step is the game's own compose world = root + R * local.
// #265: (a) probe dumps the FULL 12 floats of entries 38..45 + the
//   y-profile of all 108 entries + every S buffer at idx — the head
//   entry (y ~ 1.34) becomes visible; (b) compose candidates
//   world = feet + local and world = feet + Ryaw(root quat) * local,
//   tri layouts (3,7,11) / (9,10,11) / (0,1,2) / (4,5,6).
//   COMPOSE IS HELD TO A STRICTER PROOF: it must agree <= 0.35 m with
//   the game's MEASURED head at least once (no dy-only escape) — a
//   composed point that does not match the game's own head never
//   serves. No fabricated coordinates, ever.
// ============================================================================
typedef struct {
    int      listSlot;      // S field holding the list ptr (0x18..0x60)
    int      remap;         // 1: idx = *(u32)(*(S+0x20) + idx*4)
    int      stride;        // 48, 64, 12, 16
    int      tri;           // 0:(3,7,11) 1:(12,13,14) 2:(0,1,2) 3:(9,10,11) 4:(4,5,6)
    int      compose;       // 0: raw world; 1: feet+local; 2: feet+Ryaw*local
} FFBmRecipe;
static const FFBmRecipe kBmR[] = {
    // — raw world candidates (264 table) —
    { 0x18, 1, 48, 0, 0 }, { 0x18, 0, 48, 0, 0 },
    { 0x18, 1, 64, 0, 0 }, { 0x18, 0, 64, 0, 0 },
    { 0x18, 1, 64, 1, 0 }, { 0x18, 0, 64, 1, 0 },
    { 0x18, 1, 48, 2, 0 }, { 0x18, 0, 48, 2, 0 },
    { 0x18, 1, 12, 0, 0 }, { 0x18, 0, 12, 0, 0 },
    { 0x20, 0, 48, 0, 0 }, { 0x20, 0, 64, 0, 0 },
    { 0x20, 0, 48, 2, 0 }, { 0x20, 0, 12, 0, 0 },
    { 0x28, 0, 48, 0, 0 }, { 0x28, 0, 64, 0, 0 },
    { 0x30, 0, 48, 0, 0 }, { 0x30, 0, 64, 0, 0 },
    { 0x48, 0, 48, 0, 0 }, { 0x48, 0, 64, 0, 0 },
    { 0x50, 0, 48, 0, 0 }, { 0x50, 0, 64, 0, 0 },
    { 0x60, 0, 48, 0, 0 }, { 0x60, 0, 64, 0, 0 },
    // — COMPOSE candidates (the 265 hypothesis) —
    { 0x18, 1, 48, 0, 1 }, { 0x18, 0, 48, 0, 1 },
    { 0x18, 1, 48, 3, 1 }, { 0x18, 0, 48, 3, 1 },
    { 0x18, 1, 48, 2, 1 }, { 0x18, 0, 48, 2, 1 },
    { 0x18, 1, 48, 4, 1 }, { 0x18, 0, 48, 4, 1 },
    { 0x18, 1, 64, 0, 1 }, { 0x18, 0, 64, 0, 1 },
    { 0x18, 1, 48, 0, 2 }, { 0x18, 0, 48, 0, 2 },
    { 0x18, 1, 48, 3, 2 }, { 0x18, 0, 48, 3, 2 },
};
#define KBM_RN ((int)(sizeof(kBmR) / sizeof(kBmR[0])))

typedef struct {
    int      rid;
    FFVector3 last;
    FFVector3 lastFeet;
    int      agree, measAgree;
    CFAbsoluteTime at;
} FFBoneMatCand;
static FFBoneMatCand sBm[8];
static int sBmN = 0;
static int sBmConf = -1;
static CFAbsoluteTime sBmDumpAt = 0, sBmSweepAt = 0, sBmLogAt = 0;
static int sBmSweepTry = 0;

static uint64_t ffBoneMatT(FFMemory *mem, uint64_t ent, uint64_t nodeOff,
                           uint64_t *outNode, uint64_t *outManaged) {
    uint64_t node = 0, t1 = 0, t2 = 0;
    if (outNode) *outNode = 0;
    if (outManaged) *outManaged = 0;
    if (![mem read:ent + nodeOff to:&node size:8]) return 0;
    if (node < 0x100000000ULL || node > 0x800000000ULL) return 0;
    if (outNode) *outNode = node;
    if ([mem read:node + OFF_NODE_TRANSFORM to:&t1 size:8] &&
        t1 > 0x100000000ULL && t1 < 0x800000000ULL) {
        if (outManaged) *outManaged = t1;
        if ([mem read:t1 + OFF_MANAGED_CACHED_PTR to:&t2 size:8] &&
            t2 > 0x100000000ULL && t2 < 0x800000000ULL)
            return t2;
        return t1;
    }
    return 0;
}

static int ffBmValid(float x, float y, float z) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return 0;
    if (fabsf(x) < 0.01f && fabsf(y) < 0.01f && fabsf(z) < 0.01f) return 0;
    if (fabsf(x) > 2000.f || fabsf(z) > 2000.f) return 0;
    if (y < -50.f || y > 300.f) return 0;   // #273
    return 1;
}

// Raw triple from one list entry. tri: 0:(3,7,11) 1:(12,13,14) 2:(0,1,2)
// 3:(9,10,11) 4:(4,5,6).
static int ffBmEntryTri(FFMemory *mem, uint64_t list, uint32_t idx,
                        int stride, int tri, FFVector3 *out) {
    if (stride == 12 || stride == 16) {
        float w[3];
        if (![mem read:list + (uint64_t)idx * (uint64_t)stride to:w size:12])
            return 0;
        if (!ffBmValid(w[0], w[1], w[2])) return 0;
        *out = (FFVector3){ w[0], w[1], w[2] };
        return 1;
    }
    if (stride == 48) {
        float m[12];
        if (![mem read:list + (uint64_t)idx * 48ULL to:m size:48]) return 0;
        float w[3];
        if (tri == 2)      { w[0] = m[0]; w[1] = m[1]; w[2] = m[2]; }
        else if (tri == 3) { w[0] = m[9]; w[1] = m[10]; w[2] = m[11]; }
        else if (tri == 4) { w[0] = m[4]; w[1] = m[5]; w[2] = m[6]; }
        else               { w[0] = m[3]; w[1] = m[7]; w[2] = m[11]; }
        if (!ffBmValid(w[0], w[1], w[2])) return 0;
        *out = (FFVector3){ w[0], w[1], w[2] };
        return 1;
    }
    float m[16];
    if (![mem read:list + (uint64_t)idx * 64ULL to:m size:64]) return 0;
    float w[3];
    if (tri == 1)      { w[0] = m[12]; w[1] = m[13]; w[2] = m[14]; }
    else if (tri == 2) { w[0] = m[0];  w[1] = m[1];  w[2] = m[2]; }
    else               { w[0] = m[3];  w[1] = m[7];  w[2] = m[11]; }
    if (!ffBmValid(w[0], w[1], w[2])) return 0;
    *out = (FFVector3){ w[0], w[1], w[2] };
    return 1;
}

// The game's own read, extended with the grounded compose:
// world = rootPos (+ Ryaw) * local. Returns the WORLD triple.
// ============================================================================
// #261-#267 — THE HEAD-BONE MATRIX READ (layout decoded by 263-266 probes)
//   node (TransformNode) +0x10 -> t1 (managed Transform) +0x10 -> T (native).
//   T: +0x38 = S (matrix holder), +0x40 = transformIndex; S: +0x18 matrixList
//   (108 x 48-byte LOCAL TRS entries), +0x20 matrixIndices (108 x u32).
//   Entry = [pos(3) pad | quat(4) | scale(3) pad] — 264/265 trap: the
//   (12,28,44) triple is (pad, quat.w, pad): the fake constant feet+1.00
//   (chest aim) came from quat.w of an unrotated bone.
//   Head world = FORWARD KINEMATICS: W = feet + sum(R_i * p_i) with R the
//   accumulated parent rotation. Two grounded chain sources, both proven
//   against measured heads before serving (measAgree <= 0.50 m, >= 2 ticks):
//     (a) parent walk — the trs sweep pins parent=+0x90 on the NATIVE
//         transform (266 walked t1+0x90, the managed object: 1 level only);
//     (b) named chain from the Player+0x16B8 bone dict (bone_Root, Root,
//         Bip01, bone_Hips, bone_Spine, bone_Neck, bone_Head — exact keys).
//   Unproven candidates never serve; if none prove, the ladder holds.
// ============================================================================

static NSString *ffBm12(FFMemory *mem, uint64_t a) {
    float f[12] = {0};
    [mem read:a to:f size:48];
    return [NSString stringWithFormat:
        @"(%.2f,%.2f,%.2f,%.2f|%.2f,%.2f,%.2f,%.2f|%.2f,%.2f,%.2f,%.2f)",
        (double)f[0], (double)f[1], (double)f[2], (double)f[3],
        (double)f[4], (double)f[5], (double)f[6], (double)f[7],
        (double)f[8], (double)f[9], (double)f[10], (double)f[11]];
}

#define FK_NCAND 10
typedef struct {
    uint64_t addr;
    FFVector3 last;
    FFVector3 lastFeet;
    int       agree[FK_NCAND];
    int       meas[FK_NCAND];
    int       structN;          // #271: distinct ticks of STRUCTURAL proof
    CFAbsoluteTime at;
} FkSlot;
static FkSlot sFk[32];
static int sFkN = 0;
// #271 — GLOBAL ALGORITHM PROOF. The chain-up compose must have matched
// REAL MEASURED HEADS (measAgree >= 3 ticks each) on at least TWO DISTINCT
// entities this session before the structural tier may serve anyone. This
// is the "confirmed on a second entity" bar: the rig family is validated
// on device, not assumed.
static uint64_t sFkProofEnt[4] = {0};
static int sFkProofN = 0;

// Named-dict cache (per entity): the 7 chain nodes.
static uint64_t sNkAddr = 0;
static uint64_t sNk[7];
static CFAbsoluteTime sNkAt = 0;

// One 48-byte local-TRS entry: position + unit quaternion.
static int ffBmEntry(FFMemory *mem, uint64_t list, uint32_t realIdx,
                     float pos[3], float quat[4]) {
    float f[12] = {0};
    if (!list || realIdx > 4096u) return 0;
    if (![mem read:list + (uint64_t)realIdx * 48ULL to:f size:48]) return 0;
    for (int i = 0; i < 12; i++) if (!isfinite(f[i])) return 0;
    float n2 = f[4]*f[4] + f[5]*f[5] + f[6]*f[6] + f[7]*f[7];
    if (n2 < 0.5f || n2 > 1.5f) return 0;
    pos[0] = f[0]; pos[1] = f[1]; pos[2] = f[2];
    quat[0] = f[4]; quat[1] = f[5]; quat[2] = f[6]; quat[3] = f[7];
    return 1;
}

// Native transform -> its matrix-list entry slot.
static int ffBmResolveN(FFMemory *mem, uint64_t Tn,
                        uint64_t *outList, uint32_t *outRi) {
    uint64_t S = 0, list = 0, inds = 0;
    uint32_t idx = 0, ri = 0;
    if (!Tn) return 0;
    if (![mem read:Tn + OFF_XFORM_MATRIX to:&S size:8]) return 0;
    if (S < 0x100000000ULL || S > 0x800000000ULL) return 0;
    if (![mem read:Tn + OFF_XFORM_INDEX to:&idx size:4]) return 0;
    if (idx > 4096u) return 0;
    if (![mem read:S + OFF_XFORM_MATRIX_LIST to:&list size:8]) return 0;
    if (list < 0x100000000ULL || list > 0x800000000ULL) return 0;
    if (![mem read:S + OFF_XFORM_MATRIX_INDICES to:&inds size:8]) return 0;
    if (inds < 0x100000000ULL || inds > 0x800000000ULL) return 0;
    if (![mem read:inds + (uint64_t)idx * 4ULL to:&ri size:4]) return 0;
    if (ri > 4096u) return 0;
    if (outList) *outList = list;
    if (outRi) *outRi = ri;
    return 1;
}

// Managed transform (t1) -> entry slot (via its native).
static int ffBmResolve(FFMemory *mem, uint64_t t1,
                       uint64_t *outList, uint32_t *outRi) {
    uint64_t Tn = 0;
    if (!t1) return 0;
    if (![mem read:t1 + OFF_MANAGED_CACHED_PTR to:&Tn size:8]) return 0;
    if (Tn < 0x100000000ULL || Tn > 0x800000000ULL) return 0;
    return ffBmResolveN(mem, Tn, outList, outRi);
}

static void ffBmQMul(const float a[4], const float b[4], float o[4]) {
    o[0] = a[3]*b[0] + a[0]*b[3] + a[1]*b[2] - a[2]*b[1];
    o[1] = a[3]*b[1] - a[0]*b[2] + a[1]*b[3] + a[2]*b[0];
    o[2] = a[3]*b[2] + a[0]*b[1] - a[1]*b[0] + a[2]*b[3];
    o[3] = a[3]*b[3] - a[0]*b[0] - a[1]*b[1] - a[2]*b[2];
}

static void ffBmQRot(const float q[4], const float v[3], float o[3]) {
    float u[3] = { q[0], q[1], q[2] };
    float s = q[3];
    float t[3] = {
        2.f * (u[1]*v[2] - u[2]*v[1]),
        2.f * (u[2]*v[0] - u[0]*v[2]),
        2.f * (u[0]*v[1] - u[1]*v[0]) };
    o[0] = v[0] + s*t[0] + (u[1]*t[2] - u[2]*t[1]);
    o[1] = v[1] + s*t[1] + (u[2]*t[0] - u[0]*t[2]);
    o[2] = v[2] + s*t[2] + (u[0]*t[1] - u[1]*t[0]);
}

// Compose levels stored ANCHOR-FIRST (root -> head): W = feet + sum R*p.
static int ffBmCompose(const float pos[][3], const float quat[][4], int n,
                       FFVector3 feet, FFVector3 *out) {
    if (n < 2 || n > 8) return 0;
    const float *tp = pos[0];            // root-like offset from entity
    if (fabsf(tp[0]) > 3.0f || fabsf(tp[2]) > 3.0f ||
        tp[1] < -2.0f || tp[1] > 4.0f) return 0;
    float W[3] = { feet.x, feet.y, feet.z };
    float R[4] = { 0.f, 0.f, 0.f, 1.f };
    for (int i = 0; i < n; i++) {
        float rp[3], rq[4];
        ffBmQRot(R, pos[i], rp);
        W[0] += rp[0]; W[1] += rp[1]; W[2] += rp[2];
        ffBmQMul(R, quat[i], rq);
        for (int k = 0; k < 4; k++) R[k] = rq[k];
    }
    if (!ffBmValid(W[0], W[1], W[2])) return 0;
    out->x = W[0]; out->y = W[1]; out->z = W[2];
    return 1;
}

// Parent walk from the head node. mode 0: parent ptr on the NATIVE
// transform (+0x90, the trs-validated field). mode 1: on the managed t1
// (the 266 walk). Levels are stored ANCHOR-FIRST on return.
static int ffBmWalk(FFMemory *mem, uint64_t headNode, int mode,
                    float pos[][3], float quat[][4],
                    uint32_t *riOut, NSMutableString *trace) {
    float tp[8][3], tq[8][4];
    uint32_t tr[8];
    int n = 0, anchor = 0;
    uint64_t t1 = 0, Tn = 0;
    if (!headNode) return 0;
    if (![mem read:headNode + OFF_NODE_TRANSFORM to:&t1 size:8]) return 0;
    if (t1 < 0x100000000ULL || t1 > 0x800000000ULL) return 0;
    if (![mem read:t1 + OFF_MANAGED_CACHED_PTR to:&Tn size:8]) return 0;
    if (Tn < 0x100000000ULL || Tn > 0x800000000ULL) return 0;
    while (n < 8) {
        uint64_t list = 0; uint32_t ri = 0;
        if (!ffBmResolveN(mem, Tn, &list, &ri)) break;
        if (!ffBmEntry(mem, list, ri, tp[n], tq[n])) break;
        tr[n] = ri;
        if (trace) [trace appendFormat:
            @" L%d/ri%u(%.2f,%.2f,%.2f)", n, (unsigned)ri,
            (double)tp[n][0], (double)tp[n][1], (double)tp[n][2]];
        n++;
        uint64_t par = 0;
        if (mode == 0) {
            if (![mem read:Tn + 0x90 to:&par size:8]) break;
        } else {
            if (![mem read:t1 + 0x90 to:&par size:8]) break;
        }
        if (par < 0x100000000ULL || par > 0x800000000ULL) { anchor = 1; break; }
        uint64_t l2 = 0; uint32_t r2 = 0;
        int ok = (mode == 0) ? ffBmResolveN(mem, par, &l2, &r2)
                             : ffBmResolve(mem, par, &l2, &r2);
        if (!ok) { anchor = 1; break; }
        if (mode == 0) { Tn = par; }
        else { t1 = par; [mem read:par + OFF_MANAGED_CACHED_PTR to:&Tn size:8]; }
    }
    if (!anchor || n < 2) {
        if (trace) [trace appendFormat:@" REJ(lv=%d anchor=%d)", n, anchor];
        return 0;
    }
    for (int i = 0; i < n; i++) {         // reverse to anchor-first
        int j = n - 1 - i;
        for (int k = 0; k < 3; k++) { pos[i][k] = tp[j][k]; }
        for (int k = 0; k < 4; k++) { quat[i][k] = tq[j][k]; }
        if (riOut) riOut[i] = tr[j];
    }
    return n;
}

// Named-chain nodes from the Player+0x16B8 bone dict. Order of kNames:
// 0 Root, 1 Bip01, 2 bone_Root, 3 bone_Hips, 4 bone_Spine, 5 bone_Neck,
// 6 bone_Head. Returns count found. Cached 2 s per entity.
static int ffBmNamedNodes(FFMemory *mem, uint64_t ent, uint64_t nkOut[7]) {
    static const char *kNames[7] = {
        "Root", "Bip01", "bone_Root", "bone_Hips",
        "bone_Spine", "bone_Neck", "bone_Head" };
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sNkAddr == ent && now - sNkAt < 2.0) {
        for (int i = 0; i < 7; i++) nkOut[i] = sNk[i];
        int c = 0;
        for (int i = 0; i < 7; i++) if (sNk[i]) c++;
        return c;
    }
    uint64_t nk[7] = {0};
    uint64_t helper = 0, dict = 0;
    int found = 0;
    if ([mem read:ent + OFF_PLAYER_BONE_HELPER to:&helper size:8] &&
        helper > 0x100000000ULL && helper < 0x800000000ULL &&
        [mem read:helper + OFF_BONE_HELPER_DICT to:&dict size:8] &&
        dict > 0x100000000ULL && dict < 0x800000000ULL) {
        int32_t count = 0;
        if ([mem read:dict + OFF_DICT_COUNT to:&count size:4] &&
            count > 0 && count <= 512) {
            uint64_t entries = 0;
            if ([mem read:dict + OFF_DICT_ENTRIES to:&entries size:8] &&
                entries > 0x100000000ULL && entries < 0x800000000ULL) {
                int32_t alen = 0;
                [mem read:entries + OFF_ARRAY_LENGTH to:&alen size:4];
                if (alen <= 0 || alen > 512) alen = count;
                if (alen > 512) alen = 512;
                for (int i = 0; i < alen && found < 7; i++) {
                    uint64_t k = 0, v = 0;
                    uint64_t e = entries + OFF_ARRAY_DATA +
                                 (uint64_t)i * OFF_DICT_ENTRY_STRIDE;
                    if (![mem read:e + OFF_DICT_ENTRY_KEY to:&k size:8]) continue;
                    if (![mem read:e + OFF_DICT_ENTRY_VALUE to:&v size:8]) continue;
                    if (k < 0x100000000ULL || k > 0x800000000ULL) continue;
                    if (v < 0x100000000ULL || v > 0x800000000ULL) continue;
                    NSString *s = [mem readIL2CPPString:k];
                    if (!s.length || s.length > 64) continue;
                    const char *cs = s.UTF8String;
                    if (!cs) continue;
                    for (int m = 0; m < 7; m++) {
                        if (nk[m]) continue;
                        if (strcmp(cs, kNames[m]) == 0) { nk[m] = v; found++; break; }
                    }
                }
            }
        }
    }
    sNkAddr = ent;
    sNkAt = now;
    for (int i = 0; i < 7; i++) { sNk[i] = nk[i]; nkOut[i] = nk[i]; }
    return found;
}

// Named-node -> its local TRS entry.
static int ffBmNodeLevel(FFMemory *mem, uint64_t node,
                         float pos[3], float quat[4], uint32_t *outRi) {
    uint64_t t1 = 0;
    if (!node) return 0;
    if (![mem read:node + OFF_NODE_TRANSFORM to:&t1 size:8]) return 0;
    if (t1 < 0x100000000ULL || t1 > 0x800000000ULL) return 0;
    uint64_t list = 0; uint32_t ri = 0;
    if (!ffBmResolve(mem, t1, &list, &ri)) return 0;
    if (outRi) *outRi = ri;
    return ffBmEntry(mem, list, ri, pos, quat);
}

// m_boneRoot — dump.cs UIAvatarBoneNodeAdapter.m_boneRoot @ helper+0x18:
// the rig-root managed Transform, the level ABOVE the named bones
// (helper = Player+0x16B8; dict @ helper+0x10, root @ helper+0x18).
static int ffBmRootLevel(FFMemory *mem, uint64_t ent,
                         float pos[3], float quat[4], uint32_t *outRi) {
    uint64_t helper = 0, root = 0;
    if (![mem read:ent + OFF_PLAYER_BONE_HELPER to:&helper size:8]) return 0;
    if (helper < 0x100000000ULL || helper > 0x800000000ULL) return 0;
    if (![mem read:helper + 0x18 to:&root size:8]) return 0;
    if (root < 0x100000000ULL || root > 0x800000000ULL) return 0;
    uint64_t list = 0; uint32_t ri = 0;
    if (!ffBmResolve(mem, root, &list, &ri)) return 0;
    return ffBmEntry(mem, list, ri, pos, quat);
}

// #269 — THE REAL FK COMPOSE, grounded in the 268 bmHop device probe:
// matrixIndices[] is the game's own PARENT-LINK chain over the 48-byte
// TRS entries (int32, -1 = end). Starting at a node's own entry
// (T+0x40) and applying each level's FULL TRS — pos + quat + SCALE —
// while following inds[] walks the bone UP to the chain root, and that
// root entry carries the entity's WORLD transform (measured on device:
// e0.pos == worldPos to 0.05 m, e0.quat == world yaw). The accumulated
// result IS the bone's world position — the exact computation the game
// itself performs. No feet anchor, no constants: pure game data. The
// terminal entry is verified against THIS entity's feet (<= 2.0 m) so a
// foreign / unanchored matrix list can never pass.

// ============================================================
// #272 — THE FK BULK WALK. Same disease as posExtIdx: the chain-up did
// TWO vm_reads PER HOP (~27 syscalls per call, called per candidate x
// per entity x tick). Same cure, ZERO math changes: cache the node's
// resolved topology (list/inds pointers + the parent-index chain —
// stable while the body lives) for 1 s and read the whole list block
// in ONE vm_read per call. All original guards stay (per-entry quat
// norm, finite, terminal-vs-feet anchor <= 2.0 m) — a stale or torn
// cache only FAILS them and falls back to the full resolve below.
// sFkTopoLock: the ESP roster refresh and the aim queue's ladder both
// call this concurrently for DIFFERENT entities.
// ============================================================
typedef struct {
    uint64_t node, list, inds;
    uint32_t idx;
    int nChain;
    int32_t chain[26];
    int32_t term;
    CFAbsoluteTime at;
} FkTopo;
static FkTopo sFkTopo[32];
static atomic_flag sFkTopoLock;   // #272: static storage = zero-init = clear (C11 7.17.8)

// compose the FK chain-up from a list buffer. chain[0] = the node's own
// entry, then each parent link. Math is byte-identical to the pre-272
// per-hop loop (full TRS: pos + quat + scale, correct-sign rotation).
static int ffFkComposeBuf(const float *lb, int lbN, const int32_t *chain,
                          int nChain, FFVector3 feet, FFVector3 *out,
                          int *lvOut, float *anchorDist) {
    if (nChain < 2 || chain[0] < 0 || chain[0] >= lbN) return 0;
    const float *e0 = lb + (size_t)chain[0] * 12;
    float res[3] = { e0[0], e0[1], e0[2] };
    int lv = 1;
    int32_t last = chain[0];
    for (int k = 1; k < nChain; k++) {
        int32_t ti = chain[k];
        if (ti < 0 || ti >= lbN) return 0;
        const float *m48 = lb + (size_t)ti * 12;
        float px = m48[0], py = m48[1], pz = m48[2];
        float rx = m48[4], ry = m48[5], rz = m48[6], rw = m48[7];
        float sx = m48[8], sy = m48[9], sz = m48[10];
        float qn = rx * rx + ry * ry + rz * rz + rw * rw;
        if (!(qn > 0.5f && qn < 1.5f)) return 0;
        float vx = res[0] * sx, vy = res[1] * sy, vz = res[2] * sz;
        float tx = vx * (1.f - 2.f * ry * ry - 2.f * rz * rz)
                 + vy * (2.f * rx * ry - 2.f * rw * rz)
                 + vz * (2.f * rx * rz + 2.f * rw * ry);
        float ty = vx * (2.f * rx * ry + 2.f * rw * rz)
                 + vy * (1.f - 2.f * rx * rx - 2.f * rz * rz)
                 + vz * (2.f * ry * rz - 2.f * rw * rx);
        float tz = vx * (2.f * rx * rz - 2.f * rw * ry)
                 + vy * (2.f * ry * rz + 2.f * rw * rx)
                 + vz * (1.f - 2.f * rx * rx - 2.f * ry * ry);
        res[0] = px + tx; res[1] = py + ty; res[2] = pz + tz;
        last = ti;
        lv++;
    }
    if (lv < 2) return 0;
    if (!isfinite(res[0]) || !isfinite(res[1]) || !isfinite(res[2])) return 0;
    // world-anchor check: the chain's TERMINAL entry must carry this
    // entity's own world position (measured: entry0.pos == feet).
    if (last < 0 || last >= lbN) return 0;
    const float *tp = lb + (size_t)last * 12;
    float ax = tp[0] - feet.x, ay = tp[1] - feet.y, az = tp[2] - feet.z;
    float ad = sqrtf(ax * ax + ay * ay + az * az);
    if (!(ad <= 2.0f)) return 0;
    out->x = res[0]; out->y = res[1]; out->z = res[2];
    if (lvOut) *lvOut = lv;
    if (anchorDist) *anchorDist = ad;
    return 1;
}

static int ffBmChainUp(FFMemory *mem, uint64_t node, FFVector3 feet,
                       FFVector3 *out, int *lvOut, float *anchorDist) {
    if (!node) return 0;

    // ---- #272 WARM WALK: cached topology → ONE vm_read of the list ----
    {
        FkTopo hc; BOOL have = NO;
        while (atomic_flag_test_and_set(&sFkTopoLock)) { /* spin */ }
        for (int i = 0; i < 32; i++) {
            if (sFkTopo[i].node == node) { hc = sFkTopo[i]; have = YES; break; }
        }
        atomic_flag_clear(&sFkTopoLock);
        if (have) {
            CFAbsoluteTime nowF = CFAbsoluteTimeGetCurrent();
            BOOL cOK = (nowF - hc.at <= 1.0) && hc.list && hc.inds &&
                       hc.idx < 64 && hc.term >= 0 && hc.term < 64 &&
                       hc.nChain >= 2 && hc.nChain <= 26;
            int32_t chain2[26]; int maxI = (int)hc.idx;
            for (int k = 0; cOK && k < hc.nChain; k++) {
                chain2[k] = hc.chain[k];
                if (chain2[k] > maxI) maxI = chain2[k];
            }
            if (cOK && maxI < 64) {
                float lb[64 * 12];
                if ([mem read:hc.list to:lb size:sizeof(lb)] &&
                    ffFkComposeBuf(lb, 64, chain2, hc.nChain, feet, out, lvOut, anchorDist))
                    return 1;
            }
            while (atomic_flag_test_and_set(&sFkTopoLock)) { /* spin */ }
            for (int i = 0; i < 32; i++)
                if (sFkTopo[i].node == node) { sFkTopo[i].node = 0; break; }
            atomic_flag_clear(&sFkTopoLock);
        }
    }
    uint64_t t1 = 0, T = 0, S = 0, list = 0, inds = 0;
    uint32_t idx = 0;
    if (![mem read:node + OFF_NODE_TRANSFORM to:&t1 size:8]) return 0;
    if (t1 < 0x100000000ULL || t1 > 0x800000000ULL) return 0;
    if (![mem read:t1 + OFF_MANAGED_CACHED_PTR to:&T size:8]) return 0;
    if (T < 0x100000000ULL || T > 0x800000000ULL) return 0;
    if (![mem read:T + OFF_XFORM_MATRIX to:&S size:8]) return 0;
    if (![mem read:T + OFF_XFORM_INDEX to:&idx size:4]) return 0;
    if (S < 0x100000000ULL || S > 0x800000000ULL) return 0;
    if (idx > 4096u) return 0;
    if (![mem read:S + OFF_XFORM_MATRIX_LIST to:&list size:8]) return 0;
    if (![mem read:S + OFF_XFORM_MATRIX_INDICES to:&inds size:8]) return 0;
    if (list < 0x100000000ULL || list > 0x800000000ULL ||
        inds < 0x100000000ULL || inds > 0x800000000ULL) return 0;

    // #272 — BULK WALK: parent chain from ONE inds-block read, then
    // compose from ONE list-block read (was 2 syscalls PER HOP). Any
    // index >= 64, failed read or failed guard falls straight into the
    // ORIGINAL per-hop loop below, unchanged.
    if (idx < 64) {
        int32_t chain[26]; int nChain = 0; BOOL bulkOK = NO;
        chain[nChain++] = (int32_t)idx;
        int32_t ib[64];
        if ([mem read:inds to:ib size:sizeof(ib)]) {
            int32_t ti = ib[idx]; int hops = 0;
            bulkOK = YES;
            while (ti >= 0 && hops++ < 24) {
                if (ti >= 64 || nChain >= 26) { bulkOK = NO; break; }
                chain[nChain++] = ti;
                ti = ib[ti];
            }
            if (ti >= 0) bulkOK = NO;
        }
        if (bulkOK) {
            int maxI = chain[0];
            for (int k = 1; k < nChain; k++) if (chain[k] > maxI) maxI = chain[k];
            float lb[64 * 12];
            if (maxI >= 64 || ![mem read:list to:lb size:sizeof(lb)]) bulkOK = NO;
            else if (ffFkComposeBuf(lb, 64, chain, nChain, feet, out, lvOut, anchorDist)) {
                // warm-cache this topology for the node
                while (atomic_flag_test_and_set(&sFkTopoLock)) { /* spin */ }
                int slot = 0; CFAbsoluteTime oldA = sFkTopo[0].at;
                for (int i = 0; i < 32; i++) {
                    if (sFkTopo[i].node == node) { slot = i; break; }
                    if (sFkTopo[i].at < oldA) { oldA = sFkTopo[i].at; slot = i; }
                }
                FkTopo *cc = &sFkTopo[slot];
                cc->node = node; cc->list = list; cc->inds = inds; cc->idx = idx;
                cc->nChain = nChain; cc->term = chain[nChain - 1];
                for (int k = 0; k < nChain && k < 26; k++) cc->chain[k] = chain[k];
                cc->at = CFAbsoluteTimeGetCurrent();
                atomic_flag_clear(&sFkTopoLock);
                return 1;
            }
        }
    }

    float ent48[12];
    if (![mem read:list + (uint64_t)idx * 48ULL to:ent48 size:48]) return 0;
    float res[3] = { ent48[0], ent48[1], ent48[2] };
    int32_t ti = 0;
    if (![mem read:inds + (uint64_t)idx * 4ULL to:&ti size:4]) return 0;
    int lv = 1, hops = 0;
    int32_t last = (int32_t)idx;
    BOOL okc = YES;
    while (ti >= 0 && hops++ < 24) {
        if (ti > 4096) { okc = NO; break; }
        float m48[12];
        if (![mem read:list + (uint64_t)ti * 48ULL to:m48 size:48]) { okc = NO; break; }
        float px = m48[0], py = m48[1], pz = m48[2];
        float rx = m48[4], ry = m48[5], rz = m48[6], rw = m48[7];
        float sx = m48[8], sy = m48[9], sz = m48[10];
        float qn = rx * rx + ry * ry + rz * rz + rw * rw;
        if (!(qn > 0.5f && qn < 1.5f)) { okc = NO; break; }
        float vx = res[0] * sx, vy = res[1] * sy, vz = res[2] * sz;
        float tx = vx * (1.f - 2.f * ry * ry - 2.f * rz * rz)
                 + vy * (2.f * rx * ry - 2.f * rw * rz)
                 + vz * (2.f * rx * rz + 2.f * rw * ry);
        float ty = vx * (2.f * rx * ry + 2.f * rw * rz)
                 + vy * (1.f - 2.f * rx * rx - 2.f * rz * rz)
                 + vz * (2.f * ry * rz - 2.f * rw * rx);
        float tz = vx * (2.f * rx * rz - 2.f * rw * ry)
                 + vy * (2.f * ry * rz + 2.f * rw * rx)
                 + vz * (1.f - 2.f * rx * rx - 2.f * ry * ry);
        res[0] = px + tx; res[1] = py + ty; res[2] = pz + tz;
        last = ti;
        lv++;
        int32_t nt = -1;
        if (![mem read:inds + (uint64_t)ti * 4ULL to:&nt size:4]) break;
        ti = nt;
    }
    if (!okc || lv < 2) return 0;
    if (!isfinite(res[0]) || !isfinite(res[1]) || !isfinite(res[2])) return 0;
    // world-anchor check: the chain's TERMINAL entry must carry this
    // entity's own world position (measured: entry0.pos == feet).
    float tpos[3];
    if (![mem read:list + (uint64_t)last * 48ULL to:tpos size:12]) return 0;
    float ax = tpos[0] - feet.x, ay = tpos[1] - feet.y, az = tpos[2] - feet.z;
    float ad = sqrtf(ax * ax + ay * ay + az * az);
    if (!(ad <= 2.0f)) return 0;
    out->x = res[0]; out->y = res[1]; out->z = res[2];
    if (lvOut) *lvOut = lv;
    if (anchorDist) *anchorDist = ad;
    return 1;
}

- (BOOL)ffBoneMatHeadFor:(uint64_t)ent feet:(FFVector3)feet out:(FFVector3 *)out {
    if (!ent || !out) return NO;
    FFMemory *mem = [FFMemory shared];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    uint64_t node = 0, t1 = 0;
    uint64_t T = ffBoneMatT(mem, ent, OFF_PLAYER_HEAD_NODE, &node, &t1);
    if (!T || !node) return NO;

    uint64_t nk[7] = {0};
    ffBmNamedNodes(mem, ent, nk);

    // ---- RAW probe — 60 s cadence + once per NEW entity (capped) ----
    static uint64_t sBmSeen[12];
    static int sBmSeenN = 0, sBmSeenCap = 0;
    int isNew = 1;
    for (int i = 0; i < sBmSeenN; i++) if (sBmSeen[i] == ent) { isNew = 0; break; }
    if (isNew && sBmSeenN < 12) sBmSeen[sBmSeenN++] = ent;
    if (isNew && sBmSeenCap >= 12) isNew = 0;
    if (isNew) sBmSeenCap++;
    if (FFDiagVerbose() && (now - sBmDumpAt > 60.0 || isNew)) {   // #272 — kills boneMatProbe/bmE*/bmPY/bmNode*/bmWalk*/bmPar/bmRoot/bmNodes/bmHop (22 lines per new entity)
        sBmDumpAt = now;
        uint64_t S = 0, list = 0, inds = 0;
        uint32_t idx = 0, ri = 0;
        [mem read:T + OFF_XFORM_MATRIX to:&S size:8];
        [mem read:T + OFF_XFORM_INDEX to:&idx size:4];
        if (S) {
            [mem read:S + OFF_XFORM_MATRIX_LIST to:&list size:8];
            [mem read:S + OFF_XFORM_MATRIX_INDICES to:&inds size:8];
        }
        if (inds > 0x100000000ULL && inds < 0x800000000ULL)
            [mem read:inds + (uint64_t)idx * 4ULL to:&ri size:4];
        void (^hd)(NSString *) = self.logHandler;
        if (hd) hd([NSString stringWithFormat:
            @"boneMatProbe: e=0x%llX node=0x%llX t1=0x%llX T=0x%llX S=0x%llX "
            @"idx=%u remap=%u list=0x%llX nk=%d%d%d%d%d%d%d",
            (unsigned long long)ent, (unsigned long long)node,
            (unsigned long long)t1, (unsigned long long)T,
            (unsigned long long)S, (unsigned)idx, (unsigned)ri,
            (unsigned long long)list,
            nk[0] ? 1 : 0, nk[1] ? 1 : 0, nk[2] ? 1 : 0, nk[3] ? 1 : 0,
            nk[4] ? 1 : 0, nk[5] ? 1 : 0, nk[6] ? 1 : 0]);
        if (list > 0x100000000ULL && list < 0x800000000ULL && idx < 4096u) {
            for (uint32_t k = 38u; k < 46u; k++) {
                if (!hd) break;
                hd([NSString stringWithFormat:
                    @"bmE%u: %@", k, ffBm12(mem, list + (uint64_t)k * 48ULL)]);
            }
            NSMutableString *ys = [NSMutableString stringWithString:@"bmPY(localY):"];
            for (uint32_t k = 0; k < 108u; k++) {
                float y = 0.f;
                [mem read:list + (uint64_t)k * 48ULL + 4ULL to:&y size:4];
                [ys appendFormat:@" %u=%.2f", k, (double)y];
            }
            if (hd) hd(ys);
        }
        // The named skeleton map: name -> entry -> local TRS.
        static const char *kNm[7] = {
            "Root", "Bip01", "bone_Root", "bone_Hips",
            "bone_Spine", "bone_Neck", "bone_Head" };
        for (int m = 0; m < 7; m++) {
            if (!hd) break;
            if (!nk[m]) { hd([NSString stringWithFormat:@"bmNode %s: -", kNm[m]]); continue; }
            float p[3] = {0}, q[4] = {0};
            uint32_t r = 0;
            if (ffBmNodeLevel(mem, nk[m], p, q, &r)) {
                hd([NSString stringWithFormat:
                    @"bmNode %s: n=0x%llX ri%u pos=(%.2f,%.2f,%.2f) "
                    @"q=(%.2f,%.2f,%.2f,%.2f)",
                    kNm[m], (unsigned long long)nk[m], (unsigned)r,
                    (double)p[0], (double)p[1], (double)p[2],
                    (double)q[0], (double)q[1], (double)q[2], (double)q[3]]);
            } else {
                hd([NSString stringWithFormat:
                    @"bmNode %s: n=0x%llX (no entry)", kNm[m],
                    (unsigned long long)nk[m]]);
            }
        }
        // Parent-pointer probe: which +0x90 walks?
        uint64_t parT = 0, parT1 = 0;
        [mem read:T + 0x90 to:&parT size:8];
        [mem read:t1 + 0x90 to:&parT1 size:8];
        NSMutableString *trN = [NSMutableString stringWithString:@"bmWalkN:"];
        float wp[8][3], wq[8][4];
        int ln = ffBmWalk(mem, node, 0, wp, wq, NULL, trN);
        FFVector3 fw;
        if (ln >= 2) ffBmCompose(wp, wq, ln, feet, &fw);
        [trN appendFormat:@" -> lv=%d", ln];
        if (hd) hd(trN);
        NSMutableString *trM = [NSMutableString stringWithString:@"bmWalkM:"];
        int lm = ffBmWalk(mem, node, 1, wp, wq, NULL, trM);
        [trM appendFormat:@" -> lv=%d", lm];
        if (hd) hd(trM);
        if (hd) hd([NSString stringWithFormat:
            @"bmPar: T+90=0x%llX t1+90=0x%llX",
            (unsigned long long)parT, (unsigned long long)parT1]);
        // m_boneRoot level (dump.cs UIAvatarBoneNodeAdapter.m_boneRoot @0x18).
        {
            float rrp[3] = {0}, rrq[4] = {0};
            uint32_t rri2 = 0;
            int hasR = ffBmRootLevel(mem, ent, rrp, rrq, &rri2);
            if (hd) hd([NSString stringWithFormat:
                @"bmRoot: %s ri%u pos=(%.2f,%.2f,%.2f) q=(%.2f,%.2f,%.2f,%.2f)",
                hasR ? "OK" : "NO", (unsigned)rri2,
                (double)rrp[0], (double)rrp[1], (double)rrp[2],
                (double)rrq[0], (double)rrq[1], (double)rrq[2], (double)rrq[3]]);
        }
        // #269 chain-up compose — the game's own parent-link walk.
        {
            FFVector3 wU; int lvU = 0; float adU = -1.f;
            if (ffBmChainUp(mem, node, feet, &wU, &lvU, &adU) && hd)
                hd([NSString stringWithFormat:
                    @"bmUp0: OK lv=%d ad=%.2f head=(%.2f,%.2f,%.2f) dy=%.2f",
                    lvU, (double)adU, (double)wU.x, (double)wU.y, (double)wU.z,
                    (double)(wU.y - feet.y)]);
            else if (hd)
                hd(@"bmUp0: REJ");
            if (nk[6]) {
                FFVector3 wD; int lvD = 0; float adD = -1.f;
                if (ffBmChainUp(mem, nk[6], feet, &wD, &lvD, &adD) && hd)
                    hd([NSString stringWithFormat:
                        @"bmUp1: OK lv=%d ad=%.2f head=(%.2f,%.2f,%.2f) dy=%.2f",
                        lvD, (double)adD, (double)wD.x, (double)wD.y,
                        (double)wD.z, (double)(wD.y - feet.y)]);
                else if (hd)
                    hd(@"bmUp1: REJ");
            }
        }
        // named-skeleton one-liner (compact: every paste should capture it).
        if (hd) {
            NSMutableString *nd = [NSMutableString stringWithString:@"bmNodes:"];
            for (int m = 0; m < 7; m++) {
                float p[3] = {0}, q[4] = {0};
                uint32_t r = 0;
                if (nk[m] && ffBmNodeLevel(mem, nk[m], p, q, &r))
                    [nd appendFormat:@" %s=ri%u(%.2f,%.2f,%.2f)", kNm[m],
                     (unsigned)r, (double)p[0], (double)p[1], (double)p[2]];
                else
                    [nd appendFormat:@" %s=-", kNm[m]];
            }
            hd(nd);
        }
        // matrixIndices PARENT-LINK chain from the head's own entry
        // (the Fl0rk compose walks ti = matrixIndices[ti]; -1 = root).
        if (hd && inds > 0x100000000ULL && inds < 0x800000000ULL &&
            idx < 4096u && list > 0x100000000ULL && list < 0x800000000ULL) {
            NSMutableString *hp = [NSMutableString stringWithString:@"bmHop:"];
            int32_t ti = (int32_t)idx;
            int hh = 0;
            while (hh < 10 && ti >= 0 && ti < 4096) {
                [hp appendFormat:@" e%d=%@", ti, ffBm12(mem, list + (uint64_t)ti * 48ULL)];
                int32_t nt = -2;
                if (![mem read:inds + (uint64_t)ti * 4ULL to:&nt size:4]) break;
                ti = nt;
                hh++;
            }
            [hp appendFormat:@" end%d", ti];
            hd(hp);
        }
    }

    // ---- #269 candidates: THE GAME'S OWN CHAIN-UP COMPOSE ------------
    // c0 = head node (Player+0x720), c1 = dict bone_Head node, c2 = the
    // other head transform (Player+0x718). Each walks the matrixIndices
    // parent links UP to the world entry (ffBmChainUp) — the exact
    // computation the game performs. No anchor math, no constants.
    float cp[FK_NCAND][8][3], cq[FK_NCAND][8][4];
    int clv[FK_NCAND];
    FFVector3 cw[FK_NCAND];
    int cok[FK_NCAND];
    float cAd[FK_NCAND];
    for (int c = 0; c < FK_NCAND; c++) {
        clv[c] = 0; cok[c] = 0; cAd[c] = -1.f;
        memset(cp[c], 0, sizeof(cp[c]));
        memset(cq[c], 0, sizeof(cq[c]));
    }
    {
        int lvA = 0, lvB = 0;
        float adA = -1.f, adB = -1.f;
        FFVector3 wA, wB;
        // #270 — c2 (Player+0x718 chain) REMOVED: on device it composed a
        // point at dy 0.66-0.86 (chest level) — close enough to a
        // crouched measured head to pass measAgree (<=0.50 m) and thus
        // a real risk of serving the CHEST. Only the two verified
        // head-node paths remain (they agreed to 0.00 m on every entity).
        if (ffBmChainUp(mem, node, feet, &wA, &lvA, &adA)) {
            cw[0] = wA; clv[0] = lvA; cok[0] = 1; cAd[0] = adA;
        }
        if (nk[6] && ffBmChainUp(mem, nk[6], feet, &wB, &lvB, &adB)) {
            cw[1] = wB; clv[1] = lvB; cok[1] = 1; cAd[1] = adB;
        }
    }

    FFVector3 meas; float mAge = 1e9f;
    BOOL hasM = [self ffLastHeadFor:ent head:&meas ageS:&mAge];
    int measFresh = (hasM && mAge < 3.f);

    int distinct = 0;
    int slot = -1;
    for (int i = 0; i < sFkN; i++) if (sFk[i].addr == ent) { slot = i; break; }
    if (slot < 0) {
        if (sFkN >= 32) {
            // #270 — evict the LEAST RECENTLY UPDATED slot, not FIFO:
            // with 14+ entities the old 8-slot table wiped proof
            // progress before the second agreeing tick could land.
            int victim = 0;
            for (int i = 1; i < sFkN; i++)
                if (sFk[i].at < sFk[victim].at) victim = i;
            slot = victim;
        } else {
            slot = sFkN++;
        }
        memset(&sFk[slot], 0, sizeof(FkSlot));
        sFk[slot].addr = ent;
    }
    distinct = (now - sFk[slot].at > 0.25);
    FFVector3 best; int bestC = -1, bestAgree = 0;
    int crossOK = 1;   // #271: hoisted — used by Tier B after the loop

    for (int c = 0; c < FK_NCAND; c++) {
        if (!cok[c]) {
            if (clv[c] < 2) continue;
            if (!ffBmCompose(cp[c], cq[c], clv[c], feet, &cw[c])) continue;
            cok[c] = 1;
        }
        double dx = (double)cw[c].x - (double)feet.x;
        double dz = (double)cw[c].z - (double)feet.z;
        double dy = (double)cw[c].y - (double)feet.y;
        double lat = hypot(dx, dz);
        int inBand = (dy >= 0.28 && dy <= 2.35 && lat <= 0.75);
        // #270 — structural cross-check: the two head-node paths must
        // agree with EACH OTHER (<=0.25 m) or neither may prove — an
        // unusual skeleton layout holds instead of serving.
        if (cok[0] && cok[1]) {
            double xdx = (double)cw[0].x - (double)cw[1].x;
            double xdy = (double)cw[0].y - (double)cw[1].y;
            double xdz = (double)cw[0].z - (double)cw[1].z;
            if (xdx * xdx + xdy * xdy + xdz * xdz > 0.0625) crossOK = 0;
        }
        int measAgree = (hasM && mAge < 30.f &&
            (double)((cw[c].x-meas.x)*(cw[c].x-meas.x) +
                     (cw[c].y-meas.y)*(cw[c].y-meas.y) +
                     (cw[c].z-meas.z)*(cw[c].z-meas.z)) <= 0.25);
        if (inBand && measAgree && distinct && crossOK) {
            if (sFk[slot].agree[c] < 99) sFk[slot].agree[c]++;
            if (sFk[slot].meas[c] < 99) sFk[slot].meas[c]++;
            // #271 — register this entity as an on-device PROOF of the
            // compose algorithm (real measured head matched, >=3 ticks).
            if (sFk[slot].meas[c] >= 3 && sFkProofN < 4) {
                int seen = 0;
                for (int i = 0; i < sFkProofN; i++)
                    if (sFkProofEnt[i] == ent) { seen = 1; break; }
                if (!seen) sFkProofEnt[sFkProofN++] = ent;
            }
        }
        // #271 — STRUCTURAL PROOF TICKS (the entity's OWN skeleton data,
        // no external reference): the world anchor (terminal entry ==
        // this entity's feet, measured ad=0.00 on device), the c0/c1
        // cross-check and the head band all hold on a distinct tick.
        if (c == 0 && distinct && crossOK && inBand &&
            cAd[0] >= 0.f && cAd[0] <= 0.35f) {
            if (sFk[slot].structN < 99) sFk[slot].structN++;
        }
        // runtime sanity: a fresh measured head far from a proven compose
        // (teleport / respawn) demotes the candidate back to unproven.
        if (measFresh &&
            (double)((cw[c].x-meas.x)*(cw[c].x-meas.x) +
                     (cw[c].y-meas.y)*(cw[c].y-meas.y) +
                     (cw[c].z-meas.z)*(cw[c].z-meas.z)) > 0.7225 &&
            sFk[slot].agree[c] > 1) {
            sFk[slot].agree[c] = 1;
        }
        if (sFk[slot].agree[c] >= 2 && sFk[slot].meas[c] >= 1 &&
            crossOK && sFk[slot].agree[c] > bestAgree) {
            bestAgree = sFk[slot].agree[c];
            bestC = c;
            best = cw[c];
        }
    }
    // #271 — TIER B: STRUCTURAL PROOF. Entities whose measured-head
    // reference never arrives (the tracker only measures the current
    // target; posePos answers foreign for most bodies) could never
    // accrue Tier A — the 20:38 log showed a perfect compose (dy=1.13,
    // ad=0.00) starving at a0/m0. The coordinate is NOT fabricated: it
    // is THIS entity's own skeleton composed by the game's own algorithm,
    // anchored at THIS entity's own world transform (ad measured 0.00),
    // cross-checked by two independent head-node paths, inside the head
    // band. Serving it additionally requires the algorithm itself to be
    // proven ON DEVICE (>=2 distinct entities matched real measured
    // heads this session) AND this entity's structural proof (>=3
    // distinct ticks). Any measured head that contradicts the compose
    // within 30 s blocks the serve and resets the structural proof —
    // a wrong serve remains worse than no serve.
    {
        // #280 — >= 1, NOT >= 2. The 11:43 session had exactly ONE entity
        // with a REAL measured head (the local player itself — measured
        // every tick through Player+0x710>+0x104; its own compose agreeing
        // a99/m99 → P1) and the static-rig mannequin died on this line:
        // its structural proof was COMPLETE (sN99, c0/c1 agreeing to
        // 0.00 m, ad=0.00 = anchored at its own measured feet, dy=1.25 in
        // band) yet the aim held "NO measured head" forever while the user
        // scoped on that enemy at 3 m. The compose is the game's OWN
        // chain-up algorithm anchored at THIS entity's own world transform
        // and cross-checked by two independent head-node paths — requiring
        // a SECOND proof entity was a luxury that 1v1/lobby play never has.
        // The local player is measured in EVERY session, so >= 1 reads
        // "the algorithm was verified against a real measured head on this
        // device, this session" — and every per-entity gate still has to
        // hold below (structN >= 3, crossOK <= 0.25 m, head band, ad
        // anchor, contradiction block).
        int algoProven = (sFkProofN >= 1);
        int contra = 0;
        if (hasM && mAge < 30.f) {
            for (int c = 0; c < 2; c++) {
                if (!cok[c]) continue;
                if ((double)((cw[c].x-meas.x)*(cw[c].x-meas.x) +
                             (cw[c].y-meas.y)*(cw[c].y-meas.y) +
                             (cw[c].z-meas.z)*(cw[c].z-meas.z)) > 0.7225)
                    contra = 1;
            }
        }
        if (contra && sFk[slot].structN > 0) sFk[slot].structN = 0;
        if (bestC < 0 && algoProven && !contra && crossOK &&
            sFk[slot].structN >= 3) {
            for (int c = 0; c < 2; c++) {
                if (!cok[c]) continue;
                double dyB = (double)cw[c].y - (double)feet.y;
                double latB = hypot((double)cw[c].x - (double)feet.x,
                                    (double)cw[c].z - (double)feet.z);
                if (dyB >= 0.28 && dyB <= 2.35 && latB <= 0.75 &&
                    cAd[c] >= 0.f && cAd[c] <= 0.35f) {
                    bestC = c;
                    best = cw[c];
                    break;
                }
            }
        }
    }
    if (distinct) {
        sFk[slot].lastFeet = feet;
        sFk[slot].at = now;
        if (bestC >= 0) sFk[slot].last = best;
    }

    if (now - sBmLogAt > 3.0) {
        sBmLogAt = now;
        void (^hd)(NSString *) = self.logHandler;
        if (hd) {
            NSMutableString *ls = [NSMutableString stringWithFormat:
                @"boneFK: e=0x%llX hasMeas=%d(%.1fs) P%d sN%d",
                (unsigned long long)ent, hasM ? 1 : 0, (double)mAge,
                sFkProofN, sFk[slot].structN];
            for (int c = 0; c < FK_NCAND; c++) {
                if (clv[c] < 2) { [ls appendFormat:@" c%d=-", c]; continue; }
                if (!cok[c]) { [ls appendFormat:@" c%d=REJ(lv%d)", c, clv[c]]; continue; }
                if (cAd[c] >= 0.f)
                    [ls appendFormat:
                        @" c%d=(%.2f,%.2f,%.2f)dy%.2f ad%.2f a%d/m%d",
                        c, (double)cw[c].x, (double)cw[c].y, (double)cw[c].z,
                        (double)(cw[c].y - feet.y), (double)cAd[c],
                        sFk[slot].agree[c], sFk[slot].meas[c]];
                else
                    [ls appendFormat:
                        @" c%d=(%.2f,%.2f,%.2f)dy%.2f a%d/m%d",
                        c, (double)cw[c].x, (double)cw[c].y, (double)cw[c].z,
                        (double)(cw[c].y - feet.y),
                        sFk[slot].agree[c], sFk[slot].meas[c]];
            }
            hd(ls);
        }
    }

    // ---- serve only a proven candidate ---------------------------
    if (bestC >= 0) {
        double dy = (double)best.y - (double)feet.y;
        double lat = hypot((double)best.x - (double)feet.x,
                           (double)best.z - (double)feet.z);
        if (dy >= 0.28 && dy <= 2.35 && lat <= 0.75) {
            *out = best;
            return YES;
        }
    }
    return NO;
}

// ============================================================================
// ffDanceHeadFor: — the animated head capsule's world triple. Until the
// recipe proves itself this runs the candidate sweep + validation; once
// confirmed it is a straight read through the latched recipe.
// ============================================================================
- (BOOL)ffDanceHeadFor:(uint64_t)ent feet:(FFVector3)feet out:(FFVector3 *)out {
    if (!ent || !out) return NO;
    FFMemory *mem = [FFMemory shared];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    FFDanceSrc src[12];
    int nSrc = ffDanceSrcs(mem, ent, src, 12);

    // ---- 60 s chain diagnostics — NEVER silent --------------------
    if (now - sDcDumpAt > 60.0) {
        sDcDumpAt = now;
        uint64_t hb = 0, capA = 0, capB = 0, one = 0, lst = 0;
        [mem read:ent + OFF_PLAYER_DANCE_HB to:&hb size:8];
        if (hb > 0x100000000ULL && hb < 0x800000000ULL) {
            [mem read:hb + OFF_DANCE_CAP_A to:&capA size:8];
            [mem read:hb + OFF_DANCE_CAP_B to:&capB size:8];
        }
        [mem read:ent + OFF_PLAYER_HITBOX_SINGLE to:&one size:8];
        [mem read:ent + OFF_PLAYER_HITBOX_LIST to:&lst size:8];
        void (^hd)(NSString *) = self.logHandler;
        if (hd && FFDiagVerbose()) hd([NSString stringWithFormat:   // #273
            @"danceProbe: e=0x%llX dance=0x%llX capA=0x%llX capB=0x%llX "
            @"single=0x%llX list=0x%llX natives=%d cand=%d conf=%d",
            (unsigned long long)ent, (unsigned long long)hb,
            (unsigned long long)capA, (unsigned long long)capB,
            (unsigned long long)one, (unsigned long long)lst,
            nSrc, sDcN, sDcKind >= 0 ? 1 : 0]);
    }

    if (!nSrc) return NO;

    // ---- CONFIRMED: straight read + the standard gates ------------
    if (sDcKind >= 0) {
        for (int i = 0; i < nSrc; i++) {
            if (src[i].kind != sDcKind || src[i].sub != sDcSub) continue;
            uint64_t base = ffDanceBase(mem, src[i].nat, sDcPath, sDcHopN);
            if (!base) return NO;
            float w[3];
            if (![mem read:base + sDcOff to:w size:12]) return NO;
            if (!isfinite(w[0]) || !isfinite(w[1]) || !isfinite(w[2])) return NO;
            if (fabsf(w[0]) > 2000.f || fabsf(w[2]) > 2000.f) return NO;
            if (w[1] < -100.f || w[1] > 2000.f) return NO;
            float dy = w[1] - feet.y;
            float dx = w[0] - feet.x, dz = w[2] - feet.z;
            float lat = sqrtf(dx * dx + dz * dz);
            if (dy < 0.28f || dy > 2.35f || lat > 0.75f) return NO;
            *out = (FFVector3){ w[0], w[1], w[2] };
            if (now - sDcLogAt > 8.0) {
                sDcLogAt = now;
                void (^hd)(NSString *) = self.logHandler;
                if (hd) hd([NSString stringWithFormat:
                    @"danceHead: e=0x%llX head=(%.2f,%.2f,%.2f) dy=%.2f "
                    @"lat=%.2f src=hitbox kind=%d sub=%d nat+0x%X hopN=%d",
                    (unsigned long long)ent, (double)w[0], (double)w[1],
                    (double)w[2], (double)dy, (double)lat,
                    sDcKind, sDcSub, (unsigned)sDcOff, sDcHopN]);
            }
            return YES;
        }
        return NO;
    }

    // ---- PROBE / VALIDATE ----------------------------------------
    if (sDcN == 0) {
        if (sDcSweepTry >= 6) return NO;          // #258 exhausted
        if (now - sDcSweepAt < 0.25) return NO;
        sDcSweepAt = now; sDcSweepTry++;
        for (int si = 0; si < nSrc && sDcN < 12; si++) {
            uint8_t buf[0x120];
            memset(buf, 0, sizeof(buf));
            if (![mem read:src[si].nat to:buf size:0x120]) continue;
            ffDanceScanWin(buf, 0x120, src[si], 0, NULL, feet, now);
            for (int p = 0; p + 8 <= 0x120 && sDcN < 12; p += 8) {
                uint64_t t; memcpy(&t, buf + p, 8);
                if (t < 0x100000000ULL || t > 0x800000000ULL) continue;
                uint8_t tb[0x80];
                memset(tb, 0, sizeof(tb));
                if (![mem read:t to:tb size:0x80]) continue;
                uint32_t path1[2] = { (uint32_t)p, 0 };
                ffDanceScanWin(tb, 0x80, src[si], 1, path1, feet, now);
                for (int p2 = 0; p2 + 8 <= 0x80 && sDcN < 12; p2 += 8) {
                    uint64_t t2; memcpy(&t2, tb + p2, 8);
                    if (t2 < 0x100000000ULL || t2 > 0x800000000ULL) continue;
                    uint8_t tc[0x40];
                    memset(tc, 0, sizeof(tc));
                    if (![mem read:t2 to:tc size:0x40]) continue;
                    uint32_t path2[2] = { (uint32_t)p, (uint32_t)p2 };
                    ffDanceScanWin(tc, 0x40, src[si], 2, path2, feet, now);
                }
            }
        }
        void (^hd)(NSString *) = self.logHandler;
        if (sDcN) {
            if (hd) hd([NSString stringWithFormat:
                @"danceHead: %d candidate(s) found on %d collider native(s) "
                @"(sweep %d) — validating against feet + measured head",
                sDcN, nSrc, sDcSweepTry]);
        } else if (sDcSweepTry >= 6) {
            if (hd) hd([NSString stringWithFormat:
                @"danceHead: sweep EXHAUSTED after 6 passes over %d collider "
                @"native(s) — no feet-anchored world triple reachable in the "
                @"capsule windows; record chains stay the head source", nSrc]);
        }
        return NO;
    }

    // ---- VALIDATE the candidates ---------------------------------
    int okIdx = -1;
    FFVector3 mh = {0.f, 0.f, 0.f};
    [self ffLastHeadFor:ent head:&mh ageS:NULL];
    int haveM = (fabsf(mh.x) + fabsf(mh.y) + fabsf(mh.z)) > 0.01f;
    for (int i = 0; i < sDcN; i++) {
        FFDanceCand *cc = &sDc[i];
        int si = -1;
        for (int k = 0; k < nSrc; k++) {
            if (src[k].kind == cc->kind && src[k].sub == cc->sub) { si = k; break; }
        }
        if (si < 0) continue;
        uint64_t base = ffDanceBase(mem, src[si].nat, cc->path, cc->hopN);
        if (!base) continue;
        float w[3];
        if (![mem read:base + cc->off to:w size:12]) continue;
        if (!isfinite(w[0]) || !isfinite(w[1]) || !isfinite(w[2])) continue;
        if (fabsf(w[0]) > 2000.f || fabsf(w[2]) > 2000.f) continue;
        if (w[1] < -100.f || w[1] > 2000.f) continue;
        float dfeet = sqrtf((w[0] - cc->lastFeet.x) * (w[0] - cc->lastFeet.x) +
                            (w[2] - cc->lastFeet.z) * (w[2] - cc->lastFeet.z));
        if (dfeet > 0.012f) {
            cc->agree++;
            cc->lastFeet = feet;
            if (haveM) {
                float g = sqrtf((w[0] - mh.x) * (w[0] - mh.x) +
                                (w[1] - mh.y) * (w[1] - mh.y) +
                                (w[2] - mh.z) * (w[2] - mh.z));
                if (g < 0.30f) cc->measAgree++;
            }
        }
        cc->last = (FFVector3){ w[0], w[1], w[2] };
        cc->at = now;
        float dy = w[1] - feet.y;
        float dx = w[0] - feet.x, dz = w[2] - feet.z;
        float lat = sqrtf(dx * dx + dz * dz);
        if (dy < 0.35f || dy > 2.35f || lat > 0.50f) continue;
        if (cc->agree < 3) continue;
        if (cc->measAgree < 1 && dy < 0.95f) continue;
        if (okIdx < 0 || cc->last.y > sDc[okIdx].last.y) {
            okIdx = i;
        }
    }
    if (okIdx >= 0) {
        FFDanceCand *cc = &sDc[okIdx];
        sDcKind = cc->kind; sDcSub = cc->sub;
        sDcOff = cc->off; sDcHopN = cc->hopN;
        sDcPath[0] = cc->path[0]; sDcPath[1] = cc->path[1];
        *out = cc->last;
        void (^hd)(NSString *) = self.logHandler;
        if (hd) hd([NSString stringWithFormat:
            @"danceHead: CONFIRMED e=0x%llX head=(%.2f,%.2f,%.2f) dy=%.2f "
            @"kind=%d sub=%d nat+0x%X hopN=%d path=(0x%X,0x%X) "
            @"agree=%d measAgree=%d",
            (unsigned long long)ent, (double)cc->last.x, (double)cc->last.y,
            (double)cc->last.z, (double)(cc->last.y - feet.y),
            cc->kind, cc->sub, (unsigned)cc->off, cc->hopN,
            (unsigned)cc->path[0], (unsigned)cc->path[1],
            cc->agree, cc->measAgree]);
        return YES;
    }
    return NO;
}

// ================================================================
// #230 — HITBOX HEAD: the live coordinate the bone chains can't give.
// ================================================================
// dump.cs (class Player :1336190) collider field table:
//   CapsuleCollider      BNEBOGAOHLN @0xBD8   (single capsule)
//   List<CapsuleCollider>BMEAMHAFOJP @0xC00   (per-bone hitbox list)
//   JNHPMNJDKEN          @0xBB8 / @0xF18      (wrapper: Collider @0x20,
//       in-class Vector3 cluster @0x28/@0x34/@0x40/@0x4C, dump 1490124)
// The bone dict answers with static bind pose on this build (#166-#173)
// and the +0x710 pose chain drops out for remotes — but a shooter's
// HITBOXES must be live: the engine refreshes their world AABBs from
// the animated skeleton every physics step, so the world centre of the
// head capsule IS the real head coordinate, in real time.
// Every candidate is band-gated over the feet (dy 0.55-2.35, lat
// <= 0.60 m, small extent on the capsule paths so the TORSO capsule
// can never pass). Nothing passes ⇒ NO — #230 rule: no measurement,
// no aim, never a stance-table height.
- (BOOL)ffHitBoxHead:(uint64_t)entity feet:(FFVector3)feet out:(FFVector3 *)out srcOut:(int *)srcOut {   // #244 srcOut
    if (!entity || !out) return NO;
    FFMemory *mem = [FFMemory shared];

    // Unity native Collider::mAabb (centre f3 + extent f3) — the
    // engine-wide offset is latched once, on the first collider whose
    // window reads like a real AABB standing over these feet.
    static int sAabbOff = 0;
    static int sAabbMM = 0;   // #231: 1 = the layout is min/max corners
    float bestDy = -999.f;
    FFVector3 bestP = {0.f, 0.f, 0.f};
    int bestSrc = 0;   // 1 single, 2 list, 3/4 JNH in-class, 10..19 chain kP[kI]
    float bestExtY = 0.f, bestLat = 0.f;
    float winBv[3] = {0.f, 0.f, 0.f};   // #240 PATH D winning triple (diag)
    float bestRawY = -999.f;   // #241 calibration candidate (tallest raw)
    float learnedP = 0.f;      // #241: pose dy that calibrated THIS body
    BOOL  learnedPOK = NO;
    float rawDy[4] = {999.f, 999.f, 999.f, 999.f};
    float rawLat[4] = {999.f, 999.f, 999.f, 999.f};   // #233: why-gated
    int rawN = 0;
    float paWinLat = 1e9f;   // #244: PATH A winner = freshest (lowest lat)

    // ============================================================
    // PATH A — the PROVEN wrapper chains (#231).
    // Build-230's aimProbe on a live remote read
    //   +0xBB8>+0x18C dy=1.05 lat=0.12 | +0xBB8>+0x1B4 dy=1.34 lat=0.20
    // — the same table ffPoseHeadLoose walks, but the LOOSE rung only
    // ever ran for the LOCKED target inside the aim ladder, while the
    // SCAN's refreshHeadFor (strict posePos) rejects bodies on latRej
    // / family gates and never stamps them (meas-rej=11 of 13 in the
    // build-230 log). Reading the chains HERE, in the scan, with the
    // headBox gate (dy 0.55-2.35, lat <= 0.90, tallest wins), stamps
    // exactly the bodies the strict path threw away — all measured,
    // never a table.
    // #233 — lat widened 0.60 → 0.90: the wrapper is PER-ENTITY (its
    // own collider/pose object), so a point 0.9 m off the feet column
    // is still THIS body's head, just lagged by the pose/physics tick
    // (build-232 aimProbe: sprinting nobita's +0xBB8 sat at lat
    // 0.57-0.65 — the old 0.60 gate flapped the stamp on and off
    // while dy stayed perfectly in band). The far/origin bodies show
    // lat 20-90 m and stay rejected either way.
    // ============================================================
    static const uint64_t kP[10] = {0x710, 0x710, 0xBB8, 0xBB8, 0xF18,
                                    0xF20, 0xF18, 0xF18, 0x710, 0xF20};
    static const uint32_t kI[10] = {0x104, 0x114, 0x18C, 0x1B4, 0x04C,
                                    0x04C, 0x18C, 0x1B4, 0x0C4, 0x0EC};
    for (int c = 0; c < 10; c++) {
        uint64_t obj = 0;
        if (![mem read:entity + kP[c] to:&obj size:8]) continue;
        if (obj < 0x100000000ULL || obj > 0x800000000ULL) continue;
        float v[3];
        if (![mem read:obj + kI[c] to:v size:12]) continue;
        if (!(isfinite(v[0]) && isfinite(v[1]) && isfinite(v[2]))) continue;
        if (fabsf(v[0]) > 2000.f || fabsf(v[2]) > 2000.f) continue;
        if (v[1] < -100.f || v[1] > 2000.f) continue;
        if (v[0] == 0.f && v[1] == 0.f && v[2] == 0.f) continue;
        float dy = v[1] - feet.y;
        float lat = sqrtf((v[0] - feet.x) * (v[0] - feet.x) +
                          (v[2] - feet.z) * (v[2] - feet.z));
        if (rawN < 4) { rawLat[rawN] = lat; rawDy[rawN++] = dy; }
        if (dy < 0.55f || dy > 2.35f) continue;
        if (lat > 0.90f) continue;              // #233: own-body lag, not wrong body
        // #244 — FRESHEST read wins (lowest lateral vs the CURRENT
        // feet), not the tallest: the +0x710 FollowCamera can answer
        // with a stale, high, lagged point while a wrapper chain reads
        // the same-tick head lower. Tie-break keeps the taller.
        if (lat < paWinLat - 0.001f ||
            (fabsf(lat - paWinLat) <= 0.001f && dy > bestDy)) {
            paWinLat = lat;
            bestDy = dy; bestLat = lat; bestExtY = 0.f;
            bestP = (FFVector3){v[0], v[1], v[2]};
            bestSrc = 10 + c;              // 10..19 = chain-table index
        }
    }

    uint64_t cands[10]; int cn = 0;
    uint64_t m1 = 0;
    if ([mem read:entity + OFF_PLAYER_HITBOX_SINGLE to:&m1 size:8] &&
        m1 > 0x100000000ULL && m1 < 0x800000000ULL) cands[cn++] = m1;
    uint64_t lst = 0;
    if ([mem read:entity + OFF_PLAYER_HITBOX_LIST to:&lst size:8] &&
        lst > 0x100000000ULL && lst < 0x800000000ULL) {
        // List layout: _items@0x10, _size@0x18 (same as the entity list);
        // IL2CPP array data starts at +0x20 of the array object.
        uint64_t items = 0; int32_t sz = 0;
        if ([mem read:lst + 0x10 to:&items size:8] &&
            [mem read:lst + 0x18 to:&sz size:4] &&
            items > 0x100000000ULL && items < 0x800000000ULL &&
            sz > 0 && sz <= 32) {
            for (int i = 0; i < sz && cn < 8; i++) {
                uint64_t e = 0;
                if ([mem read:items + 0x20 + (uint64_t)i * 8 to:&e size:8] &&
                    e > 0x100000000ULL && e < 0x800000000ULL)
                    cands[cn++] = e;
            }
        }
    }
    for (int ci = 0; ci < cn; ci++) {
        uint64_t nat = 0;
        if (![mem read:cands[ci] + OFF_MANAGED_CACHED_PTR to:&nat size:8]) continue;
        if (nat < 0x100000000ULL || nat > 0x800000000ULL) continue;
        // #251 — THE PERF KILLER: the window sweep below cost ~94 reads
        // PER CANDIDATE, EVERY call, for every body, forever — the latch
        // never fired (`aabb=+0x0` on every log line across builds
        // #231–#250) and the sweep was the single largest source of the
        // 250k reads/s / 40 ms update (device log 22:47: `perf:
        // up=50.20ms reads=250374/s`). ONE sweep per process now; every
        // later candidate skips the capsule path exactly as before
        // (sweep never latched). PATH A / +0x80 carry the function.
        static BOOL sAabbSwept = NO;
        if (!sAabbOff && sAabbSwept) continue;
        if (!sAabbOff) {
            sAabbSwept = YES;
            // #231 — window widened to +0x260 and a SECOND pattern is
            // accepted: some builds store Aabb as min/max corners, not
            // centre/extent (build-230's `aabb=+0x0` proved the
            // centre/extent-only gates matched nothing at all).
            for (int off = 0x18; off <= 0x260; off += 4) {
                float cf[6];
                if (![mem read:nat + (uint64_t)off to:cf size:24]) continue;
                BOOL fin = YES;
                for (int f = 0; f < 6; f++) if (!isfinite(cf[f])) { fin = NO; break; }
                if (!fin) continue;
                float clat = sqrtf((cf[0] - feet.x) * (cf[0] - feet.x) +
                                   (cf[2] - feet.z) * (cf[2] - feet.z));
                // pattern 1: centre + extent (positive, body-sized)
                BOOL p1 = cf[3] > 0.02f && cf[4] > 0.02f && cf[5] > 0.02f &&
                          cf[3] <= 1.5f && cf[4] <= 1.5f && cf[5] <= 1.5f &&
                          (cf[1] - feet.y) >= 0.20f && (cf[1] - feet.y) <= 2.60f &&
                          clat <= 1.0f;
                // pattern 2: min + max corners — min near the feet
                // column, max inside the body's height range, span
                // body-sized (a head box's min.y is high; that is fine,
                // the read-side head gate decides).
                BOOL p2 = !p1 && cf[3] > cf[0] && cf[4] > cf[1] && cf[5] > cf[2] &&
                          (cf[1] - feet.y) >= -0.50f && (cf[1] - feet.y) <= 2.00f &&
                          (cf[4] - feet.y) >= 0.30f && (cf[4] - feet.y) <= 2.60f &&
                          (cf[4] - cf[1]) <= 2.60f && clat <= 1.0f;
                if (!(p1 || p2)) continue;
                sAabbOff = off;
                sAabbMM = p2 ? 1 : 0;
                [self log:[NSString stringWithFormat:
                    @"headBox: Aabb latched at native+0x%X %s (dy=%.2f)",
                    off, p2 ? "minmax" : "ctrExt",
                    p2 ? (cf[1] + cf[4]) * 0.5f - feet.y : cf[1] - feet.y]];
                break;
            }
            if (!sAabbOff) continue;
        }
        float cf[6];
        if (![mem read:nat + (uint64_t)sAabbOff to:cf size:24]) continue;
        float cX, cY, cZ, eX, eY, eZ;
        if (sAabbMM) {
            cX = (cf[0] + cf[3]) * 0.5f; cY = (cf[1] + cf[4]) * 0.5f;
            cZ = (cf[2] + cf[5]) * 0.5f;
            eX = (cf[3] - cf[0]) * 0.5f; eY = (cf[4] - cf[1]) * 0.5f;
            eZ = (cf[5] - cf[2]) * 0.5f;
        } else {
            cX = cf[0]; cY = cf[1]; cZ = cf[2];
            eX = cf[3]; eY = cf[4]; eZ = cf[5];
        }
        float dy = cY - feet.y;
        float lat = sqrtf((cX - feet.x) * (cX - feet.x) +
                          (cZ - feet.z) * (cZ - feet.z));
        if (rawN < 4) { rawLat[rawN] = lat; rawDy[rawN++] = dy; }
        if (dy < 0.55f || dy > 2.35f) continue;    // head band (knock→stand)
        if (lat > 0.60f) continue;                 // own body's column
        if (eY > 0.55f || eX > 0.45f || eZ > 0.45f) continue;  // small capsule, not torso
        if (dy > bestDy) {                          // head = highest small capsule
            bestDy = dy; bestLat = lat; bestExtY = eY;
            bestP = (FFVector3){cX, cY, cZ};
            bestSrc = (ci == 0) ? 1 : 2;
        }
    }
    // Direct in-class Vector3s of the JNHPMNJDKEN wrappers — only when
    // no capsule already answered (tighter dy band: unknown semantics).
    for (int k = 0; k < 2 && bestSrc == 0; k++) {
        uint64_t jo = 0;
        uint64_t joff = k ? OFF_PLAYER_COLLIDER_B : OFF_PLAYER_COLLIDER_A;
        if (![mem read:entity + joff to:&jo size:8]) continue;
        if (jo < 0x100000000ULL || jo > 0x800000000ULL) continue;
        static const uint32_t vo[4] = {OFF_JNH_V0, OFF_JNH_V1, OFF_JNH_V2, OFF_JNH_V3};
        for (int v = 0; v < 4; v++) {
            float w[3];
            if (![mem read:jo + vo[v] to:w size:12]) continue;
            if (!(isfinite(w[0]) && isfinite(w[1]) && isfinite(w[2]))) continue;
            if (w[0] == 0.f && w[1] == 0.f && w[2] == 0.f) continue;
            float dy = w[1] - feet.y;
            float lat = sqrtf((w[0] - feet.x) * (w[0] - feet.x) +
                              (w[2] - feet.z) * (w[2] - feet.z));
            if (rawN < 4) { rawLat[rawN] = lat; rawDy[rawN++] = dy; }
            if (dy < 1.00f || dy > 2.30f || lat > 0.55f) continue;
            if (dy > bestDy) {
                bestDy = dy; bestLat = lat; bestExtY = 0.f;
                bestP = (FFVector3){w[0], w[1], w[2]};
                bestSrc = 3 + k;
            }
        }
    }
    // ============================================================
    // #239 — PATH D: NATIVE COLLIDER LOCAL CENTRE (the far rung).
    // Build-238 verdicts that force this path:
    //  * PATH C is DEAD — jnh238 probe (3 samples): part enum reads 0
    //    on every wrapper (never Head=1), slots hold WORLD points for
    //    the local player and all-zero for remotes. Removed.
    //  * But the 238 headBox lines prove remote NATIVE colliders are
    //    ALIVE while every managed/world chain is zero: cands=8,
    //    nat0 valid, and the nat+0x80 y-sample answered 1.6 / 1.2 /
    //    1.6 / 1.0 — different per entity, i.e. per-body data. Unity
    //    native Collider stores its AABB in LOCAL space, which is why
    //    the #231 latch (world-frame patterns over the feet) never
    //    matched (`aabb=+0x0` for two builds).
    // If the +0x80 triple is the centre in body-root frame, its y is
    // THIS body's part height read live this tick — measured, never a
    // table value. Gates are the safety: finite, y in [0.85, 2.15],
    // |x|,|z| <= 0.60, tallest in band wins (the head capsule is the
    // highest small collider). World-frame data (y ≈ feet.y ≈ 25)
    // and bone-local data (y ≈ 0.1) both fail the band → the rung can
    // only fire when the frame really is body-root. Only the HEIGHT
    // is taken; X/Z stay on the live feet column (#198 rule). The
    // natBox239 probe below prints every candidate's triple so the
    // log audits exactly what fired (src 30..37 = PATH D).
    // #240 — build-239 verdict: PATH D FIRED for ~10 remotes (dy=1.60
    // stand / 1.25 crouch), seeded the tracker (fresh=99%) and the aim
    // LOCKED at 26–34 m (err 7.9° → 0.1°) — the far deadlock is broken.
    // Two accuracy debts from that log, both fixed here:
    //  * HEIGHT: raw capsule centre (stand 1.60) sits ~0.26 m above the
    //    posePos head POINT (1.34) — sPathDCal (learned from LOC) shifts
    //    centre → point. Band widened to [0.45, 2.15] so calibrated
    //    PRONE heads (~0.7 raw → ~0.44) are covered too; post-cal band
    //    [0.25, 2.30] re-checked after the shift.
    //  * LEAN (history): the point used the feet column (lat=0) — a
    //    running head leans forward of the feet, which is exactly
    //    "ESP head không dính đầu thật".
    //    #241 ABANDONED BLOOPER (XE XOÁ): the #240 "lean" rotated bv
    //    x/z by the feet-ring travel heading. bv is a static model
    //    constant — build-240 logs show IDENTICAL winBv=(0.48,1.60,0.00)
    //    for unrelated entities while running in different headings, so
    //    rotating it only injected heading-dependent lateral error
    //    ("lúc lệch lúc không"). #241 removes the rotation outright;
    //    #242: height = capsule + cal, x/z = feet column PLUS the last
    //    MEASURED sway grafted from the tracker latch (never invented).
    // ============================================================
    if (bestSrc == 0) {
        for (int ci = 0; ci < cn; ci++) {
            uint64_t nat = 0;
            if (![mem read:cands[ci] + OFF_MANAGED_CACHED_PTR to:&nat size:8])
                continue;
            if (nat < 0x100000000ULL || nat > 0x800000000ULL) continue;
            float bv[3];
            if (![mem read:nat + 0x80 to:bv size:12]) continue;
            if (!isfinite(bv[0]) || !isfinite(bv[1]) || !isfinite(bv[2]))
                continue;
            if (bv[1] < 0.45f || bv[1] > 2.15f) continue;   // raw band (prone incl.)
            if (fabsf(bv[0]) > 0.60f || fabsf(bv[2]) > 0.60f) continue;
            if (bv[1] > bestRawY) bestRawY = bv[1];  // #241 calibration cand
            // #241 — record THIS body's measured pose dy; the global
            // delta is learned once, below, from the winning capsule
            // (learning per-candidate would mix different capsules).
            {
                float pdy = 0.f;
                if (ffPoseDyLookup(entity, &pdy)) { learnedP = pdy; learnedPOK = YES; }
            }
            float yUse = bv[1] + sPathDCal;    // centre → head point
            if (yUse < 0.25f || yUse > 2.30f) continue;
            if (yUse > bestDy) {               // highest small capsule = head
                bestDy = yUse; bestLat = 0.f; bestExtY = 0.f;
                winBv[0] = bv[0]; winBv[1] = bv[1]; winBv[2] = bv[2];
                bestP = (FFVector3){feet.x, feet.y + yUse, feet.z};
                bestSrc = 30 + ci;              // 30..37 = PATH D
            }
        }
    }
    if (bestSrc >= 30 && bestSrc <= 37 && learnedPOK && bestRawY > -900.f) {
        // #241 calibrate: delta = measured pose head − winning raw
        // centre. Expected ≈ 1.34 − 1.60 = −0.26.
        // #242 — STAND↔STAND SAMPLES ONLY. Build-241 log: cal drifted
        // −0.26 → −0.10 within ~20 s (dy 1.34 → 1.50 — head pos pinned
        // high and fixed). Causes: (a) the carry path re-recorded the
        // last dy every tick, so a STANDING dy stayed "fresh" forever
        // and was paired with a now-CROUCH capsule (raw 1.25 → delta
        // +0.09); (b) phantom posePos reads at dy≈1.50. Gates: poseDy
        // in the verified standing family [1.20, 1.45], raw capsule in
        // the standing band [1.45, 1.80], outlier reject |Δ−cal|>0.12
        // once learned, slower EMA 0.92/0.08.
        if (learnedP >= 1.20f && learnedP <= 1.45f &&
            bestRawY >= 1.45f && bestRawY <= 1.80f) {
            float dlt = learnedP - bestRawY;
            if (dlt > -0.60f && dlt < 0.30f &&
                (sPathDCal == 0.f || fabsf(dlt - sPathDCal) <= 0.12f)) {
                if (sPathDCal == 0.f) sPathDCal = dlt;
                else sPathDCal = 0.92f * sPathDCal + 0.08f * dlt;
            }
        }
    }
    if (bestSrc >= 30 && bestSrc <= 37) {
        // #242 — SWAY GRAFT. The capsule triple is a STATIC bind-pose
        // constant (0.48, 1.60, 0.00) every tick: PATH D can supply
        // HEIGHT only, never lateral sway. Feeding the column point
        // (0,dy,0) into the latch erased the measured posePos dx/dz
        // within ticks (EMA 0.40) — "head pos cố định, không đổi khi
        // địch lay động" (build-241 log: off=(0.00,dy,0.00) on every
        // aimHead line). So PATH D keeps its calibrated y and takes
        // x/z from the last MEASURED tracker offset (posePos/bone
        // reads, < 3 s old, |lat| < 0.45). No measured sway → column.
        FFHeadTrk *ts = ffTrkFor(entity);
        if (ts && ts->offOK &&
            CFAbsoluteTimeGetCurrent() - ts->offAt < 3.0) {
            float lx = ts->off.x, lz = ts->off.z;
            if (lx * lx + lz * lz < 0.45f * 0.45f) {
                bestP.x = feet.x + lx;
                bestP.z = feet.z + lz;
            }
        }
    }
    {   // one line per 10 s — the evidence for/against this source
        static CFAbsoluteTime sHbLogAt = 0;
        CFAbsoluteTime tHb = CFAbsoluteTimeGetCurrent();
        if (tHb - sHbLogAt > 10.0) {
            sHbLogAt = tHb;
            // #231 — WHY the Aabb latch failed (build-230 printed only
            // aabb=+0x0): the first collider's native pointer and a
            // y-sample across its window. nat0=0 → no native collider
            // at all (path dead); a y≈ feet+1.5 somewhere in ys[] →
            // that offset IS the head/Aabb field.
            uint64_t nat0 = 0;
            float ys[8] = {999.f, 999.f, 999.f, 999.f,
                           999.f, 999.f, 999.f, 999.f};
            if (cn > 0) {
                [mem read:cands[0] + OFF_MANAGED_CACHED_PTR to:&nat0 size:8];
                if (!sAabbOff && nat0 > 0x100000000ULL && nat0 < 0x800000000ULL) {
                    static const int yo[8] = {0x20, 0x40, 0x60, 0x80,
                                              0xA0, 0xC0, 0xE0, 0x100};
                    for (int i = 0; i < 8; i++) {
                        float t3[3];
                        if ([mem read:nat0 + yo[i] to:t3 size:12] && isfinite(t3[1]))
                            ys[i] = t3[1];
                    }
                }
            }
            void (^hb)(NSString *) = self.logHandler;
            if (hb && FFDiagVerbose()) hb([NSString stringWithFormat:   // #272
                @"headBox: e=0x%llX feet=(%.1f,%.1f,%.1f) cands=%d nat0=0x%llX "
                @"aabb=+0x%X%s dy=[%.2f %.2f %.2f %.2f] lat=[%.2f %.2f %.2f %.2f] "
                @"ys=[%.1f %.1f %.1f %.1f %.1f %.1f %.1f %.1f] → src=%d dy=%.2f lat=%.2f extY=%.2f winBv=(%.2f,%.2f,%.2f) cal=%.2f",
                (unsigned long long)entity, feet.x, feet.y, feet.z, cn,
                (unsigned long long)nat0, sAabbOff, sAabbMM ? "mm" : "",
                (double)rawDy[0], (double)rawDy[1], (double)rawDy[2], (double)rawDy[3],
                (double)rawLat[0], (double)rawLat[1], (double)rawLat[2], (double)rawLat[3],
                (double)ys[0], (double)ys[1], (double)ys[2], (double)ys[3],
                (double)ys[4], (double)ys[5], (double)ys[6], (double)ys[7],
                bestSrc, (double)bestDy, (double)bestLat, (double)bestExtY,
                (double)winBv[0], (double)winBv[1], (double)winBv[2],
                (double)sPathDCal]);
        }
    }
    // #239 probe (self-throttled 10 s/tag): audit PATH D's raw triples.
    [self ffNatBoxProbe:entity tag:"ent"];
    if (_localPlayer && _localPlayer != entity)
        [self ffNatBoxProbe:_localPlayer tag:"LOC"];   // uint64 ADDRESS ivar
    if (srcOut) *srcOut = bestSrc;   // #244: PATH A 10-19 vs PATH D 30-37
    if (bestSrc == 0) return NO;
    *out = bestP;
    return YES;
}

// #243 — per-entity cooldowns for the expensive MIDDLE rungs of
// refreshHeadFor (bone dict solve, headNode walk, sHeadNodeOff, UMA,
// playerNodes). On remotes they fail on (nearly) every tick — the
// build-242 log runs ~240k vm_reads/s with the middle rungs returning
// zeros (boneMapDiag dy=0.00, UMA uma=0x0) — yet each failure costs
// tens-to-hundreds of reads, capping the whole pump at ~15 Hz and the
// remote pos phase at ~5 Hz. Retry each rung at most 1×/s (UMA/nodes
// 1×/2 s); a rung that succeeds returns before its fail stamp is set,
// so live sources are never throttled.
typedef struct {
    uint64_t ent;
    CFAbsoluteTime tBone, tNode, tSNode, tUma, tNodes;
} FFLadderCd;
static FFLadderCd sLadderCd[32];
static int sLadderCdNext = 0;
static FFLadderCd *ffLadderCdFor(uint64_t ent) {
    for (int i = 0; i < 32; i++)
        if (sLadderCd[i].ent == ent) return &sLadderCd[i];
    FFLadderCd *cd = &sLadderCd[sLadderCdNext];
    sLadderCdNext = (sLadderCdNext + 1) & 31;
    memset(cd, 0, sizeof(*cd));
    cd->ent = ent;
    return cd;
}

// ============================================================
// #244 — bone2Diag:/settle the Fl0rk-on-bones question ONCE.
// #166-#173 concluded "bone natives are not in the matrix tree" from
// walks that landed on the avatar root — but those walks used only the
// globally latched mo and the index field at nat+0x40. dump.cs
// (Player :1336190) shows the game itself exposes
// get_HeadBoneTransform(), get_NeckBone(), GetHeadTF(), a
// Transform[] @0x1F08 and three ITransformNode groups
// (0x718/0xA80/0x2580) — none of which was ever composed with a full
// (mo x index) sweep. This probe, for ONE near enemy every 10 s:
//   * resolves every candidate Transform holder on Player (dict
//     bone_Head/bone_Spine01, the three node groups, the concrete
//     TransformNode fields @0x1C10/@0x1C38, direct Transform fields,
//     Transform[] elements),
//   * composes each with the Fl0rk walk over mo {0x28..0x50} x the
//     index stored at nat+mo+8, printing any hit in the body band —
//     the dy pattern names the head slot directly,
//   * scans Player's own Vector3 fields for a cached head/chest
//     world point (the values GetChestPos() /
//     GetHeadOverlayAnchorPosition() must be reading from).
// One line per probe; cost ~7k reads at 0.1 Hz.
// ============================================================
// ============================================================
// #245 — bone3Diag:/the two remaining hiding places for a live
// animated head, after bone2Diag (21:53 log) settled the matrix
// tree for good:
//   * Fl0rk compose over EVERY Transform holder (dict bones, the
//     0x718/0xA80/0x2580 node groups, direct Transform fields,
//     Transform[]) landed on feet+0.2 or nothing — remote bones
//     are NOT in a live hierarchy;
//   * bone2V found NO cached head Vector3 on Player;
//   * aimProbe proved the pose chains are pooled/shared buffers:
//     a locked remote's +0x710 read the LOCAL camera anchor 53 m
//     away (lat=53.14, dy=1.34 = local head height); +0xBB8/+0xF18
//     read another body's stale point or zeros. posePos "fresh"
//     wins on remotes are ring-matched lagged reads replanted on
//     the current feet (dx/dz ~ 0 by construction) — the #245 LM
//     marker in the posePos log now separates those from true
//     same-tick reads.
// Remaining candidates for a TRUE animated external head read:
//   (A) WORLD AABBs of the per-bone CapsuleColliders — PATH D
//       proves physics refreshes these natives every step (body
//       capsule centre follows stance: 1.28 stand / 0.93 knocked).
//       If a world centre/extent or min/max pair lives in the
//       native window, the head capsule's centre IS the live
//       head. C0 (body capsule) is the control: its world centre
//       must sit ~0.8-1.0 m over the feet if the pattern exists.
//   (B) SkinnedMeshRenderer bone matrices — FF's UMA-style avatar
//       drives skinning directly (why the Transform hierarchy is
//       dead); the matrices must exist CPU-side in the native SMR
//       object (Player+0x14B0). Scan for float4x4 translations
//       (GL floats 12-14 / Unity floats 3,7,11) in the head band.
//   (C) the dict bone_Head native window and the JOACEPLLDFP
//       helper object, wider than the old sweeps.
// One line per 10 s for a near enemy or the locked target.
// ============================================================
- (void)ffBone3Diag:(FFPlayer *)p {
    if (!FFDiagVerbose()) return;   // #272 — bone3 window scans proved dead 268-270
    static CFAbsoluteTime sB3At = 0;
    CFAbsoluteTime nowB3 = CFAbsoluteTimeGetCurrent();
    if (nowB3 - sB3At < 10.0) return;
    if (!p || !p.alive || p.isTeammate) return;
    if (p.address == _localPlayer) return;
    FFVector3 feet = p.worldPos;
    if (!isfinite(feet.x) || !isfinite(feet.y) || !isfinite(feet.z)) return;
    if (fabsf(feet.x) > 2000.f || fabsf(feet.z) > 2000.f) return;
    BOOL isLock = (sAimLockAddr && p.address == sAimLockAddr);
    if (_camCalibrated && !isLock) {
        float dx = feet.x - _camPos.x, dy = feet.y - _camPos.y,
              dz = feet.z - _camPos.z;
        if (dx * dx + dy * dy + dz * dz > 80.f * 80.f) return;
    }
    sB3At = nowB3;
    FFMemory *mem = [FFMemory shared];
    NSMutableString *ms = [NSMutableString stringWithFormat:
        @"bone3: %@ e=0x%llX feet=(%.1f,%.1f,%.1f) ",
        p.name.length ? p.name : @"?", (unsigned long long)p.address,
        feet.x, feet.y, feet.z];
    __block int toks = 0;
    // Float3s in [0, winEnd) of `nat` sitting in a generous body box
    // around feet — a world centre/min/max corner shows up here.
    void (^winScan)(uint64_t, int, const char *, int, float, float) =
    ^(uint64_t nat, int winEnd, const char *tag, int cap,
      float dyLo, float dyHi) {
        if (toks >= 20) return;
        int got = 0;
        uint8_t chunk[256];
        for (int base = 0; base < winEnd && got < cap && toks < 20;
             base += 256) {
            int rd = (winEnd - base < 256) ? (winEnd - base) : 256;
            if (![mem read:nat + (uint64_t)base to:chunk
                       size:(size_t)rd]) continue;
            for (int o = 0; o + 12 <= rd && got < cap && toks < 20;
                 o += 4) {
                float a, b, c2;
                memcpy(&a, chunk + o, 4);
                memcpy(&b, chunk + o + 4, 4);
                memcpy(&c2, chunk + o + 8, 4);
                if (!isfinite(a) || !isfinite(b) || !isfinite(c2)) continue;
                if (a == 0.f && b == 0.f && c2 == 0.f) continue;
                float dy = b - feet.y;
                float lat = sqrtf((a - feet.x) * (a - feet.x) +
                                  (c2 - feet.z) * (c2 - feet.z));
                if (dy < dyLo || dy > dyHi || lat > 2.50f) continue;
                [ms appendFormat:@"%s+%X:dy%.2f/l%.2f ", tag,
                 (unsigned)(base + o), dy, lat];
                toks++; got++;
            }
        }
    };
    // (A) per-bone CapsuleCollider natives — world AABB hunt.
    {
        uint64_t cands[13]; int cn = 0;
        uint64_t m1 = 0;
        if ([mem read:p.address + OFF_PLAYER_HITBOX_SINGLE to:&m1 size:8] &&
            m1 > 0x100000000ULL && m1 < 0x800000000ULL) cands[cn++] = m1;
        uint64_t lst = 0, items = 0; int32_t sz = 0;
        if ([mem read:p.address + OFF_PLAYER_HITBOX_LIST to:&lst size:8] &&
            lst > 0x100000000ULL && lst < 0x800000000ULL &&
            [mem read:lst + 0x10 to:&items size:8] &&
            [mem read:lst + 0x18 to:&sz size:4] &&
            items > 0x100000000ULL && items < 0x800000000ULL &&
            sz > 0 && sz <= 32) {
            for (int i = 0; i < sz && cn < 13; i++) {
                uint64_t e = 0;
                if ([mem read:items + 0x20 + (uint64_t)i * 8
                        to:&e size:8] &&
                    e > 0x100000000ULL && e < 0x800000000ULL)
                    cands[cn++] = e;
            }
        }
        char tag[16];
        for (int ci = 0; ci < cn; ci++) {
            uint64_t nat = 0;
            if (![mem read:cands[ci] + OFF_MANAGED_CACHED_PTR
                        to:&nat size:8]) continue;
            if (nat < 0x100000000ULL || nat > 0x800000000ULL) continue;
            snprintf(tag, sizeof(tag), "C%d", ci);
            winScan(nat, 0x600, tag, 3, -0.50f, 2.60f);
        }
        [ms appendFormat:@"(cands=%d) ", cn];
    }
    // (B) SkinnedMeshRenderer native bone-matrix hunt.
    {
        uint64_t arr = 0; int32_t slen = 0;
        if ([mem read:p.address + 0x14B0 to:&arr size:8] &&
            arr > 0x100000000ULL && arr < 0x800000000ULL &&
            [mem read:arr + OFF_ARRAY_LENGTH to:&slen size:4] &&
            slen > 0 && slen <= 16) {
            int lim = slen < 3 ? (int)slen : 3;
            for (int e = 0; e < lim && toks < 20; e++) {
                uint64_t sm = 0, nat = 0;
                if (![mem read:arr + OFF_ARRAY_DATA + (uint64_t)e * 8
                             to:&sm size:8]) continue;
                if (sm < 0x100000000ULL || sm > 0x800000000ULL) continue;
                if (![mem read:sm + OFF_MANAGED_CACHED_PTR
                             to:&nat size:8]) continue;
                if (nat < 0x100000000ULL || nat > 0x800000000ULL) continue;
                for (int off = 0; off < 0x2000 && toks < 20; off += 32) {
                    float m[16];
                    if (![mem read:nat + (uint64_t)off to:m size:64])
                        continue;
                    for (int lay = 0; lay < 2; lay++) {
                        float tx = lay ? m[3] : m[12];
                        float ty = lay ? m[7] : m[13];
                        float tz = lay ? m[11] : m[14];
                        if (!isfinite(tx) || !isfinite(ty) ||
                            !isfinite(tz)) continue;
                        float dy = ty - feet.y;
                        float lat = sqrtf((tx - feet.x) * (tx - feet.x) +
                                          (tz - feet.z) * (tz - feet.z));
                        if (dy < 1.15f || dy > 2.05f || lat > 0.70f)
                            continue;
                        [ms appendFormat:@"S%d+%X%c:dy%.2f/l%.2f ", e,
                         (unsigned)off, lay ? 'u' : 'g', dy, lat];
                        toks++;
                    }
                }
            }
        }
    }
    // (C) helper object + dict bone_Head native windows.
    {
        uint64_t helper = 0, dict = 0, hn = 0, cn2 = 0, nn2 = 0;
        NSMutableArray<NSString *> *ks = [NSMutableArray array];
        if ([mem read:p.address + OFF_PLAYER_BONE_HELPER to:&helper size:8] &&
            helper > 0x100000000ULL && helper < 0x800000000ULL) {
            winScan(helper, 0x200, "HLP", 4, 0.80f, 2.20f);
            if ([mem read:helper + OFF_BONE_HELPER_DICT to:&dict size:8] &&
                dict > 0x100000000ULL && dict < 0x800000000ULL)
                [self ffScanBoneDict:dict head:&hn chest:&cn2
                                 neck:&nn2 keys:ks];
        }
        if (hn > 0x100000000ULL && hn < 0x800000000ULL) {
            uint64_t tr = 0, nat = 0;
            if ([mem read:hn + OFF_NODE_TRANSFORM to:&tr size:8] &&
                tr > 0x100000000ULL && tr < 0x800000000ULL &&
                [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8] &&
                nat > 0x100000000ULL && nat < 0x800000000ULL) {
                winScan(nat, 0x400, "HN", 6, 0.80f, 2.20f);
            }
        }
    }
    if (toks == 0) [ms appendString:@"(no hits)"];
    [self log:ms];
}

- (void)ffBone2Diag:(FFPlayer *)p {
    if (!FFDiagVerbose()) return;   // #272 — bone2/bone2V sweeps were pure log cost
    static CFAbsoluteTime sB2At = 0;
    CFAbsoluteTime nowB2 = CFAbsoluteTimeGetCurrent();
    if (nowB2 - sB2At < 10.0) return;
    if (!p || !p.alive || p.isTeammate) return;
    if (p.address == _localPlayer) return;
    FFVector3 feet = p.worldPos;
    if (!isfinite(feet.x) || !isfinite(feet.y) || !isfinite(feet.z)) return;
    if (fabsf(feet.x) > 2000.f || fabsf(feet.z) > 2000.f) return;
    if (_camCalibrated) {
        float dx = feet.x - _camPos.x, dy = feet.y - _camPos.y,
              dz = feet.z - _camPos.z;
        if (dx * dx + dy * dy + dz * dz > 80.f * 80.f) return;  // near only
    }
    sB2At = nowB2;
    FFMemory *mem = [FFMemory shared];
    NSMutableString *ms = [NSMutableString stringWithFormat:
        @"bone2: %@ e=0x%llX feet=(%.1f,%.1f,%.1f) ",
        p.name.length ? p.name : @"?", (unsigned long long)p.address,
        feet.x, feet.y, feet.z];
    __block int toks = 0;
    int tried = 0;
    // Fl0rk compose for one managed Transform at an EXPLICIT matrix
    // offset — posExtIdx only ever tries the globally latched mo,
    // which is exactly what #166-#173 may have gotten wrong for bones.
    void (^compose)(uint64_t, NSString *) = ^(uint64_t tr, NSString *tag) {
        if (toks >= 16) return;
        uint64_t nat = 0;
        if (!tr || ![mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8] ||
            nat < 0x100000000ULL || nat > 0x800000000ULL) return;
        static const int kMo[6] = {0x28, 0x30, 0x38, 0x40, 0x48, 0x50};
        for (int mi = 0; mi < 6 && toks < 16; mi++) {
            int mo = kMo[mi];
            uint64_t matrix = 0, list = 0, idxs = 0;
            uint32_t index = 0;
            if (![mem read:nat + (uint64_t)mo to:&matrix size:8]) continue;
            if (![mem read:nat + (uint64_t)(mo + 8) to:&index size:4]) continue;
            if (matrix < 0x100000000ULL || matrix > 0x800000000ULL) continue;
            if (index > 4096) continue;
            if (![mem read:matrix + 0x18 to:&list size:8]) continue;
            if (![mem read:matrix + 0x20 to:&idxs size:8]) continue;
            if (list < 0x100000000ULL || list > 0x800000000ULL ||
                idxs < 0x100000000ULL || idxs > 0x800000000ULL) continue;
            float ent48[12];
            if (![mem read:list + (uint64_t)48 * index to:ent48 size:48])
                continue;
            FFVector3 res = { ent48[0], ent48[1], ent48[2] };
            int32_t ti = 0;
            if (![mem read:idxs + (uint64_t)4 * index to:&ti size:4]) continue;
            BOOL okc = YES;
            int hops = 0;
            while (ti >= 0 && hops++ < 32) {
                if (ti > 100000) { okc = NO; break; }
                float m48[12];
                if (![mem read:list + (uint64_t)48 * (uint64_t)ti
                             to:m48 size:48]) { okc = NO; break; }
                float px = m48[0], py = m48[1], pz = m48[2];
                float rx = m48[4], ry = m48[5], rz = m48[6], rw = m48[7];
                float sx = m48[8], sy = m48[9], sz = m48[10];
                float qn = rx * rx + ry * ry + rz * rz + rw * rw;
                if (!(qn > 0.5f && qn < 1.5f)) { okc = NO; break; }
                float sX = res.x * sx, sY = res.y * sy, sZ = res.z * sz;
                res.x = px + sX
                      + sX * ((ry * ry * -2.0f) - (rz * rz * 2.0f))
                      + sY * ((rw * rz * -2.0f) - (ry * rx * -2.0f))
                      + sZ * ((rz * rx * 2.0f) - (rw * ry * -2.0f));
                res.y = py + sY
                      + sX * ((rx * ry * 2.0f) - (rw * rz * -2.0f))
                      + sY * ((rz * rz * -2.0f) - (rx * rx * 2.0f))
                      + sZ * ((rw * ry * -2.0f) - (rz * rx * 2.0f));
                res.z = pz + sZ
                      + sX * ((rw * rz * 2.0f) - (ry * rx * -2.0f))
                      + sY * ((rx * rx * 2.0f) - (ry * ry * -2.0f))
                      + sZ * ((rw * ry * -2.0f) - (rx * rx * 2.0f));
                int32_t nti = 0;
                if (![mem read:idxs + (uint64_t)4 * (uint64_t)ti
                             to:&nti size:4]) { okc = NO; break; }
                ti = nti;
            }
            if (!okc) continue;
            if (!isfinite(res.x) || !isfinite(res.y) ||
                !isfinite(res.z)) continue;
            float dy = res.y - feet.y;
            float lat = sqrtf((res.x - feet.x) * (res.x - feet.x) +
                              (res.z - feet.z) * (res.z - feet.z));
            if (dy < 0.15f || dy > 2.60f || lat > 1.50f) continue;
            [ms appendFormat:@"%@/m%X:dy%.2f/l%.2f ", tag,
             (unsigned)mo, dy, lat];
            toks++;
        }
    };
    // (a) dict bone_Head / bone_Spine01 (JOACEPLLDFP @Player+0x16B8)
    {
        uint64_t helper = 0, dict = 0, hn = 0, cn2 = 0, nn2 = 0;
        NSMutableArray<NSString *> *ks = [NSMutableArray array];
        if ([mem read:p.address + OFF_PLAYER_BONE_HELPER to:&helper size:8] &&
            helper > 0x100000000ULL && helper < 0x800000000ULL &&
            [mem read:helper + OFF_BONE_HELPER_DICT to:&dict size:8] &&
            dict > 0x100000000ULL && dict < 0x800000000ULL) {
            [self ffScanBoneDict:dict head:&hn chest:&cn2 neck:&nn2 keys:ks];
        }
        if (hn > 0x100000000ULL && hn < 0x800000000ULL) {
            uint64_t tr = 0;
            if ([mem read:hn + OFF_NODE_TRANSFORM to:&tr size:8]) {
                tried++; compose(tr, @"dictHead");
            }
        }
        if (cn2 > 0x100000000ULL && cn2 < 0x800000000ULL) {
            uint64_t tr = 0;
            if ([mem read:cn2 + OFF_NODE_TRANSFORM to:&tr size:8]) {
                tried++; compose(tr, @"dictChest");
            }
        }
    }
    // (b) the three ITransformNode groups (dump 0x718-0x7B0 = 17,
    //     0xA80-0xAB0 = 7, 0x2580-0x25C0 = 9) + TransformNode fields
    {
        static const uint64_t kGrp[3] = {0x718, 0xA80, 0x2580};
        static const int kCnt[3] = {17, 7, 9};
        for (int g = 0; g < 3; g++) {
            for (int i = 0; i < kCnt[g]; i++) {
                uint64_t node = 0;
                if (![mem read:p.address + kGrp[g] + (uint64_t)i * 8
                        to:&node size:8]) continue;
                if (node < 0x100000000ULL || node > 0x800000000ULL) continue;
                uint64_t tr = 0;
                if ([mem read:node + OFF_NODE_TRANSFORM to:&tr size:8] &&
                    tr > 0x100000000ULL && tr < 0x800000000ULL) {
                    tried++;
                    compose(tr, [NSString stringWithFormat:@"n%llX[%d]",
                                 (unsigned long long)kGrp[g], i]);
                }
            }
        }
        static const uint64_t kTN[2] = {0x1C10, 0x1C38};
        for (int i = 0; i < 2; i++) {
            uint64_t node = 0;
            if (![mem read:p.address + kTN[i] to:&node size:8]) continue;
            if (node < 0x100000000ULL || node > 0x800000000ULL) continue;
            uint64_t tr = 0;
            if ([mem read:node + OFF_NODE_TRANSFORM to:&tr size:8] &&
                tr > 0x100000000ULL && tr < 0x800000000ULL) {
                tried++;
                compose(tr, [NSString stringWithFormat:@"tn%llX",
                             (unsigned long long)kTN[i]]);
            }
        }
    }
    // (c) direct Transform fields — the backing fields behind
    //     get_HeadBoneTransform()/get_RootTransform()/... must live
    //     among these (0x460 is MainCameraTransform, excluded).
    {
        static const uint64_t kTF[5] = {0x780, 0xB88, 0x1478, 0x1A00, 0x25C8};
        for (int i = 0; i < 5; i++) {
            uint64_t tr = 0;
            if (![mem read:p.address + kTF[i] to:&tr size:8]) continue;
            if (tr < 0x100000000ULL || tr > 0x800000000ULL) continue;
            tried++;
            compose(tr, [NSString stringWithFormat:@"tf%llX",
                         (unsigned long long)kTF[i]]);
        }
    }
    // (d) Transform[] @0x1F08 (MJLAKGGGLPH)
    {
        uint64_t arr = 0;
        int32_t len = 0;
        if ([mem read:p.address + 0x1F08 to:&arr size:8] &&
            arr > 0x100000000ULL && arr < 0x800000000ULL &&
            [mem read:arr + OFF_ARRAY_LENGTH to:&len size:4] &&
            len > 0 && len <= 256) {
            int lim = len < 24 ? (int)len : 24;
            for (int i = 0; i < lim; i++) {
                uint64_t tr = 0;
                if (![mem read:arr + OFF_ARRAY_DATA + (uint64_t)i * 8
                             to:&tr size:8]) continue;
                if (tr < 0x100000000ULL || tr > 0x800000000ULL) continue;
                tried++;
                compose(tr, [NSString stringWithFormat:@"T[%d]", i]);
            }
        }
    }
    [ms appendFormat:@"| tried=%d", tried];
    [self log:ms];
    // (e) Player's OWN Vector3 fields: a cached head/chest world
    //     point (what GetChestPos()/GetHeadOverlayAnchorPosition()
    //     read from) shows up here as dy 0.8-2.2, lat < 0.8.
    {
        NSMutableString *vs = [NSMutableString stringWithFormat:
            @"bone2V: e=0x%llX ", (unsigned long long)p.address];
        int vt = 0;
        uint8_t chunk[256];
        for (int base = 0x10; base < 0x2900 && vt < 12; base += 256) {
            if (![mem read:p.address + (uint64_t)base
                        to:chunk size:sizeof(chunk)]) continue;
            for (int o = 0; o + 12 <= 256 && vt < 12; o += 4) {
                float a, b, c2;
                memcpy(&a, chunk + o, 4);
                memcpy(&b, chunk + o + 4, 4);
                memcpy(&c2, chunk + o + 8, 4);
                if (!isfinite(a) || !isfinite(b) || !isfinite(c2)) continue;
                if (a == 0.f && b == 0.f && c2 == 0.f) continue;
                float dy = b - feet.y;
                float lat = sqrtf((a - feet.x) * (a - feet.x) +
                                  (c2 - feet.z) * (c2 - feet.z));
                if (dy < 0.80f || dy > 2.20f || lat > 0.80f) continue;
                [vs appendFormat:@"V+0x%X:dy%.2f/l%.2f ",
                 (unsigned)(base + o), dy, lat];
                vt++;
            }
        }
        if (vt == 0) [vs appendString:@"(none)"];
        [self log:vs];
    }
}

// ============================================================
// #246 — REAL BONE via the symbol-verified Player fields
// (BoneOffsets.md 2026-12-22). Thin wrapper over FFBoneRealSolve:
// reads Player+0xA98 (get_HeadBoneTransform → bone_Head) / +0x720
// (GetHeadTF) and composes the world position from the bone's own
// native matrix entry. Self-throttled diagnostic line (1 / 10 s
// per entity) so the device log shows the winning field + layout.
// ============================================================
- (BOOL)ffRealBoneFor:(FFPlayer *)p head:(FFVector3 *)h chest:(FFVector3 *)c {
    if (!p || !p.address) return NO;
    FFVector3 wp = p.worldPos;
    if (!isfinite(wp.x) || !isfinite(wp.y) || !isfinite(wp.z)) return NO;
    if (fabsf(wp.x) > 2000.f || fabsf(wp.z) > 2000.f) return NO;
    float feet[3] = { wp.x, wp.y, wp.z };
    // #255 — one-shot NATIVE TRANSFORM LAYOUT PROBE. The managed
    // Transform's world position lives on the native side and winScan
    // found no world triplet in the native OBJECT itself — the next
    // candidate is the TransformData block the object points to. Dump
    // the native head bytes + up to 3 pointer targets ONCE per session
    // so the layout can be decoded from a real log instead of guessed
    // ("KHÔNG ĐOÁN" — probe, then read the true bone_Head chain).
    {
        static BOOL sTfDump = NO;
        if (!sTfDump) {
            sTfDump = YES;
            FFMemory *dmem = [FFMemory shared];
            uint64_t dnode = 0, dtr = 0, dnat = 0;
            [dmem read:p.address + 0xA98 to:&dnode size:8];
            if (dnode > 0x100000000ULL && dnode < 0x800000000ULL)
                [dmem read:dnode + OFF_NODE_TRANSFORM to:&dtr size:8];
            if (dtr > 0x100000000ULL && dtr < 0x800000000ULL)
                [dmem read:dtr + 0x10 to:&dnat size:8];
            uint8_t nb[0x80] = {0};
            if (dnat > 0x100000000ULL && dnat < 0x800000000ULL &&
                [dmem read:dnat to:nb size:0x80]) {
                NSMutableString *hx = [NSMutableString stringWithFormat:
                    @"tform: e=0x%llX node=0x%llX tr=0x%llX nat=0x%llX "
                    @"feet=(%.2f,%.2f,%.2f) nat:",
                    (unsigned long long)p.address, (unsigned long long)dnode,
                    (unsigned long long)dtr, (unsigned long long)dnat,
                    (double)feet[0], (double)feet[1], (double)feet[2]];
                for (int o = 0; o < 0x80; o += 8) {
                    uint64_t q; memcpy(&q, nb + o, 8);
                    [hx appendFormat:@" [%X]=0x%llX", (unsigned)o,
                        (unsigned long long)q];
                }
                [self log:hx];
                int tp = 0;
                for (int o = 0; o < 0x80 && tp < 3; o += 8) {
                    uint64_t q; memcpy(&q, nb + o, 8);
                    if (q < 0x100000000ULL || q > 0x800000000ULL) continue;
                    uint8_t tb[0x40] = {0};
                    if (![dmem read:q to:tb size:0x40]) continue;
                    NSMutableString *ts = [NSMutableString stringWithFormat:
                        @"tform: nat+0x%X→0x%llX:", (unsigned)o,
                        (unsigned long long)q];
                    for (int w = 0; w < 0x40; w += 8) {
                        uint64_t q2; memcpy(&q2, tb + w, 8);
                        [ts appendFormat:@" 0x%llX", (unsigned long long)q2];
                    }
                    float ff4[4];
                    memcpy(ff4, tb, 16);
                    [ts appendFormat:@" | f0..3=(%.3f,%.3f,%.3f,%.3f)",
                        (double)ff4[0], (double)ff4[1],
                        (double)ff4[2], (double)ff4[3]];
                    [self log:ts];
                    tp++;
                }
            }
        }
    }
    // #257 — THE ANIMATED HEAD HITBOX FIRST (see ffDanceHeadFor): the
    // game's own head capsule — DanceGroupHitbox.Update() re-places it
    // on the animated skeleton every frame (dump.cs 1337059/1495229,
    // get_HeadCollider). Served only after the candidate PROVES itself
    // on device (feet-motion + measured-head agreement); otherwise NO
    // and the legacy solve below is untouched. This replaces the #256
    // arena trio: device-proven the TransformAccess tree resolves to
    // the avatar ROOT for every bone (#166-#173 entry 0 collapse — the
    // 06:17 log REJECTs dy=0.00 distinct=0 on every body).
    // #261 — THE HEAD-BONE MATRIX FIRST (see ffBoneMatHeadFor): the
    // game's own matrix entry for bone_Head via the user-verified
    // transform offsets. Structured reads, proven-valid serve; if it
    // cannot prove itself the dance capsule below runs unchanged.
    {
        FFVector3 fev = { feet[0], feet[1], feet[2] };
        FFVector3 bh;
        if ([self ffBoneMatHeadFor:p.address feet:fev out:&bh]) {
            float bdy = bh.y - fev.y;
            float bdx = bh.x - fev.x, bdz = bh.z - fev.z;
            if (bdy > 0.28f && bdy < 2.35f &&
                sqrtf(bdx * bdx + bdz * bdz) <= 0.75f) {
                if (h) *h = bh;
                if (c) {
                    float cdy = bdy * 0.72f;
                    if (cdy > 0.15f && cdy < 2.0f) {
                        c->x = fev.x + bdx * 0.72f;
                        c->y = fev.y + cdy;
                        c->z = fev.z + bdz * 0.72f;
                    }
                }
                static CFAbsoluteTime sBmhAt = 0;
                static uint64_t sBmhEnt = 0;
                CFAbsoluteTime tBmh = CFAbsoluteTimeGetCurrent();
                if (FFDiagVerbose() && (sBmhEnt != p.address ? (tBmh - sBmhAt > 3.0)
                                         : (tBmh - sBmhAt > 10.0))) {   // #272/#273
                    sBmhEnt = p.address; sBmhAt = tBmh;
                    [self log:[NSString stringWithFormat:
                        @"boneHead: %@ e=0x%llX head=(%.2f,%.2f,%.2f) "
                        @"dy=%.2f lat=%.2f src=boneMatrix (headNode matrix)",
                        p.name.length ? p.name : @"?",
                        (unsigned long long)p.address,
                        (double)bh.x, (double)bh.y, (double)bh.z,
                        (double)bdy,
                        (double)sqrtf(bdx * bdx + bdz * bdz)]];
                }
                return YES;
            }
        }
    }
    {
        FFVector3 fev = { feet[0], feet[1], feet[2] };
        FFVector3 dh;
        if ([self ffDanceHeadFor:p.address feet:fev out:&dh]) {
            float dy = dh.y - fev.y;
            float dx = dh.x - fev.x, dz = dh.z - fev.z;
            if (dy > 0.28f && dy < 2.35f &&
                sqrtf(dx * dx + dz * dz) <= 0.75f) {
                if (h) *h = dh;
                if (c) {                 // chest on the same lean axis
                    float cdy = dy * 0.72f;
                    if (cdy > 0.15f && cdy < 2.0f) {
                        c->x = fev.x + dx * 0.72f;
                        c->y = fev.y + cdy;
                        c->z = fev.z + dz * 0.72f;
                    }
                }
                static CFAbsoluteTime sDhAt = 0;
                static uint64_t sDhEnt = 0;
                CFAbsoluteTime tDh = CFAbsoluteTimeGetCurrent();
                if (FFDiagVerbose() && (sDhEnt != p.address ? (tDh - sDhAt > 3.0)
                                        : (tDh - sDhAt > 10.0))) {   // #272/#273
                    sDhEnt = p.address; sDhAt = tDh;
                    [self log:[NSString stringWithFormat:
                        @"boneHead: %@ e=0x%llX head=(%.2f,%.2f,%.2f) "
                        @"dy=%.2f lat=%.2f src=hitbox (DanceGroupHead)",
                        p.name.length ? p.name : @"?",
                        (unsigned long long)p.address,
                        (double)dh.x, (double)dh.y, (double)dh.z,
                        (double)dy,
                        (double)sqrtf(dx * dx + dz * dz)]];
                }
                return YES;
            }
        }
    }
    FFBoneRealHit rh;
    if (!FFBoneRealSolve(p.address, feet, &rh)) return NO;
    // A stale avatar pointer can survive a respawn — the composed head
    // must sit on this body's own column (the solve already band-checks,
    // re-check against the feet THIS caller is using). v2: lat tightened
    // 1.25 → 0.75 (the collapsed junk lives at lat 0.5–1.2; measured
    // leans in the device log top out at 0.46).
    float dy = rh.head[1] - feet[1];
    float dx = rh.head[0] - feet[0], dz = rh.head[2] - feet[2];
    if (dy < 0.28f || dy > 2.35f || sqrtf(dx * dx + dz * dz) > 0.75f)
        return NO;
    if (h) { h->x = rh.head[0]; h->y = rh.head[1]; h->z = rh.head[2]; }
    if (c && rh.hasChest) {
        float cdy = rh.chest[1] - feet[1];
        if (cdy > 0.15f && cdy < 2.0f) {
            c->x = rh.chest[0]; c->y = rh.chest[1]; c->z = rh.chest[2];
        }
    }
    static CFAbsoluteTime sRlAt = 0;
    static uint64_t sRlEnt = 0;
    CFAbsoluteTime tRl = CFAbsoluteTimeGetCurrent();
    if (sRlEnt != p.address ? (tRl - sRlAt > 3.0) : (tRl - sRlAt > 10.0)) {
        sRlEnt = p.address; sRlAt = tRl;
        [self log:[NSString stringWithFormat:
            @"headReal: %@ e=0x%llX head=(%.2f,%.2f,%.2f) dy=%.2f src=0x%X %@",
            p.name.length ? p.name : @"?", (unsigned long long)p.address,
            rh.head[0], rh.head[1], rh.head[2], (double)dy,
            (unsigned)rh.headField, FFBoneRealStatus()]];
    }
    return YES;
}

- (BOOL)refreshHeadFor:(FFPlayer *)p {
    if (!p || !p.address) return NO;
    [self ffBone2Diag:p];   // #244 — self-throttled (10 s) bone probe
    [self ffBone3Diag:p];   // #245 — self-throttled (10 s) bone probe
    FFVector3 wp = p.worldPos;
    float hh = FFBoneHeadHeightForPose(p.pose);
    float ch = FFBoneChestHeightForPose(p.pose);
    // #281 — THE TABLE NO LONGER OVERWRITES A LIVE MEASUREMENT. The entry
    // write below stamps the stance TABLE into headPos on every call; on a
    // tick where every rung fails (throttled / chain dropout) the #192
    // carry cannot help a RUNNING body (the cached head is >2 m from the
    // new feet), so the table used to leak into headPos while headMeasAt
    // was still fresh — the ESP box top then flickered between the real
    // measured head and the table height ("Head pos van chua gan dinh").
    // The previous measured point is saved here and restored at the bottom
    // with its TRUE old timestamp, so every consumer still sees the honest
    // age (a wrong serve is worse than no serve).
    FFVector3 prevH281 = p.headPos, prevC281 = p.chestPos;
    float prevHH281 = p.headHeight;
    CFAbsoluteTime prevMeas281 = p.headMeasAt;
    BOOL prevOK281 = p.headBoneOK;
    p.headHeight = hh;
    p.headBoneOK = NO;
    p.headPos   = (FFVector3){wp.x, wp.y + hh, wp.z};
    p.chestPos  = (FFVector3){wp.x, wp.y + ch, wp.z};
    {   // struct property → copy-out / copy-back (see refreshBones)
        FFBoneCache bc = p.bones;
        bc.ref = wp;
        p.bones = bc;
    }
    // #193 — head-source success counters (file scope, shared by the block
    // below and by the next block).
    static int sPoseOK = 0, sPoseAll = 0;

    // ================================================================
    // #246 — HEAD SOURCE #R: THE SYMBOL-VERIFIED BONE FIELDS
    // (BoneOffsets.md 2026-12-22, dump.cs Player :1336190).
    // Player+0xA98 AEBHJNEMBIC = get_HeadBoneTransform() → rig
    // "bone_Head"; alias Player+0x720 HMLALBOMDAL = GetHeadTF().
    // The node's managed Transform (node+0x10) is composed to world
    // space through the bone's OWN native matrix entry (root-anchored
    // layout latch inside FFBoneReal). This is the game's real,
    // animated skull — everything below is a proxy for it. Fronted,
    // not merged: on success the ladder ends here.
    // ================================================================
    {
        FFVector3 rh = {0, 0, 0}, rc = {0, 0, 0};
        // v2 perf gate — the differential solve composes up to four
        // bones (~70 reads); running it for every rostered body at the
        // 30 Hz refresh rate would add tens of thousands of reads/s
        // (exactly what the #243/#245 perf work fought). Sample the real
        // bone at ~10 Hz per body here (8-slot hash); the pose rung
        // below covers the gap at pointer-read cost, and the AIM's own
        // rung 0 calls ffRealBoneFor directly at full rate for the
        // locked target. Unlatched solves are already rate-limited to
        // 0.5 s inside FFBoneReal.
        BOOL tryReal = YES;
        {
            static uint64_t sRrEnt[8] = {0};
            static CFAbsoluteTime sRrAt[8] = {0};
            CFAbsoluteTime tRr = CFAbsoluteTimeGetCurrent();
            int slot = (int)(p.address & 7);
            // #281 — 10 Hz -> ~60 Hz per body. The 14:40 complaint: "Head
            // pos van chua gan dinh va cap nhat nhanh gan bang cac chuyen
            // dong that". The 0.10 s throttle made every non-locked head
            // (ESP dot, box top, candidate picks) step at 10 Hz — half a
            // metre behind a running body — while the aim's own rung 0
            // already calls ffRealBoneFor at full rate for the locked
            // target. The boneFK compose is a structured chain walk (the
            // expensive rungs inside self-throttle), and the pump measured
            // up=0.24 ms in the 14:40 log, so the per-body rate rides the
            // frame now; the #192 carry below still covers a missed tick at
            // pointer cost.
            if (sRrEnt[slot] == p.address && (tRr - sRrAt[slot]) < 0.016)
                tryReal = NO;
            else { sRrEnt[slot] = p.address; sRrAt[slot] = tRr; }
        }
        if (tryReal && [self ffRealBoneFor:p head:&rh chest:&rc]) {
            float dy = rh.y - wp.y;
            p.headPos     = rh;
            p.headHeight  = dy;
            p.headBoneOK  = YES;
            p.headMeasAt  = CFAbsoluteTimeGetCurrent();   // true measurement
            if (rc.y != 0.f || rc.x != 0.f || rc.z != 0.f) {
                float cdy = rc.y - wp.y;
                if (cdy > 0.15f && cdy < 2.0f) p.chestPos = rc;
                else p.chestPos = (FFVector3){ wp.x, wp.y + dy * 0.72f, wp.z };
            } else {
                p.chestPos = (FFVector3){ wp.x + (rh.x - wp.x) * 0.72f,
                                          wp.y + dy * 0.72f,
                                          wp.z + (rh.z - wp.z) * 0.72f };
            }
            p.stanceDown = (dy < 1.15f);
            {   // struct property → copy-out / copy-back
                FFBoneCache bc = p.bones;
                bc.pos[0] = p.headPos;
                bc.pos[1] = p.chestPos;
                bc.ok[0]  = 1;
                bc.ok[1]  = 1;
                bc.ref    = wp;
                p.bones   = bc;
            }
            // Teach the stance table (family-gated, like the pose rung):
            // this is a TRUE measurement of this pose's head height.
            // #248 — hard anatomy bounds: the 20:56 log shows the learned
            // standing height drifted to 1.75 (and a dy=1.90 chain read
            // tried to push it further) because the family gate follows
            // its own drift. Real heads live in 0.30–1.90; junk beyond.
            {
                int lp2 = (p.pose >= 0) ? p.pose
                                        : (p.knocked ? POSE_KNOCKDOWN
                                                     : POSE_STANDING);
                float eH2 = FFBoneHeadHeightForPose(lp2);
                if ((eH2 <= 0.2f || fabsf(dy - eH2) <= 0.30f) &&
                    dy > 0.30f && dy < 1.90f)
                    FFBoneLearnHeadHeight(p.pose, dy);
            }
            [self ffHeadObserve:p.address head:rh feet:wp pose:p.pose];
            return YES;
        }
    }

    // ================================================================
    // #190 — HEAD SOURCE #P: THE ANIMATED POSE OBJECT (Player+0x710)
    // ================================================================
    // Tried FIRST: it is two reads, it is the only source that has ever
    // returned a real head (see ffPosePos:), and everything under it is
    // either the static bind pose or a height guess. If it fails the
    // chain below is untouched — no behaviour is removed, only fronted.
    {
        FFVector3 pp;
        sPoseAll++;                        // #193: honest denominator
        if ([self ffPosePos:p.address feet:wp out:&pp]) {
            float dy = pp.y - wp.y;
            p.headPos    = pp;
            p.headHeight = dy;
            p.headBoneOK = YES;
            p.headMeasAt = CFAbsoluteTimeGetCurrent();   // #230: true measurement
            // chest on the same lean axis, 72 % of the way up
            p.chestPos = (FFVector3){ wp.x + (pp.x - wp.x) * 0.72f,
                                      wp.y + dy * 0.72f,
                                      wp.z + (pp.z - wp.z) * 0.72f };
            // #197 — 1.35 split real standing bodies (1.28–1.44) down the
            // middle and labelled them DOWN. Measured crouch is 1.00–1.10.
            p.stanceDown = (dy < 1.15f);
            // #201 — this dy IS the stance height for p.pose, measured.
            // Feed it to the per-pose table so the fallback stops being a
            // guess; a body that stops resolving keeps the height this
            // stance was really measured at, not 1.34/1.10/0.45.
            // #223 — BUT ONLY WHEN IT STAYS IN THE POSE'S FAMILY. The
            // build-222 log shows `boneMapDiag … pose=1 h=1.55`: three
            // agreeing posePos phantoms (1.55, the same family the F-D
            // latch gate rejects at 1.57–1.71) taught the LEARNED table
            // itself, so even the stance-table fallback aimed 0.45 m
            // over a crouching head. Mirror the family gate here —
            // |dy − expected| ≤ 0.30, expected = learned-if-valid else
            // the rigid constant — so only real measurements teach.
            {
                int lp2 = (p.pose >= 0) ? p.pose
                                        : (p.knocked ? POSE_KNOCKDOWN
                                                     : POSE_STANDING);
                float eH2 = FFBoneHeadHeightForPose(lp2);
                // #248 — hard anatomy bounds (see the #R rung).
                if ((eH2 <= 0.2f || fabsf(dy - eH2) <= 0.30f) &&
                    dy > 0.30f && dy < 1.90f)
                    FFBoneLearnHeadHeight(p.pose, dy);
            }
            // #220 — and feed the TRACKER LATCH with the same-tick pair:
            // this is the read that must start (and keep alive) the 15 s
            // carry, so a lock that lands a second later already has a
            // measured head instead of the stance table.
            [self ffHeadObserve:p.address head:pp feet:wp pose:p.pose];
            {
                FFBoneCache bc = p.bones;
                bc.pos[0] = p.headPos;
                bc.pos[1] = p.chestPos;
                bc.ok[0]  = 1;
                bc.ok[1]  = 1;
                bc.ref    = wp;
                p.bones   = bc;
            }
            static uint64_t sPoseEnt = 0;
            static CFAbsoluteTime sPoseAt = 0;
            static CFAbsoluteTime sPoseSumAt = 0;
            CFAbsoluteTime tP = CFAbsoluteTimeGetCurrent();
            sPoseOK++;
            // #192: rate-limited to one line per 2 s. The old
            // `entity changed` test fired on every call in the multi-entity
            // loop, which is why 14:47:54 printed ten posePos lines in the
            // same second and buried the rest of the log.
            if ((sPoseEnt != p.address) ? ((tP - sPoseAt) > 2.0)
                                        : ((tP - sPoseAt) > 15.0)) {
                sPoseEnt = p.address; sPoseAt = tP;
                void (^hp)(NSString *) = self.logHandler;
                if (hp) hp([NSString stringWithFormat:
                    @"posePos: %@ e=0x%llX +0x%X>+0x%X head=(%.2f,%.2f,%.2f) dy=%.2f "
                    @"dx=%.2f dz=%.2f %@%@",
                    p.name.length ? p.name : @"?", (unsigned long long)p.address,
                    (unsigned)sPoseWinPtr, (unsigned)sPoseWinIn,
                    pp.x, pp.y, pp.z, dy, pp.x - wp.x, pp.z - wp.z,
                    p.stanceDown ? @"DOWN" : @"stand",
                    sPoseWinLate ? @" LM" : @""]);   // #245
            }
            if (tP - sPoseSumAt > 45.0) {   // #273: was 20 s
                sPoseSumAt = tP;
                void (^hs)(NSString *) = self.logHandler;
                if (hs) hs([NSString stringWithFormat:
                    @"posePos: %d/%d entity ticks got a head — fresh=%d "
                    @"carried=%d (stance height only, ≤3 s, X/Z re-read "
                    @"every tick) fallback=%d latRej=%d (head not over its "
                    @"own body) foreign=%d credited=%d", sPoseOK, sPoseAll,
                    sPoseFreshN, sPoseCarriedN,
                    sPoseAll - sPoseFreshN - sPoseCarriedN, sPoseLatN,
                    sPoseForeignN, sPoseCreditN]);
                sPoseOK = 0; sPoseAll = 0;
                sPoseFreshN = 0; sPoseCarriedN = 0; sPoseLatN = 0;
                sPoseForeignN = 0; sPoseCreditN = 0;
            }
            return YES;
        }
    }

    FFLadderCd *cd = ffLadderCdFor(p.address);   // #243 cooldowns
    CFAbsoluteTime nowCd = CFAbsoluteTimeGetCurrent();
    BOOL boneTried = NO, nodeTried = NO, sNodeTried = NO,
         umaTried = NO, nodesTried = NO;   // #243 (function scope: the
    // fail stamps below sit AFTER each rung's closing brace)

    // ================================================================
    // 2026-12-19 — HEAD SOURCE #0: THE GAME'S OWN BONE CACHE
    // ================================================================
    // Player+0x16B8 (JOACEPLLDFP) → +0x10 Dictionary<string,
    // ADMNGLOGIDL>, keyed by the UMA rig names this build actually
    // ships ("bone_Head", "bone_Neck", "bone_Spine01" …), each value
    // holding a MANAGED UnityEngine.Transform at +0x10. The world
    // position of that Transform is read with the engine's own
    // get_position() through the in-process IL2CPP bridge, so this is
    // the animated skull of the avatar — it follows crouch/prone/jump
    // by construction and needs no envelope guesswork.
    //
    // Everything below it (native Transform wallet scans, matrix-tree
    // walks, the pose table) stays as fallback for the frames where
    // the dictionary is not up yet (spawn/teleport) — but when this
    // succeeds the head is REAL, which is what the aim core needs.
    {
        float feet[3] = { wp.x, wp.y, wp.z };
        FFBoneHit bh;
        boneTried = (nowCd - cd->tBone >= 1.0);
        if (boneTried && FFBoneSolve(p.address, feet, &bh) && bh.hasHead) {
            float dy = bh.head[1] - wp.y;
            float dx = bh.head[0] - wp.x, dz = bh.head[2] - wp.z;
            if (dy > -0.80f && dy < 2.60f &&
                sqrtf(dx * dx + dz * dz) < 1.80f) {
                p.headPos     = (FFVector3){ bh.head[0], bh.head[1], bh.head[2] };
                p.headHeight  = dy;
                p.headBoneOK  = YES;
                p.headMeasAt  = CFAbsoluteTimeGetCurrent();   // #230
                p.headNode    = bh.headNode;
                // #220 — the animated skull is the best measurement there
                // is: hand it to the latch too (same rules as posePos).
                [self ffHeadObserve:p.address head:p.headPos feet:wp
                               pose:p.pose];
                if (bh.hasChest) p.chestPos = (FFVector3){ bh.chest[0], bh.chest[1], bh.chest[2] };
                else             p.chestPos = (FFVector3){ wp.x, wp.y + dy * 0.72f, wp.z };
                if (dy > 0.15f && dy < 2.40f) p.stanceDown = (dy < 1.35f);
                {
                    FFBoneCache bc = p.bones;
                    bc.pos[0] = p.headPos;
                    bc.pos[1] = p.chestPos;
                    bc.ok[0] = 1;
                    bc.ok[1] = 1;
                    bc.ref = wp;
                    p.bones = bc;
                }
                static uint64_t sBoneSrcEnt = 0;
                static int      sBoneSrc = 0;
                static CFAbsoluteTime sBoneSrcAt = 0;
                CFAbsoluteTime tB = CFAbsoluteTimeGetCurrent();
                if (sBoneSrcEnt != p.address || sBoneSrc != bh.source ||
                    (tB - sBoneSrcAt) > 15.0) {
                    sBoneSrcEnt = p.address; sBoneSrc = bh.source; sBoneSrcAt = tB;
                    void (^hb)(NSString *) = self.logHandler;
                    if (hb) hb([NSString stringWithFormat:
                        @"HEAD[%d] %@ key=%@ h=%.2fm keys=%d node=0x%llX",
                        bh.source, p.name.length ? p.name : @"?",
                        bh.headKey[0] ? [NSString stringWithUTF8String:bh.headKey] : @"-",
                        (double)dy, bh.keys,
                        (unsigned long long)bh.headNode]);
                }
                return YES;
            }
        }
        if (boneTried) cd->tBone = nowCd;   // #243 (fallthrough = failed)
    }
    nodeTried = (p.headNode && nowCd - cd->tNode >= 1.0);
    if (nodeTried) {
        FFVector3 bp;
        // #166: bone-specific conversion — ffNodeWorld/posExtFull returns
        // the avatar ROOT for every bone (log #165: dy=0.00 everywhere),
        // which can never pass the envelope below. ffBoneWorld reads the
        // native Transform's direct position field instead.
        if ([self ffBoneWorld:p.headNode feet:wp out:&bp]) {
            float dy = bp.y - wp.y;
            // The head bone must live inside the body's height envelope
            // and stay roughly above the feet. A node left over from a
            // previous avatar/round fails this and is dropped so the
            // 2 Hz scan re-resolves it.
            // #163: the old window (−0.60…2.60 m, 1.60 m column) also
            // accepted shoulder-height and overhead (hat/weapon) nodes —
            // the resolver then aimed at ONE fixed body spot per enemy.
            // A real head — standing or crouching — lives in
            // [1.05, 2.15] m and within 1.30 m of the feet (#170:
            // 0.30 let foot-level skeleton results poison aim).
            if (dy > 1.05f && dy < 2.15f &&
                fabsf(bp.x - wp.x) < 1.30f && fabsf(bp.z - wp.z) < 1.30f) {
                // +lift: the Head bone sits at the base of the skull; the
                // hit collider / visual centre is ~0.10 m above it.
                bp.y += 0.10f;
                p.headPos = bp;
                p.headHeight = bp.y - wp.y;
                p.headBoneOK = YES;
                p.headMeasAt = CFAbsoluteTimeGetCurrent();   // #230
                // #220 — a resolved head node position is measured: feed
                // the latch so the carry survives even when the pose
                // chains go stale (the pooled-buffer case).
                [self ffHeadObserve:p.address head:p.headPos feet:wp
                               pose:p.pose];
                {
                    FFBoneCache bc = p.bones;
                    bc.pos[0] = bp;
                    if (p.chestNode) {
                        FFVector3 cp;
                        if ([self ffBoneWorld:p.chestNode feet:wp out:&cp] &&
                            (cp.y - wp.y) > 0.55f && (cp.y - wp.y) < 1.80f &&
                            fabsf(cp.x - wp.x) < 1.30f && fabsf(cp.z - wp.z) < 1.30f) {
                            p.chestPos = cp;
                            bc.pos[1] = cp;
                        }
                    }
                    p.bones = bc;
                }
                return YES;
            }
            // #165: THE decisive diagnostic — refreshBones keeps handing
            // us the dict's ADMNGLOGIDL(bone_Head) value (step2c logs
            // head=0x…), but every device log still shows h=1.62/bone=0,
            // i.e. this branch rejects it. Log the actual walk result so
            // the next log shows WHICH gate fails and with what numbers
            // (dy≈0 → the matrix walk landed on the avatar root;
            // dy≈wp+… → double-compose; ffN=0 → the walk itself broke).
            {
                static CFAbsoluteTime sRejAt = 0;
                CFAbsoluteTime tRej = CFAbsoluteTimeGetCurrent();
                if (tRej - sRejAt > 10.0) {   // global rate — the first
                    sRejAt = tRej;            // build spammed one line
                    [self log:[NSString stringWithFormat:   // per entity
                        @"headNode reject: ent=0x%llX node=0x%llX dy=%.2f dx=%.2f dz=%.2f wp=(%.1f,%.1f,%.1f)",
                        (unsigned long long)p.address,
                        (unsigned long long)p.headNode, dy,
                        bp.x - wp.x, bp.z - wp.z, wp.x, wp.y, wp.z]];
                }
            }
            p.headNode = 0;   // stale → re-resolve on the next scan
        }
    }

    if (nodeTried) cd->tNode = nowCd;   // #243 (fallthrough = failed)
    // ---- fallback: auto-resolved head node (see ffStepHeadResolveFor) --
    sNodeTried = (sHeadNodeOff && nowCd - cd->tSNode >= 1.0);
    if (sNodeTried) {
        uint64_t node = 0;
        if ([[FFMemory shared] read:p.address + sHeadNodeOff to:&node size:8] &&
            node > 0x100000000ULL && node < 0x800000000ULL) {
            FFVector3 hp2;
            // #166: same bone conversion as everywhere else
            if ([self ffBoneWorld:node feet:wp out:&hp2]) {
                float dy = hp2.y - wp.y;
                // #163: same tightened head envelope as above — the old
                // −0.80…2.80 m window accepted knees and overhead props.
                // #170: min 0.30→1.05, same foot-level poison guard.
                if (dy > 1.05f && dy < 2.15f &&
                    fabsf(hp2.x - wp.x) < 1.30f && fabsf(hp2.z - wp.z) < 1.30f) {
                    hp2.y += 0.10f;                 // skull base → hit centre
                    p.headPos    = hp2;
                    p.chestPos   = (FFVector3){wp.x, wp.y + (hp2.y - wp.y) * 0.72f, wp.z};
                    p.headHeight = hp2.y - wp.y;
                    p.headBoneOK = YES;
                    p.headMeasAt = CFAbsoluteTimeGetCurrent();   // #230
                    {
                        FFBoneCache bc = p.bones;
                        bc.pos[0] = p.headPos;
                        bc.pos[1] = p.chestPos;
                        bc.ok[0] = 1;
                        bc.ok[1] = 1;
                        bc.ref = wp;
                        p.bones = bc;
                    }
                    if (p.headHeight > 0.15f && p.headHeight < 2.40f)
                        p.stanceDown = (p.headHeight < 1.35f);
                    return YES;
                }
            }
        }
    }

    if (sNodeTried) cd->tSNode = nowCd;   // #243
    // ---- fallback: UMA skeleton, name-keyed (see ffUMABonesFor) --------
    {
        FFVector3 uh = {0, 0, 0}, uc = {0, 0, 0}, un = {0, 0, 0};
        umaTried = (nowCd - cd->tUma >= 2.0);
        if (umaTried && [self ffUMABonesFor:p head:&uh chest:&uc neck:&un]) {
            p.headPos    = uh;
            p.chestPos   = uc;
            p.headHeight = uh.y - wp.y;
            p.headBoneOK = YES;
            p.headMeasAt = CFAbsoluteTimeGetCurrent();   // #230
            {
                FFBoneCache bc = p.bones;
                bc.pos[0] = uh;
                bc.pos[1] = uc;
                bc.pos[2] = un;
                bc.ok[0] = 1;
                bc.ok[1] = 1;
                bc.ok[2] = (un.y != 0.f) ? 1 : 0;
                bc.ref = wp;
                p.bones = bc;
            }
            float hhU = p.headHeight;
            if (hhU > 0.15f && hhU < 2.40f) p.stanceDown = (hhU < 1.35f);
            return YES;
        }
    }

    if (umaTried) cd->tUma = nowCd;   // #243
    // ---- fallback: Player's own ITransformNode slots (see above) -------
    {
        FFVector3 nh = {0, 0, 0}, nc = {0, 0, 0};
        int slots = 0;
        nodesTried = (nowCd - cd->tNodes >= 2.0);
        if (nodesTried && [self ffHeadFromPlayerNodes:p outHead:&nh outChest:&nc slots:&slots]) {
            p.headPos   = nh;
            p.chestPos  = nc;
            p.headHeight = nh.y - wp.y;
            p.headBoneOK = YES;
            p.headMeasAt = CFAbsoluteTimeGetCurrent();   // #230
            {
                FFBoneCache bc = p.bones;
                bc.pos[0] = nh;
                bc.pos[1] = nc;
                bc.ok[0] = 1;
                bc.ok[1] = 1;
                bc.ref = wp;
                p.bones = bc;
            }
            // measured stance: the ESP "knocked" tint and the aim bone now
            // come from the real skeleton, not from a pose id that reads 0
            // for every remote player in this build.
            float hhR = p.headHeight;
            if (hhR > 0.15f && hhR < 2.40f) p.stanceDown = (hhR < 1.35f);
            static uint64_t sNodeLogEnt = 0;
            if (sNodeLogEnt != p.address) {
                sNodeLogEnt = p.address;
                [self log:[NSString stringWithFormat:
                    @"bones: head from Player nodes @0x%llX (slots=%d/31) h=%.2fm down=%d",
                    (unsigned long long)p.address, slots, hhR, p.stanceDown ? 1 : 0]];
            }
            return YES;
        }
    }

    if (nodesTried) cd->tNodes = nowCd;   // #243
    // ================================================================
    // #230 — HITBOX RUNG: last measured source before the carry.
    // The game's own collider centre (ffHitBoxHead:) — live for BOTH
    // local and remote bodies, because hitboxes follow the animation.
    // Band-gated inside; on success it is a TRUE measurement and gets
    // the same stamps as every rung above.
    // ================================================================
    {
        FFVector3 hb;
        int hbSrc = 0;   // #244
        if ([self ffHitBoxHead:p.address feet:wp out:&hb srcOut:&hbSrc]) {
            float dy = hb.y - wp.y;
            float dx = hb.x - wp.x, dz = hb.z - wp.z;
            // #233 — column gate 0.60 → 0.90, matching PATH A's lag
            // tolerance (the point is read from THIS entity's own
            // wrapper, so a sub-metre offset is pose/physics lag, not
            // another body).
            if (dy > 0.55f && dy < 2.35f &&
                (dx * dx + dz * dz) < 0.90f * 0.90f) {
                p.headPos    = hb;
                p.headHeight = dy;
                // #247 (2026-12-22 device log) — headBoneOK is reserved
                // for MEASURED points. PATH D (src 30-37) is the
                // calibrated capsule HEIGHT (feet+1.60 constant): the aim
                // steered at exactly that synthetic point
                // (aimHead off=(0.00,1.60,0.00) src=2, tgtHeadH=1.60)
                // through the unconditional headBoneOK stamp below, which
                // satisfied the ladder's rung-4 test. v2: only the PATH A
                // chain reads (src 10-19 — the same proven chains
                // ffPosePos watches) mark the head measurable. PATH D
                // still fills headPos/headBox (ESP dot, v61) and stamps
                // headMeasAt (the pick gate + dwell keep their lock
                // reach), but a height constant can never steer the aim.
                p.headBoneOK = (hbSrc >= 10 && hbSrc <= 19) ? YES : NO;
                p.headMeasAt = CFAbsoluteTimeGetCurrent();   // #230 (lock reach)
                p.chestPos   = (FFVector3){ wp.x + dx * 0.72f,
                                            wp.y + dy * 0.72f,
                                            wp.z + dz * 0.72f };
                // collider CENTRE sits ~0.2 m above the old head point:
                // split stand (~1.55) / crouch (~1.15) at 1.35.
                p.stanceDown = (dy < 1.35f) ? YES : NO;
                // #244 — PATH D (src 30-37) is a calibrated capsule
                // HEIGHT, not a measured head point: feeding it to
                // ffTrkLatch let the static dy=1.20 overwrite the
                // measured posePos offset within ticks (build-243:
                // aimHead off=(0.00,1.20,0.00) on every lock while
                // posePos measured 1.00-1.42). PATH D still stamps
                // headMeasAt/headPos above (pick gate + ESP dot), but
                // only PATH A chain reads (src 10-19 — the same proven
                // chains ffPosePos watches) may enter the latch.
                if (hbSrc >= 10 && hbSrc <= 19)
                    [self ffHeadObserve:p.address head:hb feet:wp pose:p.pose];
                {
                    FFBoneCache bc = p.bones;
                    bc.pos[0] = p.headPos;
                    bc.pos[1] = p.chestPos;
                    bc.ok[0]  = 1;
                    bc.ok[1]  = 1;
                    bc.ref    = wp;
                    p.bones   = bc;
                }
                static uint64_t sHbEnt = 0;
                static CFAbsoluteTime sHbAt = 0;
                CFAbsoluteTime tHb2 = CFAbsoluteTimeGetCurrent();
                // #240 — global 2 s floor: PATH D fires for every body now,
                // entity-change alone flooded the log (~10 lines/s).
                if ((tHb2 - sHbAt) > 2.0 &&
                    (sHbEnt != p.address || (tHb2 - sHbAt) > 15.0)) {
                    sHbEnt = p.address; sHbAt = tHb2;
                    void (^hbx)(NSString *) = self.logHandler;
                    if (hbx && FFDiagVerbose()) hbx([NSString stringWithFormat:   // #272 — "SYNTH (height-only, NEVER aims)" spam
                        @"headBox %@: %@ src=%d dy=%.2f lat=%.2f head=(%.2f,%.2f,%.2f)",
                        (hbSrc >= 30) ? @"SYNTH (height-only, NEVER aims)"
                                      : @"MEASURED",
                        p.name.length ? p.name : @"?", hbSrc, dy,
                        sqrtf(dx * dx + dz * dz), hb.x, hb.y, hb.z]);
                }
                return YES;
            }
        }
    }

    // ================================================================
    // #192 — NEVER hand the aim a 1.62 m guess while a REAL head for this
    // same body is still in hand.
    // ================================================================
    // The +0x710 chain drops out for a tick now and then (recycled entity,
    // a teleport, a distant avatar whose pose object is not refreshed), and
    // every dropout used to replace the measured head with the pose
    // constant — the 14:47 log shows exactly that on Nam673x55:
    //
    //   headBest=[-0.3,10.8,44.3]  = feet + 1.62   (tgtHeadH=1.62)
    //
    // while KHAIKYSEVEN in the same second had a real 1.10 m crouched head.
    // The last accepted head for the entity is stored in the player's own
    // bone cache (p.bones.pos[0], only ever written by a successful
    // measurement above), so it is safe to reuse while it still describes
    // the same body: inside the height envelope, within 2 m of the feet.
    {
        FFBoneCache bc2 = p.bones;
        if (bc2.ok[0]) {
            float jx = bc2.pos[0].x - wp.x, jy = bc2.pos[0].y - wp.y,
                  jz = bc2.pos[0].z - wp.z;
            if (jy > 0.25f && jy < 2.30f && (jx * jx + jz * jz) < 4.00f) {
                p.headPos    = bc2.pos[0];
                p.headHeight = jy;
                p.headBoneOK = YES;
                return YES;
            }
        }
    }
    // #281 — restore the last MEASURED point (true old timestamp) instead
    // of leaving the entry's stance table in headPos. See the entry note.
    if (prevMeas281 > 0 &&
        (CFAbsoluteTimeGetCurrent() - prevMeas281) < 3.0) {
        p.headPos    = prevH281;
        p.chestPos   = prevC281;
        p.headHeight = prevHH281;
        p.headMeasAt = prevMeas281;
        p.headBoneOK = prevOK281;
        return YES;
    }
    return NO;
}


// ============================================================
// 2026-12-18 — HP / DEATH, rebuilt around three independent sources
// ============================================================
// Reported symptom: "ESP vẽ thanh máu cho cái xác mà nó cứ còn một
// nửa, không cạn".
//
// Root cause (confirmed by the dump): Free Fire's survival mode RESETS
// the replicated HP var to 100 when a player goes down, while maxHP
// stays 200 → 100/200 = exactly "half a bar" on a corpse. Any code that
// derives "dead" from hp alone therefore draws half bars forever.
//
// The dump gives two independent, non-HP death signals:
//   * roster  : PlayerData.isDead (UIBaseScene nameplate dict → PlayerData)
//   * posture : PlayerNetwork.DHPGHCHDMGA @0x2A58 (JKLBHBEFFAI) — the
//               enum with EPHYSXPOSE_KNOCKDOWN = 8. A killed player is
//               in KNOCKDOWN; that is the "body" the user sees.
// Both are authoritative; HP is only used for the bar height.
//
// ============================================================
// #163 — TRI-STATE ROSTER + DEATH LATCH (the "chập chờn" fix)
// ============================================================
// Reported: on a dead enemy the bar flickers empty ↔ half and the box
// flickers dead-grey ↔ alive-red. Two structural causes:
//   1) FFRosterDeadForEntity mapped EVERY miss (roster empty, key not
//      present yet, PlayerData unresolved) to "not dead" — one failed
//      lookup flipped charDead back to NO and the pool's reset 100/200
//      drew a half bar again;
//   2) updatePlayers rebuilds FFPlayer objects at 2 Hz, and
//      updateFromAddress re-derives alive from the PRI pool (a corpse
//      reads 100/200 → alive) — so for up to 66 ms after every scan the
//      fresh object claimed it was alive.
// Fixes: the roster read becomes TRI-STATE (-1 unknown / 0 alive /
// 1 dead) so a miss can never mean "alive", and a per-address DEATH
// LATCH remembers a observed death until the roster EXPLICITLY reports
// the same entity alive twice in a row (a real revive) or the address
// disappears for 12 s (match end / address reuse). The latch is applied
// at publication time in updatePlayers, so a fresh object is dead from
// its very first frame.
int FFRosterStateForEntity(uint64_t addr);   // -1 unknown / 0 alive / 1 dead
int FFRosterDeadForEntity(uint64_t addr);    // legacy wrapper: 1 only
void FFDeathLatchClearAll(void);             // match change → forget all

typedef struct {
    uint64_t       ent;
    CFAbsoluteTime at;         // last time this address was observed
    CFAbsoluteTime mvAliveAt;  // #273: last movement-proof-of-life time
    uint8_t        dead;       // latched death
    uint8_t        aliveHits;  // consecutive roster-confirmed alive reads
    uint8_t        deadHits;   // #275 consecutive dead observations
    CFAbsoluteTime mvLogAt;    // #276 per-entity CLEARED-log throttle
} FFDeathSlot;
static FFDeathSlot sDeath[96];

static FFDeathSlot *FFDeathSlotFor(uint64_t ent, BOOL create) {
    FFDeathSlot *freeSlot = NULL;
    for (int i = 0; i < 96; i++) {
        if (sDeath[i].ent == ent) return &sDeath[i];
        if (!sDeath[i].ent && !freeSlot) freeSlot = &sDeath[i];
    }
    if (!create) return NULL;
    if (freeSlot) {
        freeSlot->ent = ent; freeSlot->dead = 0;
        freeSlot->aliveHits = 0; freeSlot->deadHits = 0; freeSlot->mvAliveAt = 0;
        freeSlot->mvLogAt = 0;
        freeSlot->at = CFAbsoluteTimeGetCurrent();
        return freeSlot;
    }
    FFDeathSlot *old = &sDeath[ent % 96];   // full: evict by address hash
    old->ent = ent; old->dead = 0; old->aliveHits = 0; old->deadHits = 0; old->mvAliveAt = 0;
    old->mvLogAt = 0;
    old->at = CFAbsoluteTimeGetCurrent();
    return old;
}

// Update + consult the latch.
//   rst      : 1 = roster says dead, 0 = roster FOUND the entity and says
//              alive (the only evidence that may CLEAR a latch),
//              -1 = unknown (miss — must NEVER clear).
//   rawDead  : hp==0-with-max or recycle — an observed death, latches.
// Returns YES while the entity must be treated as dead.
static BOOL FFDeathDecide(uint64_t ent, int rst, BOOL rawDead) {
    if (!ent) return NO;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    FFDeathSlot *s = FFDeathSlotFor(ent, YES);
    if (!s) return rawDead;
    // address unseen for 12 s → gone (match end, entity-pool reuse)
    if (now - s->at > 12.0) { s->dead = 0; s->aliveHits = 0; }
    if (rawDead || rst == 1) {
        // #273 — MOVEMENT OUTRANKS A STALE ROSTER BYTE. A body whose
        // position really MOVED within the last 3 s is alive even if the
        // roster's isDead / hp reads still say dead (the 21:45 log:
        // Mayarchas grey + aim-rejected for a whole round after it had
        // respawned and was walking around).
        // #275 — AND A SINGLE STALE BYTE IS NOT A DEATH. The 22:34 log flaps
        // `dead=1`↔alive and prints `deathLatch CLEARED by movement …
        // moved=1.6m`: one transient recycle/roster byte latched a LIVE
        // enemy dead, the box went grey, the next movement sample revived
        // it. Death now needs TWO consecutive dead observations (the same
        // symmetry the alive path already has) — a real corpse reads dead
        // on every refresh tick and latches within one frame or two, while
        // a one-tick byte flicker can never latch.
        if (now - s->mvAliveAt > 3.0) {
            if (s->deadHits < 255) s->deadHits++;
            if (s->deadHits >= 2) {
                s->dead = 1;
                s->aliveHits = 0;
            }
        } else {
            s->deadHits = 0;   // movement outranks — alive
        }
    } else if (rst == 0) {
        // explicit alive: require 2 consecutive confirms (~1 s at the
        // 2 Hz scan) so one stale roster read cannot flip a corpse
        s->deadHits = 0;
        if (s->aliveHits < 255) s->aliveHits++;
        if (s->aliveHits >= 2) s->dead = 0;
    } else {
        s->aliveHits = 0;   // unknown — hold whatever we know
        s->deadHits = 0;    // #275: a dead latch needs CONSECUTIVE reads
    }
    s->at = now;
    return s->dead ? YES : NO;
}

static void FFDeathLatchSet(uint64_t ent) {
    if (!ent) return;
    FFDeathSlot *s = FFDeathSlotFor(ent, YES);
    if (s) { s->dead = 1; s->aliveHits = 0; s->deadHits = 2;
              s->at = CFAbsoluteTimeGetCurrent(); }
}

void FFDeathLatchClearAll(void) {
    memset(sDeath, 0, sizeof(sDeath));
}

- (void)readHpFor:(FFPlayer *)p {
    if (!p || !p.address) return;
    FFMemory *mem = [FFMemory shared];

    // ---- posture (also refreshes the stance used by the bone fallback)
    int pose = [self poseFor:p.address];
    if (pose >= 0) {
        p.pose = pose;
        p.stanceDown = FFBonePoseIsDown(pose) ? YES : NO;
    }

    // ---- source A: roster isDead (TRI-STATE, #163) ---------------
    int rst = FFRosterStateForEntity(p.address);   // -1 unknown / 0 alive / 1 dead

    // ---- source B: PlayerAttributes (the numbers the game's HUD uses)
    int32_t ahp = -1;
    uint32_t amax = 0;
    uint64_t attr = 0;
    if ([mem read:p.address + OFF_PLAYER_ATTR to:&attr size:8] &&
        attr > 0x100000000ULL && attr < 0x800000000ULL) {
        int32_t h = -1;
        uint32_t m = 0;
        if ([mem read:attr + OFF_HP_CURRENT to:&h size:4] &&
            [mem read:attr + OFF_HP_MAX to:&m size:4] &&
            h >= 0 && h <= 20000 && m >= 1 && m <= 20000 && h <= (int32_t)m) {
            ahp = h;
            amax = m;
        }
    }

    // ---- source C: replication pool (var 0/1 = cur/max, then 23/24)
    int32_t php = -1, pmax = -1;
    uint64_t items = p.priItems;
    if (items < 0x100000000ULL || items > 0x800000000ULL) {
        uint64_t pool = 0;
        if ([mem read:p.address + OFF_PRI_POOL to:&pool size:8] &&
            pool > 0x100000000ULL && pool < 0x800000000ULL) {
            p.priPool = pool;
            [mem read:pool + OFF_PRI_ITEMS to:&items size:8];
        }
    }
    if (items > 0x100000000ULL && items < 0x800000000ULL) {
        p.priItems = items;
        int32_t alen = 0;
        [mem read:items + OFF_LIST_COUNT to:&alen size:4];
        if (alen >= 8 && alen <= 400) {
            #define FF_RD_VAR(idx) ({                                      \
                int32_t _r = -1;                                               \
                int _i = (idx);                                                \
                if (_i >= 0 && _i < alen) {                                    \
                    uint64_t _e = 0, _v = 0;                                   \
                    if ([mem read:items + OFF_ARRAY_DATA + (uint64_t)_i * 8   \
                             to:&_e size:8] &&                                 \
                        _e > 0x100000000ULL && _e < 0x800000000ULL &&          \
                        [mem read:_e + OFF_REPL_DATA_VALUE to:&_v size:8]) {   \
                        int32_t _x = (int32_t)(_v & 0xFFFF);                   \
                        if (_x >= 0 && _x <= 20000) _r = _x;                   \
                    }                                                          \
                }                                                              \
                _r; })
            // 2026-12-18: v0 is THE slot. The old code trusted
            // p.hpVarIdx, a value cached by the 2 Hz roster scan — a
            // stale 23 carried over from a previous match made this read
            // return 0 (= dead) for a full-health enemy, on alternating
            // frames, which is exactly the flicker the user logged.
            int32_t a = FF_RD_VAR(PRI_VAR_HP);
            if (a < 0) a = FF_RD_VAR(23);          // legacy slot, read-only fallback
            if (a >= 0) php = a;
            int32_t b1 = FF_RD_VAR(1);
            if (b1 >= 0) pmax = b1;
            if (pmax < php) pmax = php;
            #undef FF_RD_VAR
        }
    }

    // ---- decide -------------------------------------------------------
    // 2026-12-18 (log 16:04:42): the REPLICATION POOL is authoritative.
    // The old "attr first" order preferred PlayerAttributes 0xE0..0xE8,
    // which for a live remote avatar holds a constant 100 — while the
    // pool's var 0 was the real HP (167 -> 48 -> 196). Result: the bar
    // sat at half and flipped between half and full whenever the attr
    // read failed for a frame ("thanh máu chập chờn ẩn-hiện").
    // Order now: pool v0/v1 -> pool legacy -> attributes -> last good.
    int32_t hp = -1, mx = 0;
    if (php >= 0) {
        hp = php;
        if (pmax > 0) mx = (int32_t)pmax;
    }
    if (hp < 0 && ahp >= 0) {
        hp = ahp;
        if (amax > 0) mx = (int32_t)amax;
    }
    if (mx <= 0) mx = (amax > 0) ? (int32_t)amax : (pmax > 0 ? pmax : 0);
    if (hp < 0) hp = p.hp;              // transient read failure → keep last
    if (mx <= 0) mx = p.maxHp;
    if (mx > 0 && hp > mx) mx = hp;     // never a >100% bar

    BOOL hpDead     = (hp == 0 && mx > 0);
    // #164: OR the dump-verified IsKnockedDownBleed bool (Player+0x13C8,
    // old FFEX 0x1258) with the posture — an independent "downed but
    // alive" signal for the corpse/knocked styling.
    uint8_t kb = 0;
    [mem read:p.address + OFF_PLAYER_KNOCKED_BLEED to:&kb size:1];
    BOOL knocked    = (p.pose == POSE_KNOCKDOWN) || (kb != 0);
    // #163: one decision point — tri-state roster + observed death +
    // latch. A roster MISS (-1) can no longer resurrect a corpse, and
    // the latch keeps the state stable between the 2 Hz scan, the 15 Hz
    // HP tick and any transient read failure (the flicker).
    BOOL latched    = FFDeathDecide(p.address, rst, hpDead);
    BOOL dead       = (rst == 1) || hpDead || latched || knocked;

    p.hp = hp;
    p.maxHp = mx;
    p.charDead = dead;
    p.knocked = knocked;                // bleeding-out / on the ground
    // `alive` keeps its old meaning for the AIM (a knocked enemy is still
    // a legal target and still has a body on screen): only a roster death,
    // an explicit hp==0-with-max or the death LATCH removes it.
    p.alive = !((rst == 1) || hpDead || latched);

    // one-shot cross-check so a mis-read attribute offset is visible in
    // the log instead of silently skewing every bar
    static int sHpCrossN = 0;
    if (sHpCrossN < 6 && (ahp >= 0 || php >= 0)) {
        sHpCrossN++;
        [self log:[NSString stringWithFormat:
            @"hpCross: attr=%d/%u pool=%d/%d → hp=%d/%d pose=%d rst=%d latch=%d dead=%d",
            ahp, amax, php, pmax, p.hp, p.maxHp, p.pose, rst, latched ? 1 : 0,
            dead ? 1 : 0]];
    }
}

- (NSString *)boneStateFor:(FFPlayer *)p {
    if (!p) return @"-";
    return [NSString stringWithFormat:@"bone=%d pose=%d down=%d h=%.2f node=0x%llX",
            p.headBoneOK ? 1 : 0, p.pose, p.stanceDown ? 1 : 0,
            p.headHeight, (unsigned long long)p.headNode];
}

// One-shot dictionary dump for maintenance: shows every rig key of a
// live player so the name matcher can be extended without a new build.
// #183 — one-shot RAW dump of a transform node.
// Every attempt so far guessed which offset inside the node holds the
// position (0x40/0x38/0x48/0x50/0x58/0x60/0x30/0x90 …) and every guess
// passed nothing. The node itself is findable every single frame
// (`bones: nodeDict via Player+0x16B8 … head=0x…`), so print its bytes and
// read the layout off the log instead of searching for it.
// #189 — ONE-HOP OBJECT-GRAPH HUNT.
// The 13:33 log closed every bone route we had:
//   bones: HEAD HUNT local-head — no (feet+1.0..2.25) triple in any slot
//   bones: HEAD HUNT remote-head — no …
//   bones: native TRS sweep finished (448 combinations, 0 in the head band)
//   boneProbe.C 0x28A962300: l+4C=(0,0,1) l+50=(0,1,0) l+54=(1,0,0)
//                            l+5C=(0,0,1) l+6C=(1,-0,0)
//   boneProbe.quat 0x28A962300: +48=(0,0,0,1) +4C=(0,0,1,0) +50=(0,1,0,0)
//                               +54=(1,0,0,0) +58=(0,0,0,1)
// That is DECISIVE: the "native transform" holds only identity/axis
// quaternions and no position at all — it is the STATIC BIND POSE. The
// avatar is skinned in the native animation path; the managed Transform
// objects are never updated in this build. No offset in that object can
// ever give a head, which is why #167…#188 all failed on the same wall.
//
// So widen the net instead of guessing again: walk ONE hop of the entity's
// own pointer graph (+0x0000…+0x0FFF), read 0x200 bytes of every object it
// points at, and look for a triple that IS the head (feet + 1.0…2.25 m,
// within 1.2 m laterally). The local player is used because the answer is
// known exactly. If a bone position is reachable at depth 1 this finds it;
// if not, the question is answered for good.
// #190 — THE HEAD, FOUND.
// #189's graph walk answered on its first run (13:49 log):
//
//   bones: GRAPH HUNT local HIT entity+0x710 → 0x1381C8000 +0x104
//                                    = (67.42,12.78,15.42) dy=1.34 dx=0.00 dz=0.00
//   bones: GRAPH HUNT local HIT entity+0x710 → 0x1381C8000 +0x114
//                                    = (67.42,12.78,15.42) dy=1.34 dx=0.00 dz=0.00
//
// feet were (67.42,11.44,15.42) on that tick. So `Player+0x710` points
// straight at a pose object that carries the LIVE head at +0x104 (written
// twice, +0x114 is the same triple) — exactly on the spine axis above the
// feet, 1.34 m up. It is not the static bind pose: that thing is at
// Player+0x16B8 and holds only identity quaternions.
//
// 1.34 m instead of the 1.62 m fallback is the whole story behind the
// `err=8…14°` lines: we have been aiming 28 cm over every helmet, so the
// solver had to keep dragging the view down and the crosshair never
// settled. This also gives the real crouch/prone height for free (dy
// collapses when the avatar sits), and the lateral component makes lean
// and prone-body aim correct, which a height offset can never do.
//
// Cheap on purpose — two pointer/float reads per entity per tick, no
// sweeps — because it now runs for EVERY entity on the 60 Hz aim path.
// #198 — how the head was obtained this window: a fresh chain read, a
// carried measurement, or the pose table. Reported together so "measured"
// can never quietly mean "guessed".
static int sPoseFreshN = 0, sPoseCarriedN = 0, sPoseLatN = 0;
// #254 — the foreign-head credit ring is declared above
// ffCreditForeignHeads (this line's neighbours keep their #219 names).

// ============================================================
// #216 — LOOSE POSE READ (no lateral filter, no LEARN, no logging).
// Used only when the strict read failed. It returns the head a chain
// answers together with |head - feet| in the XZ plane, so the caller can
// decide: on-column (lat < 0.45) the point is the head; off-column it is a
// LAGGED pose buffer and only its HEIGHT is trustworthy.
// ============================================================
- (BOOL)ffPoseHeadLoose:(uint64_t)entity feet:(FFVector3)feet
                    out:(FFVector3 *)out lat:(float *)lat {
    if (!entity || entity < 0x100000000ULL || entity > 0x800000000ULL) return NO;
    static const uint64_t kLP[10] = {0x710, 0x710, 0xBB8, 0xBB8, 0xF18,
                                     0xF20, 0xF18, 0xF18, 0x710, 0xF20};
    static const uint64_t kLI[10] = {0x104, 0x114, 0x18C, 0x1B4, 0x04C,
                                     0x04C, 0x18C, 0x1B4, 0x0C4, 0x0EC};
    FFMemory *mem = [FFMemory shared];
    BOOL ok = NO;
    float bestLat = 1e9f;
    FFVector3 got = (FFVector3){0, 0, 0};
    for (int c = 0; c < 10; c++) {
        uint64_t obj = 0;
        if (![mem read:entity + kLP[c] to:&obj size:8]) continue;
        if (obj < 0x100000000ULL || obj > 0x800000000ULL) continue;
        float v[3] = {0, 0, 0};
        if (![mem read:obj + kLI[c] to:v size:12]) continue;
        if (!isfinite(v[0]) || !isfinite(v[1]) || !isfinite(v[2])) continue;
        if (fabsf(v[0]) > 2000.f || fabsf(v[2]) > 2000.f) continue;
        if (v[1] < -100.f || v[1] > 2000.f) continue;
        if (fabsf(v[0]) < 0.01f && fabsf(v[1]) < 0.01f && fabsf(v[2]) < 0.01f)
            continue;                       // zeroed pose slot
        float dy = v[1] - feet.y;
        if (dy < 0.25f || dy > 2.30f) continue;   // not a head-height point
        float dx = v[0] - feet.x, dz = v[2] - feet.z;
        float l = sqrtf(dx * dx + dz * dz);
        if (l > 6.0f) continue;             // not this body at all
        if (l < bestLat) {
            bestLat = l;
            got = (FFVector3){v[0], v[1], v[2]};
            ok = YES;
        }
    }
    if (!ok) return NO;
    if (out) *out = got;
    if (lat) *lat = bestLat;
    return YES;
}

// ============================================================
// #255 — HITBOX RECORD IDENTITY (dump.cs: COW.GamePlay.JNHPMNJDKEN).
// Record fields: GameObject 0x18, Collider 0x20, Vector3 0x28/0x34/
// 0x40/0x4C/0x74, part-name string 0x90. The NAME is the identity
// proof — "KHÔNG ĐOÁN": a record naming a chest, arm, leg… is NEVER
// accepted as a head source however plausible its triple looks; a
// head-named record is identity-verified. Unknown/undecodable names
// fall back to the geometry gates only (dy band + own-column).
// ============================================================
static int sHbVKey[8], sHbVVal[8], sHbVN = 0;

- (int)ffHitboxVerdictForOffset:(int)ptrOff entity:(uint64_t)entity {
    for (int i = 0; i < sHbVN; i++)
        if (sHbVKey[i] == ptrOff) return sHbVVal[i];
    int v = 0;
    NSString *nm = nil;
    FFMemory *mem = [FFMemory shared];
    uint64_t rec = 0;
    if ([mem read:entity + (uint64_t)ptrOff to:&rec size:8] &&
        rec > 0x100000000ULL && rec < 0x800000000ULL) {
        // #257 — PART ENUM FIRST (dump.cs 1490113): JNHPMNJDKEN+0x64
        // IPHCIFLEPML : EPKKBKAKNIP { Default=0, Head=1, Body=2 }. The
        // obfuscated record name reads NULL on device, but the game's
        // own part tag is the identity channel the user asked for —
        // "chuỗi head offset thật", grounded in dump.cs, not geometry.
        int32_t tag = 0;
        [mem read:rec + 0x64 to:&tag size:4];
        if (tag == 1) v = 1;
        else if (tag == 2) v = -1;
        if (v != 0) {
            if (sHbVN < 8) {
                sHbVKey[sHbVN] = ptrOff;
                sHbVVal[sHbVN] = v;
                sHbVN++;
                void (^hv0)(NSString *) = self.logHandler;
                if (hv0) hv0([NSString stringWithFormat:
                    @"posePos: hitboxTag +0x%X tag=%d verdict=%d "
                    @"(EPKKBKAKNIP 1=Head 2=Body)", (unsigned)ptrOff, tag, v]);
            }
            return v;
        }
        uint64_t sp = 0;
        if ([mem read:rec + 0x90 to:&sp size:8] &&
            sp > 0x100000000ULL && sp < 0x800000000ULL) {
            nm = [mem readIL2CPPString:sp];
            if (!(nm.length > 0 && nm.length <= 32)) {
                uint32_t l16 = 0;
                uint8_t b16[64] = {0};
                if ([mem read:sp + 0x10 to:&l16 size:4] && l16 >= 1 && l16 <= 32 &&
                    [mem read:sp + 0x14 to:b16 size:l16 * 2])
                    nm = [[NSString alloc] initWithBytes:b16 length:l16 * 2
                        encoding:NSUTF16LittleEndianStringEncoding];
            }
        }
    }
    if (nm.length > 0 && nm.length <= 32) {
        NSString *lc = nm.lowercaseString;
        if ([lc containsString:@"head"] || [lc containsString:@"skull"] ||
            [lc containsString:@"face"])
            v = 1;
        else if ([lc containsString:@"chest"] || [lc containsString:@"spine"] ||
                 [lc containsString:@"arm"] || [lc containsString:@"hand"] ||
                 [lc containsString:@"leg"] || [lc containsString:@"foot"] ||
                 [lc containsString:@"ankle"] || [lc containsString:@"toe"] ||
                 [lc containsString:@"hip"] || [lc containsString:@"neck"] ||
                 [lc containsString:@"pelvis"] || [lc containsString:@"weapon"] ||
                 [lc containsString:@"root"] || [lc containsString:@"hat"] ||
                 [lc containsString:@"hair"])
            v = -1;
    }
    if (sHbVN < 8) {
        sHbVKey[sHbVN] = ptrOff;
        sHbVVal[sHbVN] = v;
        sHbVN++;
        void (^hv)(NSString *) = self.logHandler;
        if (hv) hv([NSString stringWithFormat:
            @"posePos: hitboxName +0x%X name='%@' verdict=%d "
            @"(1=head-verified -1=rejected part 0=unknown)",
            (unsigned)ptrOff, nm.length ? nm : @"(null)", v]);
    }
    return v;
}

- (BOOL)ffPosePos:(uint64_t)entity feet:(FFVector3)feet out:(FFVector3 *)out {
    if (!entity || entity < 0x100000000ULL || entity > 0x800000000ULL) return NO;
    // #191 — one-entry-per-entity memo. The chain read drops out for a
    // tick now and then (recycled entity, teleport, LOD cull on a distant
    // avatar). Without this the head collapsed back to the 1.62 m pose
    // constant for that tick, the box jumped 28 cm and `src` flipped
    // bone→pose→bone.
    static struct { uint64_t e; FFVector3 h; FFVector3 f; CFAbsoluteTime t; int chain; } sMemo[16];   // #243 chain = last-good
    static int sMemoNext = 0;
    // #193 — the set of (Player+ptr, innerOffset) pairs that produce a
    // head, grown at runtime. 16:38 log, `posePos: MISS … why=1` on
    // 0x142576000 / 0x142551000 / 0x142359000: for those entities ALL
    // three known pointers are NULL, so no amount of retrying helps — the
    // pointer lives at a different offset for that body. Instead of
    // guessing again, run one bounded graph walk for the body and REMEMBER
    // the pair that answered. A learned pair is tried for every entity,
    // because they are all the same class.
    static int kPtr[16], kIn[16];
    static int kN = 0;
    if (kN == 0) {
        // #255 — IN-BOUNDS CHAINS ONLY (dump.cs 2026-12-22,
        // COW.GamePlay.Player @1336190). The old +0x18C/+0x1B4 pairs were
        // OUT OF OBJECT: JNHPMNJDKEN ends at 0x90, and
        //   0x18C = 0x140 + 0x4C,  0x1B4 = 0x140 + 0x74
        // — the NEXT POOL RECORD's Vector3 fields, i.e. ANOTHER body's
        // hitbox centre (the "pooled pose buffer" cross-reads that fed
        // latRej ~3600/min and served the wrong body's head). DROPPED.
        // In-bounds identities (field names from dump.cs):
        //   0x710  FollowCamera NPIGAIENJIN
        //          Vector3 LDIEOEOLHGE@0x104, FGCHDANKAHH@0x114
        //   0xBB8 NKMDDEENOEG / 0xBC8 GFNAKGHOBJL /
        //   0xF18 AHIECPJOJOL / 0xF20 BDIDJEBPDHD  =  JNHPMNJDKEN
        //   hitbox records (GameObject@0x18, Collider@0x20,
        //   Vector3 IOOEGEGOKKM@0x28 / FNGPECCEDNC@0x34 /
        //   DMHAABEHJFF@0x40 / DBLKHBPJNBJ@0x4C (proven dy≈1.29),
        //   part-name string@0x90 — identity check: ffHitboxVerdictForOffset)
        kPtr[0] = 0x710; kIn[0] = 0x104;   // FollowCamera LDIEOEOLHGE
        kPtr[1] = 0x710; kIn[1] = 0x114;   // FollowCamera FGCHDANKAHH
        kPtr[2] = 0xF18; kIn[2] = 0x04C;   // JNHPMNJDKEN.DBLKHBPJNBJ
        kPtr[3] = 0xF20; kIn[3] = 0x04C;   // JNHPMNJDKEN.DBLKHBPJNBJ
        kPtr[4] = 0xF18; kIn[4] = 0x028;   // IOOEGEGOKKM
        kPtr[5] = 0xF20; kIn[5] = 0x028;
        kPtr[6] = 0xF18; kIn[6] = 0x040;   // DMHAABEHJFF
        kPtr[7] = 0xF20; kIn[7] = 0x040;
        kPtr[8] = 0xBB8; kIn[8] = 0x04C;
        kPtr[9] = 0xBB8; kIn[9] = 0x028;
        kPtr[10] = 0xBC8; kIn[10] = 0x04C;
        kPtr[11] = 0xBC8; kIn[11] = 0x028;
        kPtr[12] = 0xBB8; kIn[12] = 0x040;
        kPtr[13] = 0xBC8; kIn[13] = 0x040;
        kPtr[14] = 0xF18; kIn[14] = 0x034; // FNGPECCEDNC
        kPtr[15] = 0xF20; kIn[15] = 0x034;
        kN = 16;
    }
    CFAbsoluteTime tNow = CFAbsoluteTimeGetCurrent();
    // #220 — warm this body's feet ring from the PUMP side. The ring
    // used to fill only inside ffHeadTrackTick (the aim's current
    // candidate), so late reads for any other body — and for a body
    // locked <1 s ago — had nothing to match against and were thrown
    // away as "wrong object" (build-219: latRej=11889 of 15082).
    // Same ring the aim reads, so a latch built here is visible to the
    // tracker immediately; the 2 ms dedup absorbs pump+aim double ticks.
    FFHeadTrk *trk = ffTrkFor(entity);
    ffTrkAppendFeet(trk, &feet, tNow);
    int slot = -1;
    for (int i = 0; i < 16; i++)
        if (sMemo[i].e == entity) { slot = i; break; }
    BOOL ok = NO;
    // #197: 4 = the chain answered with a ZEROED position (world origin)
    int  missWhy = 0;            // 1 no pointer, 2 height band, 3 lateral, 4 zeroed
    float missDy = 0.f, missLat = 0.f;
    int  usefulN = 0, degenN = 0;   // chains that gave a real / a zeroed triple
    FFVector3 got = (FFVector3){0, 0, 0};
    FFMemory *mem = [FFMemory shared];
    // #243 — this body's last-good chain FIRST (2 reads on a hit
    // instead of up to 16); misses still walk every chain.
    int prefChain = (slot >= 0) ? sMemo[slot].chain : 0;
    if (prefChain < 0 || prefChain >= kN) prefChain = 0;
    int winChain = -1;
    sPoseWinLate = NO;   // #245
    for (int ci2 = 0; ci2 < kN && !ok; ci2++) {
        int c = (prefChain + ci2) % kN;
        // #255 — identity gate: a record named Chest/Arm/Leg/… is never
        // a head source (camera chain 0x710 carries no record name).
        if (kPtr[c] != 0x710 &&
            [self ffHitboxVerdictForOffset:kPtr[c] entity:entity] < 0)
            continue;
        uint64_t obj = 0;
        if (![mem read:entity + (uint64_t)kPtr[c] to:&obj size:8] ||
            obj < 0x100000000ULL || obj > 0x800000000ULL) { if (!missWhy) missWhy = 1; continue; }
        float v[3] = {0, 0, 0};
        if (![mem read:obj + (uint64_t)kIn[c] to:v size:12]) continue;
        if (!isfinite(v[0]) || !isfinite(v[1]) || !isfinite(v[2])) continue;
        if (fabsf(v[0]) > 2000.f || fabsf(v[2]) > 2000.f) continue;
        if (v[1] < -100.f || v[1] > 2000.f) continue;
        float dy = v[1] - feet.y;
        float dx = v[0] - feet.x, dz = v[2] - feet.z;
        // #197 — A ZEROED POSE BUFFER IS NOT A STANCE. The 19:21 log shows
        // four different bodies all reporting byte-identical
        // `dy=-11.84 lat≈70`: subtract the feet and you land on (0,0,0),
        // the world origin. That pooled pose slot was never filled (culled
        // body, recent respawn, spectator slot). Counting that as
        // "why=2/3 stance reject" was actively harmful: LEARN only runs
        // when why==1, so the bodies that most needed learning were the
        // ones that could never trigger it.
        if (fabsf(v[0]) < 0.01f && fabsf(v[1]) < 0.01f && fabsf(v[2]) < 0.01f) {
            degenN++;
            if (!missWhy) missWhy = 4;
            continue;
        }
        usefulN++;                       // a real position came back
        // The offsets are PROVEN, so this band is only a sanity net
        // against a stale pointer on a recycled entity. It has to admit a
        // PRONE head (~0.3 m) but not a corpse field on the floor.
        missDy = dy;
        missLat = sqrtf(dx * dx + dz * dz);
        // #220 — LATE, NOT WRONG: before rejecting a read that failed
        // the same-tick gates, try it against this body's own feet
        // RING (the pump now keeps that ring warm — see the append at
        // entry). A match means the pose buffer answered with a spot
        // the body visited in the last ~3.9 s (LOD/pooled update): the
        // head is replanted on the CURRENT feet and returned as a real
        // measurement. A pooled read belonging to ANOTHER body (the
        // build-219 latRej lines, lat 16–79 m) matches nothing here
        // and is still rejected — the #199 gates are untouched.
        if (dy < 0.30f || dy > 2.25f) {
            FFVector3 lh = {0,0,0}, lo = {0,0,0};
            if (ffTrkLateMatch(trk, v, &feet, tNow, &lh, &lo)) {
                sPoseWinLate = YES; got = lh; ok = YES; winChain = c;
            } else {
                if (!missWhy) missWhy = 2;
                continue;
            }
        }
        // #199 — 1.20 m was three times too generous and it is the reason
        // the crosshair parked somewhere that was not the head. A real head
        // sits ON the body's column: every verified hit in the device logs
        // has dx 0.00–0.09, dz 0.00–0.13 (lean adds ~0.3 m at most). A
        // 1.20 m tolerance therefore accepted a NEIGHBOURING avatar's head
        // — a teammate standing 1 m to the side — and the aim pointed there
        // while the real head moved away, which reads exactly as "aim cứ
        // aim về chỗ đầu lúc địch đứng im".
        if (!ok && dx * dx + dz * dz > 0.45f * 0.45f) {
            FFVector3 lh = {0,0,0}, lo = {0,0,0};
            if (ffTrkLateMatch(trk, v, &feet, tNow, &lh, &lo)) {
                sPoseWinLate = YES; got = lh; ok = YES; winChain = c;
            } else {
                sPoseLatN++;                    // #199: off-column head
                if (!missWhy) missWhy = 3;
                // #254 — offer the read to the body it IS over (see the
                // foreign-head credit ring + ffCreditForeignHeads).
                sForeign[sForeignNext].head = (FFVector3){ v[0], v[1], v[2] };
                sForeign[sForeignNext].from = entity;
                sForeign[sForeignNext].at   = tNow;
                sForeignNext = (sForeignNext + 1) % 12;
                sPoseForeignN++;
                continue;
            }
        }
        if (ok) break;
        sPoseWinLate = NO;   // #245: fresh same-tick chain read
        got = (FFVector3){ v[0], v[1], v[2] };
        ok = YES; winChain = c;
    }
    // #193/#196 — one LEARN for a body whose known pointers are all NULL,
    // and now EVERY attempt reports itself. The 19:14 device log ran a full
    // session with `why=1` on every remote body and produced ZERO "LEARNED"
    // lines — and a silent learn is indistinguishable from a learn that
    // never ran, so we could not tell whether the walk was wrong or absent.
    // Range widened to +0x100..+0x2FFF (the local player's live head object
    // hangs off +0x710 / +0xBB8 / +0xF18, all inside that window; a remote's
    // may sit higher) with a cap on how many objects we probe, so one
    // attempt can never stall the render tick.
    if (FF_DIAG_BONES && !ok && usefulN == 0) {
        static CFAbsoluteTime sLearnAt = 0;
        static int sLearnTries = 0, sLearnHits = 0, sMapDumps = 0;
        void (^hl0)(NSString *) = self.logHandler;
        if (tNow - sLearnAt > 2.0) {
            sLearnAt = tNow;
            sLearnTries++;
            int ptrN = 0, probed = 0, hitOff = 0, hitIn = 0;
            // #197 NEAR — the 19:21 log proved the walk runs (161 pointers,
            // 80 tries) but said nothing about HOW CLOSE it got, so "no hit"
            // was still ambiguous: wrong region, or band only 30 cm off?
            // Keep the three triplets closest to a head and print them even
            // when none qualifies.
            int   nearN = 0;
            int   nearOff[3] = {0, 0, 0}, nearIn[3] = {0, 0, 0};
            float nearDy[3] = {0, 0, 0}, nearLat[3] = {0, 0, 0};
            float nearScore[3] = {1e9f, 1e9f, 1e9f};
            for (int off = 0x100; off + 8 <= 0x3000 && !ok; off += 8) {
                uint64_t obj = 0;
                if (![mem read:entity + (uint64_t)off to:&obj size:8]) continue;
                if (obj < 0x100000000ULL || obj > 0x800000000ULL) continue;
                ptrN++;
                if (probed >= 240) continue;
                probed++;
                uint8_t buf[0x200];
                memset(buf, 0, sizeof(buf));
                if (![mem read:obj to:buf size:sizeof(buf)]) continue;
                for (int o = 0x00; o + 12 <= 0x200; o += 4) {
                    float a = 0, b = 0, c2 = 0;
                    memcpy(&a, buf + o, 4);
                    memcpy(&b, buf + o + 4, 4);
                    memcpy(&c2, buf + o + 8, 4);
                    if (!isfinite(a) || !isfinite(b) || !isfinite(c2)) continue;
                    float dy = b - feet.y;
                    float dx = a - feet.x, dz = c2 - feet.z;
                    {
                        float lat2 = sqrtf(dx * dx + dz * dz);
                        if (dy > 0.10f && dy < 3.00f && lat2 < 3.00f) {
                            float sc = fabsf(dy - 1.30f) + lat2;
                            for (int q = 0; q < 3; q++) {
                                if (sc >= nearScore[q]) continue;
                                for (int w = 2; w > q; w--) {
                                    nearScore[w] = nearScore[w - 1];
                                    nearOff[w]   = nearOff[w - 1];
                                    nearIn[w]    = nearIn[w - 1];
                                    nearDy[w]    = nearDy[w - 1];
                                    nearLat[w]   = nearLat[w - 1];
                                }
                                nearScore[q] = sc; nearOff[q] = off;
                                nearIn[q] = o; nearDy[q] = dy; nearLat[q] = lat2;
                                if (nearN < 3) nearN++;
                                break;
                            }
                        }
                    }
                    if (dy < 1.00f || dy > 2.10f) continue;
                    if (dx * dx + dz * dz > 0.45f * 0.45f) continue;
                    got = (FFVector3){ a, b, c2 };
                    ok = YES;
                    hitOff = off; hitIn = o;
                    if (kN < 12) { kPtr[kN] = off; kIn[kN] = o; kN++; }
                    break;
                }
            }
            if (ok) {
                sLearnHits++;
                if (hl0) hl0([NSString stringWithFormat:
                    @"posePos: LEARNED entity+0x%X +0x%X for e=0x%llX dy=%.2f "
                    @"lat=%.2f (%d ptr / %d probed, known pairs now %d, hits=%d)",
                    hitOff, hitIn, (unsigned long long)entity,
                    (double)(got.y - feet.y),
                    (double)sqrtf((got.x - feet.x) * (got.x - feet.x) +
                                  (got.z - feet.z) * (got.z - feet.z)),
                    ptrN, probed, kN, sLearnHits]);
            } else if (sLearnTries <= 4 || (sLearnTries % 8) == 0) {
                NSMutableString *ns = [NSMutableString string];
                for (int q = 0; q < nearN; q++)
                    [ns appendFormat:@"+0x%X/+0x%X dy=%.2f lat=%.2f  ",
                        nearOff[q], nearIn[q],
                        (double)nearDy[q], (double)nearLat[q]];
                if (hl0) hl0([NSString stringWithFormat:
                    @"posePos: LEARN try #%d e=0x%llX feet=(%.1f,%.1f,%.1f) — "
                    @"%d pointer(s) in +0x100..+0x2FFF, %d probed, no head in "
                    @"band (1.00..2.10 m / 0.60 m lat); NEAREST %d: [%@] hits=%d",
                    sLearnTries, (unsigned long long)entity,
                    (double)feet.x, (double)feet.y, (double)feet.z,
                    ptrN, probed, nearN, ns, sLearnHits]);
            }
        }
        // #196 PMAP — a one-off map of which 8-byte slots in the entity hold
        // a plausible pointer. The LOCAL player answers at +0x710/+0xBB8/
        // +0xF18; printing the SAME map for up to 4 bodies makes the diff
        // that finds a remote body's head object visible in a single log,
        // instead of another round of guessing.
        if (sMapDumps < 5) {
            sMapDumps++;
            // #197 — a pointer list alone was not enough. For every pointer
            // we now ask the only question that matters: does the object it
            // points at CONTAIN a head-like position triple (0.30..2.30 m
            // above the feet, within 1.20 m of the feet column)? The local
            // player answers `+0x710 → +0x104`; whatever answers for a body
            // whose +0x710 is NULL is the offset we are looking for, named
            // outright instead of inferred.
            NSMutableString *ms = [NSMutableString string];
            int n = 0, probed = 0, headLike = 0;
            for (int off = 0x100; off + 8 <= 0x2000; off += 8) {
                uint64_t obj = 0;
                if (![mem read:entity + (uint64_t)off to:&obj size:8]) continue;
                if (obj < 0x100000000ULL || obj > 0x800000000ULL) continue;
                n++;
                if (probed >= 90) continue;
                probed++;
                uint8_t hb[0x120];
                memset(hb, 0, sizeof(hb));
                if (![mem read:obj to:hb size:sizeof(hb)]) continue;
                int bestO = -1;
                float bestDy = 0.f, bestLat = 1e9f;
                for (int o = 0x00; o + 12 <= 0x120; o += 4) {
                    float a = 0, b = 0, c2 = 0;
                    memcpy(&a, hb + o, 4);
                    memcpy(&b, hb + o + 4, 4);
                    memcpy(&c2, hb + o + 8, 4);
                    if (!isfinite(a) || !isfinite(b) || !isfinite(c2)) continue;
                    if (fabsf(a) < 0.01f && fabsf(b) < 0.01f && fabsf(c2) < 0.01f)
                        continue;
                    float dy = b - feet.y;
                    float dx = a - feet.x, dz = c2 - feet.z;
                    float lat = sqrtf(dx * dx + dz * dz);
                    if (dy < 0.30f || dy > 2.30f) continue;
                    if (lat > 1.20f) continue;
                    if (lat < bestLat) { bestLat = lat; bestDy = dy; bestO = o; }
                }
                if (bestO >= 0) {
                    headLike++;
                    if (headLike <= 6)
                        [ms appendFormat:@"+0x%X>+0x%X dy=%.2f lat=%.2f | ",
                            off, bestO, (double)bestDy, (double)bestLat];
                }
            }
            if (hl0) hl0([NSString stringWithFormat:
                @"posePos: PMAP e=0x%llX local=%d ptrs=%d probed=%d headLike=%d [%@]",
                (unsigned long long)entity, (entity == _localPlayer) ? 1 : 0,
                n, probed, headLike, ms]);
        }
    }
    if (ok) {
        sPoseFreshN++;
        if (slot < 0) { slot = sMemoNext; sMemoNext = (sMemoNext + 1) & 15; }
        sMemo[slot].e = entity;
        sMemo[slot].h = got;
        sMemo[slot].f = feet;
        sMemo[slot].t = tNow;
        sMemo[slot].chain = winChain;   // #243
        if (winChain >= 0 && winChain < kN) {   // #244
            sPoseWinPtr = kPtr[winChain];
            sPoseWinIn  = kIn[winChain];
        }
        ffPoseDyRecord(entity, got.y - feet.y);   // #241 cal source (fresh only, #242)
        if (out) *out = got;
        return YES;
    }
    // ================================================================
    // #198 — CARRY THE MEASURED HEAD, DO NOT SNAP BACK TO A CONSTANT.
    // This is the whole "đầu địch không cố định, nó dao động theo chạy và
    // nhảy" complaint, and the old memo test was the cause:
    //
    //     if (fdx*fdx + fdz*fdz < 1.00f)   // feet still where they were
    //
    // A running enemy covers 6–7 m/s, so that test failed after 0.15 s and
    // the head SNAPPED back to `feet + 1.34` — the box and the crosshair
    // jumped 30–90 cm the instant the chain dropped a tick, which is
    // exactly what a player sees as "aim không theo đầu khi nó chạy/nhảy".
    //
    // The measured quantity that IS stable for a body is its STANCE HEIGHT
    // (dy = 0.94 crouched … 1.51 standing, 0.32–0.56 knocked down). So
    // store dy, and re-apply it to the feet as they are read NOW — the
    // head column then follows the run and the jump exactly, because X and
    // Z are never remembered. Only while the body has not teleported.
    // 3 s: the stance (dy) of a body is stable for seconds — a body that
    // was standing 2 s ago is still standing. X/Z are re-read every tick,
    // so a longer window cannot make the point stale, only the height.
    if (slot >= 0 && (tNow - sMemo[slot].t) < 3.00) {
        // Only the HEIGHT is carried. The sideways lean measured a moment
        // ago belongs to a moment ago — carrying it moved the aim point up
        // to 1.8 m off the body (log: tgt=(34.5,9.0,72.8) but the target
        // point used (35.0,10.5,71.0)). X and Z always come from the feet
        // that were read THIS tick, so the head column is current even when
        // the chain drops out; only the stance height is remembered.
        float mdy = sMemo[slot].h.y - sMemo[slot].f.y;
        float fdx = feet.x - sMemo[slot].f.x, fdz = feet.z - sMemo[slot].f.z;
        if (fdx * fdx + fdz * fdz < 625.0f &&      // < 25 m: not a respawn
            mdy > 0.30f && mdy < 2.25f) {
            sPoseCarriedN++;
            { int wc = sMemo[slot].chain;   // #244
              if (wc >= 0 && wc < kN) {
                  sPoseWinPtr = kPtr[wc];
                  sPoseWinIn  = kIn[wc];
              } }
            // #242 — do NOT ffPoseDyRecord here: re-recording the carried
            // dy every tick kept a stale stance height alive indefinitely
            // and poisoned PATH D calibration (build-241: cal −0.26→−0.10).
            got = (FFVector3){ feet.x, feet.y + mdy, feet.z };
            if (out) *out = got;
            return YES;
        }
    }
    {
        static CFAbsoluteTime sMissAt = 0;
        if (FFDiagVerbose() && tNow - sMissAt > 8.0) {   // #273
            sMissAt = tNow;
            void (^hm)(NSString *) = self.logHandler;
            if (hm) hm([NSString stringWithFormat:
                @"posePos: MISS e=0x%llX why=%d dy=%.2f lat=%.2f known=%d "
                @"(why: 1=no pointer 2=height band 3=lateral 4=zeroed pose)",
                (unsigned long long)entity, missWhy,
                (double)missDy, (double)missLat, kN]);
        }
    }
    if (slot >= 0) sMemo[slot].e = 0;
    return NO;
}

// ============================================================
// #200 — PROBE THE LOCKED REMOTE, NOT THE LOCAL PLAYER.
// Every head diagnostic in the log so far has been spent on the LOCAL
// player, because the 60 s gate in refreshBones: is global and the local
// entity is processed first:
//     bones: nodeDict via Player+0x16B8 … keys=[bone_Root … bone_Head]
//     bones: DUMP local-head … / GRAPH HUNT local …
// The result is that we know exactly where the local head is (5 graph
// hits, dy 1.28/1.29/1.34) and NOTHING about a remote one — while the
// lock reports `hOK=0 tgtHeadH=1.34` forever, i.e. the aim point is
// `feet + table constant` and never a measured head.
//
// The two entities that never resolve — 0x14AF38000 ({dâu}@) and
// 0x145C07000 (snzjshshtwsv) — report `posePos: MISS … lat=608.85`,
// i.e. the known graph pairs hand back a point 600 m away. This prints,
// for the entity the aim is actually locked on:
//   (1) what each of the 5 proven pairs returns right now (dy / lateral),
//   (2) whether that entity has its own Player+0x16B8 bone dict (the
//       path that yields bone_Head for the local player),
//   (3) the full one-hop graph hunt for THAT body, which has never run
//       on a remote.
// ============================================================
- (void)ffLockProbe:(uint64_t)entity name:(NSString *)name feet:(FFVector3)feet {
    if (!FFDiagVerbose()) return;   // #272 — aimProbe: 3-line dump + node/graph hunts per lock
    static CFAbsoluteTime sAt = 0;
    static uint64_t sEnt = 0;
    static CFAbsoluteTime sAnyAt = 0;
    static int sProbeN = 0;
    CFAbsoluteTime tNow = CFAbsoluteTimeGetCurrent();
    // ============================================================
    // #208 — THE PROBE WAS COSTING 18–33 ms PER HIT, DURING THE FIGHT.
    // The 21:59 log pairs every probe burst with a frame-time spike:
    //     perf: up=0.53ms  →  perf: up=18.70ms / 19.33ms / 33.62ms
    // and each burst is ~25 log lines plus a one-hop graph hunt over
    // 101–115 objects, emitted from the SAME queue the 60 Hz aim rides.
    // The old throttle was `per entity, 15 s` — useless: the lock changes
    // entity every ~2 s, so it re-fired on every switch. It is now also
    // throttled GLOBALLY: one probe burst per 20 s, period. Diagnostics
    // must never outrank the aim loop.
    // ============================================================
    if (entity == sEnt && tNow - sAt < 15.0) return;
    if (tNow - sAnyAt < 20.0) { sEnt = entity; sAt = tNow; return; }
    sAnyAt = tNow; sProbeN++;
    sEnt = entity; sAt = tNow;
    if (!entity || entity < 0x100000000ULL || entity > 0x800000000ULL) return;
    FFMemory *mem = [FFMemory shared];
    NSString *nm = name.length ? name : @"?";
    [self log:[NSString stringWithFormat:
        @"aimProbe: %@ e=0x%llX feet=(%.2f,%.2f,%.2f) local=%d",
        nm, (unsigned long long)entity, feet.x, feet.y, feet.z,
        (entity == _localPlayer) ? 1 : 0]];
    // (1) the five proven pairs, one line
    static const int kP[5] = { 0x710, 0x710, 0xBB8, 0xBB8, 0xF18 };
    static const int kI[5] = { 0x104, 0x114, 0x18C, 0x1B4, 0x04C };
    NSMutableString *ms = [NSMutableString string];
    for (int c = 0; c < 5; c++) {
        uint64_t obj = 0;
        if (![mem read:entity + (uint64_t)kP[c] to:&obj size:8] ||
            obj < 0x100000000ULL || obj > 0x800000000ULL) {
            [ms appendFormat:@"+0x%X>nil | ", kP[c]];
            continue;
        }
        float v[3] = {0, 0, 0};
        if (![mem read:obj + (uint64_t)kI[c] to:v size:12]) {
            [ms appendFormat:@"+0x%X>rd | ", kP[c]];
            continue;
        }
        float lat = sqrtf((v[0]-feet.x)*(v[0]-feet.x) + (v[2]-feet.z)*(v[2]-feet.z));
        [ms appendFormat:@"+0x%X>+0x%X dy=%.2f lat=%.2f | ",
            kP[c], kI[c], v[1] - feet.y, lat];
    }
    [self log:[NSString stringWithFormat:@"aimProbe: %@ pairs %@", nm, ms]];
    // (2) does THIS body carry its own bone dictionary?
    uint64_t helper = 0, dict2 = 0;
    if ([mem read:entity + OFF_PLAYER_BONE_HELPER to:&helper size:8] &&
        helper > 0x100000000ULL && helper < 0x800000000ULL &&
        [mem read:helper + OFF_BONE_HELPER_DICT to:&dict2 size:8] &&
        dict2 > 0x100000000ULL && dict2 < 0x800000000ULL) {
        uint64_t hd = 0, ch = 0, nk = 0;
        NSMutableArray<NSString *> *keys = [NSMutableArray array];
        [self ffScanBoneDict:dict2 head:&hd chest:&ch neck:&nk keys:keys];
        NSString *j = [keys componentsJoinedByString:@","];
        if (j.length > 400) j = [j substringToIndex:400];
        [self log:[NSString stringWithFormat:
            @"aimProbe: %@ +0x16B8=0x%llX dict=0x%llX count=%lu head=0x%llX keys=[%@]",
            nm, (unsigned long long)helper, (unsigned long long)dict2,
            (unsigned long)keys.count, (unsigned long long)hd, j]];
        if (hd) [self ffNodeDump:hd tag:[NSString stringWithFormat:@"lock:%@", nm] feet:feet];
    } else {
        [self log:[NSString stringWithFormat:
            @"aimProbe: %@ +0x16B8=0x%llX dict=0x%llX — no bone dictionary on this body",
            nm, (unsigned long long)helper, (unsigned long long)dict2]];
    }
    // (3) the graph hunt for THIS body
    [self ffGraphHunt:entity feet:feet tag:[NSString stringWithFormat:@"lock:%@", nm]];
}

// ============================================================
// #232 — headMiss: the aimProbe inventory for a body the PICK just
// rejected as unmeasurable (meas-rej=11-13 of 14 in build-231).
// aimProbe only ever ran for LOCKED targets, so the failing bodies
// were never inspected. One line per 10 s names the first of them
// and prints every field that could still hold its REAL head as
// dy/lat against its own feet: -999 = pointer null, -888 = vector
// unreadable. #233 gates on this evidence, never on a guess.
// ============================================================
- (void)ffHeadMissDiag:(FFPlayer *)p dist:(float)dist {
    if (!p || !p.address) return;
    static CFAbsoluteTime sAt = 0;
    static uint64_t sLast = 0;
    CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
    if (t - sAt < 10.0) return;
    // #233 — rotate: never name the same body twice in a row while
    // another failing one is available (the pick's iteration order is
    // fixed, so without this the line repeated the first entity
    // forever); a lone failing body still re-logs after 30 s.
    if (p.address == sLast && t - sAt < 30.0) return;
    sAt = t;
    sLast = p.address;
    FFMemory *mem = [FFMemory shared];
    uint64_t entity = p.address;
    FFVector3 feet = p.worldPos;
    NSMutableString *ms = [NSMutableString string];
    static const uint64_t kP[5] = {0x710, 0x710, 0xBB8, 0xBB8, 0xF18};
    static const uint32_t kI[5] = {0x104, 0x114, 0x18C, 0x1B4, 0x04C};
    float p0[3] = {999.f, 999.f, 999.f};      // #233: BB8 raw vector
    for (int c = 0; c < 5; c++) {
        uint64_t obj = 0;
        float dy = 999.f, lat = 999.f;
        if (![mem read:entity + kP[c] to:&obj size:8] ||
            obj < 0x100000000ULL || obj > 0x800000000ULL) {
            dy = -999.f;                      // pointer null
        } else {
            float v[3];
            if ([mem read:obj + kI[c] to:v size:12] && isfinite(v[0]) &&
                isfinite(v[1]) && isfinite(v[2])) {
                dy = v[1] - feet.y;
                lat = sqrtf((v[0] - feet.x) * (v[0] - feet.x) +
                            (v[2] - feet.z) * (v[2] - feet.z));
                if (c == 2) { p0[0] = v[0]; p0[1] = v[1]; p0[2] = v[2]; }
            } else {
                dy = -888.f;                  // pointer live, vector dead
            }
        }
        [ms appendFormat:@" %u:%.1f/%.1f", (unsigned)(kP[c] & 0xFFF), dy, lat];
    }
    // bone dict → head node → Transform → raw position field
    uint64_t helper = 0, dict = 0, hd = 0, tr = 0, nat = 0;
    float ndy = 999.f, nlat = 999.f;
    if ([mem read:entity + OFF_PLAYER_BONE_HELPER to:&helper size:8] &&
        helper > 0x100000000ULL && helper < 0x800000000ULL &&
        [mem read:helper + OFF_BONE_HELPER_DICT to:&dict size:8] &&
        dict > 0x100000000ULL && dict < 0x800000000ULL) {
        uint64_t ch = 0, nk = 0;
        NSMutableArray<NSString *> *kk = [NSMutableArray array];
        [self ffScanBoneDict:dict head:&hd chest:&ch neck:&nk keys:kk];
    }
    if (hd > 0x100000000ULL && hd < 0x800000000ULL &&
        [mem read:hd + OFF_NODE_TRANSFORM to:&tr size:8] &&
        tr > 0x100000000ULL && tr < 0x800000000ULL) {
        [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8];
        // managed Transform → its native (if any) → the position field
        uint64_t use = (nat > 0x100000000ULL && nat < 0x800000000ULL)
                       ? nat : 0;
        float v[3];
        int ro = (_posOffset > 0) ? _posOffset : 0x58;
        if (use && [mem read:use + (uint64_t)ro to:v size:12] &&
            isfinite(v[0]) && isfinite(v[1]) && isfinite(v[2])) {
            ndy = v[1] - feet.y;
            nlat = sqrtf((v[0] - feet.x) * (v[0] - feet.x) +
                         (v[2] - feet.z) * (v[2] - feet.z));
        } else {
            ndy = use ? -888.f : -999.f;      // no native / field dead
        }
    } else {
        ndy = -999.f;                         // no node / no Transform
    }
    [self log:[NSString stringWithFormat:
        @"headMiss: %@ e=0x%llX dist=%.0fm feet=(%.1f,%.1f,%.1f) chain[off:dy/lat]=%@ "
        @"p0=(%.2f,%.2f,%.2f) | dict=0x%llX head=0x%llX tr=0x%llX nat=0x%llX node58=%.1f/%.1f",
        p.name.length ? p.name : @"?", (unsigned long long)entity, (double)dist,
        feet.x, feet.y, feet.z, ms,
        (double)p0[0], (double)p0[1], (double)p0[2],
        (unsigned long long)dict, (unsigned long long)hd,
        (unsigned long long)tr, (unsigned long long)nat, ndy, nlat]];
}

#if FF_DIAG_BONES   // #218 — real ffGraphHunt/ffHeadHunt/ffNodeDump
- (void)ffGraphHunt:(uint64_t)entity feet:(FFVector3)feet tag:(NSString *)tag {
    if (!entity || entity < 0x100000000ULL || entity > 0x800000000ULL) return;
    FFMemory *mem = [FFMemory shared];
    int hits = 0, probed = 0;
    uint64_t seen[64];
    int nSeen = 0;
    for (int off = 0; off + 8 <= 0x1000 && probed < 480; off += 8) {
        uint64_t p = 0;
        if (![mem read:entity + (uint64_t)off to:&p size:8]) continue;
        if (p < 0x100000000ULL || p > 0x800000000ULL) continue;
        BOOL dup = NO;
        for (int i = 0; i < nSeen; i++) if (seen[i] == p) { dup = YES; break; }
        if (dup) continue;
        if (nSeen < 64) seen[nSeen++] = p;
        probed++;
        uint8_t buf[0x200];
        memset(buf, 0, sizeof(buf));
        if (![mem read:p to:buf size:sizeof(buf)]) continue;
        for (int o = 0x00; o + 8 <= 0x200; o += 4) {
            float a = 0, b = 0, c = 0;
            memcpy(&a, buf + o, 4);
            memcpy(&b, buf + o + 4, 4);
            memcpy(&c, buf + o + 8, 4);
            if (!isfinite(a) || !isfinite(b) || !isfinite(c)) continue;
            if (fabsf(a) > 2000.f || fabsf(c) > 2000.f) continue;
            if (b < -100.f || b > 2000.f) continue;
            float dy = b - feet.y;
            float dx = a - feet.x, dz = c - feet.z;
            if (dy < 1.00f || dy > 2.25f) continue;
            if (fabsf(dx) > 1.20f || fabsf(dz) > 1.20f) continue;
            if (hits < 5) {
                hits++;
                [self log:[NSString stringWithFormat:
                    @"bones: GRAPH HUNT %@ HIT entity+0x%X → 0x%llX +0x%X "
                    @"= (%.2f,%.2f,%.2f) dy=%.2f dx=%.2f dz=%.2f",
                    tag, off, (unsigned long long)p, o, a, b, c,
                    dy, dx, dz]];
            }
        }
    }
    if (!hits)
        [self log:[NSString stringWithFormat:
            @"bones: GRAPH HUNT %@ — %d object(s) reachable from "
            @"entity+0x0000..0x0FFF, none holds a feet+1.0..2.25 triple",
            tag, probed]];
    else
        [self log:[NSString stringWithFormat:
            @"bones: GRAPH HUNT %@ — %d hit(s) in %d object(s)",
            tag, hits, probed]];
}

// #187 — automated HEAD hunt inside a bone-dict value.
// The 13:22 dump settled the layout question: the thing the resolver calls
// "the head node" is NOT a Transform. Its bytes are
//
//   +00 = shared ptr, +08 = 0, +10 = ptr, +18 = ptr, +20 = 0, +28 = 0
//   … repeated five times with stride 0x30 (same shared ptr every time)
//
// i.e. a container of FIVE entries, each carrying two pointers, and the
// pointer the composer follows (+0x10 → native) leads to an object with no
// coordinate anywhere in its first 0x80 bytes. So instead of guessing a
// sixth offset, follow every pointer in all five entries (managed → +0x10
// native, and the pointer as a native itself) and scan each object for a
// triple that IS the head: feet + 1.0 … 2.25 m, within 1.2 m laterally.
// That is the only thing left between us and real bone positions, and this
// prints exactly what to latch if it exists.
- (void)ffHeadHunt:(uint64_t)node feet:(FFVector3)feet tag:(NSString *)tag {
    if (!node || node < 0x100000000ULL || node > 0x800000000ULL) return;
    FFMemory *mem = [FFMemory shared];
    int hits = 0;
    for (int slot = 0; slot < 5 && hits < 3; slot++) {
        for (int sel = 0; sel < 2 && hits < 3; sel++) {
            uint64_t p = 0;
            if (![mem read:node + (uint64_t)(0x10 + slot * 0x30 + sel * 8)
                      to:&p size:8]) continue;
            if (p < 0x100000000ULL || p > 0x800000000ULL) continue;
            uint64_t nats[2] = {0, p};
            uint64_t n0 = 0;
            if ([mem read:p + 0x10 to:&n0 size:8] &&
                n0 > 0x100000000ULL && n0 < 0x800000000ULL) nats[0] = n0;
            for (int ni = 0; ni < 2 && hits < 3; ni++) {
                uint64_t nat = nats[ni];
                if (!nat) continue;
                uint8_t buf[0x200];
                memset(buf, 0, sizeof(buf));
                if (![mem read:nat to:buf size:sizeof(buf)]) continue;
                for (int off = 0x10; off + 8 <= 0x200; off += 4) {
                    float a = 0, b = 0, c = 0;
                    memcpy(&a, buf + off, 4);
                    memcpy(&b, buf + off + 4, 4);
                    memcpy(&c, buf + off + 8, 4);
                    if (!isfinite(a) || !isfinite(b) || !isfinite(c)) continue;
                    if (fabsf(a) > 2000.f || fabsf(c) > 2000.f) continue;
                    if (b < -100.f || b > 2000.f) continue;
                    float dy = b - feet.y;
                    float dx = a - feet.x, dz = c - feet.z;
                    if (dy < 1.00f || dy > 2.25f) continue;
                    if (fabsf(dx) > 1.20f || fabsf(dz) > 1.20f) continue;
                    hits++;
                    [self log:[NSString stringWithFormat:
                        @"bones: HEAD HUNT %@ HIT slot=%d sel=+0x%X nat=%d "
                        @"0x%llX off=+0x%X = (%.2f,%.2f,%.2f) dy=%.2f "
                        @"dx=%.2f dz=%.2f",
                        tag, slot, 0x10 + sel * 8, ni,
                        (unsigned long long)nat, off, a, b, c,
                        dy, dx, dz]];
                }
            }
        }
    }
    if (!hits)
        [self log:[NSString stringWithFormat:
            @"bones: HEAD HUNT %@ — no (feet+1.0..2.25) triple in any of "
            @"the 5 dict slots", tag]];
}

- (void)ffNodeDump:(uint64_t)node tag:(NSString *)tag feet:(FFVector3)feet {
    if (!node || node < 0x100000000ULL || node > 0x800000000ULL) return;
    FFMemory *mem = [FFMemory shared];
    uint8_t buf[0x100];
    memset(buf, 0, sizeof(buf));
    if (![mem read:node to:buf size:sizeof(buf)]) {
        [self log:[NSString stringWithFormat:
            @"bones: DUMP %@ @0x%llX unreadable", tag,
            (unsigned long long)node]];
        return;
    }
    [self log:[NSString stringWithFormat:
        @"bones: DUMP %@ node=0x%llX feet=(%.2f,%.2f,%.2f) — floats +0x00..+0xFF",
        tag, (unsigned long long)node, feet.x, feet.y, feet.z]];
    for (int q = 0; q < 4; q++) {
        NSMutableString *sv = [NSMutableString string];
        for (int i = 0; i < 0x40; i += 4) {
            int off = q * 0x40 + i;
            uint32_t bits = 0;
            float f = 0.f;
            memcpy(&bits, buf + off, 4);
            memcpy(&f, buf + off, 4);
            if (isfinite(f) && fabsf(f) < 1.0e5f)
                [sv appendFormat:@"+%02X=%.4g ", off, f];
            else
                [sv appendFormat:@"+%02X=0x%08X ", off, bits];
        }
        [self log:[NSString stringWithFormat:@"bones: DUMP %@ %@", tag, sv]];
    }
    // #186 — MATCH the dump against a position we already know instead of
    // eyeballing offsets. For the LOCAL player the head is exactly
    // feet + ~1.6 m and the feet are exactly feet, so any float triple in
    // here that equals one of those IS the world position field, and the
    // offset it sits at is then valid for every other avatar node too.
    // The nearest triple is reported as well, so a near-miss (local-space
    // position, different stance) is still visible.
    {
        float want[2][3] = {
            { feet.x, feet.y + HH_STANDING, feet.z },   // #195: was 1.62
            { feet.x, feet.y, feet.z }
        };
        char what[2][16];
        snprintf(what[0], sizeof(what[0]), "HEAD@%.2fm", (double)HH_STANDING);
        snprintf(what[1], sizeof(what[1]), "FEET");
        for (int w = 0; w < 2; w++) {
            int hitN = 0;
            for (int i = 0; i + 8 <= 0x100; i += 4) {
                float a = 0, b = 0, c = 0;
                memcpy(&a, buf + i, 4);
                memcpy(&b, buf + i + 4, 4);
                memcpy(&c, buf + i + 8, 4);
                if (!isfinite(a) || !isfinite(b) || !isfinite(c)) continue;
                if (fabsf(a - want[w][0]) > 0.75f) continue;
                if (fabsf(b - want[w][1]) > 0.75f) continue;
                if (fabsf(c - want[w][2]) > 0.75f) continue;
                hitN++;
                [self log:[NSString stringWithFormat:
                    @"bones: DUMP %@ *** %s MATCH @+0x%X = (%.2f,%.2f,%.2f)",
                    tag, what[w], i, a, b, c]];
            }
            if (!hitN)
                [self log:[NSString stringWithFormat:
                    @"bones: DUMP %@ — no %s match in +0x00..+0xFF",
                    tag, what[w]]];
        }
    }
    // Follow the managed Transform hop the composer uses, so the next line
    // shows the object the C++ side actually reads.
    uint64_t tr = 0, nat = 0;
    if ([mem read:node + OFF_NODE_TRANSFORM to:&tr size:8] &&
        tr > 0x100000000ULL && tr < 0x800000000ULL &&
        [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8] &&
        nat > 0x100000000ULL && nat < 0x800000000ULL) {
        uint8_t nb[0x80];
        memset(nb, 0, sizeof(nb));
        if ([mem read:nat to:nb size:sizeof(nb)]) {
            NSMutableString *sv = [NSMutableString string];
            for (int off = 0; off < 0x80; off += 4) {
                uint32_t bits = 0;
                float f = 0.f;
                memcpy(&bits, nb + off, 4);
                memcpy(&f, nb + off, 4);
                if (isfinite(f) && fabsf(f) < 1.0e5f)
                    [sv appendFormat:@"+%02X=%.4g ", off, f];
                else
                    [sv appendFormat:@"+%02X=0x%08X ", off, bits];
            }
            [self log:[NSString stringWithFormat:
                @"bones: DUMP %@ native=0x%llX (via 0x%llX+0x10) %@",
                tag, (unsigned long long)nat, (unsigned long long)tr, sv]];
        }
    } else {
        [self log:[NSString stringWithFormat:
            @"bones: DUMP %@ has NO native hop (tr=0x%llX nat=0x%llX)",
            tag, (unsigned long long)tr, (unsigned long long)nat]];
    }
    [self ffHeadHunt:node feet:feet tag:tag];
}
#endif  // FF_DIAG_BONES

#if !FF_DIAG_BONES
// #218 — stubs: same signature, zero work. Call sites stay untouched.
- (void)ffHeadHunt:(uint64_t)node feet:(FFVector3)feet tag:(NSString *)tag {
    (void)node; (void)feet; (void)tag;
}
- (void)ffGraphHunt:(uint64_t)entity feet:(FFVector3)feet tag:(NSString *)tag {
    (void)entity; (void)feet; (void)tag;
}
- (void)ffNodeDump:(uint64_t)node tag:(NSString *)tag feet:(FFVector3)feet {
    (void)node; (void)tag; (void)feet;
}
#endif

- (void)boneMapDiag:(FFPlayer *)p {
    if (!p || !p.address) return;
    if (!FFDiagVerbose()) return;   // #272
    // 2026-12-18: the aim tick called this EVERY frame for the locked
    // target, so the log filled with "no head node … (dict=0)" lines at
    // 60 Hz and hid everything else. One line per entity per 10 s.
    static uint64_t sDiagEnt = 0;
    static CFAbsoluteTime sDiagAt = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sDiagEnt == p.address && now - sDiagAt < 10.0) return;
    if (now - sDiagAt < 1.0) return;      // global floor: never more than 1 Hz
    sDiagEnt = p.address;
    sDiagAt = now;

    FFMemory *mem = [FFMemory shared];
    uint64_t dict = [self ffBoneDictAddr:p.address];
    if (!dict) {
        // pose field probe: 0x2A58 (PlayerNetwork) reads 0 for every
        // remote avatar in this build, so log the three pose candidates
        // side by side — the next build can latch the one that moves.
        int32_t q1 = -999, q2 = -999, q3 = -999, q4 = -999, q5 = -999;
        [mem read:p.address + OFF_PLAYER_FLIGHT_POSE to:&q1 size:4];
        [mem read:p.address + OFF_PLAYER_POSE to:&q2 size:4];
        [mem read:p.address + OFF_PLAYER_PREKNOCK_POSE to:&q3 size:4];
        uint64_t sh = 0;
        [mem read:p.address + OFF_PLAYER_SHADOW_STATE to:&sh size:8];
        if (sh > 0x100000000ULL && sh < 0x800000000ULL) {
            [mem read:sh + OFF_SHADOW_POSE to:&q4 size:4];
            [mem read:sh + OFF_SHADOW_MOVE to:&q5 size:4];
        }
        // #164: probe the two NEW dump-found sources on the same line —
        // (a) Player+0x16B8 GetTransformNode helper → bone-name dict,
        // (b) the 0x718 named-node group (FFEX-style) — ptr + world dy.
        uint64_t helper = 0, dict2 = 0, g0 = 0;
        [mem read:p.address + OFF_PLAYER_BONE_HELPER to:&helper size:8];
        if (helper > 0x100000000ULL && helper < 0x800000000ULL)
            [mem read:helper + OFF_BONE_HELPER_DICT to:&dict2 size:8];
        NSMutableArray<NSString *> *k2 = [NSMutableArray array];
        uint64_t h2 = 0, c2 = 0, n2 = 0;
        NSString *keys2s = @"-";
        if (dict2 > 0x100000000ULL && dict2 < 0x800000000ULL) {
            [self ffScanBoneDict:dict2 head:&h2 chest:&c2 neck:&n2 keys:k2];
            keys2s = k2.count ? [k2 componentsJoinedByString:@","] : @"(empty)";
            if (keys2s.length > 120) keys2s = [keys2s substringToIndex:120];
        }
        [mem read:p.address + OFF_PLAYER_NODE_GROUP0 to:&g0 size:8];
        float gdy = -999.f;
        if (g0 > 0x100000000ULL && g0 < 0x800000000ULL) {
            FFVector3 gp = {0, 0, 0};
            if ([self ffNodeWorld:g0 out:&gp] ||
                ([self posExtFull:g0 pos:&gp rot:NULL] && isfinite(gp.y)))
                gdy = gp.y - p.worldPos.y;
        }
        // #166: walk the dict's head VALUE (h2) and the first three
        // 0x718-group slots with the BONE conversion — plus the raw
        // float3 at the native position field (r58) so a local-vs-world
        // read is visible even when the gate rejects it.
        float hdy = -999.f;
        int hFn = 0;
        NSString *r58 = @"-";
        if (h2 > 0x100000000ULL && h2 < 0x800000000ULL) {
            FFVector3 hp = {0, 0, 0};
            if ([self ffBoneWorld:h2 feet:p.worldPos out:&hp]) {
                hFn = 1;
                hdy = hp.y - p.worldPos.y;
            } else {
                uint64_t tr = 0, nat = 0;
                if ([mem read:h2 + OFF_NODE_TRANSFORM to:&tr size:8] &&
                    tr > 0x100000000ULL && tr < 0x800000000ULL &&
                    [mem read:tr + OFF_MANAGED_CACHED_PTR to:&nat size:8] &&
                    nat > 0x100000000ULL && nat < 0x800000000ULL) {
                    float f3[3] = {0, 0, 0};
                    int ro = (_posOffset > 0) ? _posOffset : 0x58;
                    if ([mem read:nat + (uint64_t)ro to:f3 size:12])
                        r58 = [NSString stringWithFormat:@"(%.2f,%.2f,%.2f)",
                               f3[0], f3[1], f3[2]];
                }
            }
        }
        float gd3[3] = {-999.f, -999.f, -999.f};
        for (int gi = 0; gi < 3; gi++) {
            uint64_t gn = 0;
            [mem read:p.address + OFF_PLAYER_NODE_GROUP0 + (uint64_t)gi * 8
                    to:&gn size:8];
            if (gn < 0x100000000ULL || gn > 0x800000000ULL) continue;
            FFVector3 gp = {0, 0, 0};
            if ([self ffBoneWorld:gn feet:p.worldPos out:&gp])
                gd3[gi] = gp.y - p.worldPos.y;
        }
        uint8_t kb2 = 0;
        [mem read:p.address + OFF_PLAYER_KNOCKED_BLEED to:&kb2 size:1];
        // #183 — one remote head node per session, raw.
        // #186 — every 5th diag line (~50 s) so it cannot be missed.
        {
            static int sDumpTick = 0;
            if (h2 && (sDumpTick++ % 6) == 0)
                [self ffNodeDump:h2 tag:@"remote-head" feet:p.worldPos];
        }
        [self log:[NSString stringWithFormat:
            @"boneMapDiag: dict=0 @0x%llX → %@ pose[flight=%d net=%d preknock=%d shadow=0x%llX pose=%d move=%d] hp=%d/%d h=%.2f | "
            @"hlp=0x%llX d2=0x%llX k2=[%@] h2=0x%llX g718=0x%llX dy=%.2f kb=%d | "
            @"hd2=%d/%.2f g3=[%.2f,%.2f,%.2f] r58=%@",
            (unsigned long long)p.address, [self boneStateFor:p],
            q1, q2, q3, (unsigned long long)sh, q4, q5, p.hp, p.maxHp,
            FFPlayerHeadHeight(p),
            (unsigned long long)helper, (unsigned long long)dict2, keys2s,
            (unsigned long long)h2, (unsigned long long)g0, gdy, kb2,
            hFn, hdy, gd3[0], gd3[1], gd3[2], r58]];
        return;
    }
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    uint64_t h = 0, c = 0, n = 0;
    [self ffScanBoneDict:dict head:&h chest:&c neck:&n keys:keys];
    [self log:[NSString stringWithFormat:@"boneMapDiag: %@ | %@",
        [keys componentsJoinedByString:@","], [self boneStateFor:p]]];
}

- (BOOL)cameraFocalX:(float *)fx y:(float *)fy {
    if (!_vpOK || _vpStale) return NO;
    // 2026-12-18 — THE AIM STEP BUG. _vpCur is the VIEW-PROJECTION
    // product, so every element mixes the camera rotation into the
    // projection term: |m0| swings with YAW (the user's log: 0.13 …
    // 0.19 … 0.61 … 0.97 while the true focal never changed) and |m5|
    // swings with PITCH. Converting a pixel error with either of them
    // gives a wrong step angle — the loop then overshoots, is clipped by
    // the 900°/s rate limit and reads back as err=45°/22°/37°.
    // The focal is the LENGTH of the projection rows, which is invariant
    // under rotation:
    //     r0 = |(m0, m4, m8)| = cot(fovH/2)      → fx = (W/2)·r0
    //     r1 = |(m1, m5, m9)| = cot(fovV/2)      → fy = (H/2)·r1
    // Hip fire in the log: r0 = 0.97 → 357 px, r1 = 1.73 → 358 px, i.e.
    // the two agree, which is what square pixels look like.
    float r0 = sqrtf(_vpCur[0]*_vpCur[0] + _vpCur[4]*_vpCur[4] + _vpCur[8]*_vpCur[8]);
    float r1 = sqrtf(_vpCur[1]*_vpCur[1] + _vpCur[5]*_vpCur[5] + _vpCur[9]*_vpCur[9]);
    if (!(r0 > 0.05f) || !(r1 > 0.05f)) return NO;
    float fxv = 0.5f * _screenW * r0;
    float fyv = 0.5f * _screenH * r1;
    if (!(fxv > 1.f) || !(fyv > 1.f)) return NO;
    if (fx) *fx = fxv;
    if (fy) *fy = fyv;
    return YES;
}

// ============================================================
// #284 — THE CAMERA EYE FROM THE LIVE VP MATRIX. The 16:53 log proved
// the last hole in the chain: the camera OBJECT is alive every frame
// (`vpNat=0x105039010 vpOff=0x100` — the matrix is read and validated
// per frame, `vp=1/0/1`) while the transform walk that used to supply
// the eye never completes (`CALIB: waiting camera native (try 42..53)`,
// `pose=0 … eye=(0,0,0)`). With the eye dead the aim pivoted on the
// BODY (build-283 fallback) and a third-person camera orbits 1.5-3.5 m
// from its body — at 2-6 m target distance that parallax is 15-25°, so
// every steer wrote the view BESIDE the marked head (user: "Aim đặt tâm
// đến vị trí lệch so với vị trí head pos đánh dấu") and never converged
// (lock churn → game-assist AllOn/AllOff storm → "khá lag khi dùng").
//
// The camera position is ALREADY INSIDE the VP matrix, exactly: the
// game's own vpProjectX uses
//     clip.x = m0·x+m4·y+m8·z+m12
//     clip.y = m1·x+m5·y+m9·z+m13
//     clip.w = m3·x+m7·y+m11·z+m15
// so the camera centre C (the point that maps to clip.x=clip.y=clip.w=0)
// solves the 3x3 system
//     [m0 m4 m8 ; m1 m5 m9 ; m3 m7 m11] · C = −(m12, m13, m15)
// i.e. C = −M⁻¹·b — the exact inverse of the projection the boxes are
// drawn with. Every input is a REAL measured matrix entry; nothing is
// guessed. The result is then held to the same rules as every other eye
// source in this file: finite, sane world bounds, and within 20 m of
// the LIVE local body (a third-person camera never sits farther from
// its own body) — any failure returns NO and the previous fallbacks
// stand. Wrong serve is worse than no serve.
// ============================================================
- (BOOL)vpCameraEye:(float *)xyz {
    if (!_vpOK || _vpStale) return NO;
    float *m = _vpCur;
    float a00 = m[0], a01 = m[4], a02 = m[8];
    float a10 = m[1], a11 = m[5], a12 = m[9];
    float a20 = m[3], a21 = m[7], a22 = m[11];
    float det = a00 * (a11 * a22 - a12 * a21)
              - a01 * (a10 * a22 - a12 * a20)
              + a02 * (a10 * a21 - a11 * a20);
    if (!isfinite(det) || fabsf(det) < 1e-9f) return NO;
    float bx = -m[12], by = -m[13], bz = -m[15];
    // #285 — THE ADJUGATE IS THE TRANSPOSE OF THE COFACTOR MATRIX. The
    // 16:26 log proved the build-284 eye was garbage: it jumped 20-30 m
    // every 5 s (y up to 20.1 while the real camera sits at ~12.8), every
    // steer wrote BESIDE the head ("dView=-83.7", "scr=(-9999,-9999)"),
    // and the bogus "camera read FROZEN 9.7m from LIVE body" fired every
    // tick — each one clearing the VP, so the ESP blinked on and off
    // ("esp cũng bật dật dật ẩn hiện"). The bug: the three products below
    // paired the cofactor matrix as-is instead of its TRANSPOSE, which
    // solves M^T·C = b instead of M·C = b. Verified numerically on a
    // concrete 3x3 example: the old pairing returns 0.40 where the true
    // solution is 0.36. Now:
    //   C_i = (Cof_0i·b0 + Cof_1i·b1 + Cof_2i·b2) / det
    float inv00 = (a11 * a22 - a12 * a21), inv01 = -(a10 * a22 - a12 * a20),
          inv02 = (a10 * a21 - a11 * a20);
    float inv10 = -(a01 * a22 - a02 * a21), inv11 = (a00 * a22 - a02 * a20),
          inv12 = -(a00 * a21 - a01 * a20);
    float inv20 = (a01 * a12 - a02 * a11), inv21 = -(a00 * a12 - a02 * a10),
          inv22 = (a00 * a11 - a01 * a10);
    float cx = (inv00 * bx + inv10 * by + inv20 * bz) / det;
    float cy = (inv01 * bx + inv11 * by + inv21 * bz) / det;
    float cz = (inv02 * bx + inv12 * by + inv22 * bz) / det;
    if (!isfinite(cx) || !isfinite(cy) || !isfinite(cz)) return NO;
    if (cy < 1.f || cy > 300.f || fabsf(cx) > 5000.f || fabsf(cz) > 5000.f)
        return NO;
    // #285 — THE VALIDATION ANCHOR MUST BE LIVE, OR THE EYE IS REFUSED.
    // The 16:26 log showed `_localPos` going garbage (`bones: … lp0=
    // (0.00,0.00,nan)`) — and the old hasLocal test (nan > 0.01 == false)
    // then SKIPPED the distance gate entirely, so any garbage eye walked
    // straight through (that is how y=20.1 got accepted). The local
    // player's own worldPos (the +0x710 chain the aim already pivots on)
    // is live and proven in every log; use it first, _localPos second,
    // and when NEITHER is readable and finite there is no anchor — a
    // wrong serve is worse than no serve, so refuse the eye.
    float lx = 0.f, ly = 0.f, lz = 0.f;
    BOOL hasLocal = NO;
    {
        FFPlayer *lp284 = [self localPlayer];
        if (lp284 && lp284.worldPos.x == lp284.worldPos.x &&
            lp284.worldPos.y == lp284.worldPos.y &&
            lp284.worldPos.z == lp284.worldPos.z &&
            !(lp284.worldPos.x == 0.f && lp284.worldPos.y == 0.f &&
              lp284.worldPos.z == 0.f)) {
            lx = lp284.worldPos.x; ly = lp284.worldPos.y; lz = lp284.worldPos.z;
            hasLocal = YES;
        }
    }
    if (!hasLocal && _localPos[0] == _localPos[0] &&
        _localPos[1] == _localPos[1] && _localPos[2] == _localPos[2] &&
        (fabsf(_localPos[0]) > 0.01f || fabsf(_localPos[1]) > 0.01f ||
         fabsf(_localPos[2]) > 0.01f)) {
        lx = _localPos[0]; ly = _localPos[1]; lz = _localPos[2];
        hasLocal = YES;
    }
    if (!hasLocal) return NO;   // no live anchor → no eye (safe fallback)
    float dx = lx - cx, dy = ly - cy, dz = lz - cz;
    float dEye284 = sqrtf(dx * dx + dy * dy + dz * dz);
    // #285 — 20 m was too loose (the 16:26 garbage eyes at 15-20 m passed
    // it). A third-person camera orbits its body at 1.5-3.5 m; 10 m
    // still covers vehicle/glide/parachute views. Beyond that the eye is
    // refused and the previous fallbacks stand.
    if (dEye284 > 10.f) return NO;
    {
        static CFAbsoluteTime sEyeLog285 = 0;
        CFAbsoluteTime tE285 = CFAbsoluteTimeGetCurrent();
        if (tE285 - sEyeLog285 > 10.0) {
            sEyeLog285 = tE285;
            [self log:[NSString stringWithFormat:
                @"camEye285: VP eye (%.1f,%.1f,%.1f) %.1fm from live body",
                cx, cy, cz, dEye284]];
        }
    }
    if (xyz) { xyz[0] = cx; xyz[1] = cy; xyz[2] = cz; }
    return YES;
}

- (void)refreshCamPos {
    // #284 — LIVE CAMERA EYE FROM THE VP MATRIX, first source. The game's
    // own VP carries the exact camera centre every frame (see vpCameraEye)
    // and it survives everything that killed the transform walk (new
    // match, dead controller chain, uncalibrated layout). When it
    // validates against the live body it IS the camera position — the
    // walk below can add nothing and its frozen m_LocalPosition was the
    // #143 bug — so take it and return. The quaternion POSE (_camQ) still
    // comes from the walk when that works; project() falls to the
    // aim-quat forward + this real eye otherwise (the same VP the boxes
    // are drawn from, so crosshair and boxes finally agree).
    {
        float vpe284[3];
        if ([self vpCameraEye:vpe284]) {
            _camPos = (FFVector3){vpe284[0], vpe284[1], vpe284[2]};
            _camEyeStale = NO;
            _camPosFromVP284 = YES;
            _camEyeVPAt284 = CFAbsoluteTimeGetCurrent();
            return;
        }
        _camPosFromVP284 = NO;
    }
    if (!_camCalibrated) return;
    FFMemory *mem = [FFMemory shared];
    FFVector3 w = {0, 0, 0};
    float q[4] = {0, 0, 0, 0};
    _camPoseOK = NO;
    BOOL extRan = NO;
    if (_camTrM) extRan = [self posExtFull:_camTrM pos:&w rot:q];
    if (extRan) {
        float n2 = q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3];
        if (n2 > 0.25f && n2 < 4.f) {
            _camQ[0] = q[0]; _camQ[1] = q[1]; _camQ[2] = q[2]; _camQ[3] = q[3];
            _camPoseOK = YES;
            _camQTime = CFAbsoluteTimeGetCurrent();   // #110 pose-hold stamp
            static BOOL sPoseLog = NO;
            if (!sPoseLog) {
                sPoseLog = YES;
                float fx = 2.f * (q[3]*q[1] + q[0]*q[2]);
                float fy = 2.f * (q[1]*q[2] - q[3]*q[0]);
                float fz = 1.f - 2.f * (q[0]*q[0] + q[1]*q[1]);
                [self log:[NSString stringWithFormat:
                    @"cam pose: eye=(%.1f,%.1f,%.1f) fwd=(%.2f,%.2f,%.2f)",
                    w.x, w.y, w.z, fx, fy, fz]];
            }
        }
    }
    if (!_camPoseOK) {
        static BOOL sPoseDiag = NO;
        if (!sPoseDiag) {
            sPoseDiag = YES;
            [self log:[NSString stringWithFormat:
                @"poseDiag: trM=0x%llX extRan=%d (first pose fail)",
                _camTrM, extRan]];
        }
    }
    BOOL ok = isfinite(w.x) && isfinite(w.y) && isfinite(w.z) &&
              w.y >= 1.f && w.y <= 300.f &&   // #273: 2000→300
              fabsf(w.x) <= 5000.f && fabsf(w.z) <= 5000.f;
    // #143: reject an eye that is inconsistent with the local player —
    // NEVER trust the frozen-transform fallback (m_LocalPosition is
    // frozen across matches and sits at that one frozen point forever,
    // e.g. (-49.5,18.9,-11.9)) when the live walk failed. Keep the last
    // good _camPos; if none exists, leave _camPos untouched (the
    // axis-derived eye in project() takes over).
    if (ok) {
        float lx = _localPos[0], ly = _localPos[1], lz = _localPos[2];
        bool hasLocal = (fabsf(lx) > 0.01f || fabsf(lz) > 0.01f || fabsf(ly) > 0.01f);
        if (hasLocal) {
            float ldx = lx - w.x, ldy = ly - w.y, ldz = lz - w.z;
            float lDist = sqrtf(ldx*ldx + ldy*ldy + ldz*ldz);
            if (lDist > 20.f) ok = NO;   // wild ≫ local player — reject
        }
    }
    if (!ok && _camNat && _camPosOff > 0) {
        float c[3];
        if ([mem read:_camNat + (uint64_t)_camPosOff to:c size:12] &&
            isfinite(c[0]) && isfinite(c[1]) && isfinite(c[2]) &&
            c[1] >= 1.f && c[1] <= 2000.f &&
            fabsf(c[0]) <= 5000.f && fabsf(c[2]) <= 5000.f) {
            float ldx2 = _localPos[0] - c[0], ldy2 = _localPos[1] - c[1], ldz2 = _localPos[2] - c[2];
            float lDist2 = sqrtf(ldx2*ldx2 + ldy2*ldy2 + ldz2*ldz2);
            if (lDist2 <= 20.f) {   // same sanity bound — never a frozen point
                w.x = c[0]; w.y = c[1]; w.z = c[2];
                ok = YES;
            }
        }
    }
    if (!ok) {
        // #143: all candidates junk — keep the previous _camPos so the
        // ESP never jumps to a wildly inconsistent eye.
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // frozen-eye detection (2 s windows)
    static float sLB[3] = {0, 0, 0}, sCB[3] = {0, 0, 0};
    static CFAbsoluteTime sChk = 0;
    if (sChk == 0) {
        sChk = now;
        sLB[0] = _localPos[0]; sLB[1] = _localPos[1]; sLB[2] = _localPos[2];
        sCB[0] = w.x; sCB[1] = w.y; sCB[2] = w.z;
    } else if (now - sChk > 2.0) {
        float dx = _localPos[0] - sLB[0], dz = _localPos[2] - sLB[2];
        float ex = w.x - sCB[0], ez = w.z - sCB[2];
        float dl = sqrtf(dx * dx + dz * dz);
        float dc = sqrtf(ex * ex + ez * ez);
        // #275 — 4 m/2 s only ever fired for a SPRINTING body: the 22:34
        // log walked <1 m/s with the camera frozen at (118.3,5.1,119.9) and
        // the derived eye never engaged. 1.5 m/2 s (a real walk) with a
        // camera that moved <0.4 m is a frozen read, not a still player.
        if (dl > 1.5f && dc < 0.4f) {
            if (!_camEyeStale) [self log:@"cam eye FROZEN → derived eye (axis)"];
            _camEyeStale = YES;
        } else if (dc > 0.75f) {
            _camEyeStale = NO;
        }
        sLB[0] = _localPos[0]; sLB[1] = _localPos[1]; sLB[2] = _localPos[2];
        sCB[0] = w.x; sCB[1] = w.y; sCB[2] = w.z;
        sChk = now;
    }
    // cam-moved log (8 s throttle — now actually fires with a live eye)
    static float sCX = 1e9f, sCY = 1e9f, sCZ = 1e9f;
    static CFAbsoluteTime sCLog = 0;
    if (sCX < 1e8f &&
        (fabsf(sCX - w.x) > 0.5f || fabsf(sCY - w.y) > 0.5f ||
         fabsf(sCZ - w.z) > 0.5f)) {
        if (now - sCLog > 8.0) {
            sCLog = now;
            [self log:[NSString stringWithFormat:
                @"cam moved: (%.1f,%.1f,%.1f) → (%.1f,%.1f,%.1f)",
                sCX, sCY, sCZ, w.x, w.y, w.z]];
        }
    }
    sCX = w.x; sCY = w.y; sCZ = w.z;
    _camPos = w;
}

// ============================================================
// #98 PER-FRAME REFRESH — runs at60Hz from the ESP pump.
// The scan timer only rebuilds the players array every0.5s, so boxes
// jumped at2Hz ("ESP ko keo duoc toc do dich") and dead/removed enemies
// stayed on screen until the next scan. This re-reads, per player:
//   recycle byte (entity gone → clear), PRI var0/1 (HP drops/death →
//   clear), posExt world position (motion → smooth tracking).
// Failure policy: keep last-known state (no flicker); the0.5s scan
// remains the authority for adding/removing entries.
// ============================================================
// #126: PlayerData.isDead@0x6C via roster (survival resets the PRI
// HP var to 100 on death → corpse showed 100/200). Defined below.
int FFRosterDeadForEntity(uint64_t addr);

- (void)refreshFrame:(NSArray<FFPlayer *> *)players {
    FFMemory *mem = [FFMemory shared];

    // #131 ADS/scope edge check at ~4 Hz (refreshFrame = 60 Hz).
    static int sAdsTick = 0;
    if ((sAdsTick++ % 30) == 0) [self adsEdgeTick:NO];   // #272 — pump 120 Hz → same ~4 Hz edge check

    // #135/#126: refresh cadence adapts to the roster. Every position
    // read is a vm_read_overwrite INTO the game process; at 60 players
    // a flat 30 Hz cadence is ~1800 matrix-walk reads/s — the single
    // biggest CPU cost in the ESP path. Scaling the divisor keeps the
    // overlay tracking while the load stays flat.
    int nPlayers = (int)players.count;
    // #272 — the ESP pump ticks at 120 Hz now (GPU-paced), so every
    // divisor DOUBLES to keep the SAME per-second read budget (the
    // user asked for FASTER reads, not more of them).
    int posDiv = 2;
    if (nPlayers > 24) posDiv = 8;
    else if (nPlayers > 14) posDiv = 6;
    else if (nPlayers > 7) posDiv = 4;   // #243 (was >12→3)
    static int sPosTick = 0;
    BOOL posPhase = ((sPosTick++ % posDiv) == 0);

    // #105: live local pos — same cadence as the remote positions so
    // the projection centre and the boxes move together (a 2 Hz centre
    // against 60 Hz boxes is what made panning feel "lệch").
    if (posPhase) {
        FFVector3 lp = [self readWorldPos:_localPlayer];
        if (lp.x != 0 || lp.y != 0 || lp.z != 0) {
            _localPos[0] = lp.x; _localPos[1] = lp.y; _localPos[2] = lp.z;
        }
    }
    // camera forward from the local aim rotation — feeds the derived
    // eye when the camera transform's world position is frozen.
    if (_localPlayer) {
        float q[4];
        if ([mem read:_localPlayer + OFF_PLAYER_AIM_QUAT to:q size:16] &&
            isfinite(q[0]) && isfinite(q[1]) && isfinite(q[2]) && isfinite(q[3]) &&
            q[0]*q[0] + q[1]*q[1] + q[2]*q[2] + q[3]*q[3] > 0.25f) {
            float qx = q[0], qy = q[1], qz = q[2], qw = q[3];
            _eyeFwd[0] = 2.f * (qw * qy + qx * qz);
            _eyeFwd[1] = 2.f * (qy * qz - qw * qx);
            _eyeFwd[2] = 1.f - 2.f * (qx * qx + qy * qy);
            _eyeFwdOK = YES;
        }
    }
    [self refreshCamPos];

    // #132 view source diag (2 s): where local is looking + zoom.
    // div = angle between camera pose fwd and aim-quat fwd.
    static CFAbsoluteTime sVdAt = 0;
    CFAbsoluteTime tVd = CFAbsoluteTimeGetCurrent();
    if (tVd - sVdAt > 5.0) {   // #272: was 2 s
        sVdAt = tVd;
        float div = -1.f;
        if (_camPoseOK && _eyeFwdOK) {
            float qx = _camQ[0], qy = _camQ[1], qz = _camQ[2], qw = _camQ[3];
            float pf0 = 2.f * (qw * qy + qx * qz);
            float pf1 = 2.f * (qy * qz - qw * qx);
            float pf2 = 1.f - 2.f * (qx * qx + qy * qy);
            float d = pf0 * _eyeFwd[0] + pf1 * _eyeFwd[1] + pf2 * _eyeFwd[2];
            if (d > 1.f) d = 1.f;
            if (d < -1.f) d = -1.f;
            div = acosf(d) * 57.2958f;
        }
        [self log:[NSString stringWithFormat:
            @"viewDiag: ads=%d Z=%.2f th=%.2f div=%.0f pose=%d quat=%d eye=(%.0f,%.0f,%.0f)",
            _adsActive ? 1 : 0, _adsZ, _tanH, div,
            _camPoseOK ? 1 : 0, _eyeFwdOK ? 1 : 0,
            _camPos.x, _camPos.y, _camPos.z]];
    }

    // Remote positions ride the same adaptive phase computed above.

    int teleportN = 0;   // #273 — round-change detector (mass teleport)

    for (FFPlayer *p in players) {
        if (!p.address || p.address == _localPlayer) continue;

        // #128: entity-gone check rides the 30 Hz pos phase (was every
        // frame) — +16 ms detection latency, ~360 reads/s saved.
        // #273 — ROUND-TRANSITION + MOVEMENT PROOF OF LIFE (user: "esp
        // xám dữ nguyên … khiến aim không ăn vào những con esp xám").
        // The recycle byte and the death latch survive a round change
        // (same pooled address!) — the 21:45 log kept Mayarchas grey +
        // aim-rejected for a WHOLE ROUND while its FK skeleton was
        // demonstrably alive and walking. A body whose position really
        // MOVES (>1.2 m between pos ticks) is alive: the stale recycle
        // byte / latch is cleared instead of re-applied.
        uint8_t recycle = 0;
        if (posPhase) [mem readU8:p.address + OFF_ENTITY_RECYCLE to:&recycle];
        if (recycle || !p.alive || p.charDead) {
            static int sDeadProbe = 0;
            if (posPhase && (sDeadProbe++ % (recycle ? 1 : 4)) == 0) {
                FFPosCache pdc = p.posCache;
                FFVector3 wpD = [self readWorldPosC:p.address cache:&pdc];
                p.posCache = pdc;
                BOOL okD = isfinite(wpD.x) && isfinite(wpD.y) && isfinite(wpD.z) &&
                           !(wpD.x == 0 && wpD.y == 0 && wpD.z == 0) &&
                           wpD.y > -50.f && wpD.y < 300.f &&
                           fabsf(wpD.x) <= 2000.f && fabsf(wpD.z) <= 2000.f;
                BOOL hadPos = !(p.worldPos.x == 0 && p.worldPos.y == 0 &&
                                p.worldPos.z == 0);
                float mv = 0.f;
                if (okD && hadPos) {
                    float mvx = wpD.x - p.worldPos.x;
                    float mvy = wpD.y - p.worldPos.y;
                    float mvz = wpD.z - p.worldPos.z;
                    mv = sqrtf(mvx * mvx + mvy * mvy + mvz * mvz);
                }
                if (okD && hadPos && mv > 1.2f && mv < 500.f) {
                    FFDeathSlot *ds = FFDeathSlotFor(p.address, NO);
                    if (ds) {
                        ds->dead = 0;
                        ds->aliveHits = 2;
                        ds->deadHits = 0;
                        ds->mvAliveAt = CFAbsoluteTimeGetCurrent();
                    }
                    if (!p.alive || p.charDead) {
                        // #276 — per-entity log throttle: the training-ground
                        // respawn churn printed this 30× in 2 minutes.
                        // #279 — a GLOBAL gate too: the 11:12 log still had
                        // ~35 of these lines in 90 s (15 respawning entities
                        // × per-entity 5 s). One line per 3 s total, per-
                        // entity spacing raised to 8 s.
                        CFAbsoluteTime tMl = CFAbsoluteTimeGetCurrent();
                        static CFAbsoluteTime sMvLogAll279 = 0;
                        if (ds && (tMl - ds->mvLogAt) > 8.0 &&
                            (tMl - sMvLogAll279) > 3.0) {
                            ds->mvLogAt = tMl;
                            sMvLogAll279 = tMl;
                            [self log:[NSString stringWithFormat:
                                @"deathLatch CLEARED by movement: %@ e=0x%llX moved=%.1fm — alive again",
                                p.name.length ? p.name : @"?",
                                (unsigned long long)p.address, mv]];
                        }
                    }
                    p.alive = YES;
                    p.charDead = NO;
                    p.hp = (p.maxHp > 0) ? p.maxHp : 100;
                    p.worldPos = wpD;
                    p.headMeasAt = 0;   // stale head → re-measure fresh
                    p.headBoneOK = NO;
                    recycle = 0;       // stale byte — ignore it this tick
                } else if (recycle) {   // entity removed → dead for good (#163 latch)
                    FFDeathLatchSet(p.address);
                    p.alive = NO;
                    p.charDead = YES;
                    p.hp = 0;
                    continue;
                }
            } else if (recycle) {   // entity removed → dead for good (#163 latch)
                FFDeathLatchSet(p.address);
                p.alive = NO;
                p.charDead = YES;
                p.hp = 0;
                continue;
            }
        }

        // 2026-12-18 HP/DEATH — three sources (roster isDead, the
        // PlayerAttributes numbers the HUD uses, the replicated var) plus
        // the posture, so a corpse can never show a "half" bar again.
        // Throttled to ~15 Hz: HP does not need 60 Hz (position does).
        static int sHpTick = 0;
        if ((sHpTick++ % 8) == 0) [self readHpFor:p];   // #272 — 120 Hz pump → same ~15 Hz HP

        if (!p.alive) continue;
        if (!posPhase) continue;   // #126 remote pos @30 Hz

        FFPosCache pc = p.posCache;
        FFVector3 wp = [self readWorldPosC:p.address cache:&pc];
        p.posCache = pc;
        BOOL ok = isfinite(wp.x) && isfinite(wp.y) && isfinite(wp.z) &&
                  !(wp.x == 0 && wp.y == 0 && wp.z == 0) &&
                  wp.y > -50.f && wp.y < 300.f &&   // #273: garbage y (652) never plants
                  fabsf(wp.x) <= 2000.f && fabsf(wp.z) <= 2000.f;
        if (ok) {
            // #243 — previous measured offsets, for replanting on ticks
            // where this entity's head ladder is staggered out below.
            FFVector3 prevOffH = { p.headPos.x - p.worldPos.x,
                                   p.headPos.y - p.worldPos.y,
                                   p.headPos.z - p.worldPos.z };
            FFVector3 prevOffC = { p.chestPos.x - p.worldPos.x,
                                   p.chestPos.y - p.worldPos.y,
                                   p.chestPos.z - p.worldPos.z };
            BOOL prevMeas = p.headBoneOK;
            // #273 — ROUND-CHANGE DETECTOR: count bodies whose position
            // jumped >25 m since the last pos tick (two or more at once
            // = the whole roster teleported — a NEW ROUND in the SAME
            // match; matchInstance does NOT change, which is why the
            // #163 latch reset never fired between rounds).
            {
                float tjx = wp.x - p.worldPos.x, tjy = wp.y - p.worldPos.y,
                      tjz = wp.z - p.worldPos.z;
                BOOL hadP = !(p.worldPos.x == 0 && p.worldPos.y == 0 &&
                              p.worldPos.z == 0);
                if (hadP && (tjx * tjx + tjy * tjy + tjz * tjz) > 625.f)
                    teleportN++;
            }
            p.worldPos = wp;
            // 2026-12-18: stance is read every position tick (one int
            // read) and the head/chest come from the LIVE skeleton, not
            // from a constant. That is what makes the box and the aim
            // point follow a crouching / crawling / jumping / knocked
            // enemy instead of sliding off the body.
            p.pose = [self poseFor:p.address];
            p.stanceDown = (p.pose >= 0) ? (FFBonePoseIsDown(p.pose) ? YES : NO)
                                         : p.knocked;
            // resolve the bone once per entity (cached 30 s), then only
            // re-read its transform each frame (a few reads, no dict walk)
            static int sBoneTick = 0;
            if (!p.headNode && ((sBoneTick++ % 20) == 0)) [self refreshBones:p];
            // #243 — distance-staggered head ladder. NEAR bodies and
            // the aim lock run the full ladder every pos tick; far
            // bodies rotate (small angular motion). Between ladder
            // ticks the last measured offset is RE-PLANTED on the
            // fresh feet (#219 carry rule), so the dot tracks at pos
            // rate instead of freezing. The aim loop polls the locked
            // body itself at full rate regardless.
            float ddx = wp.x - _localPos[0], ddy = wp.y - _localPos[1],
                  ddz = wp.z - _localPos[2];
            float dd2 = ddx * ddx + ddy * ddy + ddz * ddz;
            int hdiv = (p.address == [self ffAimLockAddr]) ? 1
                     : (dd2 < 60.f * 60.f) ? 1     // #273: was <45 m
                     : (dd2 < 120.f * 120.f) ? 2 : 3;   // #273: was <90 m — head scans track real motion tighter
            BOOL headDue = (((sPosTick + (int)((p.address >> 12) & 0x3fff)) % hdiv) == 0);
            if (headDue) {
                if (![self refreshHeadFor:p]) {
                    // skeleton not readable yet → pose table, never 1.6 m blind
                    FFVector3 h = wp, c = wp;
                    h.y = wp.y + FFPlayerHeadHeight(p);
                    c.y = wp.y + FFPlayerChestHeight(p);
                    p.headPos = h;
                    p.chestPos = c;
                }
            } else if (prevMeas) {
                p.headPos  = (FFVector3){ wp.x + prevOffH.x, wp.y + prevOffH.y, wp.z + prevOffH.z };
                p.chestPos = (FFVector3){ wp.x + prevOffC.x, wp.y + prevOffC.y, wp.z + prevOffC.z };
            } else {
                FFVector3 h = wp, c = wp;
                h.y = wp.y + FFPlayerHeadHeight(p);
                c.y = wp.y + FFPlayerChestHeight(p);
                p.headPos = h;
                p.chestPos = c;
            }
        }
        // transient read failure → keep last position (scan will drop
        // entries that stay invalid)
    }
    // #273 — ROUND CHANGE: the whole roster teleported → new round.
    // Forget every death latch and stale measurement so the new round
    // starts clean; the fresh roster/hp/posture reads re-derive who is
    // really dead within a tick ("tự sửa lại bình thường").
    if (posPhase && teleportN >= 2) {
        FFDeathLatchClearAll();
        for (FFPlayer *q in players) {
            q.charDead = NO;
            q.alive = YES;
            q.headMeasAt = 0;
            q.headBoneOK = NO;
            FFPosCache zc;
            memset(&zc, 0, sizeof(zc));
            q.posCache = zc;
        }
        [self log:[NSString stringWithFormat:
            @"round change: %d bodies teleported — death latches + stale caches cleared",
            teleportN]];
    }

    // #254 — hand pooled-buffer "foreign" head reads to the bodies they
    // actually sit over (see ffCreditForeignHeads).
    [self ffCreditForeignHeads:players];
}

// ============================================================
// UPDATE PLAYERS — read entity list, filter, project.
// Cleanup rules (6r): dead → drop, recycled → drop, no attrs →
// drop (loot/vehicles), empty name → drop, bad pos → drop.
// ============================================================
// ============================================================ #112 ROSTER NAMES
// UIBaseScene.Instance (static +0x20) → UIInGameScene.m_PlayerNames
// (Dictionary<HMGPJFPFGNN,UIBaseController> @+0x2D0) → ctrl.m_PlayerData
// (@+0xD0) → PlayerData.nickname (@+0x38). Entities carry the SAME
// HMGPJFPFGNN key at Player+0x480 → byte-exact key
// lookup gives the server nickname for every rostered player.
typedef struct {
    uint8_t   key[OFF_ROSTER_KEY_SIZE];
    uint64_t  str;
    NSString *name;   // #124 decoded (may be UTF-16)
    uint64_t  pd;     // #126 PlayerData* for isDead@0x6C (0 = unknown)
} FFRosterSlot;
static FFRosterSlot sRoster[64];
static int sRosterN = 0;
static uint64_t sRosterScene = 0;

// #114: metadata class scan — FFClassByName (dlsym il2cpp API) returns
// NULL for every game class (rosterDiag k=0x0 even with GCommon/COW in
// the ns list), while the resolve's GameFacade name-scan proves this
// path works: string-heap addr → memmem for class->name pointer →
// validate class+nameOff+8 == class->namespaze (+ image ptr sanity).
// #254 — ALL exact occurrences of a C string in the #Strings region.
// Duplicate strings in the metadata heap are the recurring classScan
// failure class: the tdef points at one occurrence of the name/ns and
// the runtime Il2CppClass at another, so a single-needle scan can never
// hit the class (04:31 session: 2320 hits, 0 verified pairs — fire/ADS
// detection dead the whole session). Every occurrence becomes a needle.
static int ffStrAll(FFMemory *mem, uint64_t strTable, uint32_t strSz,
                    const char *s, uint64_t *out, int maxN) {
    size_t sl = strlen(s);
    if (!sl || sl + 1 > 200 || !strSz || maxN < 1) return 0;
    int n = 0;
    size_t chunk = 256 * 1024;
    uint8_t *buf = (uint8_t *)malloc(chunk);
    if (!buf) return 0;
    uint64_t at = 0;
    while (at < strSz && n < maxN) {
        vm_size_t outSize = 0;
        size_t want = (strSz - at > chunk) ? chunk : (size_t)(strSz - at);
        if (vm_read_overwrite(mem.targetTask, strTable + at, want,
                              (vm_address_t)buf, &outSize) != KERN_SUCCESS ||
            outSize < sl + 1) { at += want; continue; }
        uint8_t *p = buf;
        size_t remain = (size_t)outSize;
        while (n < maxN && remain > sl) {
            uint8_t *h = (uint8_t *)memmem(p, remain, s, sl + 1);   // exact (with NUL)
            if (!h) break;
            out[n++] = strTable + at + (uint64_t)(h - buf);
            size_t adv = (size_t)(h - buf) + sl + 1;
            if (adv >= (size_t)outSize) break;
            p = h + sl + 1;
            remain = (size_t)outSize - adv;
        }
        at += (outSize > sl) ? (uint64_t)(outSize - sl) : want;   // overlap for boundary hits
    }
    free(buf);
    return n;
}

- (uint64_t)classScan:(const char *)cname ns:(const char *)cns {
    FFMemory *mem = [FFMemory shared];
    uint64_t md = _metadataBase;
    if (!md) return 0;
    uint32_t hdr[48] = {0};
    if (![mem read:md to:hdr size:192]) return 0;
    uint32_t strOff = hdr[6], strSz = hdr[7], tdOff = hdr[40];
    uint64_t strTable = md + strOff;
    uint64_t tdTable = md + tdOff;
    int32_t nIdx = [self findCStringInRegion:strTable size:strSz name:cname];
    if (nIdx < 0) return 0;
    int32_t xiWant = [self findCStringInRegion:strTable size:strSz name:cns];
    if (xiWant < 0) return 0;
    int32_t tdStride = _cachedTdStride, tdCount = _cachedTdCount;
    if (tdStride <= 0 || tdCount <= 0 || tdCount > 100000) return 0;
    int32_t tdIdx = -1;
    for (int32_t i = 0; i < tdCount; i++) {
        uint32_t ni = 0, xi = 0;
        if (![mem read:tdTable + (uint64_t)i * tdStride to:&ni size:4]) continue;
        if ((int32_t)ni != nIdx) continue;
        [mem read:tdTable + (uint64_t)i * tdStride + 4 to:&xi size:4];
        if ((int32_t)xi == xiWant) { tdIdx = i; break; }
    }
    // #117: offset-match can miss when the #Strings heap holds a duplicate
    // of the class name (member/property named "PlayerData") — the first
    // findCString hit isn't the tdef's nameIdx. Content-compare every
    // tdef's name+ns directly and use the tdef's OWN offsets as the
    // needle (43K × 2 reads, only on primary-miss).
    int32_t nIdxUse = nIdx, xiUse = xiWant;
    // #147: ALWAYS use the tdef's OWN name/ns offsets as the needle.
    // The fast-path match (ni == nIdx, xi == xiWant) only proves the
    // tdef's name at offset nIdx matches the findCString first hit —
    // the class struct stores the #Strings address of THIS tdef's
    // name string. When the first-occurrence offset differs (duplicate
    // class name elsewhere in the heap), the needle never matches and
    // the class struct is invisible — the exact failure behind the
    // fireDiag/roster zeros. Read the authoritative offsets straight
    // from the tdef.
    if (tdIdx >= 0) {
        uint32_t ni = 0, xi = 0;
        [mem read:tdTable + (uint64_t)tdIdx * tdStride to:&ni size:4];
        [mem read:tdTable + (uint64_t)tdIdx * tdStride + 4 to:&xi size:4];
        nIdxUse = (int32_t)ni;
        xiUse = (int32_t)xi;
    }
    if (tdIdx < 0) {
        for (int32_t i = 0; i < tdCount && tdIdx < 0; i++) {
            uint32_t ni = 0, xi = 0;
            if (![mem read:tdTable + (uint64_t)i * tdStride to:&ni size:4])
                continue;
            [mem read:tdTable + (uint64_t)i * tdStride + 4 to:&xi size:4];
            char nb[96] = {0}, xb[48] = {0};
            size_t nl = strlen(cname), xl = strlen(cns);
            if (nl >= sizeof(nb) || xl >= sizeof(xb)) continue;
            if (![mem read:strTable + ni to:nb size:nl + 1] ||
                memcmp(nb, cname, nl) != 0 || nb[nl] != 0) continue;
            if (![mem read:strTable + xi to:xb size:xl + 1] ||
                memcmp(xb, cns, xl) != 0 || xb[xl] != 0) continue;
            tdIdx = i;
            nIdxUse = (int32_t)ni;
            xiUse = (int32_t)xi;
        }
    }
    if (tdIdx < 0) {
        [self log:[NSString stringWithFormat:
            @"classScan %s/%s: tdef NOT FOUND (nIdx=%d xi=%d tdCount=%d)",
            cname, cns, nIdx, xiWant, tdCount]];
        return 0;
    }
    uint64_t nameStrAddr = strTable + (uint64_t)nIdxUse;
    uint64_t nsStrAddr = strTable + (uint64_t)xiUse;
    uint8_t needle[8];
    // #254 — every exact occurrence of the name/ns strings is a needle
    // (see ffStrAll): whichever copy the runtime class points at, one
    // of the needles hits it.
    uint64_t nameOcc[4] = {0}, nsOcc[4] = {0};
    int nameOccN = ffStrAll(mem, strTable, strSz, cname, nameOcc, 4);
    int nsOccN   = ffStrAll(mem, strTable, strSz, cns, nsOcc, 4);
    if (nameOccN <= 0) { nameOcc[0] = nameStrAddr; nameOccN = 1; }
    if (nsOccN <= 0)   { nsOcc[0] = nsStrAddr; nsOccN = 1; }
    memcpy(needle, &nameStrAddr, 8);
    uint64_t ranges[4][2] = {
        {0x100000000ULL, 0x140000000ULL},
        {0x140000000ULL, 0x1C0000000ULL},
        {0x1C0000000ULL, 0x400000000ULL},
        {0x400000000ULL, 0x800000000ULL},
    };
    size_t chunkSize = 256 * 1024;
    uint8_t *buf = (uint8_t *)malloc(chunkSize);
    if (!buf) return 0;
    uint64_t found = 0;
    int hitCount = 0, nsMatch = 0, imageOk = 0;
    uint64_t fwdFirstHit = 0;   // #222: first name-needle hit (failure diag)
    int revHits = 0;
    // ============================================================
    // #222 — PHASE 1: needle = the class NAME string address. The old
    // check required the namespace pointer at hit+8 to EQUAL
    // nsStrAddr BY ADDRESS. The build-221 session logged
    //   `classScan UIBaseScene/GCommon → 0x0 (tdef=39334) hits=1 ns=0`
    // — a hit whose namespace lives at a DIFFERENT #Strings occurrence
    // of the same "GCommon" text. Duplicate strings in the heap are
    // exactly the #117/#147 failure class; when the address differs,
    // verify the CONTENT: same text = same namespace. One hit with a
    // name="UIBaseScene" + ns="GCommon" pair IS the class registration.
    // (readFireState returning NO at the klass gate kills trigFire AND
    // trigAim → engage=false every tick → the aimbot is dead the whole
    // match — "aim bot ko có tác dụng" — so this gate is critical.)
    // ============================================================
    for (int occ = 0; occ < nameOccN && !found; occ++) {
    memcpy(needle, &nameOcc[occ], 8);   // #254 occurrence needle
    for (int r = 0; r < 4 && !found; r++) {
        uint64_t scanStart = ranges[r][0], scanEnd = ranges[r][1];
        uint64_t chunkNo = 0;
        for (uint64_t addr = scanStart; addr < scanEnd && !found;
             addr += (chunkSize - 8)) {
            vm_size_t outSize = 0;
            if (vm_read_overwrite(mem.targetTask, addr, chunkSize,
                                  (vm_address_t)buf, &outSize) != KERN_SUCCESS)
                continue;
            if (outSize < 8) continue;
            uint8_t *p = buf;
            size_t remain = (size_t)outSize;
            while (remain >= 8 && !found) {
                uint8_t *hit = (uint8_t *)memmem(p, remain, needle, 8);
                if (!hit) break;
                hitCount++;
                uint64_t hitAddr = addr + (uint64_t)(hit - buf);
                if (!fwdFirstHit) fwdFirstHit = hitAddr;
                // #254 — WINDOWED partner check: name and namespaze are
                // not guaranteed adjacent (the 04:31 session had the real
                // class among 2319 namespace-needle hits yet every fixed
                // `-8` name check failed). Probe ±32 bytes of pointer
                // slots and accept when ANY slot's string content is the
                // namespace (content compare tolerates duplicate strings).
                BOOL nsOK = NO;
                for (int off2 = -32; off2 <= 32 && !nsOK; off2 += 8) {
                    if (off2 == 0) continue;
                    uint64_t sl3 = (off2 >= 0) ? (hitAddr + (uint64_t)off2)
                                               : (hitAddr - (uint64_t)(-off2));
                    if (sl3 < 0x100000000ULL) continue;
                    uint64_t ns = 0;
                    if (![mem read:sl3 to:&ns size:8]) continue;
                    if (ns == nsStrAddr) { nsOK = YES; break; }
                    if (ns >= 0x100000000ULL && ns < 0x800000000ULL) {
                        char nsb[64] = {0};
                        size_t xl = strlen(cns);
                        if (xl < sizeof(nsb) &&
                            [mem read:ns to:nsb size:xl + 1] &&
                            memcmp(nsb, cns, xl) == 0 && nsb[xl] == 0)
                            { nsOK = YES; break; }
                    }
                }
                if (nsOK) nsMatch++;
                for (int nameOff = 8; nameOff <= 48 && !found; nameOff += 8) {
                    uint64_t K = hitAddr - (uint64_t)nameOff;
                    if (K < 0x100000000ULL) continue;
                    if (nsOK) {
                        uint64_t image = 0;
                        [mem read:K to:&image size:8];
                        if (image >= 0x100000000ULL &&
                            image <= 0x800000000ULL) {
                            imageOk++;
                            found = K;
                            break;
                        }
                    }
                }
                p = hit + 1;
                remain = (size_t)outSize - (size_t)(p - buf);
            }
            if ((++chunkNo & 0xF) == 0) usleep(200);
        }
    }
    }   // #254 name-occurrence needle loop
    // ============================================================
    // #222 — PHASE 2 (only when phase 1 missed): needle = the class
    // NAMESPACE string address. Every class in the namespace carries
    // it at name+8, so at each hit read the pointer 8 bytes BEFORE
    // (the name field — name and namespaze are adjacent) and verify
    // the NAME BY CONTENT. This catches the mirror case: the class's
    // name field pointing at a different occurrence of "UIBaseScene"
    // than the tdef's — the phase-1 needle then never hits the class
    // struct at all (its only hits are references to the tdef copy).
    // ============================================================
    for (int occ2 = 0; occ2 < nsOccN && !found; occ2++) {   // #254
    if (!found) {
        memcpy(needle, &nsOcc[occ2], 8);
        size_t nl = strlen(cname);
        for (int r = 0; r < 4 && !found; r++) {
            uint64_t scanStart = ranges[r][0], scanEnd = ranges[r][1];
            uint64_t chunkNo = 0;
            for (uint64_t addr = scanStart; addr < scanEnd && !found;
                 addr += (chunkSize - 8)) {
                vm_size_t outSize = 0;
                if (vm_read_overwrite(mem.targetTask, addr, chunkSize,
                                      (vm_address_t)buf, &outSize) != KERN_SUCCESS)
                    continue;
                if (outSize < 8) continue;
                uint8_t *p = buf;
                size_t remain = (size_t)outSize;
                while (remain >= 8 && !found) {
                    uint8_t *hit = (uint8_t *)memmem(p, remain, needle, 8);
                    if (!hit) break;
                    hitCount++;
                    revHits++;
                    uint64_t hitAddr = addr + (uint64_t)(hit - buf);
                    // #254 — windowed name check (name not guaranteed at
                    // ns-8 in this layout; content compare tolerates
                    // duplicate name strings).
                    BOOL nameOK = NO;
                    uint64_t nameSlot = 0;
                    for (int off = -32; off <= 32 && !nameOK; off += 8) {
                        uint64_t sl2 = (off >= 0) ? (hitAddr + (uint64_t)off)
                                                  : (hitAddr - (uint64_t)(-off));
                        if (sl2 < 0x100000000ULL) continue;
                        uint64_t namePtr = 0;
                        if (![mem read:sl2 to:&namePtr size:8]) continue;
                        if (namePtr < 0x100000000ULL ||
                            namePtr >= 0x800000000ULL) continue;
                        char nb[64] = {0};
                        if (nl < sizeof(nb) &&
                            [mem read:namePtr to:nb size:nl + 1] &&
                            memcmp(nb, cname, nl) == 0 && nb[nl] == 0) {
                            nameOK = YES;
                            nameSlot = sl2;
                        }
                    }
                    if (nameOK) {
                            nsMatch++;     // name content verified
                            for (int nameOff = 8; nameOff <= 48 && !found;
                                 nameOff += 8) {
                                uint64_t K = nameSlot - (uint64_t)nameOff;
                                if (K < 0x100000000ULL) continue;
                                uint64_t image = 0;
                                [mem read:K to:&image size:8];
                                if (image >= 0x100000000ULL &&
                                    image <= 0x800000000ULL) {
                                    imageOk++;
                                    found = K;
                                    break;
                                }
                            }
                    }
                    p = hit + 1;
                    remain = (size_t)outSize - (size_t)(p - buf);
                }
                if ((++chunkNo & 0xF) == 0) usleep(200);
            }
        }
    }
    }   // #254 ns-occurrence needle loop
    // #222 — failure diag: what did the FIRST name-needle hit carry at
    // its namespace slot? (address + first 16 chars, sanitized) — one
    // line decides the next step if both phases still miss.
    char firstDiag[96] = {0};
    if (!found && fwdFirstHit) {
        uint64_t fns = 0;
        if ([mem read:fwdFirstHit + 8 to:&fns size:8]) {
            char fstr[20] = {0};
            if (fns >= 0x100000000ULL && fns < 0x800000000ULL)
                [mem read:fns to:fstr size:16];
            for (int i = 0; i < 16; i++)
                if (fstr[i] && (fstr[i] < 32 || fstr[i] > 126)) fstr[i] = '.';
            snprintf(firstDiag, sizeof(firstDiag),
                     " firstHit=0x%llX firstNs=0x%llX \"%.16s\"",
                     fwdFirstHit, fns, fstr);
        }
    }
    free(buf);
    [self log:[NSString stringWithFormat:
        @"classScan %s/%s → 0x%llX (tdef=%d) hits=%d ns=%d img=%d rev=%d name@0x%llX ns@0x%llX%s",
        cname, cns, found, tdIdx, hitCount, nsMatch, imageOk, revHits,
        nameStrAddr, nsStrAddr, firstDiag]];
    return found;
}

- (void)rosterEnsure {
    FFMemory *mem = [FFMemory shared];
    // #113: full-chain diag while empty (first 3 attempts + every 60th) —
    // #112 shipped SILENT (19:15 log has no `roster:` line at all); root
    // cause found offline: FFClassByName missed namespace GCommon → kb=0
    // → silent return every tick. Cache the klass once found.
    // #148: never scan synchronously on the scan queue — the 30 GB
    // classScan blocks the ESP for 10-30 s at startup ("ESP frozen at
    // boot"). The fire path (readFireState, main-thread ~every 8 s) already
    // triggers the background classScan and sets the shared sUIBKlass;
    // this path just reads it. Thin roster while it resolves → no ESP
    // lines, which the player sees as startup.
    uint64_t kb = atomic_load(&sUIBKlass);
    if (!kb) {
        static _Atomic(int) sRosterScanTries = 0;
        if (atomic_load(&sRosterScanTries) < 3) {
            atomic_fetch_add(&sRosterScanTries, 1);
            [self log:@"klass UIBaseScene: not yet resolved (readFireState scans in background)"];
        }
    }
    static int sRAtt = 0;
    static int sRScanPass = 0;   // #120: hoisted — latch needs it below
    static BOOL sRFromList = NO; // #121: roster came from UIModelMatch list
    static BOOL sRUDiagDone = NO; // #122: per-element UIMM diag once/scene
    sRAtt++;
    // #128: once latched, revalidate the scene pointer at 4 Hz only —
    // the statics+readDict walk ran every tick (biggest per-frame read
    // source after the roster filled: ~12-20 reads x 60 Hz).
    static BOOL sRLatch = NO;
    if (sRLatch && (sRAtt & 15) != 0) return;
    BOOL rlog = (sRAtt <= 3) || (sRAtt % 60 == 0);
    uint64_t sf = 0, scene = 0, nd = 0, ne2 = 0;
    int32_t nc = 0;
    if (kb) {
        sf = FFStaticFieldsOfClass(kb, "UIBaseScene");
        if (!sf)
            [mem read:kb + OFF_KLASS_STATIC_FIELDS to:&sf size:8];
        if (sf > 0x100000000ULL && sf < 0x800000000ULL)
            [mem read:sf + OFF_UIBASE_INSTANCE to:&scene size:8];
        // #128: latch BEFORE the nameplate-dict walk — this condition
        // never needed nd/nc, but readDict ran every tick anyway.
        if (scene == sRosterScene && sRosterN >= 3 &&
            (sRScanPass >= 1 || sRFromList)) {
            sRLatch = YES;
            return;
        }
        sRLatch = NO;
        if (scene > 0x100000000ULL && scene < 0x800000000ULL)
            [mem read:scene + OFF_UIGAME_PLAYERNAMES to:&nd size:8];
        if (nd > 0x100000000ULL && nd < 0x800000000ULL)
            [self readDict:nd entries:&ne2 count:&nc];
    }
    if (rlog && sRosterN == 0)
        [self log:[NSString stringWithFormat:
            @"rosterDiag a=%d k=0x%llX sf=0x%llX sc=0x%llX nd=0x%llX nc=%d",
            sRAtt, kb, sf, scene, nd, nc]];
    // #116: nameplate links (nd/nc) are OPTIONAL — nc=0 the whole match
    // when no nameplates are on screen (visibility-dependent); the
    // PlayerData heap scan below runs regardless.
    if (!kb || sf < 0x100000000ULL || scene < 0x100000000ULL) return;
    // Refill per scene change; keep retrying while the nameplate dict is
    // still empty (nameplates bind a beat after the scene loads).
    // #120/#121: heap path needs a full pass; the UIModelMatch list path
    // is authoritative and latches as soon as it has n >= 3.
    // #128: latch hoisted above readDict (see kb block).
    // #115: the dump says UIOB...+0xD0=m_PlayerData, but the LIVE value
    // reads FLOATS there (0x3F58D8D9/0x3F800000=1.0f) → the runtime
    // controller class has a different layout. Probe: log the klass name,
    // window-scan ctrl+0x10..0x1C0 and auto-detect the name route:
    //   mode1 = ptr→PlayerData.nickname@0x38   mode2 = field IS string
    //   mode3 = ptr→UILabel.mText@0x180        mode4 = ptr→nick@0x28
    static int sRMode = 0;      // 0=probe, 1=pd38, 2=direct, 3=label, 4=pd28
    static uint32_t sROff = 0;
    static BOOL sRIdent = NO;
    static int sRProbeN = 0;
    // #118: continue accumulating across ticks for the same scene so the
    // incremental PD scan's finds survive to the next rosterEnsure call.
    int got;
    if (scene == sRosterScene) got = sRosterN;
    else { got = 0; sRFromList = NO; sRUDiagDone = NO; }
    // #121: GameFacade.m_UIModelMatch@0x320 → UIModelMatch.
    // m_PlayerDataList@0x1F0 = AUTHORITATIVE match roster (every real
    // player + nickname) — primary source; nameplate dict and heap scan
    // are fallbacks. Runs while the roster is still thin (got < 3).
    if (got < 3) {
        uint64_t um = 0, ml = 0, items = 0;
        int32_t sz = 0;
        BOOL okList = NO;
        if (_staticFieldsAddr > 0x100000000ULL &&
            [mem read:_staticFieldsAddr + OFF_UIMODELMATCH_STATIC to:&um size:8] &&
            um > 0x100000000ULL && um < 0x800000000ULL) {
            uint64_t uk = 0;
            if ([mem read:um to:&uk size:8]) {
                uk &= ~7ULL;
                NSString *un = FFKlassName(mem, uk);
                if ([un isEqualToString:@"UIModelMatch"]) okList = YES;
            }
        }
        if (okList &&
            [mem read:um + 0x1F0 to:&ml size:8] &&
            ml > 0x100000000ULL && ml < 0x800000000ULL &&
            [mem read:ml + 0x10 to:&items size:8] &&
            items > 0x100000000ULL && items < 0x800000000ULL &&
            [mem read:ml + 0x18 to:&sz size:4] && sz > 0 && sz <= 64) {
            for (int i = 0; i < sz && got < 40; i++) {
                uint64_t pd = 0;
                if (![mem read:items + 0x20 + (uint64_t)i * 8 to:&pd
                           size:8] ||
                    pd < 0x100000000ULL || pd > 0x800000000ULL) {
                    if (!sRUDiagDone)
                        [self log:[NSString stringWithFormat:
                            @"uimmEl: i=%d pd=0x%llX (badpd)", i, pd]];
                    continue;
                }
                // #122: nickname@0x38 may be empty — also try
                // originalNickName@0x40 / teamname@0x48; log EVERY
                // element's raw 0x38 state on the first pass (why did
                // 14 of 15 reject?).
                const int nickOffs[3] = {0x38, 0x40, 0x48};
                uint64_t q = 0;
                NSString *nick = nil;
                for (int n = 0; n < 3; n++) {
                    uint64_t t = 0;
                    if (![mem read:pd + nickOffs[n] to:&t size:8] ||
                        t < 0x10000ULL || t >= 0x800000000ULL) continue;
                    NSString *s = [mem readIL2CPPString:t];
                    BOOL good = (s.length >= 2 && s.length <= 24 &&
                        ![s isEqualToString:@"Player"] &&
                        ![s isEqualToString:@"PlayerNetwork"] &&
                        ![s hasPrefix:@"TXT"] && ![s hasPrefix:@"UI"] &&
                        ![s hasPrefix:@"txt"]);
                    if (!good) {
                        // #123: raw bytes showed NULs/high bytes — try
                        // UTF-16LE over 2×len bytes (len = char count).
                        uint32_t l16 = 0;
                        uint8_t b16[128];
                        if ([mem read:t + 0x10 to:&l16 size:4] &&
                            l16 >= 2 && l16 <= 64 &&
                            [mem read:t + 0x14 to:b16 size:l16 * 2]) {
                            NSString *u16 = [[NSString alloc]
                                initWithBytes:b16 length:l16 * 2
                                encoding:NSUTF16LittleEndianStringEncoding];
                            if (u16.length >= 2 && u16.length <= 24 &&
                                ![u16 isEqualToString:@"Player"] &&
                                ![u16 isEqualToString:@"PlayerNetwork"] &&
                                ![u16 hasPrefix:@"TXT"] &&
                                ![u16 hasPrefix:@"UI"] &&
                                ![u16 hasPrefix:@"txt"]) {
                                s = u16; good = YES;
                            }
                        }
                    }
                    if (good) { q = t; nick = s; break; }
                }
                if (!sRUDiagDone) {
                    uint64_t q38 = 0, k38 = 0;
                    [mem read:pd + 0x38 to:&q38 size:8];
                    int32_t rl = -1;
                    uint8_t hb[16] = {0};
                    if (q38 >= 0x10000ULL && q38 < 0x800000000ULL) {
                        [mem read:q38 + 0x10 to:&rl size:4];
                        [mem read:q38 + 0x14 to:hb size:16];
                        [mem read:q38 to:&k38 size:8];
                        k38 &= ~7ULL;
                    }
                    NSString *kn = (k38 > 0x100000000ULL)
                        ? (FFKlassName(mem, k38) ?: @"?") : @"-";
                    NSMutableString *hx = [NSMutableString string];
                    for (int b = 0; b < 16; b++)
                        [hx appendFormat:@"%02X", hb[b]];
                    [self log:[NSString stringWithFormat:
                        @"uimmEl: i=%d pd=0x%llX q38=0x%llX k=%@ rawlen=%d hex=%@ nick=%@",
                        i, pd, q38, kn, rl, hx, nick ?: @"(none)"]];
                }
                if (!nick) continue;
                uint8_t keyb[OFF_ROSTER_KEY_SIZE];
                if (![mem read:pd + 0x10 to:keyb size:OFF_ROSTER_KEY_SIZE]) continue;
                int dup = 0;
                for (int d = 0; d < got; d++)
                    if (memcmp(sRoster[d].key, keyb, OFF_ROSTER_KEY_SIZE) == 0) {
                        dup = 1; break;
                    }
                if (dup) continue;
                memcpy(sRoster[got].key, keyb, OFF_ROSTER_KEY_SIZE);
                sRoster[got].str = q;
                sRoster[got].name = nick;   // #124 decoded (may be UTF-16)
                sRoster[got].pd = pd;       // #126
                got++;
            }
            if (!sRUDiagDone) sRUDiagDone = YES;
            if (got >= 3) sRFromList = YES;
        }
        if (rlog)
            [self log:[NSString stringWithFormat:
                @"rosterUIMM: um=0x%llX ml=0x%llX sz=%d n=%d list=%d",
                um, ml, sz, got, okList]];
    }
    for (int i = 0; i < nc && got < 64; i++) {
        // Dictionary<HMGPJFPFGNN, UIBaseController>: Entry stride 0x28,
        // value (the controller) at +0x20, key (HMGPJFPFGNN) at +0x08.
        uint64_t ent = ne2 + OFF_ARRAY_DATA +
                       (uint64_t)i * OFF_DICT_ENTRY_STRIDE_KEY24;
        uint64_t ctrl = 0;
        if (![mem read:ent + OFF_DICT_ENTRY_VALUE_KEY24 to:&ctrl size:8] ||
            ctrl < 0x100000000ULL || ctrl > 0x800000000ULL) continue;
        uint64_t nsp = 0;
        if (sRMode == 0) {
            if (!sRIdent) {
                sRIdent = YES;
                uint64_t ck = 0;
                [mem read:ctrl to:&ck size:8];
                ck &= ~7ULL;
                NSString *cn = FFKlassName(mem, ck) ?: @"?";
                [self log:[NSString stringWithFormat:
                    @"rosterCtrl: ctrl=0x%llX klass=0x%llX name=%@",
                    ctrl, ck, cn]];
            }
            if (sRProbeN < 6) {
                sRProbeN++;
                static const uint32_t pOff[] = {
                    0x10,0x18,0x20,0x28,0x30,0x38,0x40,0x48,0x50,0x58,0x60,
                    0x68,0x70,0x78,0x80,0x88,0x90,0x98,0xA0,0xA8,0xB0,0xB8,
                    0xC0,0xC8,0xD0,0xD8,0xE0,0xE8,0xF0,0xF8,0x100,0x108,
                    0x110,0x118,0x120,0x128,0x130,0x138,0x140,0x148,0x150,
                    0x158,0x160,0x168,0x170,0x178,0x180,0x188,0x190,0x198,
                    0x1A0,0x1A8,0x1B0,0x1B8,0x1C0 };
                NSMutableString *win = [NSMutableString string];
                int wl = 0;
                for (int o = 0; o < (int)(sizeof(pOff)/sizeof(pOff[0])) && !nsp;
                     o++) {
                    uint64_t v = 0;
                    if (![mem read:ctrl + pOff[o] to:&v size:8] ||
                        v < 0x100000000ULL || v > 0x800000000ULL) continue;
                    if (wl < 10) {
                        [win appendFormat:@" %X=%llX", pOff[o], v];
                        wl++;
                    }
                    NSString *(^valid)(NSString *) = ^NSString *(NSString *t) {
                        if (t.length < 2 || t.length > 24) return nil;
                        if ([t isEqualToString:@"Player"] ||
                            [t isEqualToString:@"PlayerNetwork"]) return nil;
                        if ([t hasPrefix:@"TXT"] || [t hasPrefix:@"UI"] ||
                            [t hasPrefix:@"txt"]) return nil;
                        return t;
                    };
                    // (a) the field IS the string pointer
                    if (valid([mem readIL2CPPString:v])) {
                        sRMode = 2; sROff = pOff[o]; nsp = v; break;
                    }
                    uint64_t q = 0;
                    // (b) PlayerData-like nickname @+0x38
                    if ([mem read:v + 0x38 to:&q size:8] &&
                        q > 0x100000000ULL && q < 0x800000000ULL &&
                        valid([mem readIL2CPPString:q])) {
                        sRMode = 1; sROff = pOff[o]; nsp = q; break;
                    }
                    // (c) UILabel mText @+0x180
                    q = 0;
                    if ([mem read:v + 0x180 to:&q size:8] &&
                        q > 0x100000000ULL && q < 0x800000000ULL &&
                        valid([mem readIL2CPPString:q])) {
                        sRMode = 3; sROff = pOff[o]; nsp = q; break;
                    }
                    // (d) profile-like nickname @+0x28
                    q = 0;
                    if ([mem read:v + 0x28 to:&q size:8] &&
                        q > 0x100000000ULL && q < 0x800000000ULL &&
                        valid([mem readIL2CPPString:q])) {
                        sRMode = 4; sROff = pOff[o]; nsp = q; break;
                    }
                }
                if (nsp) {
                    [self log:[NSString stringWithFormat:
                        @"rosterHit: mode=%d off=0x%X", sRMode, sROff]];
                } else {
                    [self log:[NSString stringWithFormat:
                        @"rosterProbe no-hit:%@", win]];
                }
            }
        } else if (sRMode == 2) {
            uint64_t v = 0;
            if ([mem read:ctrl + sROff to:&v size:8] &&
                v > 0x100000000ULL && v < 0x800000000ULL) nsp = v;
        } else {
            uint32_t inner = (sRMode == 1) ? 0x38 :
                             (sRMode == 4) ? 0x28 : 0x180;
            uint64_t v = 0, q = 0;
            if ([mem read:ctrl + sROff to:&v size:8] &&
                v > 0x100000000ULL && v < 0x800000000ULL &&
                [mem read:v + inner to:&q size:8] &&
                q > 0x100000000ULL && q < 0x800000000ULL) nsp = q;
        }
        // #123: dump-verified view chain — ctrl+0x180 UIHudNameView →
        // +0x98 UILabel Name → +0x180 mText = game-decrypted PLAINTEXT.
        // Wins over probe/mode when the chain resolves.
        uint64_t vw = 0, lb = 0;
        if ([mem read:ctrl + 0x180 to:&vw size:8] &&
            vw > 0x100000000ULL && vw < 0x800000000ULL &&
            [mem read:vw + 0x98 to:&lb size:8] &&
            lb > 0x100000000ULL && lb < 0x800000000ULL) {
            uint64_t mt = 0;
            if ([mem read:lb + 0x180 to:&mt size:8] &&
                mt > 0x10000ULL && mt < 0x800000000ULL)
                nsp = mt;
        }
        if (!nsp) continue;
        NSString *nick = [mem readIL2CPPString:nsp];
        if (nick.length < 2 || nick.length > 24) continue;
        uint8_t keyb[OFF_ROSTER_KEY_SIZE];
        if (![mem read:ent + OFF_DICT_ENTRY_KEY to:keyb size:OFF_ROSTER_KEY_SIZE]) continue;
        memcpy(sRoster[got].key, keyb, OFF_ROSTER_KEY_SIZE);
        sRoster[got].str = nsp;
        sRoster[got].name = nick;   // #124
        sRoster[got].pd = 0;        // #126 no PlayerData link here
        got++;
    }
    if (got == 0 && rlog && ne2 && nc > 0 && nc <= 128) {
        // first entry raw — pins WHICH link rejects (ctrl / pd / nsp)
        uint64_t e0 = ne2 + 0x20, c0 = 0, p0 = 0, n0 = 0;
        [mem read:e0 + 0x20 to:&c0 size:8];
        if (c0 > 0x100000000ULL && c0 < 0x800000000ULL)
            [mem read:c0 + OFF_UIDIR_NAMEPLATE to:&p0 size:8];
        if (p0 > 0x100000000ULL && p0 < 0x800000000ULL)
            [mem read:p0 + 0x38 to:&n0 size:8];
        [self log:[NSString stringWithFormat:
            @"rosterDiag0: e0ctrl=0x%llX pd=0x%llX nsp=0x%llX", c0, p0, n0]];
    }
    if (!sRFromList && got < 40) {
        // #116/#118: nameplate dict is visibility-dependent — scan the
        // heap for PlayerData instances (klass@0 needle, nickname@0x38,
        // id HMGPJFPFGNN@0x10). #118: INCREMENTAL ≤256 chunks (64MB) per
        // tick with a resume cursor (v1 blocked the tick ~20s); hit/ok
        // counters; nickname ptr range relaxed (low string addrs like
        // 0x2A500840 were observed); state resets on scene change; up to
        // 3 passes while the roster stays < 3.
        static uint64_t sPdK = 0;
        static int sPdKT = 0;
        if (!sPdK && sPdKT < 3) {
            sPdKT++;
            sPdK = [self classScan:"PlayerData" ns:"COW"];
        }
        static uint64_t sRScanScene = 0;
        static BOOL sRScanDone = NO;
        static int sRScanR = 0;
        static uint64_t sRScanA = 0;
        static int sRScanHits = 0, sRScanOk = 0, sRScanNick = 0;
        static uint64_t sRLastProg = 0;
        if (sRScanScene != scene) {
            sRScanScene = scene;
            sRScanPass = 0; sRScanDone = NO;
            sRScanR = 0; sRScanA = 0;
            sRScanHits = 0; sRScanOk = 0; sRScanNick = 0;
        }
        if (sPdK && !sRScanDone && sRScanPass < 3) {
            uint8_t needle[8];
            memcpy(needle, &sPdK, 8);
            static const uint64_t ranges[4][2] = {
                {0x100000000ULL, 0x140000000ULL},
                {0x140000000ULL, 0x1C0000000ULL},
                {0x1C0000000ULL, 0x400000000ULL},
                {0x400000000ULL, 0x800000000ULL},
            };
            size_t chunkSize = 256 * 1024;
            uint8_t *buf = (uint8_t *)malloc(chunkSize);
            if (buf) {
                // #119: time-boxed — ≤120ms of scanning per call (vm_read
                // cost varies by range; fixed chunk counts either starved
                // the scan or blocked too long).
                uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                uint64_t nCh = 0;
                while (got < 40) {
                    if (sRScanR >= 4) { sRScanDone = YES; break; }
                    nCh++;
                    if ((nCh & 0x1F) == 0 &&
                        clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0 >
                            120000000ULL) break;
                    uint64_t base = ranges[sRScanR][0];
                    uint64_t end = ranges[sRScanR][1];
                    uint64_t addr = sRScanA ? sRScanA : base;
                    if (addr >= end) { sRScanR++; sRScanA = 0; continue; }
                    vm_size_t outSize = 0;
                    BOOL rd = (vm_read_overwrite(mem.targetTask, addr,
                                                  chunkSize,
                                                  (vm_address_t)buf,
                                                  &outSize) == KERN_SUCCESS);
                    uint64_t next = addr + (chunkSize - 8);
                    if (next >= end) { sRScanR++; sRScanA = 0; }
                    else sRScanA = next;
                    if (!rd || outSize < 8) continue;
                    uint8_t *p = buf;
                    size_t remain = (size_t)outSize;
                    while (remain >= 8 && got < 40) {
                        uint8_t *hit = (uint8_t *)memmem(p, remain, needle, 8);
                        if (!hit) break;
                        uint64_t O = addr + (uint64_t)(hit - buf);
                        sRScanHits++;
                        uint64_t q = 0;
                        if ([mem read:O + 0x38 to:&q size:8] &&
                            q >= 0x10000ULL && q < 0x800000000ULL) {
                            NSString *nick = [mem readIL2CPPString:q];
                            if (nick.length >= 2 && nick.length <= 24 &&
                                ![nick isEqualToString:@"Player"] &&
                                ![nick isEqualToString:@"PlayerNetwork"] &&
                                ![nick hasPrefix:@"TXT"] &&
                                ![nick hasPrefix:@"UI"] &&
                                ![nick hasPrefix:@"txt"]) {
                                sRScanNick++;
                                // #120: liveness — a LIVE PlayerData's
                                // player@0x100 → Player.id@0x480 must equal
                                // its own id@0x10 (freed objects keep stale
                                // player ptrs → mismatch → rejected).
                                uint8_t keyb[OFF_ROSTER_KEY_SIZE], pkey[OFF_ROSTER_KEY_SIZE];
                                uint64_t pl = 0;
                                if ([mem read:O + 0x100 to:&pl size:8] &&
                                    pl >= 0x100000000ULL &&
                                    pl <= 0x800000000ULL &&
                                    [mem read:pl + OFF_ROSTER_KEY to:pkey size:OFF_ROSTER_KEY_SIZE] &&
                                    [mem read:O + 0x10 to:keyb size:OFF_ROSTER_KEY_SIZE] &&
                                    memcmp(pkey, keyb, OFF_ROSTER_KEY_SIZE) == 0) {
                                    int dup = 0;
                                    for (int d = 0; d < got; d++)
                                        if (memcmp(sRoster[d].key, keyb,
                                                   40) == 0) { dup = 1; break; }
                                    if (!dup) {
                                        memcpy(sRoster[got].key, keyb, OFF_ROSTER_KEY_SIZE);
                                        sRoster[got].str = q;
                                        sRoster[got].name = nick;  // #124
                                        sRoster[got].pd = O;       // #126
                                        got++;
                                        sRScanOk++;
                                    }
                                }
                            }
                        }
                        p = hit + 1;
                        remain = (size_t)outSize - (size_t)(p - buf);
                    }
                }
                free(buf);
            }
            if (sRScanDone) {
                sRScanPass++;
                [self log:[NSString stringWithFormat:
                    @"rosterPD pass%d: k=0x%llX hits=%d nick=%d ok=%d n=%d",
                    sRScanPass, sPdK, sRScanHits, sRScanNick, sRScanOk,
                    got]];
                if (got < 3 && sRScanPass < 3) {
                    sRScanDone = NO;
                    sRScanR = 0; sRScanA = 0;
                }
            } else {
                uint64_t nowp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                if (nowp - sRLastProg > 1000000000ULL) {
                    sRLastProg = nowp;
                    [self log:[NSString stringWithFormat:
                        @"rosterPD prog: r=%d a=0x%llX hits=%d nick=%d ok=%d n=%d",
                        sRScanR, sRScanA, sRScanHits, sRScanNick, sRScanOk,
                        got]];
                }
            }
        }
    }
    if (got > 0 && (got != sRosterN || scene != sRosterScene)) {
        sRosterN = got;
        sRosterScene = scene;
        NSString *s0 = sRoster[0].name
            ?: [mem readIL2CPPString:sRoster[0].str] ?: @"-";
        char kh[OFF_ROSTER_KEY_SIZE * 2 + 1];
        for (int i = 0; i < OFF_ROSTER_KEY_SIZE; i++)
            snprintf(kh + i * 2, 3, "%02X", sRoster[0].key[i]);
        kh[OFF_ROSTER_KEY_SIZE * 2] = 0;
        [self log:[NSString stringWithFormat:
            @"roster: n=%d scene=0x%llX sample=%@ key0=%s",
            got, scene, s0, kh]];
    }
}

NSString *FFRosterNameForEntity(uint64_t addr) {
    if (!addr || sRosterN == 0) return nil;
    FFMemory *mem = [FFMemory shared];
    uint8_t k[OFF_ROSTER_KEY_SIZE];
    if (![mem read:addr + OFF_ROSTER_KEY to:k size:OFF_ROSTER_KEY_SIZE]) return nil;
    for (int i = 0; i < sRosterN; i++)
        if (memcmp(k, sRoster[i].key, OFF_ROSTER_KEY_SIZE) == 0)
            return sRoster[i].name
                ?: [mem readIL2CPPString:sRoster[i].str];
    return nil;
}

// #126: PlayerData.isDead@0x6C — authoritative death (survival resets
// the PRI HP var to 100 on death, so HP alone showed corpses at
// 100/200). Returns 1 = dead, 0 = alive/unknown.
// #163 — TRI-STATE roster death read.
//   1 = roster says dead (PlayerData.isDead @0x6C)
//   0 = roster FOUND this entity and says alive
//  -1 = unknown (roster empty / key not present / read failed)
// The old two-state version mapped every miss to "not dead", which is
// what made corpses flicker: one failed lookup flipped charDead back to
// NO and the pool's reset 100/200 drew the half bar again.
int FFRosterStateForEntity(uint64_t addr) {
    if (!addr || sRosterN == 0) return -1;
    FFMemory *mem = [FFMemory shared];
    uint8_t k[OFF_ROSTER_KEY_SIZE];
    if (![mem read:addr + OFF_ROSTER_KEY to:k size:OFF_ROSTER_KEY_SIZE]) return -1;
    for (int i = 0; i < sRosterN; i++) {
        if (memcmp(k, sRoster[i].key, OFF_ROSTER_KEY_SIZE) != 0) continue;
        if (!sRoster[i].pd) return -1;
        uint8_t d = 0;
        if (![mem read:sRoster[i].pd + 0x6C to:&d size:1]) return -1;
        return d ? 1 : 0;
    }
    return -1;
}

int FFRosterDeadForEntity(uint64_t addr) {
    return (FFRosterStateForEntity(addr) == 1) ? 1 : 0;
}

NSString *FFRosterKeyDiag(uint64_t addr) {   // #120 one-shot key compare
    if (!addr || sRosterN == 0) return nil;
    FFMemory *mem = [FFMemory shared];
    uint8_t k[OFF_ROSTER_KEY_SIZE];
    if (![mem read:addr + OFF_ROSTER_KEY to:k size:OFF_ROSTER_KEY_SIZE]) return nil;
    int m = -1;
    for (int i = 0; i < sRosterN; i++)
        if (memcmp(k, sRoster[i].key, OFF_ROSTER_KEY_SIZE) == 0) { m = i; break; }
    char eh[OFF_ROSTER_KEY_SIZE * 2 + 1], rh[OFF_ROSTER_KEY_SIZE * 2 + 1];
    for (int i = 0; i < OFF_ROSTER_KEY_SIZE; i++) {
        snprintf(eh + i * 2, 3, "%02X", k[i]);
        snprintf(rh + i * 2, 3, "%02X", sRoster[0].key[i]);
    }
    eh[OFF_ROSTER_KEY_SIZE * 2] = rh[OFF_ROSTER_KEY_SIZE * 2] = 0;
    return [NSString stringWithFormat:
        @"e=0x%llX match=%d ent=%s ros0=%s", addr, m, eh, rh];
}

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
            FFDeathLatchClearAll();   // #163: new match → forget every latch
            _entityList = 0;
            _localPlayer = 0;
            _camCalibrated = NO;
            _camNat = 0;
            _camPosOff = 0;
            _camTrM = 0;
            // #283 — THE CAMERA CHAIN MUST DIE WITH THE MATCH. The reset
            // above cleared _camTrM/_camNat but NOT _camMgr/_camObj — so
            // after a match change the chain walk kept reading the PREVIOUS
            // match's freed CameraControllerManager and resolved the DEAD
            // camera native forever (16:26 log: Cnat=0x285F3DA10, position
            // frozen at (-49.5,18.9,-11.9) — the old match's camera — 118 m
            // from the live body, while `off=0x0 calib=0` killed every
            // position read and the aim eye). A new match recreates the
            // manager and the camera object: drop both and let resolve()
            // find the live ones.
            _camMgr = 0;
            _camObj = 0;
            _camEyeStale = NO;
            _camPosFromVP284 = NO;   // #284 — new match → VP eye re-derives
            _camEyeVPAt284 = 0;
            _eyeFwdOK = NO;
            _vpD8Logged = NO;
            _camPoseOK = NO;
            _camQTime = 0;      // #110 no pose-hold across matches
            _tanHScope = 0.f;   // #135 new match → re-measure both focals
            _adsZ = 1.f;
            _scopeFocalLive = NO;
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

    // #105: camera eye now refreshed on the MAIN thread at 60 Hz from
    // refreshFrame (refreshCamPos) — the scan-thread native read here
    // was returning a FROZEN local position (identical across matches)
    // and raced the live writer. Removed from this path on purpose.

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
        // #100: TeamModeID may be a MODE id shared by the whole match —
        // the reliable teammate signal is TeamColorStr equality.
        {
            uint64_t lcp = 0;
            if ([[FFMemory shared] read:_localPlayer + OFF_PLAYER_TEAM_COLOR
                                     to:&lcp size:8] &&
                lcp > 0x100000000ULL && lcp < 0x800000000ULL) {
                NSString *c = [[FFMemory shared] readIL2CPPString:lcp];
                if (c.length) _localTeamColor = c;
            }
        }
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

    {   // change-only: this line used to fire2×/s and flood the panel
        static int sLastEntN = -1;
        static uint64_t sLastEntA = 0;
        if (count != sLastEntN || entries != sLastEntA) {
            sLastEntN = count;
            sLastEntA = entries;
            [self log:[NSString stringWithFormat:@"Reading %d entities from 0x%llX (%@)",
                        count, entries, isDictionary ? @"Dictionary" : @"List"]];
        }
    }
    _probeNatN = 0;   // refill each tick for calibrate
    [self rosterEnsure];   // #112: nameplate → PlayerData nicknames (per scene)
    uint64_t backupNats[6]; int nBackup = 0;  // dict natives — merged AFTER players
    uint64_t backupEnts[6] = {0, 0, 0, 0, 0, 0};

    // ============================================================
    // PLAYER COLLECTION — multi-source (dump-verified JMAGGLCNGIG):
    //   List<Player> @+0x158 / +0x160 on the Match object (Match+0x90) and
    //   Dictionary<byte,Player> @+0x148; (v1.135.2: +0x570 is NJOAGCAJNEE[]
    //   — NOT a List<Player> — dropped) entity
    //   Dictionary<uint,ReplicationEntity> as third source. Separate
    //   bounded arrays so a garbage source cannot starve the others;
    //   validation accepts ONLY klass == local player's klass.
    // ============================================================
    uint64_t cList[96];   int nList = 0;  // lists 0x158/0x160/0x570
    uint64_t cEnt[160];   int nEnt = 0;   // entity dict (16/20/24 strides)
    uint64_t cP148[200];  int nP148 = 0;  // Player dicts @match+0x128..0x150
    int src158 = 0, src160 = 0, src570 = 0;   // src570 kept for log compat (v1.135.2 always 0)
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
        const int listOffs[2] = {0x158, 0x160};   // 0x570 is NJOAGCAJNEE[] in v1.135.2
        int listCnt[2] = {0, 0};
        for (int li = 0; li < 2; li++) {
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
        src158 = listCnt[0]; src160 = listCnt[1]; src570 = 0;   // 0x570 not a List<Player> in v1.135.2
    }

    // Entity Dictionary<uint, ReplicationEntity> — #99 stride order:
    // uint key → Entry = hash4+key4+value8 = stride 16 (dump.cs). The old
    // {24,20} loop never hit the value slot on stride-16 dicts → in modes
    // where only the entity dict is populated, ZERO players appeared
    // ("other modes no ESP"), and in BR half the roster was missed.
    // Correct stride first so real pushes land before the cap fills.
    if (isDictionary) {
        static int sEntStride = 0;   // #100: stride that actually yields values
        // #112: pick-then-push — trial-pushing EVERY stride polluted cEnt
        // with the losing strides' garbage (validation burned klassFail/
        // kZero on it), and net-new dedup let a garbage stride win the
        // `got` tie-break (pdDiag 148 es=20 got=2 → cached dead stride →
        // P148 pushed 0 for whole matches). Count RAW in-range values
        // first (no push), then push ONCE with the winner. First-max tie
        // keeps the il2cpp-correct stride (listed first) on equal counts.
        // #111: uint-key Entry = hash4+next4+key4+pad4+value8 = 24 (value@16)
        // FIRST; +0x20 = array DATA offset (obj+bounds+len — device-pin).
        int esCommit = sEntStride;
        if (esCommit <= 0) {
            const int eStr[3] = {24, 16, 20};
            int eBest = 0, eBestN = -1;
            for (int esi = 0; esi < 3; esi++) {
                int es = eStr[esi], rawN = 0;
                for (int i = 0; i < count; i++) {
                    uint64_t pl = 0;
                    [mem read:entries + 0x20 + (uint64_t)i * es + (es - 8) to:&pl size:8];
                    if (pl >= 0x100000000ULL && pl <= 0x800000000ULL) rawN++;
                }
                if (rawN > eBestN) { eBestN = rawN; eBest = es; }
            }
            if (eBestN > 0) { esCommit = eBest; sEntStride = eBest; }
        }
        if (esCommit <= 0) {
            // #149: the entity dict yielded no in-range value for ANY
            // stride — log once per match so the failure mode is visible
            // in the next device log (was silent: nEnt=0 → roster empty).
            static BOOL sEntDiag = NO;
            if (!sEntDiag) {
                sEntDiag = YES;
                [self log:[NSString stringWithFormat:
                    @"entDict: no in-range value for strides {24,16,20} (count=%d) — entity dict unusable", count]];
            }
        }
        if (esCommit > 0) {
            for (int i = 0; i < count; i++) {
                uint64_t pl = 0;
                [mem read:entries + 0x20 + (uint64_t)i * esCommit + (esCommit - 8) to:&pl size:8];
                FFPUSH(cEnt, nEnt, 160, pl);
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
    }

    // Player dicts on the Match object — dump.cs JMAGGLCNGIG has FIVE
    // Dictionary<id,Player> fields: 0x128, 0x130, 0x140, 0x148, 0x150.
    // Read ALL of them (0x148 was the only one tried before).
    int dcnt[5] = {0, 0, 0, 0, 0};
    int pdEs[5] = {0, 0, 0, 0, 0}, pdGot[5] = {0, 0, 0, 0, 0};   // #110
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
                // dump.cs HGLGCJPLLHH (Match+0x90): 0x128/0x130/0x140/
                // 0x150 are Dictionary<HMGPJFPFGNN, Player> — the key is
                // the 0x18-byte HMGPJFPFGNN struct → Entry = hashCode4 +
                // next4 + key0x18 + value8 = 0x28 (40), value @+0x20.
                // 0x148 is Dictionary<byte,Player> → Entry 24, value @+0x10.
                // Correct stride FIRST so real pushes precede garbage.
                static int sPdStride[5] = {0, 0, 0, 0, 0};   // #100 cache
                // #112: pick-then-push + RAW in-range metric (entity note):
                // trial pushes polluted cP148 and net-new dedup let garbage
                // strides win — 148 cached es=20 got=2 → P148 dead all
                // match2/3 (acc=0). First-max: on tie the correct stride
                // (listed first) wins, so uid-garbage at wrong byte offsets
                // can't outrank the real value slot.
                int esC = sPdStride[d];
                if (esC <= 0) {
                    int strides[6]; int ns = 0;
                    if (d == 3) {
                        // #110: byte-key Entry = hash4+next4+key1+pad7+value8
                        // = stride 24 (value@16) — il2cpp-correct FIRST.
                        strides[ns++] = 24; strides[ns++] = 16; strides[ns++] = 20;
                    } else {
                        // 2026-12-18: the key is HMGPJFPFGNN = 0x18
                        // bytes (dump-verified), so Entry is
                        // 4+4+0x18+8 = 0x28 = 40 with the value at +0x20.
                        // 40 goes FIRST; the 56/48 guesses assumed a
                        // 0x28-byte key and only ever produced garbage
                        // (which is why the 0x128/130/140/150 sources
                        // showed acc=0). 24 stays as a legacy fallback.
                        strides[ns++] = OFF_DICT_ENTRY_STRIDE_KEY24;
                        strides[ns++] = 56; strides[ns++] = 48; strides[ns++] = 24;
                        strides[ns++] = 20; strides[ns++] = 16;
                    }
                    int pBest = 0, pBestN = -1;
                    for (int si = 0; si < ns; si++) {
                        int es = strides[si], rawN = 0;
                        for (int i = 0; i < pc; i++) {
                            uint64_t pl = 0;
                            // #111: +0x20 array data (see entity-dict note)
                            [mem read:pe + 0x20 + (uint64_t)i * es + (es - 8) to:&pl size:8];
                            if (pl >= 0x100000000ULL && pl <= 0x800000000ULL) rawN++;
                        }
                        if (rawN > pBestN) { pBestN = rawN; pBest = es; }
                    }
                    if (pBestN > 0) { esC = pBest; sPdStride[d] = pBest; }
                }
                int pRaw = 0;
                if (esC > 0) {
                    for (int i = 0; i < pc; i++) {
                        uint64_t pl = 0;
                        [mem read:pe + 0x20 + (uint64_t)i * esC + (esC - 8) to:&pl size:8];
                        if (pl >= 0x100000000ULL && pl <= 0x800000000ULL) pRaw++;
                        FFPUSH(cP148, nP148, 200, pl);
                    }
                }
                pdEs[d] = esC;
                pdGot[d] = pRaw;
            }
        }
        // #110: per-dict stride/got — pins why kZero=14 (garbage values)
        static BOOL sPdDiag = NO;
        if (!sPdDiag && (pdGot[0] | pdGot[1] | pdGot[2] | pdGot[3] | pdGot[4])) {
            sPdDiag = YES;
            [self log:[NSString stringWithFormat:
                @"pdDiag: 128 pc=%d es=%d got=%d | 130 pc=%d es=%d got=%d | 140 pc=%d es=%d got=%d | 148 pc=%d es=%d got=%d | 150 pc=%d es=%d got=%d",
                dcnt[0], pdEs[0], pdGot[0], dcnt[1], pdEs[1], pdGot[1],
                dcnt[2], pdEs[2], pdGot[2], dcnt[3], pdEs[3], pdGot[3],
                dcnt[4], pdEs[4], pdGot[4]]];
        }
    }

    // Second entity dict: m_LReplicationEntitis @MatchGame+0xD0 — count only
    // (values are LReplicationEntity, not Player klass — diagnostic).
    int c8cnt = 0;
    if (_matchInstance) {
        uint64_t ld = 0;
        [mem read:_matchInstance + OFF_MATCH_LREPLICATION to:&ld size:8];
        if (ld >= 0x100000000ULL && ld <= 0x800000000ULL) {
            uint64_t le = 0; int32_t lc = 0;
            if ([self readDict:ld entries:&le count:&lc] && le && lc > 0 && lc <= 1000)
                c8cnt = lc;
        }
    }

    // ---- validate every candidate: klass == Player klass, transform,
    //      recycle, attr; cross-source dupes die on players-array scan ----
    int klassFail = 0, trFail = 0, recycled = 0, noAttr = 0, added = 0;
    int accSrc[3] = {0, 0, 0};   // #99 accepts per source (158/Ent/P148)
    int kZero = 0;               // #99 klass ptr unreadable (garbage stride)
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
            NSString *wn = nil;    // world-accept validated name (hoisted #96)
            BOOL wnField = NO;     // #109: wn came from a REAL string field
            if (entity == _localPlayer) { localSeen = YES; continue; }
            BOOL dup = NO;
            for (FFPlayer *q in players) if (q.address == entity) { dup = YES; break; }
            if (dup) continue;
            if (_playerKlass) {
                uint64_t k = 0;
                [mem read:entity to:&k size:8];
                k &= ~7ULL;   // #109: tag bits (kfail=0x1438FE6C1 ODD → klass read broke)
                if (k == 0 || k < 0x100000000ULL || k > 0x800000000ULL) {
                    kZero++;
                    // #110: first 3 garbage candidates — raw bytes show
                    // whether the value slot read a key/hash (small) or
                    // landed mid-object (heap ptr).
                    static int sKzDiag = 0;
                    if (sKzDiag < 3) {
                        sKzDiag++;
                        uint64_t r0 = 0, r1 = 0;
                        [mem read:entity to:&r0 size:8];
                        [mem read:entity + 8 to:&r1 size:8];
                        [self log:[NSString stringWithFormat:
                            @"kZeroDiag s%d e=0x%llX raw0=0x%llX raw8=0x%llX",
                            src, entity, r0, r1]];
                    }
                }
                if (k != _playerKlass) {
                    BOOL accepted = NO;
                    for (int t = 0; t < nks; t++) if (ksub[t] == k) { accepted = YES; break; }
                    if (!accepted) {
                        BOOL knownBad = NO;
                        for (int t = 0; t < nkf; t++) if (kfail[t] == k) { knownBad = YES; break; }
                        if (!knownBad) {
                            // #109: name the klass FIRST — it feeds the
                            // training-bot reject, the Player* accept and the
                            // kfail cache (once per distinct klass; cheap).
                            NSString *kn = FFKlassName(mem, k);
                            if (kn.length &&
                                [kn rangeOfString:@"Training"
                                          options:NSCaseInsensitiveSearch].location != NSNotFound) {
                                // #109 (user decision): HIDE training bots —
                                // reverses #97's show-bots request.
                                klassFail++;
                                continue;
                            }
                            // new klass: maybe a Player SUBCLASS (run71 kfail
                            // showed 2 unknown klasses among 16 rejects)
                            if (FFIsSubclass(mem, k, _playerKlass)) {
                                if (nks < 4) ksub[nks++] = k;
                                accepted = YES;
                            } else if (kn.length &&
                                       [kn rangeOfString:@"Player"
                                                 options:NSCaseInsensitiveSearch].location != NSNotFound) {
                                // #97 dump.cs: Player* klasses accepted BY NAME
                                // (parent-walk misses direct subclasses).
                                if (nks < 4) ksub[nks++] = k;
                                accepted = YES;
                                worldTag = kn;   // klass tag — NOT displayed (#109)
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
                        const int nOffs[5] = {0x510, 0x508, 0x598, 0x4D8, 0x4E0};
                        for (int ni = 0; ni < 5 && !wn; ni++) {
                            if ([mem read:entity + (uint64_t)nOffs[ni] to:&np size:8] &&
                                np > 0x100000000ULL && np < 0x800000000ULL) {
                                NSString *s = [mem readIL2CPPString:np];
                                if (s.length >= 2 && s.length <= 64 &&
                                    !FFNameFake(s)) {   // #109 junk ≠ nick
                                    wn = s;
                                    wnField = YES;      // real string field
                                }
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
                } else {
                    // exact Player klass — display fallback when the
                    // nickname offset is empty (run87 skip name '(nil)'
                    // killed an hp=100 player)
                    worldTag = FFKlassName(mem, k) ?: @"Player";
                }
            }
            uint64_t tr = 0;
            [mem read:entity + OFF_ENTITY_TRANSFORM to:&tr size:8];
            if (tr < 0x100000000ULL || tr > 0x800000000ULL) { trFail++; continue; }
            uint8_t recycle = 0;
            [mem readU8:entity + OFF_ENTITY_RECYCLE to:&recycle];
            if (recycle) { recycled++; continue; }
            if (!fromWorld) {
                // attr@0x7E8 is a Player field — meaningless on world klasses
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
            if (fromWorld) {
                // #96: entity is NOT a Player object — updateFromAddress's
                // Player-field reads are garbage here → zero HP (alive rule
                // unchanged). #155: knocked is real Player data — zero it too,
                // otherwise a training target renders as prone (orange box).
                p.name = (wnField && wn.length >= 2) ? wn : @"";
                p.hp = 0;
                p.maxHp = 0;
                p.knocked = NO;
                p.isTeammate = NO;
            }
            // #109: NO klass-tag fallback for weak nicks (same reason).
            // nameDiag one-shot: raw name fields + klass tag for the first
            // 3 accepted players — the log that pins the real nickname.
            static int sNameDiagN = 0;
            if (sNameDiagN < 3) {
                sNameDiagN++;
                uint64_t kd = 0;   // klass of THIS entity (k is block-scoped)
                [mem read:entity to:&kd size:8];
                kd &= ~7ULL;
                NSMutableString *dg = [NSMutableString stringWithFormat:
                    @"nameDiag s%d e=0x%llX k=0x%llX wn=%@(%d) tag=%@ → name=%@ |",
                    src, entity, kd, wn ?: @"-", wnField, worldTag ?: @"-",
                    p.name.length ? p.name : @"(blank)"];
                // #111: profile+Region validity, GameObject.name chain
                // (m_GameObject@0x10 → m_Name probe), raw ptrs when a
                // string read fails (shows WHERE badptr points), and the
                // remaining Player string fields (4D8/4E0/11E8).
                uint64_t prof2 = 0, pn2 = 0;
                NSString *psv = @"(noptr)";
                if ([mem read:entity + OFF_PLAYER_PROFILE to:&prof2 size:8] &&
                    prof2 > 0x100000000ULL && prof2 < 0x800000000ULL) {
                    uint64_t rp = 0; NSString *rg = @"-";
                    if ([mem read:prof2 + 0x18 to:&rp size:8] &&
                        rp > 0x100000000ULL && rp < 0x800000000ULL)
                        rg = [mem readIL2CPPString:rp] ?: @"(bad)";
                    NSString *nk = @"(nonick)";
                    if ([mem read:prof2 + OFF_PROFILE_NICK to:&pn2 size:8] &&
                        pn2 > 0x100000000ULL && pn2 < 0x800000000ULL) {
                        nk = [mem readIL2CPPString:pn2];
                        if (!nk) nk = [NSString stringWithFormat:@"(bad:%llX)", pn2];
                    }
                    psv = [NSString stringWithFormat:@"%@ R=%@", nk, rg];
                }
                [dg appendFormat:@" prof=%@", psv];
                // #113: probe Player's OWN GameObject fields (dump-verified
                // 0x328/0x358/0x380) — entity+0x10 = m_CachedPtr (native);
                // the old `go=(nonm)` never tested the real GO chain.
                NSString *gsv = @"(nogo)";
                static const int goO[3] = {0x328, 0x358, 0x380};
                for (int g = 0; g < 3; g++) {
                    uint64_t go2 = 0;
                    if (![mem read:entity + (uint64_t)goO[g] to:&go2 size:8])
                        continue;
                    if (go2 < 0x100000000ULL || go2 > 0x800000000ULL) {
                        if (go2 && [gsv isEqualToString:@"(nogo)"])
                            gsv = [NSString stringWithFormat:@"(badgo:%llX)", go2];
                        continue;
                    }
                    gsv = @"(nonm)";
                    static const int nmO[9] = {0x40,0x48,0x50,0x58,0x60,0x68,0x70,0x78,0x80};
                    for (int i = 0; i < 9; i++) {
                        uint64_t sp = 0;
                        if (![mem read:go2 + (uint64_t)nmO[i] to:&sp size:8] ||
                            sp < 0x100000000ULL || sp > 0x800000000ULL) continue;
                        NSString *sg = [mem readIL2CPPString:sp];
                        if (sg.length >= 2 && sg.length <= 30) {
                            gsv = [NSString stringWithFormat:@"0x%X@0x%X=%@",
                                   goO[g], nmO[i], sg];
                            break;
                        }
                    }
                    if (![gsv isEqualToString:@"(nonm)"]) break;   // name found
                }
                [dg appendFormat:@" go=%@", gsv];
                for (int i = 0; i < 6; i++) {
                    static const int co[6] = {0x510, 0x508, 0x598, 0x4D8, 0x4E0, 0x11E8};
                    uint64_t np2 = 0; NSString *sv = @"(nil)";
                    if ([mem read:entity + (uint64_t)co[i] to:&np2 size:8] &&
                        np2 > 0x100000000ULL && np2 < 0x800000000ULL) {
                        sv = [mem readIL2CPPString:np2];
                        if (!sv) sv = [NSString stringWithFormat:@"(bad:%llX)", np2];
                    }
                    [dg appendFormat:@" %X=%@", co[i], sv];
                }
                [self log:dg];
            }
            if (p.address) { [players addObject:p]; added++; accSrc[src]++; }
        }
    }

    // #96 one-shot: what names actually reach the overlay (verify the
    // 1-char fix + hp source in the next test log)
    static BOOL sNamesLogged = NO;
    if (!sNamesLogged && players.count >= 2) {
        sNamesLogged = YES;
        NSMutableString *ns = [NSMutableString stringWithString:@"names:"];
        int shown = 0;
        for (FFPlayer *p in players) {
            if (shown >= 4) break;
            if (p.address == _localPlayer) continue;
            NSString *nm = p.name.length > 24 ? [p.name substringToIndex:24] : p.name;
            [ns appendFormat:@" '%@'(%lu) hp=%d/%d",
             nm, (unsigned long)p.name.length, p.hp, p.maxHp];
            shown++;
        }
        [self log:ns];
    }

    if (!_srcLogged && (nList + nEnt + nP148) > 0) {
        _srcLogged = YES;
        [self log:[NSString stringWithFormat:
            @"psrc: L158=%d L160=%d L570=%d | nList=%d nEnt=%d nP148=%d add=%d klassFail=%d trFail=%d recy=%d noAttr=%d localInSrc=%d klass=0x%llX | raw158=0x%llX raw160=0x%llX raw570=0x%llX raw148=0x%llX | kfail=%llX %llX %llX %llX | kfn=%@/%@ | acc=%d/%d/%d kZero=%d",
            src158, src160, src570, nList, nEnt, nP148,
            added, klassFail, trFail, recycled, noAttr, localSeen, _playerKlass,
            rawL[0], rawL[1], rawL[2], rawD148,
            nkf > 0 ? kfail[0] : 0, nkf > 1 ? kfail[1] : 0,
            nkf > 2 ? kfail[2] : 0, nkf > 3 ? kfail[3] : 0,
            nkf > 0 ? (FFKlassName(mem, kfail[0]) ?: @"?") : @"-",
            nkf > 1 ? (FFKlassName(mem, kfail[1]) ?: @"?") : @"-",
            accSrc[0], accSrc[1], accSrc[2], kZero]];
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
    int skipDead = 0, skipName = 0, skipPos = 0, skipDist = 0, skipJunk = 0;
    static int samples = 0;   // skip-reason budget per 3 s stats window
    for (FFPlayer *p in players) {
        // #228 — junk guard: an object with NO hp pool at all
        // (maxHp<=0 && hp<=0) is NOT a player. The build-227 log had
        // `name=HTTP/1.1 200 OK max=0` (a network buffer read through
        // the name offset) flowing through head resolution EVERY tick
        // and driving `bones: no head node (dict=0)` spam + an inflated
        // players=15 roster. Real players always carry max=200 after
        // the hp pass has seen them (corpse lines read hp=200/max=200),
        // so this only drops never-hp'd junk — a real entity re-appears
        // the moment a genuine hp read succeeds.
        if (p.maxHp <= 0 && p.hp <= 0) {
            skipJunk++;
            continue;
        }
        // #155: dead players are NOT dropped from the list — they are
        // drawn with an EMPTY HP bar and a dimmed box (the reported
        // "half bar" bug was the survival PRI reset to 100/200 on death;
        // never trust the repData HP alone — the roster isDead flag is
        // authoritative). The roster-death re-check happens at scan time
        // (2 Hz) so a corpse never shows a stale half bar and never
        // flickers back to alive before the next HP tick.
        // #163: apply the SAME tri-state + death latch AT PUBLICATION —
        // updateFromAddress re-derives alive from the PRI pool (a corpse
        // reads the survival reset 100/200 → alive=YES, charDead=NO), so
        // until the next readHpFor the fresh object claimed it was alive
        // ("box sống + thanh nửa" for up to 66 ms every 0.5 s — the
        // visible flicker). Dead from frame one now.
        int rstNow = FFRosterStateForEntity(p.address);
        BOOL hpDeadNow = (!p.alive && p.maxHp > 0 && p.hp == 0);
        BOOL latchedNow = FFDeathDecide(p.address, rstNow, hpDeadNow);
        if (rstNow == 1 || hpDeadNow || latchedNow) {
            p.alive = NO;
            p.hp = 0;
            p.charDead = YES;
        } else {
            p.charDead = p.knocked;   // knocked = corpse STYLING only
        }
        if (!p.alive) {
            skipDead++;
            if (samples < 2) { samples++;
                if (FFDiagVerbose()) [self log:[NSString stringWithFormat:   // #272
                    @"corpse: hp=%d max=%d name=%@ attr=0x%llX nmp=0x%llX",
                    p.hp, p.maxHp, p.name ?: @"(nil)", p.address,
                    ({ uint64_t _n = 0;
                       [[FFMemory shared] read:p.address + OFF_PLAYER_NAME to:&_n size:8];
                       _n; })]];
            }
            // Do NOT continue — dead players flow through to position
            // resolution and are drawn by the ESP (empty bar, dimmed).
        }
        // #111: the old "+0x510 failed string validation → not a player"
        // gate is GONE — names are blank by design (#109/#110 junk guard)
        // and klass+transform+attr already prove the entity. Culling on
        // name emptied the final list (log: name=7 → 0 boxes everywhere).

        // World position via calibrated native-transform chain
        FFVector3 wp = [self readWorldPos:p.address];
        if (!isfinite(wp.x) || !isfinite(wp.y) || !isfinite(wp.z) ||
            fabsf(wp.x) > 2000.f || fabsf(wp.z) > 2000.f ||
            (fabsf(wp.x) < 0.01f && fabsf(wp.y) < 0.01f && fabsf(wp.z) < 0.01f)) {
            skipPos++;
            {   // throttled: was 4×/s spam during pos failures
                static CFAbsoluteTime sSkipLogAt = 0;
                CFAbsoluteTime tNow = CFAbsoluteTimeGetCurrent();
                if (samples < 2 || tNow - sSkipLogAt > 15.0) {
                    samples++;
                    sSkipLogAt = tNow;
                    [self log:[NSString stringWithFormat:
                        @"skip pos: (%.1f,%.1f,%.1f) off=0x%X", wp.x, wp.y, wp.z, _posOffset]];
                }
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
        // 2026-12-18: resolve the head/chest node once per entity at scan
        // rate (cached), then take the position from the live skeleton.
        [self refreshBones:p];
        // #163: posture is known only after refreshBones — apply the
        // knocked corpse styling immediately instead of waiting up to
        // 66 ms for the next readHpFor (another flicker window).
        if (!p.charDead && p.pose == POSE_KNOCKDOWN) p.charDead = YES;
        if (![self refreshHeadFor:p]) {
            FFVector3 hp3 = wp; hp3.y = wp.y + FFPlayerHeadHeight(p);
            FFVector3 cp3 = wp; cp3.y = wp.y + FFPlayerChestHeight(p);
            p.headPos = hp3;
            p.chestPos = cp3;
        }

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
        // #100: TeamColorStr equality first (TeamModeID may be shared
        // match-wide); legacy id compare only when strings unavailable.
        {
            uint64_t pcp = 0;
            NSString *pc = nil;
            if ([mem read:p.address + OFF_PLAYER_TEAM_COLOR to:&pcp size:8] &&
                pcp > 0x100000000ULL && pcp < 0x800000000ULL)
                pc = [mem readIL2CPPString:pcp];
            if (_localTeamColor.length && pc.length)
                p.isTeammate = [_localTeamColor isEqualToString:pc];
            else
                p.isTeammate = (_localTeam >= 0 && p.team == _localTeam);
        }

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

    // #104: ALL-MATE RESET EVERY TICK. This used to live inside the 6 s
    // stats gate below — so the per-scan color-equality pass re-flagged
    // EVERYONE as teammate (FFA/training share TeamColorStr) and the
    // flags stayed YES for ~6 s → ESP blank "mate=N" windows + aim
    // inFov=0 (the 12:18 log's root cause; stats always showed mate=0
    // because the reset ran right before the print).
    // #109 team diag (one-shot): why does the mate cull miss?
    static BOOL sTeamDiag = NO;
    if (!sTeamDiag && final.count >= 2) {
        sTeamDiag = YES;
        NSString *cd[2] = {@"(nil)", @"(nil)"}; int td[2] = {0, 0};
        for (int i = 0; i < 2 && i < (int)final.count; i++) {
            FFPlayer *tp = final[i];
            uint64_t cp = 0;
            if ([mem read:tp.address + OFF_PLAYER_TEAM_COLOR to:&cp size:8] &&
                cp > 0x100000000ULL && cp < 0x800000000ULL)
                cd[i] = [mem readIL2CPPString:cp] ?: @"(badptr)";
            td[i] = tp.team;
        }
        [self log:[NSString stringWithFormat:
            @"teamDiag: local color=%@ team=%d | p0 color=%@ team=%d | p1 color=%@ team=%d",
            _localTeamColor ?: @"(nil)", _localTeam,
            cd[0], td[0], cd[1], td[1]]];
    }
    // #155: teammates are NEVER cleared from the isTeammate flag here,
    // and the ESP/aim never draw/lock a teammate (hard-off). The old
    // all-mate reset would have re-flagged everyone as enemy in an all-mate
    // roster ("esp cứ vẽ cho đồng đội tôi"); the user explicitly wants mates
    // to be skipped entirely, so nothing in the scan or the aim overrides it.

    // Surface cleanup stats to the UI log — #99:6s + change-only (the
    // 3s repeat with live hp values spammed ~20 lines/min and lagged play)
    static CFAbsoluteTime sLastStats = 0;
    static NSString *sLastStatsLine = nil;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastStats > 6.0) {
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
                const uint32_t widx[6] = {0, 1, PRI_VAR_HP, PRI_VAR_MAXHP, 112, 113};
                for (int i = 0; i < 6; i++) {
                    uint64_t e = 0, val = 0;
                    [mem read:wi + 0x20 + (uint64_t)widx[i] * 8 to:&e size:8];
                    if (e > 0x100000000ULL && e < 0x800000000ULL)
                        [mem read:e + OFF_REPL_DATA_VALUE to:&val size:8];
                    wv[i] = (int32_t)(val & 0xFFFF);
                }
                hpWatch = [NSString stringWithFormat:
                    @" | v0=%d v1=%d v23=%d v24=%d v112=%d v113=%d",
                    wv[0], wv[1], wv[2], wv[3], wv[4], wv[5]];
            }
        }
        // #104: the all-mate reset now runs EVERY scan tick right after
        // the player loop (moved out of this 6 s gate — see above).
        int mateN = 0;
        for (FFPlayer *mp in final) if (mp.isTeammate) mateN++;
        NSString *sl = [NSString stringWithFormat:
            @"→ %lu alive+named / %lu entities (dead=%d name=%d pos=%d dist=%d w=%d mate=%d junk=%d) | off=0x%X calib=%d%@ | d128=%d d130=%d d140=%d d148=%d d150=%d C8=%d",
            (unsigned long)final.count, (unsigned long)players.count,
            skipDead, skipName, skipPos, skipDist, worldAcc, mateN, skipJunk,
            _posOffset, _camCalibrated, hpWatch,
            dcnt[0], dcnt[1], dcnt[2], dcnt[3], dcnt[4], c8cnt];
        if (!sLastStatsLine || ![sLastStatsLine isEqualToString:sl]) {
            sLastStatsLine = sl;
            [self log:sl];
        }
        // #234: one-shot managed/scriptId status (6 s after first stats so
        // the script-RVA probe — first FFBoneSolve — has already run).
        {
            static BOOL sStDone = NO;
            static CFAbsoluteTime sStFirst = 0;
            CFAbsoluteTime nowSt = CFAbsoluteTimeGetCurrent();
            if (!sStDone) {
                if (sStFirst == 0) sStFirst = nowSt;
                else if (nowSt - sStFirst >= 6.0) {
                    sStDone = YES;
                    [self log:[NSString stringWithFormat:@"managed: %@",
                               FFMgrStatusString()]];
                }
            }
        }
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
        // 2026-12-18: the aim source must be the LOCAL head bone too —
        // it is what makes the aim survive a jump / crouch of the
        // shooter (the old worldPos+1.6 slid off the body the instant
        // the player left the ground).
        [self refreshBones:p];
        if (![self refreshHeadFor:p]) {
            FFVector3 h = p.worldPos; h.y = p.worldPos.y + FFPlayerHeadHeight(p);
            FFVector3 c = p.worldPos; c.y = p.worldPos.y + FFPlayerChestHeight(p);
            p.headPos = h;
            p.chestPos = c;
        }
    }
    return p;
}

- (int)localTeamId {
    FFPlayer *lp = [self localPlayer];
    return lp ? lp.team : -1;
}

- (int)matchStatus {
    // 2026-12-18: the old body read "OFF_MATCH_STATUS", an offset that was
    // invented (MatchGame has no state/status int in dump.cs — only
    // m_isSendMsg @0xEE and mCurrDragonTaskPhase @0x180). Deriving it from
    // the one thing that actually means "we are in a match" is honest:
    // 1 = MatchGame exists and m_Match (0x90) is non-null, 0 = not in game.
    if (!_matchInstance) return 0;
    uint64_t m = 0;
    if (![[FFMemory shared] read:_matchInstance + OFF_CURRENT_MATCH to:&m size:8]) return 0;
    return (m > 0x100000000ULL && m < 0x800000000ULL) ? 1 : 0;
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
