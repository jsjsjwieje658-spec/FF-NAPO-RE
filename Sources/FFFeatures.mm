#import "FFFeatures.h"
#import "FFCore.h"
#import "FFManaged.h"
#import "FFMemory.h"
#import "FFOffsets.h"
#include <math.h>
#include <string.h>
#include <stdlib.h>

// ============================================================
// FFFeatures — implementation (#288 rebuild; see FFFeatures.h)
// ============================================================
// Root causes fixed here (measured in the pre-288 engine):
//  1. Player.Speed re-multiplied every 100 ms tick (ratchet to cap).
//  2. BuffWeaponReloadScale written 0.05 — a speed-scale written as a
//     time-scale, i.e. reload ~20x SLOWER with "Fast Fire" on.
//  3. Restore wrote old-match snapshot values into the NEW objects.
//  4. Turning one toggle off restored nothing while another feature
//     stayed on (groups were only restored when ALL were off).
//  5. NoRecoil existed in the menu but no code ever read the config.
//  6. attr/GMS resolution failures were silent (status never logged).
// Fixes: snapshot-relative writes, per-group restore to the snapshot
// objects, IL2CPP by-name field resolution with hardcoded fallback,
// runtime Recoil/Scatter field discovery, and a status line that logs
// orig->want for every scaled value.

#define FF_MAX_RECOIL 4

typedef struct {
    uint32_t off;
    char     name[48];
    uint32_t raw;      // snapshot raw 4 bytes (float or int — restore is exact)
    BOOL     valid;    // read sane (finite float in [0,1000] or small int)
} FFRecoilField;

typedef struct {
    BOOL     valid;
    uint64_t obj;      // PlayerAttributes*
    uint64_t player;   // Player* (for Player.Speed)
    float    runScale;    BOOL runOK;
    float    reloadScale; BOOL reloadOK;
    float    playerSpeed; BOOL speedOK;
    uint8_t  shootNoReload, reloadNoConsume, infiniteHealer;
    BOOL     boolsOK;
    float    fallScale;   BOOL fallOK;   // #293 FallingSpeedUpScale snapshot
    float    dmgAdd;      BOOL dmgOK;    // #294 DamageAdditionScale snapshot (FFEX fast-fire field @0x15C)
    FFRecoilField recoil[FF_MAX_RECOIL];
    int      recoilCount;
} FFAttrSnap;

typedef struct {
    BOOL     valid;
    uint64_t gms;
    float    ratio;   BOOL ratioOK;
    int32_t  trapMs;  BOOL trapOK;
    float    skyMin;  BOOL skyMinOK;   // #294 SkyDivingMinVSpeed
    float    skyMax;  BOOL skyMaxOK;   // #294 SkyDivingMaxVSpeed
} FFReviveSnap;

// #295 — skydiving band is a FAST-FALL feature (parachute VM speeds),
// NOT revive. It was wrongly gated on fastRevive (never snapshotted
// unless revive was on) and used a positive-only sane gate (fall speeds
// are NEGATIVE → always rejected → sky=-1.0). Own snapshot + magnitude
// gate + heal retry, decoupled from sRev.
typedef struct {
    uint64_t gms;
    float    min;  BOOL minOK;
    float    max;  BOOL maxOK;
} FFSkySnap;
static FFSkySnap sSky;

static FFAttrSnap  sAttr;
static FFReviveSnap sRev;
static int sAppliedAttr = 0;       // group mask currently written into sAttr.obj
static BOOL sAppliedRevive = NO;
enum { G_SPEED = 1, G_FIRE = 2, G_MED = 4, G_NR = 8, G_FALL = 16 };   // #293 G_FALL

static char sStatus[512] = "feat294: idle";
static char sDiag[512] = "feat294 diag: unresolved (IL2CPP class lookup pending)";
static CFAbsoluteTime sLastTick = 0;

// ---- runtime-resolved field offsets (hardcoded fallback from FFOffsets.h)
static uint32_t sOffRun     = OFF_ATTR_RUNSPEED_SCALE;
static uint32_t sOffReload  = OFF_ATTR_WEAPON_RELOAD_SCALE;
static uint32_t sOffShoot   = OFF_ATTR_SHOOT_NORELOAD;
static uint32_t sOffConsume = OFF_ATTR_RELOAD_NO_CONSUME;
static uint32_t sOffHeal    = OFF_ATTR_INFINITE_HEALER;
static uint32_t sOffRatio   = OFF_GMSEC_RESCUE_RATIO;
static uint32_t sOffTrap    = OFF_GMSEC_TRAP_RESCUE_MS;
static uint32_t sOffPlayerSpeed = OFF_PLAYER_SPEED;
static BOOL sResolved = NO;
static CFAbsoluteTime sResolveTry = 0;
// recoil discovery: every Recoil/Scatter field (for the probe log) and
// the *Scale subset actually driven to 0 by No Recoil.
static char sNrList[256] = "unresolved";
static struct { uint32_t off; char name[48]; } sNrTargets[FF_MAX_RECOIL];
static int sNrTargetCount = 0;

// #292 — the scatter scales are NOT floats in PlayerAttributes: the
// dump proves BuffWeaponScatterScale @0x118 (+0x120/+0x128/+0x130) are
// ODCGOPGCDFF *interface references*. The old discovery drove 4-byte
// zeroes into the pointer low-half (snapshot sanity rejected them, so
// recoil=NONE forever — and a lucky valid write would have corrupted
// the pointer). The VALUE lives inside the referenced scale object:
// LGHPMAKCEDJ holds one float @0x10; the accumulator impls
// (JGANGHNCJEN / JHFGNHNJHLM : OFHFFOHOAFE<ulong>) hold a Dictionary
// @0x10 and five floats @0x18..0x28 (cached value among them). Drive
// THAT to zero; restore writes the exact snapshot raw bytes back.
#define FF_NR_OBJS 4
static uint32_t sOffNrRef[FF_NR_OBJS] = { 0x118, 0x120, 0x128, 0x130 }; // dump-verified; name-resolved in fff_resolveFields
static const char *sNrRefName[FF_NR_OBJS] = {
    "BuffWeaponScatterScale", "BuffEcaWeaponScatterScale",
    "BuffEcaScatterNumScale", "BuffEcaScatterMaxScale" };
