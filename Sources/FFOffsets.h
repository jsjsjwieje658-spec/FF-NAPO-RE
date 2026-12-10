#pragma once
#include <stdint.h>

// ============================================================
// GAME OFFSETS — Free Fire v1.132.1 iOS
// Source: dump.cs (Il2CppDumper) + mkiw1464-debug/hshshhzhzhzbz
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
#define OFF_CURRENT_MATCH               0x50    // MatchGame.m_Match
#define OFF_ENTITY_DICT                 0x00    // MatchGame.m_ReplicationEntitis (TODO: verify)
#define OFF_LOCAL_PLAYER                0x00    // EMKJHAJNPDH.PDBGEOANOEP (TODO: verify)

// --- Player class fields (dump.cs v1.132.1) ---
#define OFF_PLAYER_NAME                 0x498   // Player.OriginalNickName (String*)
#define OFF_PLAYER_TEAM                 0x434   // Player.TeamModeID (uint)
#define OFF_PLAYER_SPEED                0x560   // Player.Speed (float)
#define OFF_PLAYER_IS_BOT               0x4A0   // Player.IsClientBot (bool)
#define OFF_PLAYER_IS_KNOCKED           0x1258  // AttackableEntity.IsKnockedDownBleed (bool)
#define OFF_PLAYER_ATTR                 0x768   // Player.IODLOCEJIOK (PlayerAttributes*)

// --- Bone nodes (ITransformNode*) ---
#define OFF_BONE_HEAD                   0x6D0   // Player.EPDCPFACIPG (head)
#define OFF_BONE_CHEST                  0x6D8   // Player.GBKFHDFCPMD
#define OFF_BONE_BODY                   0x6E0   // Player.COBFGNOIPMF
#define OFF_BONE_NECK                   0x6E8   // Player.FFFPCADFFGA

// --- HP / RepData ---
#define OFF_REP_HP                      0x00    // ReplicationEntity.m_PRIDataPool (TODO: verify)
#define OFF_HP_CURRENT                  0xE4    // RepData.m_CurHp (uint)
#define OFF_HP_MAX                      0xE8    // RepData.m_CurMaxHp (uint)

// --- IsDead ---
#define OFF_IS_DEAD                     0x00    // AttackableEntity.PIKCADEGMOH (TODO: verify)

// --- Camera / View ---
#define OFF_CAMERA_TRANSFORM            0x00    // TODO: verify
#define OFF_VIEW_MATRIX                 0x00    // TODO: verify

// --- Unity internals ---
#define OFF_GO_TRANSFORM                0x10    // GameObject.m_Transform
#define OFF_TRANSFORM_POS               0x58    // Transform.m_LocalPosition (Vector3)
#define OFF_TRANSFORM_ROT               0x64    // Transform.m_LocalRotation (Quaternion)

// ============================================================
// BONE INDICES (cho aimbot)
// ============================================================
#define BONE_HEAD                       0
#define BONE_CHEST                      1
#define BONE_PELVIS                     2

// ============================================================
// ESP SETTINGS
// ============================================================
#define ESP_MAX_DISTANCE                300.0f

// ============================================================
// NOTE: Offsets marked TODO cần verify bằng auto_offset.py
// hoặc tìm thủ công trong dump.cs mới nhất.
// Chạy: python3 auto_offset.py dump.cs -o Sources/FFOffsets.h
// ============================================================

// Missing offsets (added for compilation)
#ifndef OFF_PLAYER_REPDATA
#define OFF_PLAYER_REPDATA              0x4C0   // Player.RepData (ReplicationEntity*)
#endif
#ifndef OFF_REP_MAX_HP
#define OFF_REP_MAX_HP                  OFF_HP_MAX
#endif
#ifndef OFF_CAMERA_MATRIX
#define OFF_CAMERA_MATRIX               0x00    // TODO: verify
#endif
#ifndef OFF_LOCAL_POS
#define OFF_LOCAL_POS                   0x00    // TODO: verify
#endif
#ifndef OFF_MATCH_STATUS
#define OFF_MATCH_STATUS                0x00    // TODO: verify
#endif
