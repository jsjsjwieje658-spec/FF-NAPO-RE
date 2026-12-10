#!/usr/bin/env python3
"""
auto_offset.py — Tự tìm offsets từ dump.cs (Il2CppDumper output)
Khi FF update: chỉ cần dump.cs mới → chạy script → GameOffsets.h tự cập nhật.

Usage:
    python3 auto_offset.py dump.cs
    python3 auto_offset.py dump.cs -o Sources/FFOffsets.h
    python3 auto_offset.py dump.cs --json offsets.json
"""

import re
import sys
import json
import argparse
from pathlib import Path
from dataclasses import dataclass, field, asdict
from typing import Optional

# ============================================================
# TARGET FIELDS — tìm trong dump.cs theo pattern
# ============================================================
# Mỗi entry: (tên_offset, class_pattern, field_pattern, type_hint)
# class_pattern: regex match tên class
# field_pattern: regex match tên field

TARGETS = [
    # --- Match / Game State ---
    ("OFF_CURRENT_MATCH",      r"MatchGame",          r"m_Match",                    r"\w+\s*\*"),
    ("OFF_ENTITY_DICT",        r"MatchGame",          r"m_ReplicationEntitis",       r"\w+\s*\*"),
    ("OFF_MATCH_STATUS",       r"EMKJHAJNPDH|MatchStatus", r"MAOHIOEAMEA|MatchStatus", r"\w+"),
    ("OFF_LOCAL_PLAYER",       r"EMKJHAJNPDH|LocalPlayer", r"PDBGEOANOEP|LocalPlayer", r"\w+\s*\*"),
    
    # --- Player class fields ---
    ("OFF_PLAYER_NAME",        r"Player\b",           r"OriginalNickName",           r"String"),
    ("OFF_PLAYER_TEAM",        r"Player\b",           r"TeamModeID",                 r"uint"),
    ("OFF_PLAYER_SPEED",       r"Player\b",           r"Speed",                      r"float"),
    ("OFF_PLAYER_IS_BOT",      r"Player\b",           r"IsClientBot",                r"bool"),
    ("OFF_PLAYER_IS_KNOCKED",  r"AttackableEntity|Player", r"IsKnockedDownBleed|PIKCADEGMOH", r"bool"),
    ("OFF_PLAYER_ATTR",        r"Player\b",           r"IODLOCEJIOK|PlayerAttributes", r"\w+\s*\*"),
    
    # --- Bone nodes ---
    ("OFF_BONE_HEAD",          r"Player\b",           r"EPDCPFACIPG|Head",           r"\w+\s*\*"),
    ("OFF_BONE_CHEST",         r"Player\b",           r"GBKFHDFCPMD|Chest",          r"\w+\s*\*"),
    ("OFF_BONE_BODY",          r"Player\b",           r"COBFGNOIPMF|Body",           r"\w+\s*\*"),
    ("OFF_BONE_NECK",          r"Player\b",           r"FFFPCADFFGA|Neck",           r"\w+\s*\*"),
    
    # --- HP / RepData ---
    ("OFF_REP_HP",             r"ReplicationEntity|RepData", r"m_PRIDataPool|m_CurHp", r"\w+"),
    ("OFF_HP_CURRENT",         r"\w+",                r"m_CurHp",                    r"uint"),
    ("OFF_HP_MAX",             r"\w+",                r"m_CurMaxHp",                 r"uint"),
    
    # --- IsDead ---
    ("OFF_IS_DEAD",            r"AttackableEntity",   r"PIKCADEGMOH|IsDead",         r"bool"),
    
    # --- Camera / View ---
    ("OFF_CAMERA_TRANSFORM",   r"Camera|FollowCamera", r"MainCameraTransform|transform", r"\w+\s*\*"),
    ("OFF_VIEW_MATRIX",        r"Camera|FollowCamera", r"ViewMatrix|AimRotation",     r"\w+"),
    
    # --- Unity internals ---
    ("OFF_GO_TRANSFORM",       r"GameObject",         r"m_Transform|transform",      r"\w+\s*\*"),
    ("OFF_TRANSFORM_POS",      r"Transform",          r"m_LocalPosition|localPosition", r"Vector3"),
    ("OFF_TRANSFORM_ROT",      r"Transform",          r"m_LocalRotation|localRotation", r"Quaternion"),
    
    # --- String internal (IL2CPP String) ---
    ("OFF_STRING_LENGTH",      r"",                   r"",                           r""),  # fixed: 0x10
    ("OFF_STRING_CHARS",       r"",                   r"",                           r""),  # fixed: 0x14
]

