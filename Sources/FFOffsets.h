#pragma once
#include <stdint.h>

// ============================================================
// GAME OFFSETS — Free Fire v1.132.1 iOS
// Source: dump.cs (Il2CppDumper, metadata v31) + mkiw1464-debug/hshshhzhzhzbz
// Regenerate: python3 auto_offset.py dump.cs -o Sources/FFOffsets.h
// ============================================================

// --- Fixed IL2CPP offsets (không đổi) ---
#define OFF_STRING_LENGTH               0x10
#define OFF_STRING_CHARS                0x14
#define OFF_LIST_ITEMS                  0x10
#define OFF_LIST_COUNT                  0x18
#define OFF_ARRAY_DATA                  0x20
#define OFF_KLASS_STATIC_FIELDS         0xB8
#define OFF_OBJECT_KLASS                0x0
#define OFF_FIELDS_START                0x10

// --- Match / Game State ---
#define OFF_CURRENT_MATCH               0x90    // MatchGame.m_Match (JMAGGLCNGIG*)
#define OFF_ENTITY_DICT                 0xC0    // MatchGame.m_ReplicationEntitis (Dictionary*)
#define OFF_LOCAL_PLAYER                0x00    // TODO: verify
#define OFF_MATCHGAME_CURRENT           0x8     // static MatchGame CurrentMatchGame

// --- Player class fields (dump.cs v1.132.1) ---
#define OFF_PLAYER_NAME                 0x498   // Player.OriginalNickName (String*)
#define OFF_PLAYER_TEAM                 0x434   // Player.TeamModeID (uint)
#define OFF_PLAYER_SPEED                0x560   // Player.Speed (float)
#define OFF_PLAYER_IS_BOT               0x4A0   // Player.IsClientBot (bool)
#define OFF_PLAYER_IS_KNOCKED           0x1258  // AttackableEntity.IsKnockedDownBleed (bool)
#define OFF_PLAYER_ATTR                 0x768   // Player.IODLOCEJIOK (PlayerAttributes*)

// --- Bone nodes (ITransformNode*) — NOT floats! ptr → TransformNode.transform@0x10 ---
#define OFF_BONE_HEAD                   0x6D0   // Player.EJJBPONNECG (head ITransformNode*)
#define OFF_BONE_CHEST                  0x6D8   // Player.GPIBDOCMHBE (chest)
#define OFF_BONE_BODY                   0x6E0   // Player.EMNIJJCEKDD (body)
#define OFF_BONE_NECK                   0x6E8   // Player.GMJLIMFHMAE (neck)
#define OFF_NODE_TRANSFORM              0x10    // TransformNode.transform (managed Transform*)

// --- HP: Player.IODLOCEJIOK → PlayerAttributes* (dump-verified 473872) ---
#define OFF_HP_CURRENT                  0xE4    // PlayerAttributes.hp (int)
#define OFF_HP_MAX                      0xE8    // PlayerAttributes.maxHp (uint)
#define OFF_REP_HP                      0x00    // legacy in-process path only

// --- HP REAL source (disassembled UnityFramework Player.get_CurHP @0x56ac0c0):
//     pool = ReplicationEntity.m_PRIDataPool @+0x70 → ReplicationDataPool.m_Datas
//     @+0x10 (array, data @+0x20) → var[13] cur / var[14] max (dispatch imm 0xd).
//     ReplicationData: GroupID@0x10 (4=INT32 5=UINT32 7=FLOAT32), Value@0x18. ---
#define OFF_PRI_POOL                    0x70
#define OFF_PRI_ITEMS                   0x10
#define OFF_REPL_DATA_GROUP             0x10
#define OFF_REPL_DATA_VALUE             0x18
#define PRI_VAR_HP                      13
#define PRI_VAR_MAXHP                   14

// --- IsDead ---
#define OFF_IS_DEAD                     0x00    // TODO: verify

// --- Transform chain (engine fields STRIPPED from metadata — native via m_CachedPtr) ---
#define OFF_MANAGED_CACHED_PTR          0x10    // UnityEngine.Object.m_CachedPtr → native Transform
// Native world-position offset = AUTO-CALIBRATED at runtime (probe candidates,
// persisted in NSUserDefaults "napo.posOff"); see FFGameReader calibrate.

// --- Camera (dump-verified) ---
#define OFF_CAMERA_TRANSFORM            0x3E8   // Player.MainCameraTransform (local check)
#define OFF_MATCH_CAMERA_MANAGER        0xD8    // MatchGame.m_CameraControllerManager
#define OFF_CAMMGR_CAMERA               0x20    // CameraControllerManager.EKIPKGNKILM (Camera*)
#define OFF_CAMMGR_CONTROLLERS          0x40    // CameraControllerManager.IGFPKLMPHKE (CameraControllerBase[])
#define OFF_CCB_CAMERA_TRANSFORM        0x40    // CameraControllerBase.FFNHBHMNOAP (Transform*)
#define OFF_VIEW_MATRIX                 0x00    // computed, not read

// --- Entity base (dump-verified) ---
#define OFF_ENTITY_INFO                 0x30    // Entity.m_EntityInfo (EntityInfo struct inline)
#define OFF_ENTITY_TRANSFORM            0x58    // Entity.m_CachedTransform (managed Transform*)
#define OFF_ENTITY_UNIQUE_ID            0x60    // Entity.m_UniqueID
#define OFF_ENTITY_RECYCLE              0x28    // Entity.m_Recycle (bool) — skip recycled

// Legacy (in-process path only — external path uses calibrated native chain)
#define OFF_GO_TRANSFORM                0x10    // legacy: node + 0x10 → Transform*
#define OFF_TRANSFORM_POS               0x58    // legacy: Entity.m_CachedTransform

// --- Aim (dump-verified Player fields) ---
#define OFF_PLAYER_AIM_QUAT             0x1A8C  // Player.m_CurrentAimRotation (Quaternion)
#define OFF_PLAYER_ROTATE_DIR           0x20A4  // Player.m_CurrentRotateDirection (Vector3)
#define OFF_PLAYER_SETAIM_COUNT         0x810   // Player.CallSetAimRotationCount (uint)

// --- ESP Constants ---
#define ESP_MAX_DISTANCE                300.0f

// --- Match Status ---
#define OFF_MATCH_STATUS                0x00    // TODO: verify

// --- RepData Max HP ---
#define OFF_REP_MAX_HP                  OFF_HP_MAX

// --- GameAssembly pattern ---
#define GAME_ASSEMBLY_SIG               "\xF0\x1B\x00\x00"

// --- Version ---
#define FF_VERSION                      "1.132.1"
#define METADATA_VERSION                31