typedef struct {
    uint64_t obj;        // live scale object (0 = unresolved)
    uint64_t klass;      // its Il2CppClass*
    uint32_t off[6];     // candidate value-float offsets (dump layouts)
    uint32_t raw[6];     // snapshot raw bytes (exact restore)
    int      nOff;
    BOOL     valid;
} FFNrObjSnap;
static FFNrObjSnap sNrObj[FF_NR_OBJS];
// #293 — fire-interval scale object + falling-speed offset (same
// object-value technique as the scatter scales).
static FFNrObjSnap sFiObj;
static float sFiOrig293 = -1.f;
static uint32_t sOffFiRef293 = 0x270;   // dump: FireIntervalScaleBuffECA_AccumulateWithBounds @Attr+0x270
static uint32_t sOffFall293 = OFF_ATTR_FALLING_SPEED_SCALE;   // 0x2C4 dump+header
static uint32_t sOffDmg293 = 0x15C;    // #294 dump DamageAdditionScale (fallback)
static uint32_t sOffSkyMin293 = 0x94C, sOffSkyMax293 = 0x950;   // #294 dump GameModeSetting SkyDiving VM speeds
// #293 — impl-class identity by POINTER (the klass-name fn returns NULL
// on device). Resolved in fff_resolveFields via FFClassByName.
static uint64_t sKlassLGHP293 = 0, sKlassACC293[2] = {0, 0};
static char sNrObjDiag[256] = "nrObj=unresolved";

static BOOL fff_ptr(uint64_t p);            // forward (defined with the rd/wr helpers below)
static BOOL fff_rdRaw(uint64_t a, uint32_t *v);
static BOOL fff_rd64(uint64_t a, uint64_t *v) { return [[FFMemory shared] read:a to:v size:8]; }
// #294 — read the class NAME out of game memory (name ptr within the
// first 0x38 bytes of Il2CppClass — the same scan readFireState uses
// to validate UIBaseScene). FFClassByName is dead on this external-
// reader build (293 log: every impl :?0x140CEAF10, pointers never
// resolved), so pointer identity can never work here; the name can.
static BOOL fff_klassNameIs(uint64_t klass, const char *want) {
    if (!klass) return NO;
    FFMemory *mem = [FFMemory shared];
    size_t wl = strlen(want);
    for (int off = 8; off <= 0x38; off += 8) {
        uint64_t np = 0;
        if (![mem read:klass + (uint64_t)off to:&np size:8]) continue;
        if (np < 0x100000000ULL || np > 0x800000000ULL) continue;
        char buf[48];
        memset(buf, 0, sizeof(buf));
        if (![mem read:np to:buf size:sizeof(buf) - 1]) continue;
        if (strlen(buf) == wl && memcmp(buf, want, wl) == 0) return YES;
    }
    return NO;
}

static void fff_klassName(uint64_t klass, char *out, size_t outSz) {
    out[0] = '\0';
    if (!klass) return;
    FFMemory *mem = [FFMemory shared];
    for (int off = 8; off <= 0x38; off += 8) {
        uint64_t np = 0;
        if (![mem read:klass + (uint64_t)off to:&np size:8]) continue;
        if (np < 0x100000000ULL || np > 0x800000000ULL) continue;
        char buf[48];
        memset(buf, 0, sizeof(buf));
        if (![mem read:np to:buf size:sizeof(buf) - 1]) continue;
        size_t bl = strlen(buf);
        if (bl < 3 || bl > 40) continue;
        BOOL pr = YES;
        for (size_t i = 0; i < bl; i++)
            if (buf[i] < 32 || buf[i] > 126) { pr = NO; break; }
        if (!pr) continue;
        snprintf(out, outSz, "%s", buf);
        return;
    }
}

static int fff_nrValueOffsForKlass(uint64_t klass, uint32_t *offs) {
    // #294 — impl identity by NAME read from memory (see above).
    // Unknown impl = 0 offsets = diag only, NEVER written.
    if (klass && fff_klassNameIs(klass, "LGHPMAKCEDJ")) { offs[0] = 0x10; return 1; }
    if (klass && (fff_klassNameIs(klass, "JGANGHNCJEN") ||
                  fff_klassNameIs(klass, "JHFGNHNJHLM"))) {
        // accumulator (OFHFFOHOAFE<ulong>): cached-value floats @0x18..0x28
        offs[0] = 0x18; offs[1] = 0x1C; offs[2] = 0x20; offs[3] = 0x24; offs[4] = 0x28;
        return 5;
    }
    return 0;
}
static void fff_snapshotNrObjs(uint64_t attr) {
    memset(sNrObj, 0, sizeof(sNrObj));
    char buf[256] = "nrObj=";
    size_t used = strlen(buf);
    for (int i = 0; i < FF_NR_OBJS; i++) {
        uint64_t obj = 0;
        if (!fff_rd64(attr + sOffNrRef[i], &obj) || !fff_ptr(obj)) continue;
        FFNrObjSnap *s = &sNrObj[i];
        s->obj = obj;
        uint64_t klass = 0;
        [[FFMemory shared] read:obj to:&klass size:8];
        s->klass = klass;
        const char *kn = (klass && p_il2cpp_class_get_name)
            ? p_il2cpp_class_get_name((void *)(uintptr_t)klass) : NULL;
        s->nOff = fff_nrValueOffsForKlass(klass, s->off);
        if (!s->nOff) {   // #293 unknown impl: diag only, never write (heap-safety)
            if (used < sizeof(buf) - 44)
                used += (size_t)snprintf(buf + used, sizeof(buf) - used, "%s:?0x%llX",
                                         i ? " " : "", (unsigned long long)klass);
            if (used >= sizeof(buf) - 44) break;
            continue;
        }
        s->valid = YES;
        for (int j = 0; j < s->nOff; j++) {
            uint32_t raw = 0;
            if (fff_rdRaw(obj + s->off[j], &raw)) s->raw[j] = raw;
            else s->valid = NO;
        }
        float v0 = 0.f; memcpy(&v0, &s->raw[0], 4);
        char kname294[48];
        fff_klassName(klass, kname294, sizeof(kname294));   // #294 name read from memory
        if (used < sizeof(buf) - 40)
            used += (size_t)snprintf(buf + used, sizeof(buf) - used, "%s:%s=%.3f",
                                     i ? " " : "", kname294[0] ? kname294 : "?", (double)v0);
        if (used >= sizeof(buf) - 40) break;
    }
    snprintf(sNrObjDiag, sizeof(sNrObjDiag), "%s", buf);
}