# Fixed IL2CPP offsets (không đổi)
FIXED_OFFSETS = {
    "OFF_STRING_LENGTH": 0x10,
    "OFF_STRING_CHARS": 0x14,
    "OFF_LIST_ITEMS": 0x10,      # List<T>._items
    "OFF_LIST_COUNT": 0x18,      # List<T>._size
    "OFF_ARRAY_LENGTH": 0x18,    # Array.Length (approx)
    "OFF_ARRAY_DATA": 0x20,      # Array data start
    "OFF_KLASS_STATIC_FIELDS": 0xB8,  # Il2CppClass.static_fields
    "OFF_OBJECT_KLASS": 0x0,     # Il2CppObject.klass
    "OFF_OBJECT_MONITOR": 0x8,   # Il2CppObject.monitor
    "OFF_FIELDS_START": 0x10,    # Fields start after header
}


@dataclass
class Offset:
    name: str
    value: int
    class_name: str = ""
    field_name: str = ""
    found: bool = False
    line: int = 0


def parse_dump_cs(dump_path: str) -> dict:
    """Parse dump.cs, extract class → field → offset mappings."""
    print(f"[*] Reading: {dump_path}")
    
    classes = {}  # {class_name: {field_name: (offset, line)}}
    current_class = None
    class_re = re.compile(r'(?:public|private|protected|internal)?\s*(?:abstract\s+|sealed\s+)?(?:partial\s+)?class\s+(\w+)')
    # Match field lines: type name; // 0xOFFSET
    field_re = re.compile(r'(?:public|private|protected|internal)?\s*(?:static\s+|readonly\s+|const\s+)*([\w<>\[\],.]+)\s+(\w+)\s*(?:=\s*[^;]+)?;\s*//\s*(0x[0-9A-Fa-f]+|\d+)')
    
    line_num = 0
    with open(dump_path, 'r', encoding='utf-8', errors='replace') as f:
        for line in f:
            line_num += 1
            line = line.strip()
            
            # Detect class
            cm = class_re.search(line)
            if cm and '{' in line or (cm and line.endswith('{')):
                current_class = cm.group(1)
                if current_class not in classes:
                    classes[current_class] = {}
                continue
            
            # Detect field with offset
            if current_class:
                fm = field_re.search(line)
                if fm:
                    ftype = fm.group(1)
                    fname = fm.group(2)
                    foffset = fm.group(3)
                    try:
                        off_val = int(foffset, 16) if foffset.startswith('0x') else int(foffset)
                        classes[current_class][fname] = (off_val, line_num, ftype)
                    except ValueError:
                        pass
    
    print(f"[+] Parsed {len(classes)} classes")
    return classes


def find_offsets(classes: dict) -> list[Offset]:
    """Find target offsets in parsed classes."""
    results = []
    
    for off_name, class_pat, field_pat, type_hint in TARGETS:
        if not field_pat:  # skip fixed offsets
            continue
        
        offset = Offset(name=off_name, value=0)
        class_regex = re.compile(class_pat) if class_pat else None
        field_regex = re.compile(field_pat) if field_pat else None
        
        for cls_name, fields in classes.items():
            # Check class name match
            if class_regex and not class_regex.search(cls_name):
                continue
            
            for fname, (fval, fline, ftype) in fields.items():
                # Check field name match
                if field_regex and not field_regex.search(fname):
                    continue
                
                # Type hint check (soft)
                if type_hint and type_hint != r"\w+" and type_hint != r"\w+\s*\*":
                    if type_hint.lower() not in ftype.lower() and ftype.lower() not in type_hint.lower():
                        # Soft match — still accept but note it
                        pass
                
                offset.value = fval
                offset.class_name = cls_name
                offset.field_name = fname
                offset.found = True
                offset.line = fline
                break
            
            if offset.found:
                break
        
        results.append(offset)
    
    return results


