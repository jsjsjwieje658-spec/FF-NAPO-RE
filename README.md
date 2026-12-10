# FF-NAPO-RE

Free Fire ESP/Aimbot — source reconstruction từ NAPO-ESP-FF binary + IL2CPP runtime approach.

## Cấu trúc

```
├── auto_offset.py          # Tự tìm offsets từ dump.cs
├── Makefile                # Theos build (Linux/macOS)
├── control                 # Package metadata
├── README.md
├── Sources/
│   ├── FFOffsets.h         # Offsets (auto-generated)
│   ├── FFCore.h/.mm        # IL2CPP runtime API (dlsym)
│   ├── FFMemory.h/.mm      # Memory read/write (in-process)
│   ├── FFGame.h/.mm        # Game state reader (basic)
│   ├── FFGameReader.h/.mm  # Game state reader (expanded)
│   ├── FFCheat.h/.mm       # Main engine (tick, aim logic)
│   ├── FFAim.h/.mm         # Aimbot math (angles, smoothing, FOV)
│   ├── FFOverlay.h/.mm     # ESP overlay (UIWindow + drawRect)
│   ├── FFTouch.h/.mm       # Touch injection (IOHIDEvent)
│   ├── FFMenu.h/.mm        # In-game menu (toggle buttons)
│   ├── FFConfig.h/.mm      # Settings management (NSUserDefaults)
│   ├── FFAntiDetect.h/.mm  # Anti-detect (parent monitor, debugger check)
│   └── FFEntry.m           # Constructor entry point
├── Scripts/
│   └── update_offsets.sh   # Chạy auto_offset.py
└── .github/workflows/
    └── build.yml           # CI/CD: Theos + ldid → IPA
```

## Cơ chế hoạt động

```
1. DYLIB INJECT → FFEntry constructor chạy khi game load
2. ANTI-DETECT → FFAntiDetect: parent monitor, debugger check
3. IL2CPP INIT → FFCore: dlsym resolve il2cpp_* API
4. MEMORY → FFMemory: in-process read/write (memcpy)
5. RESOLVE → FFGameReader: MatchGame, Player, LocalPlayer → instances
6. TICK (60fps) → FFGameReader: entity dict → players (name, HP, bones)
7. ESP → FFOverlay: UIWindow → drawRect: box, health, name, snapline
8. AIM → FFAim: calcYaw/Pitch, smooth, FOV check → FFTouch inject
9. MENU → FFMenu: toggle buttons (ESP, AIM, MISC)
10. CONFIG → FFConfig: save/load settings
```

## Auto-offset script

```bash
# Dump bằng Il2CppDumper (trickhook fork cho FF packed binary)
Il2CppDumper UnityFramework global-metadata.dat output/

# Tự tìm offsets
python3 auto_offset.py output/dump.cs -o Sources/FFOffsets.h --version 1.133.0

# Build lại
make package
```

## Build (Linux)

```bash
# Cài dependencies
sudo apt-get install -y clang ldid build-essential

# Setup Theos
export THEOS=$HOME/theos
git clone --recursive https://github.com/theos/theos.git $THEOS

# Download iOS SDK
cd $THEOS/sdks && curl -sL -o sdk.zip https://github.com/theos/sdks/releases/download/main/iPhoneOS16.5.sdk.zip && unzip sdk.zip

# Build IPA
make package FINALPACKAGE=1

# Output: packages/com.napo.esp.re_1.0.0_iphoneos-arm.deb
```

## Build (GitHub Actions)

Push lên GitHub → tự build IPA → download từ Artifacts.

## Cài đặt qua TrollStore

1. Download `NAPO-ESP-RE.ipa` từ GitHub Artifacts
2. Mở TrollStore → Install IPA
3. Mở Free Fire → ESP/Aimbot tự kích hoạt

## Offsets

Xem `Sources/FFOffsets.h` — auto-generated từ dump.cs.

## Credits

- NAPO-ESP-FF binary — original RE target
- mkiw1464-debug/hshshhzhzhzbz — FFEX offsets + architecture
- trickhook/trickhook-il2cppdumper — FF packed binary dumper
- Null72X/NULL-OFFSETS-DUMPER-FF — offset extraction reference