// #293 — snapshot the fire-interval scale object (Attr+0x270 ref).
static void fff_snapshotFiObj(uint64_t attr) {
    memset(&sFiObj, 0, sizeof(sFiObj));
    sFiOrig293 = -1.f;
    uint64_t obj = 0;
    if (!fff_rd64(attr + sOffFiRef293, &obj) || !fff_ptr(obj)) return;
    sFiObj.obj = obj;
    uint64_t klass = 0;
    [[FFMemory shared] read:obj to:&klass size:8];
    sFiObj.klass = klass;
    sFiObj.nOff = fff_nrValueOffsForKlass(klass, sFiObj.off);
    if (!sFiObj.nOff) return;
    sFiObj.valid = YES;
    for (int j = 0; j < sFiObj.nOff; j++) {
        uint32_t raw = 0;
        if (fff_rdRaw(obj + sFiObj.off[j], &raw)) sFiObj.raw[j] = raw;
        else sFiObj.valid = NO;
    }
    if (sFiObj.valid) memcpy(&sFiOrig293, &sFiObj.raw[0], 4);
}

static BOOL fff_ptr(uint64_t p) { return (p > 0x100000000ULL && p < 0x800000000ULL); }
static BOOL fff_saneF(float v, float lo, float hi) {
    return (v == v) && (v > lo) && (v < hi) && isfinite(v);
}
// #295 — magnitude gate: accept NEGATIVE values (skydiving vertical
// speeds are negative while falling). |v| in [lo, hi].
static BOOL fff_saneMag(float v, float lo, float hi) {
    return (v == v) && isfinite(v) && (fabsf(v) >= lo) && (fabsf(v) <= hi);
}

static BOOL fff_rdF(uint64_t a, float *v) { return [[FFMemory shared] read:a to:v size:4]; }
static BOOL fff_wrF(uint64_t a, float v)   { return [[FFMemory shared] write:a from:&v size:4]; }
static BOOL fff_rdB(uint64_t a, uint8_t *v) { return [[FFMemory shared] read:a to:v size:1]; }
static BOOL fff_wrB(uint64_t a, uint8_t v)  { return [[FFMemory shared] write:a from:&v size:1]; }
static BOOL fff_rdRaw(uint64_t a, uint32_t *v) { return [[FFMemory shared] read:a to:v size:4]; }
static BOOL fff_wrRaw(uint64_t a, uint32_t v)  { return [[FFMemory shared] write:a from:&v size:4]; }

static BOOL fff_containsCI(const char *hay, const char *needle) {
    if (!hay || !needle || !*needle) return NO;
    size_t nl = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nl && p[i] &&
               ((p[i] >= 'A' && p[i] <= 'Z') ? p[i] + 32 : p[i]) ==
               ((needle[i] >= 'A' && needle[i] <= 'Z') ? needle[i] + 32 : needle[i]))
            i++;
        if (i == nl) return YES;
    }
    return NO;
}

static uint64_t fff_modeSetting(uint64_t matchGame) {
    uint64_t gms = 0;
    if (matchGame)
        [[FFMemory shared] read:matchGame + OFF_MATCH_GAMEMODESETTING to:&gms size:8];
    if (!fff_ptr(gms)) gms = FFMgrCurrentGameModeSetting();
    return fff_ptr(gms) ? gms : 0;
}

// ============================================================
// #288 — resolve every field offset BY NAME (IL2CPP), fallback to
// the hardcoded dump offsets. Runs once; retries every 2 s while the
// class is unavailable (early lobby / IL2CPP not attached yet).
// ============================================================
static void fff_discoverRecoil(void *klass) {
    sNrList[0] = '\0';
    sNrTargetCount = 0;
    if (!klass || !p_il2cpp_class_get_fields || !p_il2cpp_field_get_name ||
        !p_il2cpp_field_get_offset) {
        snprintf(sNrList, sizeof(sNrList), "unavailable (il2cpp field enum missing)");
        return;
    }
    void *k = klass;
    int guard = 0;
    while (k && guard++ < 8) {
        void *iter = NULL;
        void *field;
        while ((field = p_il2cpp_class_get_fields(k, &iter))) {
            const char *name = p_il2cpp_field_get_name(field);
            if (!name) continue;
            if (!fff_containsCI(name, "Recoil") && !fff_containsCI(name, "Scatter") &&
                !fff_containsCI(name, "Spread") && !fff_containsCI(name, "Dispersion"))   // #289 wider needles
                continue;
            uint32_t off = p_il2cpp_field_get_offset(field);
            // probe list: every match, name@offset
            size_t used = strlen(sNrList);
            if (used < sizeof(sNrList) - 64)
                snprintf(sNrList + used, sizeof(sNrList) - used, "%s%s@0x%X",
                         used ? " " : "", name, off);
            // drive-to-zero targets: *Scale fields only (a bool/count
            // field with Recoil in the name must never take a 4-byte
            // float write over its neighbours).
            if (fff_containsCI(name, "Scale") && sNrTargetCount < FF_MAX_RECOIL) {
                sNrTargets[sNrTargetCount].off = off;
                snprintf(sNrTargets[sNrTargetCount].name,
                         sizeof(sNrTargets[sNrTargetCount].name), "%s", name);
                sNrTargetCount++;
            }
        }
        k = p_il2cpp_class_get_parent ? p_il2cpp_class_get_parent(k) : NULL;
    }
    if (!sNrList[0]) snprintf(sNrList, sizeof(sNrList), "NONE");
}

