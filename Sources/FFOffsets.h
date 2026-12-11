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

// --- Bone nodes (ITransformNode*) ---
#define OFF_BONE_HEAD                   0x6D0   // Player.EJJBPONNECG (head)
#define OFF_BONE_CHEST                  0x6D8   // Player.GPIBDOCMHBE (chest)
#define OFF_BONE_BODY                   0x6E0   // Player.EMNIJJCEKDD (body)
#define OFF_BONE_NECK                   0x6E8   // Player.GMJLIMFHMAE (neck)

// --- HP / RepData ---
#define OFF_REP_HP                      0x00    // TODO: verify
#define OFF_HP_CURRENT                  0xE4    // RepData.m_CurHp (uint)
#define OFF_HP_MAX                      0xE8    // RepData.m_CurMaxHp (uint)

// --- IsDead ---
#define OFF_IS_DEAD                     0x00    // TODO: verify

// --- RepData / Transform ---
#define OFF_PLAYER_REPDATA               0x4C0   // Player.RepData (ReplicationEntity*)
#define OFF_GO_TRANSFORM                0x10    // GameObject.transform (Transform*)
#define OFF_TRANSFORM_POS               0x58    // Transform.m_LocalPosition (Vector3)

// --- Camera / View ---
#define OFF_CAMERA_TRANSFORM            0x3E8   // Player.MainCameraTransform
#define OFF_VIEW_MATRIX                 0x00    // TODO: verify

// --- Entity base ---
#define OFF_ENTITY_INFO                 0x30    // Entity.m_EntityInfo
#define OFF_ENTITY_TRANSFORM            0x58    // Entity.m_CachedTransform
#define OFF_ENTITY_UNIQUE_ID            0x60    // Entity.m_UniqueID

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
