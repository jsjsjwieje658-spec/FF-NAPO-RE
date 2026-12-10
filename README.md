# FF-NAPO-RE

Free Fire ESP/Aimbot — source reconstruction từ NAPO-ESP-FF binary + IL2CPP runtime approach.

## Cấu trúc

```
├── auto_offset.py          # Tự tìm offsets từ dump.cs (FF update → chạy lại)
├── Makefile                # Theos build
├── control                 # Package metadata
├── Sources/
│   ├── FFOffsets.h         # Offsets (auto-generated hoặc manual)
│   ├── FFCore.h/mm         # IL2CPP runtime API (dlsym) + in-process memory read
│   ├── FFGame.h/mm         # Game state reader (players, bones, HP)
│   ├── FFCheat.h/mm        # Main engine (tick loops, aim logic)
│   ├── FFOverlay.h/mm      # ESP overlay (UIWindow + drawRect)
│   ├── FFTouch.h/mm        # Touch injection (IOHIDEvent)
│   └── FFEntry.m           # Constructor entry point
├── Scripts/
│   └── update_offsets.sh   # Chạy auto_offset.py
└── .github/workflows/
    └── build.yml           # CI/CD (macOS + Theos)
```

## Cơ chế hoạt động

```
1. DYLIB INJECT → FFEntry constructor chạy khi game load
2. IL2CPP INIT → dlsym resolve il2cpp_class_from_name, il2cpp_field_static_get_value...
3. RESOLVE → tìm MatchGame, Player, LocalPlayer classes → static fields → instances
4. TICK (60fps) → đọc entity dict → mỗi player: name, HP, team, bones → worldToScreen
5. ESP → UIWindow overlay → drawRect: box, health bar, name, distance, snapline
6. AIM → find closest to crosshair within FOV → smooth → IOHIDEvent inject touch
7. ANTI-TAMPER → monitor parent PID → nếu chết → exit
```

## Auto-offset script

Khi FF update, chỉ cần dump.cs mới:

```bash
# 1. Dump bằng Il2CppDumper (trickhook fork cho FF packed binary)
Il2CppDumper UnityFramework global-metadata.dat output/

# 2. Chạy script tự tìm offsets
python3 auto_offset.py output/dump.cs -o Sources/FFOffsets.h --version 1.133.0

# 3. Build lại
make package
```

Script tự tìm:
- MatchGame.m_Match (current match instance)
- Player fields (name, team, HP, bones, flags)
- RepData HP fields
- Camera / view matrix
- IL2CPP fixed offsets

## Offsets hiện tại (v1.132.1)

Xem `Sources/FFOffsets.h` — field offsets từ dump.cs, pointer chains cần verify.

## Build

```bash
# Cần Theos: https://theos.dev
export THEOS=~/theos
make package FINALPACKAGE=1
```

## Credits

- NAPO-ESP-FF binary — original target for RE
- mkiw1464-debug/hshshhzhzhzbz — FFEX offsets source
- trickhook/trickhook-il2cppdumper — FF packed binary dumper
- Null72X/NULL-OFFSETS-DUMPER-FF — offset extraction reference