static char sNrClassList[384] = "";
static BOOL sNrClassScanned = NO;
// #289 — where do the recoil/spread fields actually LIVE? PlayerAttributes
// has none (diag said NONE), so enumerate every class once and report
// Class.field@offset for weapon-ish classes (diag only — we can only DRIVE
// fields on objects we hold, i.e. PlayerAttributes).
static void fff_scanRecoilClasses(void) {
    if (sNrClassScanned) return;
    if (!p_il2cpp_domain_get || !p_il2cpp_domain_get_assemblies ||
        !p_il2cpp_assembly_get_image || !p_il2cpp_image_get_class_count ||
        !p_il2cpp_image_get_class || !p_il2cpp_class_get_name ||
        !p_il2cpp_class_get_fields || !p_il2cpp_field_get_name ||
        !p_il2cpp_field_get_offset) {
        snprintf(sNrClassList, sizeof(sNrClassList), "unavailable (il2cpp class enum missing)");
        return;
    }
    void *domain = p_il2cpp_domain_get();
    if (!domain) return;
    uint32_t asmCount = 0;
    void *asms = p_il2cpp_domain_get_assemblies(domain, &asmCount);
    if (!asms || asmCount == 0) return;   // assemblies not loaded yet — retry next resolve
    sNrClassScanned = YES;
    sNrClassList[0] = '\0';
    int hits = 0;
    for (uint32_t ai = 0; ai < asmCount; ai++) {
        void *image = p_il2cpp_assembly_get_image(((void **)asms)[ai]);
        if (!image) continue;
        uint32_t nCls = p_il2cpp_image_get_class_count(image);
        for (uint32_t ci = 0; ci < nCls; ci++) {
            void *k = p_il2cpp_image_get_class(image, ci);
            if (!k) continue;
            const char *cn = p_il2cpp_class_get_name(k);
            if (!cn) continue;
            if (!fff_containsCI(cn, "Weapon") && !fff_containsCI(cn, "Gun") &&
                !fff_containsCI(cn, "Recoil") && !fff_containsCI(cn, "Scatter") &&
                !fff_containsCI(cn, "Spread") && !fff_containsCI(cn, "Attr"))
                continue;
            void *iter = NULL; void *field;
            while ((field = p_il2cpp_class_get_fields(k, &iter))) {
                const char *fn = p_il2cpp_field_get_name(field);
                if (!fn) continue;
                if (!fff_containsCI(fn, "Recoil") && !fff_containsCI(fn, "Scatter") &&
                    !fff_containsCI(fn, "Spread") && !fff_containsCI(fn, "Dispersion"))
                    continue;
                uint32_t off = p_il2cpp_field_get_offset(field);
                size_t used = strlen(sNrClassList);
                if (used < sizeof(sNrClassList) - 72)
                    snprintf(sNrClassList + used, sizeof(sNrClassList) - used,
                             "%s%s.%s@0x%X", used ? " " : "", cn, fn, off);
                if (++hits >= 24) break;
            }
            if (hits >= 24) break;
        }
        if (hits >= 24) break;
    }
    if (!sNrClassList[0]) snprintf(sNrClassList, sizeof(sNrClassList), "NONE");
}

static void fff_resolveFields(void) {
    if (sResolved) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sResolveTry < 2.0) return;   // class-walk is not free; retry at 0.5 Hz
    sResolveTry = now;
    FFIl2CppInit();
    void *attrKlass = FFClassByName("PlayerAttributes");
    if (!attrKlass) return;                // retry next window

    BOOL srcRun = NO, srcRel = NO, srcShoot = NO, srcHeal = NO, srcSpd = NO;
    uint32_t o;
    if ((o = FFGetFieldOffset(attrKlass, "RunSpeedUpScale")) != 0) { sOffRun = o; srcRun = YES; }
    if ((o = FFGetFieldOffset(attrKlass, "BuffWeaponReloadScale")) != 0) { sOffReload = o; srcRel = YES; }
    if ((o = FFGetFieldOffset(attrKlass, "ShootNoReload")) != 0) { sOffShoot = o; srcShoot = YES; }
    if ((o = FFGetFieldOffset(attrKlass, "ReloadNoConsumeAmmoclip")) != 0) { sOffConsume = o; }
    if ((o = FFGetFieldOffset(attrKlass, "Eighth_GP_InfiniteHealer")) != 0) { sOffHeal = o; srcHeal = YES; }
    void *playerKlass = FFClassByName("Player");
    if (playerKlass && (o = FFGetFieldOffset(playerKlass, "Speed")) != 0) {
        sOffPlayerSpeed = o; srcSpd = YES;
    }
    BOOL srcRatio = NO, srcTrap = NO;
    void *gmsKlass = FFClassByName("GameModeSetting");
    if (gmsKlass) {
        if ((o = FFGetFieldOffset(gmsKlass, "RescueAssistTimeRatio")) != 0) { sOffRatio = o; srcRatio = YES; }
        if ((o = FFGetFieldOffset(gmsKlass, "TrapRescureTimeMS")) != 0) { sOffTrap = o; srcTrap = YES; }
        if ((o = FFGetFieldOffset(gmsKlass, "SkyDivingMinVSpeed")) != 0) sOffSkyMin293 = o;   // #294
        if ((o = FFGetFieldOffset(gmsKlass, "SkyDivingMaxVSpeed")) != 0) sOffSkyMax293 = o;   // #294
    }

    fff_discoverRecoil(attrKlass);
    // #292 — those *Scale fields are interface references (pointers):
    // never 4-byte targets. The probe list stays for the diag; the
    // drive targets are zeroed and No Recoil drives the referenced
    // scale OBJECTS instead (fff_snapshotNrObjs / fff_applyRecoil).
    sNrTargetCount = 0;
    for (int i = 0; i < FF_NR_OBJS; i++) {
        uint32_t o = FFGetFieldOffset(attrKlass, sNrRefName[i]);
        if (o) sOffNrRef[i] = o;
    }
    // #294 impl-class identity is by NAME read from memory (fff_klassNameIs) — FFClassByName is dead externally.
    {
        uint32_t o = FFGetFieldOffset(attrKlass, "FireIntervalScaleBuffECA_AccumulateWithBounds");
        if (o) sOffFiRef293 = o;
        o = FFGetFieldOffset(attrKlass, "FallingSpeedUpScale");
        if (o) sOffFall293 = o;
        o = FFGetFieldOffset(attrKlass, "DamageAdditionScale");   // #294
        if (o) sOffDmg293 = o;
    }
    fff_scanRecoilClasses();   // #289
    snprintf(sDiag, sizeof(sDiag),
             "feat294 diag: run=0x%X(%s) reload=0x%X(%s) shootNR=0x%X(%s) "
             "consume=0x%X heal=0x%X(%s) playerSpeed=0x%X(%s) "
             "ratio=0x%X(%s) trapMS=0x%X(%s) | recoilFields=[%s] nrRefs=0x%X/0x%X/0x%X/0x%X",
             sOffRun, srcRun ? "name" : "hard", sOffReload, srcRel ? "name" : "hard",
             sOffShoot, srcShoot ? "name" : "hard", sOffConsume, sOffHeal,
             srcHeal ? "name" : "hard", sOffPlayerSpeed, srcSpd ? "name" : "hard",
             sOffRatio, srcRatio ? "name" : "hard", sOffTrap, srcTrap ? "name" : "hard",
             sNrList, sOffNrRef[0], sOffNrRef[1], sOffNrRef[2], sOffNrRef[3]);
    { size_t u_ = strlen(sDiag); snprintf(sDiag + u_, sizeof(sDiag) - u_, " | recoilClasses=[%s]", sNrClassList); }   // #289
    sResolved = YES;
}

