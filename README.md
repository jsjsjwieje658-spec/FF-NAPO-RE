# FF-NAPO-RE

Free Fire ESP/Aimbot — **dylib injection** approach (giống mkiw1464-debug/hshshhzhzhzbz).

## Cơ chế

```
1. BUILD DYLIB → NAPOESP.dylib (arm64, iOS)
2. INJECT vào Free Fire IPA → load command @executable_path/NAPOESP.dylib
3. SIGN với ldid
4. IPA modded → cài qua TrollStore/Esign/Sideloadly
5. Khi FF chạy → dylib tự load → IL2CPP resolve → scan RAM → ESP/Aimbot
```

**KHÔNG phải tweak deb** — dylib được tiêm thẳng vào game IPA.

## Cấu trúc

```
├── auto_offset.py          # Tự tìm offsets từ dump.cs
├── Makefile                # Build dylib (Theos)
├── Sources/
│   ├── FFOffsets.h         # Offsets
│   ├── FFCore.h/.mm        # IL2CPP runtime API
│   ├── FFMemory.h/.mm      # Memory R/W (in-process scan)
│   ├── FFGame.h/.mm        # Game state
│   ├── FFGameReader.h/.mm  # Entity list reader
│   ├── FFCheat.h/.mm       # Main engine
│   ├── FFAim.h/.mm         # Aimbot math
│   ├── FFOverlay.h/.mm     # ESP overlay
│   ├── FFTouch.h/.mm       # Touch injection
│   ├── FFMenu.h/.mm        # Menu
│   ├── FFConfig.h/.mm      # Settings
│   ├── FFAntiDetect.h/.mm  # Anti-detect
│   └── FFEntry.m           # Constructor entry
├── Scripts/
│   └── inject_ff.sh        # Script tiêm dylib vào FF IPA
└── .github/workflows/
    └── build.yml           # CI: build dylib + inject
```

## Build

```bash
# Build dylib
make package

# Hoặc dùng GitHub Actions → download artifact
```

## Inject vào FF IPA

```bash
# Tự động (script)
./Scripts/inject_ff.sh freefire.ipa NAPOESP.dylib output.ipa

# Hoặc thủ công
unzip freefire.ipa -d ff/
cp NAPOESP.dylib ff/Payload/*.app/
insert_dylib --inplace "@executable_path/NAPOESP.dylib" "ff/Payload/*.app/FreeFire"
ldid -S "ff/Payload/*.app/FreeFire"
cd ff && zip -r ../output.ipa Payload
```

## Offsets

```bash
python3 auto_offset.py dump.cs -o Sources/FFOffsets.h --version 1.133.0
```

## Credits

- mkiw1464-debug/hshshhzhzhzbz — dylib injection architecture
- NAPO-ESP-FF — original RE target
- trickhook/il2cppdumper — FF dump tool