def generate_header(offsets: list[Offset], output_path: str, version: str = "unknown"):
    """Generate GameOffsets.h from found offsets."""
    lines = []
    lines.append("#pragma once")
    lines.append("#include <stdint.h>")
    lines.append("")
    lines.append("// ============================================================")
    lines.append(f"// AUTO-GENERATED by auto_offset.py — FF v{version}")
    lines.append(f"// Generated from dump.cs")
    lines.append("// ============================================================")
    lines.append("")
    
    # Fixed offsets
    lines.append("// --- Fixed IL2CPP offsets (không đổi) ---")
    for name, val in sorted(FIXED_OFFSETS.items()):
        lines.append(f"#define {name:<30} 0x{val:X}")
    lines.append("")
    
    # Found offsets
    lines.append("// --- Game field offsets (từ dump.cs) ---")
    found_count = 0
    for off in offsets:
        if off.found:
            lines.append(f"#define {off.name:<30} 0x{off.value:X}   // {off.class_name}.{off.field_name}")
            found_count += 1
        else:
            lines.append(f"#define {off.name:<30} 0x0       // TODO: NOT FOUND in dump.cs")
    
    lines.append("")
    lines.append(f"// Found: {found_count}/{len(offsets)} offsets")
    lines.append("")
    
    # Summary comment
    lines.append("/*")
    lines.append("  OFFSETS SUMMARY:")
    for off in offsets:
        status = f"0x{off.value:X}" if off.found else "NOT FOUND"
        lines.append(f"    {off.name:<30} {status:<12} {off.class_name}.{off.field_name}")
    lines.append("*/")
    
    header = "\n".join(lines)
    
    Path(output_path).parent.mkdir(parents=True, exist_ok=True)
    with open(output_path, 'w') as f:
        f.write(header)
    
    print(f"[+] Generated: {output_path}")
    print(f"[+] Found {found_count}/{len(offsets)} offsets")
    
    return found_count


def generate_json(offsets: list[Offset], output_path: str, version: str = "unknown"):
    """Generate JSON config for runtime loading."""
    data = {
        "version": version,
        "fixed": FIXED_OFFSETS,
        "offsets": {}
    }
    for off in offsets:
        data["offsets"][off.name] = {
            "value": off.value,
            "found": off.found,
            "class": off.class_name,
            "field": off.field_name,
        }
    
    with open(output_path, 'w') as f:
        json.dump(data, f, indent=2)
    print(f"[+] Generated JSON: {output_path}")


def main():
    parser = argparse.ArgumentParser(description="Auto-find FF offsets from dump.cs")
    parser.add_argument("dump", help="Path to dump.cs")
    parser.add_argument("-o", "--output", default="Sources/FFOffsets.h", help="Output header file")
    parser.add_argument("--json", help="Also output JSON config")
    parser.add_argument("--version", default="unknown", help="FF version string")
    args = parser.parse_args()
    
    if not Path(args.dump).exists():
        print(f"[!] File not found: {args.dump}")
        sys.exit(1)
    
    # Parse
    classes = parse_dump_cs(args.dump)
    
    # Find offsets
    offsets = find_offsets(classes)
    
    # Generate output
    found = generate_header(offsets, args.output, args.version)
    
    if args.json:
        generate_json(offsets, args.json, args.version)
    
    # Report missing
    missing = [o for o in offsets if not o.found]
    if missing:
        print(f"\n[!] Missing {len(missing)} offsets:")
        for o in missing:
            print(f"    - {o.name} (class: {o.class_name or '?'}, field: {o.field_name or '?'})")
    
    # Exit code: 0 if all found, 1 if any missing
    sys.exit(0)  # Always succeed; missing offsets are warnings


if __name__ == "__main__":
    main()