// ============================================================
// SNAPSHOTS — taken once per object set, BEFORE any write touches
// it; restores always address the snapshot's own objects.
// ============================================================
static void fff_snapshotAttr(uint64_t attr, uint64_t player) {
    memset(&sAttr, 0, sizeof(sAttr));
    sAttr.obj = attr;
    sAttr.player = player;
    sAttr.valid = YES;
    float v;
    if (fff_rdF(attr + sOffRun, &v) && fff_saneF(v, 0.001f, 1000.f)) {
        sAttr.runScale = v; sAttr.runOK = YES;
    }
    if (fff_rdF(attr + sOffReload, &v) && fff_saneF(v, 0.001f, 1000.f)) {
        sAttr.reloadScale = v; sAttr.reloadOK = YES;
    }
    if (fff_rdF(attr + sOffFall293, &v) && fff_saneF(v, 0.01f, 100.f)) {
        sAttr.fallScale = v; sAttr.fallOK = YES;   // #293
    }
    if (fff_rdF(attr + sOffDmg293, &v) && isfinite(v) && v > -1.f && v < 10.f) {
        sAttr.dmgAdd = v; sAttr.dmgOK = YES;   // #294 (0 is a legit additive origin)
    }
    if (player && fff_rdF(player + sOffPlayerSpeed, &v) && fff_saneF(v, 0.05f, 40.f)) {   // #289 was 0.5f — legit slow-base Speed read invalid forever (spdOrig=-1)
        sAttr.playerSpeed = v; sAttr.speedOK = YES;
    }
    sAttr.boolsOK = fff_rdB(attr + sOffShoot, &sAttr.shootNoReload) &&
                    fff_rdB(attr + sOffConsume, &sAttr.reloadNoConsume) &&
                    fff_rdB(attr + sOffHeal, &sAttr.infiniteHealer);
    sAttr.recoilCount = sNrTargetCount;
    for (int i = 0; i < sNrTargetCount; i++) {
        sAttr.recoil[i].off = sNrTargets[i].off;
        snprintf(sAttr.recoil[i].name, sizeof(sAttr.recoil[i].name), "%s", sNrTargets[i].name);
        uint32_t raw = 0;
        if (fff_rdRaw(attr + sNrTargets[i].off, &raw)) {
            float fv;
            memcpy(&fv, &raw, 4);
            // sane as float scale OR as small int — either way the raw
            // bytes are what restore writes back.
            if ((fv == fv && isfinite(fv) && fv >= 0.f && fv <= 1000.f) || raw <= 100000u) {
                sAttr.recoil[i].raw = raw;
                sAttr.recoil[i].valid = YES;
            }
        }
    }
    fff_snapshotNrObjs(attr);   // #292 scale objects (No Recoil drive targets)
    fff_snapshotFiObj(attr);    // #293 fire-interval object
}

static void fff_snapshotRevive(uint64_t gms) {
    memset(&sRev, 0, sizeof(sRev));
    sRev.gms = gms;
    sRev.valid = YES;
    float v;
    if (fff_rdF(gms + sOffRatio, &v) && fff_saneF(v, 0.01f, 10.f)) {
        sRev.ratio = v; sRev.ratioOK = YES;
    }
    int32_t ms = 0;
    if ([[FFMemory shared] read:gms + sOffTrap to:&ms size:4] && ms > 0 && ms < 3600000) {
        sRev.trapMs = ms; sRev.trapOK = YES;
    }
    // #295 — sky band moved to its own fastFall-gated snapshot (sSky);
    // it was wrongly snapshotted here (gated fastRevive) with a positive-
    // only gate. See fff_snapshotSky below.
}

// #295 — skydiving VM-speed band: fast-fall feature, magnitude gate.
static void fff_snapshotSky(uint64_t gms) {
    sSky.gms = gms;
    float v;
    if (fff_rdF(gms + sOffSkyMin293, &v) && fff_saneMag(v, 0.01f, 300.f)) {
        sSky.min = v; sSky.minOK = YES;
    }
    if (fff_rdF(gms + sOffSkyMax293, &v) && fff_saneMag(v, 0.01f, 300.f)) {
        sSky.max = v; sSky.maxOK = YES;
    }
}
static void fff_healSky(void) {
    float v;
    if (!sSky.minOK && fff_rdF(sSky.gms + sOffSkyMin293, &v) && fff_saneMag(v, 0.01f, 300.f)) {
        sSky.min = v; sSky.minOK = YES;
    }
    if (!sSky.maxOK && fff_rdF(sSky.gms + sOffSkyMax293, &v) && fff_saneMag(v, 0.01f, 300.f)) {
        sSky.max = v; sSky.maxOK = YES;
    }
}
static int fff_applySky(void) {
    int bits = 0;
    if (sSky.minOK && fff_wrF(sSky.gms + sOffSkyMin293, sSky.min * 3.f)) bits |= 1024;
    if (sSky.maxOK && fff_wrF(sSky.gms + sOffSkyMax293, sSky.max * 3.f)) bits |= 1024;
    return bits;
}
static void fff_restoreSky(void) {
    if (sSky.minOK) fff_wrF(sSky.gms + sOffSkyMin293, sSky.min);
    if (sSky.maxOK) fff_wrF(sSky.gms + sOffSkyMax293, sSky.max);
}

// ---- per-group restores (to the SNAPSHOT objects, never the live ones)
static void fff_restoreSpeed(void) {
    if (sAttr.runOK)     fff_wrF(sAttr.obj + sOffRun, sAttr.runScale);
    if (sAttr.speedOK)   fff_wrF(sAttr.player + sOffPlayerSpeed, sAttr.playerSpeed);
}
static void fff_restoreFire(void) {
    if (sAttr.boolsOK) {
        fff_wrB(sAttr.obj + sOffShoot, sAttr.shootNoReload);
        fff_wrB(sAttr.obj + sOffConsume, sAttr.reloadNoConsume);
    }
    if (sAttr.reloadOK)  fff_wrF(sAttr.obj + sOffReload, sAttr.reloadScale);
    if (sAttr.dmgOK)     fff_wrF(sAttr.obj + sOffDmg293, sAttr.dmgAdd);   // #294
    // #293 — interval object exact-raw restore
    if (sFiObj.valid && fff_ptr(sFiObj.obj)) {
        for (int j = 0; j < sFiObj.nOff; j++)
            fff_wrRaw(sFiObj.obj + sFiObj.off[j], sFiObj.raw[j]);
    }
}
static void fff_restoreMed(void) {
    if (sAttr.boolsOK)   fff_wrB(sAttr.obj + sOffHeal, sAttr.infiniteHealer);
}
static void fff_restoreRecoil(void) {
    // #292 — restore the scale OBJECTS' value floats (exact raw bytes);
    // the Attr ref fields themselves were never touched.
    for (int i = 0; i < FF_NR_OBJS; i++) {
        FFNrObjSnap *s = &sNrObj[i];
        if (!s->valid || !fff_ptr(s->obj)) continue;
        for (int j = 0; j < s->nOff; j++)
            fff_wrRaw(s->obj + s->off[j], s->raw[j]);
    }
}
static void fff_restoreRevive(void) {
    if (!sRev.valid) return;
    if (sRev.ratioOK) fff_wrF(sRev.gms + sOffRatio, sRev.ratio);
    if (sRev.trapOK)  [[FFMemory shared] write:sRev.gms + sOffTrap from:&sRev.trapMs size:4];
}

// ---- desired values (single source of truth for apply + status log)
static float fff_wantReload(void) {
    if (!sAttr.reloadOK) return 0.f;
    float want = sAttr.reloadScale * 6.f;   // #293 was x10 (reload-state flicker = damage suspect); interval object carries the rate
    if (want > 20.f) want = 20.f;
    if (want < sAttr.reloadScale) want = sAttr.reloadScale;
    return want;
}
// #294 — FFEX fast-fire semantics: DamageAdditionScale x3 (flat 3.0 in
// FFEX when the origin isn't a sane ~1.0 scale).
static float fff_wantDmg(void) {
    if (!sAttr.dmgOK) return -1.f;
    return (sAttr.dmgAdd >= 0.5f && sAttr.dmgAdd <= 2.f) ? sAttr.dmgAdd * 3.f : 3.f;
}
static float fff_wantRatio(void) {
    if (!sRev.ratioOK) return 0.f;
    float want = sRev.ratio * 0.1f;            // #293 was x0.25 — stronger revive
    if (want < 0.02f) want = 0.02f;   // #293 was 0.05
    if (want > sRev.ratio) want = sRev.ratio;   // never slower than stock
    return want;
}
static int32_t fff_wantTrap(void) {
    if (!sRev.trapOK) return 0;
    int32_t want = sRev.trapMs / 20;   // #293 was /10            // 10x faster, floor 10 ms (never 0)
    if (want < 10) want = 10;
    if (want > sRev.trapMs) want = sRev.trapMs;
    return want;
}

// ---- per-group applies; return write-success bits for the status line
static int fff_applySpeed(float mult) {
    int bits = 0;
    if (fff_wrF(sAttr.obj + sOffRun, mult)) bits |= 1;
    if (sAttr.speedOK) {
        // #288: multiply the SNAPSHOT base — the live Player.Speed is
        // already patched by the previous tick (the old ratchet bug).
        float want = sAttr.playerSpeed * mult;
        if (want > 30.f) want = 30.f;
        if (fff_wrF(sAttr.player + sOffPlayerSpeed, want)) bits |= 2;
    }
    return bits;
}
static int fff_applyFire(void) {
    int bits = 0;
    if (fff_wrB(sAttr.obj + sOffShoot, 1))   bits |= 4;
    if (fff_wrB(sAttr.obj + sOffConsume, 1)) bits |= 8;
    // #294 — DamageAdditionScale x3 (the FFEX fast-fire field @0x15C).
    // The reload-scale write is REMOVED from this group: shots landing
    // in the reload-state flicker was the damage-bug suspect; the
    // interval object below carries the rate instead.
    if (sAttr.dmgOK && fff_wrF(sAttr.obj + sOffDmg293, fff_wantDmg())) bits |= 2048;
    // #293 — fire-interval scale object (Attr+0x270, JGANGHNCJEN): cached
    // value 0.40 = ~2.5x rate through the game's OWN buff path; the
    // damage path is untouched (reload-scale-only was the damage-bug
    // suspect: shots landing in the reload-state flicker).
    if (sFiObj.valid && fff_ptr(sFiObj.obj)) {
        float fi293 = 0.4f;
        if (fff_wrF(sFiObj.obj + sFiObj.off[0], fi293)) bits |= 512;
    }
    return bits;
}
static int fff_applyMed(void) {
    return fff_wrB(sAttr.obj + sOffHeal, 1) ? 32 : 0;
}
// #293 — fast parachute/fall: FallingSpeedUpScale x4 (snapshot-relative).
static int fff_applyFall(void) {
    // #294 — FallingSpeedUpScale x4 AND the GMS skydiving band x3: the
    // Attr scale alone showed no effect in the air; the parachute
    // state machine targets the GMS band velocities.
    int bits = 0;
    if (sAttr.fallOK) {
        float want = sAttr.fallScale * 4.f;
        if (want > 30.f) want = 30.f;
        if (fff_wrF(sAttr.obj + sOffFall293, want)) bits |= 1024;
    }
    bits |= fff_applySky();   // #295 sky band now in the fastFall group
    return bits;
}
static void fff_restoreFall(void) {
    if (sAttr.fallOK) fff_wrF(sAttr.obj + sOffFall293, sAttr.fallScale);
    fff_restoreSky();   // #295 sky band now in the fastFall group
}
static int fff_applyRecoil(void) {
    // #292 — zero the scatter-scale VALUE inside each referenced scale
    // object (see sNrObj). GetScatterRate multiplies the weapon base
    // scatter by these scales, so scale 0 = spread 0. Rewritten every
    // tick: a buff recompute (weapon swap / firing) re-accumulates the
    // cached value; the tick zero is what holds it down.
    int bits = 0;
    for (int i = 0; i < FF_NR_OBJS; i++) {
        FFNrObjSnap *s = &sNrObj[i];
        if (!s->valid || !fff_ptr(s->obj) || !s->nOff) continue;
        // #295 — zero EVERY cached-value float the accumulator holds
        // (0x18..0x28). #294 wrote only off[0]=0x18, but the live
        // multiplier the game reads can sit at any of the five, so a
        // single write left recoil alive. Restore writes all five raw
        // bytes back, so this is the exact inverse.
        for (int j = 0; j < s->nOff; j++)
            if (fff_wrRaw(s->obj + s->off[j], 0)) bits |= 256;
    }
    return bits;
}
static int fff_applyRevive(void) {
    int bits = 0;
    if (sRev.ratioOK && fff_wrF(sRev.gms + sOffRatio, fff_wantRatio())) bits |= 64;
    if (sRev.trapOK) {
        int32_t want = fff_wantTrap();
        if ([[FFMemory shared] write:sRev.gms + sOffTrap from:&want size:4]) bits |= 128;
    }
    return bits;
}

// #289 — snapshot HEAL: a field that read insane at snapshot time (match
// still loading: zeros) stays invalid forever otherwise (spdOrig=-1 on the
// device). Retry missing fields each tick — but ONLY while their group was
// never applied (after an apply the live value is ours, not the original).
static void fff_healAttr(void) {
    float v;
    if (!sAttr.runOK && !(sAppliedAttr & G_SPEED) &&
        fff_rdF(sAttr.obj + sOffRun, &v) && fff_saneF(v, 0.001f, 1000.f)) {
        sAttr.runScale = v; sAttr.runOK = YES;
    }
    if (!sAttr.reloadOK && !(sAppliedAttr & G_FIRE) &&
        fff_rdF(sAttr.obj + sOffReload, &v) && fff_saneF(v, 0.001f, 1000.f)) {
        sAttr.reloadScale = v; sAttr.reloadOK = YES;
    }
    if (!sAttr.speedOK && sAttr.player &&
        fff_rdF(sAttr.player + sOffPlayerSpeed, &v) && fff_saneF(v, 0.05f, 40.f)) {
        sAttr.playerSpeed = v; sAttr.speedOK = YES;   // never written while !speedOK — always safe
    }
    if (!sAttr.boolsOK && !(sAppliedAttr & (G_FIRE | G_MED))) {
        sAttr.boolsOK = fff_rdB(sAttr.obj + sOffShoot, &sAttr.shootNoReload) &&
                        fff_rdB(sAttr.obj + sOffConsume, &sAttr.reloadNoConsume) &&
                        fff_rdB(sAttr.obj + sOffHeal, &sAttr.infiniteHealer);
    }
}
static void fff_healRevive(void) {
    if (sAppliedRevive) return;
    float v;
    if (!sRev.ratioOK && fff_rdF(sRev.gms + sOffRatio, &v) && fff_saneF(v, 0.01f, 10.f)) {
        sRev.ratio = v; sRev.ratioOK = YES;
    }
    if (!sRev.trapOK) {
        int32_t ms = 0;
        if ([[FFMemory shared] read:sRev.gms + sOffTrap to:&ms size:4] && ms > 0 && ms < 3600000) {
            sRev.trapMs = ms; sRev.trapOK = YES;
        }
    }
}

void FFFeaturesReset(void) {
    // Match ended: the snapshotted objects are dying with the match,
    // so restore is pointless (and unsafe). Drop and re-snapshot the
    // next match's objects. The resolved field-offset cache is
    // class-level and survives.
    memset(&sAttr, 0, sizeof(sAttr));
    memset(&sRev, 0, sizeof(sRev));
    memset(&sSky, 0, sizeof(sSky));   // #295
    sAppliedAttr = 0;
    sAppliedRevive = NO;
    sLastTick = 0;
    snprintf(sStatus, sizeof(sStatus), "feat294: reset (match change)");
}

void FFFeaturesRestoreAll(void) {
    if (sAttr.valid) fff_restoreSpeed(), fff_restoreFire(),
                    fff_restoreMed(), fff_restoreRecoil();
    if (sRev.valid) fff_restoreRevive();
    fff_restoreSky();   // #295
    sAppliedAttr = 0;
    sAppliedRevive = NO;
    sAttr.valid = NO;
    sRev.valid = NO;
}

void FFFeaturesTick(uint64_t localPlayer, uint64_t matchGame,
                    const FFFeaturesCfg *cfg) {
    if (!cfg) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastTick < 0.10) return;    // 10 Hz: config values, not per-frame state
    sLastTick = now;

    fff_resolveFields();

    uint64_t attr = 0;
    if (localPlayer)
        [[FFMemory shared] read:localPlayer + OFF_PLAYER_ATTR to:&attr size:8];
    if (!fff_ptr(attr)) attr = 0;
    uint64_t gms = fff_modeSetting(matchGame);

    BOOL wantAttr = cfg->speedX2 || cfg->fastFire || cfg->fastMedkit || cfg->noRecoil;

    // ---- object change: restore the OLD objects from their own
    // snapshots first (never write old values into new objects), then
    // drop the snapshot so the new objects get snapshotted fresh.
    if (sAttr.valid && (!attr || attr != sAttr.obj || localPlayer != sAttr.player)) {
        fff_restoreSpeed(); fff_restoreFire(); fff_restoreMed(); fff_restoreRecoil(); fff_restoreFall();   // #293
        memset(&sAttr, 0, sizeof(sAttr));
        sAppliedAttr = 0;
    }
    if (sRev.valid && (!gms || gms != sRev.gms)) {
        fff_restoreRevive();
        memset(&sRev, 0, sizeof(sRev));
        sAppliedRevive = NO;
    }
    if ((sSky.minOK || sSky.maxOK) && (!gms || gms != sSky.gms)) {   // #295
        fff_restoreSky();
        memset(&sSky, 0, sizeof(sSky));
    }

    if (wantAttr && attr && !sAttr.valid) fff_snapshotAttr(attr, localPlayer);
    if (cfg->fastRevive && gms && !sRev.valid) fff_snapshotRevive(gms);
    if (cfg->fastFall && gms && !(sSky.minOK && sSky.maxOK)) fff_snapshotSky(gms);   // #295
    if (sAttr.valid) fff_healAttr();                    // #289
    if (cfg->fastRevive && sRev.valid) fff_healRevive();
    if (cfg->fastFall && (sSky.minOK || sSky.maxOK)) fff_healSky();                   // #295

    // ---- per-group off-transitions restore immediately (one toggle
    // off must not leave its patch alive behind another feature).
    if ((sAppliedAttr & G_SPEED) && !cfg->speedX2) { fff_restoreSpeed();  sAppliedAttr &= ~G_SPEED; }
    if ((sAppliedAttr & G_FIRE) && !cfg->fastFire)  { fff_restoreFire();   sAppliedAttr &= ~G_FIRE; }
    if ((sAppliedAttr & G_MED) && !cfg->fastMedkit) { fff_restoreMed();    sAppliedAttr &= ~G_MED; }
    if ((sAppliedAttr & G_NR) && !cfg->noRecoil)    { fff_restoreRecoil(); sAppliedAttr &= ~G_NR; }
    if ((sAppliedAttr & G_FALL) && !cfg->fastFall)  { fff_restoreFall();   sAppliedAttr &= ~G_FALL; }   // #293
    if (sAppliedRevive && !cfg->fastRevive)         { fff_restoreRevive(); sAppliedRevive = NO; }

    // ---- applies
    float mult = cfg->speedMult;
    if (!(mult >= 1.0f && mult <= 4.0f)) mult = 2.0f;
    int bits = 0;
    if (cfg->speedX2 && sAttr.valid)    { bits |= fff_applySpeed(mult); sAppliedAttr |= G_SPEED; }
    if (cfg->fastFire && sAttr.valid)   { bits |= fff_applyFire();      sAppliedAttr |= G_FIRE; }
    if (cfg->fastMedkit && sAttr.valid) { bits |= fff_applyMed();       sAppliedAttr |= G_MED; }
    if (cfg->noRecoil && sAttr.valid && !sNrObj[0].valid) fff_snapshotNrObjs(attr);
    if (cfg->fastFire && sAttr.valid && !sFiObj.valid) fff_snapshotFiObj(attr);   // #293   // #292 snapshot may predate the buff object existing
    if (cfg->noRecoil && sAttr.valid)   { bits |= fff_applyRecoil();    sAppliedAttr |= G_NR; }
    if (cfg->fastFall && sAttr.valid)   { bits |= fff_applyFall();      sAppliedAttr |= G_FALL; }   // #293
    if (cfg->fastRevive && sRev.valid)  { bits |= fff_applyRevive();    sAppliedRevive = YES; }

    // ---- status (orig->want proves the semantics on the device log)
    const char *nrName = (bits & 256) ? "ON" : "NONE";   // #292 was targets[0] name — NONE forever (pointer fields)
    snprintf(sStatus, sizeof(sStatus),
             "feat294 spd=%d fire=%d med=%d rev=%d nr=%d bits=0x%X "
             "attr=0x%llX gms=0x%llX | runOrig=%.2f relOrig=%.2f "
             "spdOrig=%.1f ratioOrig=%.2f->%.2f trapOrig=%d->%d recoil=%s %s fi=%.2f->%.2f fall=%d/%.2f dmg=%.2f->%.2f sky=%.1f | cfg=nr%d ff%d fd%d fr%d fm%d",
             cfg->speedX2 && sAttr.valid ? 1 : 0,
             cfg->fastFire && sAttr.valid ? 1 : 0,
             cfg->fastMedkit && sAttr.valid ? 1 : 0,
             cfg->fastRevive && sRev.valid ? 1 : 0,
             cfg->noRecoil && sAttr.valid ? 1 : 0,
             bits,
             (unsigned long long)attr, (unsigned long long)gms,
             sAttr.runOK ? sAttr.runScale : -1.f,
             sAttr.reloadOK ? sAttr.reloadScale : -1.f,
             sAttr.speedOK ? sAttr.playerSpeed : -1.f,
             sRev.ratioOK ? sRev.ratio : -1.f, fff_wantRatio(),
             sRev.trapOK ? sRev.trapMs : -1, fff_wantTrap(),
             nrName, sNrObjDiag,
             (double)sFiOrig293, (double)((cfg->fastFire && sFiObj.valid) ? 0.4 : -1),
             cfg->fastFall && sAttr.valid ? 1 : 0,
             (double)(sAttr.fallOK ? sAttr.fallScale : -1),
             (double)(sAttr.dmgOK ? sAttr.dmgAdd : -1),
             (double)(cfg->fastFire && sAttr.dmgOK ? fff_wantDmg() : -1),
             (double)(sSky.maxOK ? sSky.max : -1),
             cfg->noRecoil ? 1 : 0, cfg->fastFire ? 1 : 0,
             cfg->fastFall ? 1 : 0, cfg->fastRevive ? 1 : 0,
             cfg->fastMedkit ? 1 : 0);
}

NSString *FFFeaturesStatus(void) {
    return [NSString stringWithUTF8String:sStatus];
}

NSString *FFFeaturesRecoilProbe(void) {
    return [NSString stringWithUTF8String:sDiag];
}
