# #246 — AIM ĐẦU THẬT QUA OFFSET ĐÃ XÁC MINH (2026-12-22)

## Yêu cầu

Aimbot "không hề tìm vị trí thật của đầu địch trong trận thật mà lại cứ aim
về 1 chỗ khác hoàn toàn với vị trí đầu thật" — ESP ổn, aim sai gốc. Dùng
bảng `BoneOffsets.md` (symbol-verified, "KHÔNG ĐOÁN") để lấy offset thật
và viết lại đường aim vào đầu thật.

## Nguyên nhân gốc (đã chốt bằng đọc mã + dump)

Mọi nguồn "đầu" trước đây đều không biết **field nào là đầu**:

| Nguồn cũ | Vấn đề |
|---|---|
| `Entity+0x48` dict / UMA / AvatarProp | NULL trên mọi avatar remote (log `dict=0 uma=0`) |
| `Player+0x16B8` dict + quét node group 0x718–0x7B0 | tìm theo TÊN trong cache, nhưng vị trí thì compose bằng mo (matrix offset) **latch từ entity root** — với bone native mo đó cho ra **avatar root** (dy=0.00, #165/#166) |
| `sHeadNodeOff` quét hình học 1.45–2.05 m | latch được vai/nón/prop — "aim về một chỗ cố định" |
| pose chain +0x710/+0xBB8/+0xF18 | buffer pose trễ 0.3–1 s, kềnh cạnh heap (+0x18C/0x1B4 đọc ra ngoài object) |
| stance table `worldPos + 1.34` | hằng số — sai khi địch ngồi/nằm/chạy |

`BoneOffsets.md` (2026-12-22, decode từ `UnityFramework` 207.215.760B +
global-metadata v31) chốt **identity** — phần mà mọi bản trước đều đoán:

| Offset | Field | Getter (symbol-verified) | Rig |
|---|---|---|---|
| **0xA98** | `AEBHJNEMBIC` | `get_HeadBoneTransform()` | `bone_Head` |
| **0x720** | `HMLALBOMDAL` | `GetHeadTF()` (alias) | (đầu) |
| 0x730 | `KNJOKBDGPMN` | `GetChestPos(bool)` đọc nó | ngực |
| 0x25C0 | `KLKFBKEJOCK` | `get_NeckBone()` | `bone_Neck` |
| 0xAA0 | `DNHGJONNPIJ` | `get_HipsBoneTransform()` | `bone_Hips` |
| 0x748 | `AAPGFKBKNCI` | `RootTF()` | `bone_Root` |

Layout node (dump-verified trên cả `TransformNode`, `ADMNGLOGIDL`,
`GCommon.TransformNode`): `node+0x10` = managed `UnityEngine.Transform`
→ `+0x10 m_CachedPtr` = native Transform.

## Bản sửa — `Sources/FFBoneReal.h/.mm` (mới)

1. **Đọc thẳng field đã xác minh**: `Player+0xA98` (chính) / `+0x720`
   (alias) → `node+0x10` → managed Transform → native. Không đoán, không
   quét tên, không quét hình học làm identity.
2. **Vị trí thế giới = Fl0rk compose qua entry CỦA CHÍNH XƯƠNG** — cùng
   phép compose đã xác minh resolve entity root 60 Hz trong build này
   (entry 48 B: pos@0, quat@0x10, scale@0x20; walk `idxs` cha ≤32 hop).
   Khác biệt then chốt với #166: **mo (matrix offset) được sweep
   {0x28,0x30,0x38,0x40,0x48,0x50,0x58,0x60} × index@nat+mo+8 của BONE**,
   không dùng mo latch từ entity root (đúng experiment `bone2Diag` trong
   v61 còn nợ: "NONE of these was ever composed with a full (mo × index)
   Fl0rk sweep").
3. **Latch layout có mỏ neo**: một mo chỉ được chốt khi CÙNG lúc compose
   ra đầu (band dy 0.28–2.35, lat ≤1.25) VÀ neo (root ≈ feet, dy
   −0.35…0.55, lat ≤0.9 — hoặc ngực trong band) — layout chỉ cho ra
   root-height (lỗi #165/#166) không bao giờ latch được. 60 lần miss liên
   tiếp → reset latch, sweep lại.
4. **Band role riêng** (đầu/cổ/ngực/hông/root) chặn prop, bàn chân, body
   hàng xóm; sàn dy đầu = 0.28 m (đo thực body nằm thấp nhất 0.32) —
   root-trap dy 0.00–0.10 bị loại.
5. Cache per-Transform (mo,index) + TTL 120 s → mỗi tick chỉ còn
   ~25 read/bone; managed `get_position` (FFMgrGetTransformPos) được
   thử trước cho build dylib, no-op khi external.
6. Cross-check caller (`ffRealBoneFor:`): đầu phải nằm trên cột body của
   CHÍNH entity đó (band lặp lại theo feet của caller) — con trỏ avatar
   cũ sau respawn bị loại.

## Nối mạch

- **`refreshHeadFor:`** — rung **#R đứng đầu** (trước posePos): thành công
  → headPos/chestPos/headBoneOK/headMeasAt + học chiều cao stance
  (family-gated) + `ffHeadObserve`. ESP dot/box theo đầu thật luôn.
- **Thang chọn target của aim (`aimTickWork`)** — **rung 0 (src=9)**:
  `ffRealBoneFor:` chạy TRƯỚC tracker/pose/loose/refreshHeadFor. Aim chỉ
  steer vào `best.headPos` khi rung này (hoặc proxy đo được) trả điểm —
  rule "measured-or-hold" cũ giữ nguyên. `aimBone=1` (chest) lấy luôn
  ngực thật từ `Player+0x730`.
- Fallback: toàn bộ thang cũ (tracker → posePos → loose → refreshHeadFor
  → held 0.45 s) còn nguyên khi field trống lúc spawn/đổi avatar.

## Log trên máy (để xác nhận)

```
headReal: <name> e=0x… head=(x,y,z) dy=1.42 src=0xA98 real: head src=0xA98 mo=latched idx=12 dy=1.42
aimHead: … src=9 …            ← rung 0 thắng
aim(245) lock: … tgtHeadH=1.42 hOK=1 src=headPos
```

Nếu `real:` hiện `mo=0x?` + `idx` + `dy` hội band → compose đúng entry
đầu thật. Nếu 60 miss → `real: layout reset` rồi sweep lại; thang cũ gánh.

## Build

Theos local (iOS SDK 14.5 + sbingner toolchain): `make package
FINALPACKAGE=1` — **0 error, 0 warning**, ra `.deb` (packages/) — trước
khi push. CI `.github/workflows/build.yml` chạy đúng lệnh đó.

## File

- `Sources/FFBoneReal.h/.mm` — module mới (compose + latch + cache).
- `Sources/FFOffsets.h` — block "SYMBOL-VERIFIED BONE NODE FIELDS".
- `Sources/FFGameReader.h/.mm` — `ffRealBoneFor:head:chest:` + rung #R.
- `Sources/FFCheat.mm` — rung 0 (src=9) của thang aim.
- `Makefile` — thêm `FFBoneReal.mm`.

---

# Build 247 (v2) — chẩn đoán từ log máy 20:29–20:30

## Hai lỗi thật trong log

### Lỗi 1 — compose Fl0rk cho BONE bị collapse (junk hình học)

Mọi bone trong log đều ra **cùng một đường chéo dy≈lat**:

```
headReal: PTL=))) head=(29.51,9.40,62.48) dy=1.05   idx=42
bone2: dictHead/m38:dy1.05/l1.05  dictChest/m38:dy1.08/l1.09
       n718[8]LeftAnkle/m38:dy0.89  n718[12]LeftToe/m38:dy1.19
```

Cổ chân dy=0.89, mũi chân dy=1.19 — **giải phẫu không thể**. Mo=0x38
đã latch vì band cũ (head lat ≤ 1.25) không phân biệt được "đầu nghiêng"
và "junk đường chéo". Bản chất: entry compose của native bone Transform
không trả world pos từng bone — mọi bone dồn về một điểm. **Không re-tune
compose** — chỉ có validation đa-bone mới chặn được, không thì phải im.

### Lỗi 2 — aim vẫn lao vào điểm tổng hợp `feet+1.60`

```
aimHead … off=(0.00,1.60,0.00) tgtHeadH=1.60 …
```

Hitbox PATH D (hbSrc 30–37) = **chiều cao capsule hiệu chuẩn (hằng số
1.60)**, bị `p.headBoneOK=YES` vô điều kiện (FFGameReader:6641) nên
qua cửa rung 4 (`t.headBoneOK && fresh`) — đúng triệu chứng "aim vào
chỗ khác hoàn toàn". Nguồn đầu THẬT trong log là posePos chains
(`+0x710>+0x104` dx=0.00 dy=1.28–1.34 đứng / 1.10–1.17 ngồi,
`+0xF18>+0x4C`) — chúng tiếp tục là nguồn aim chính.

## Sửa (build 247)

1. **FFBoneReal v2 — validation sai phân, anchor bắt buộc**:
   `head−root dy ∈ [0.35,1.95]`, `root dy ∈ [−0.4,0.6]` (root phải ở
   bàn chân) HOẶC `head−hips dy ∈ [0.15,1.30]`; `|head−chest| ∈
   [0.08,1.10]`, head ≥ chest−0.15; **head lat ≤ 0.75**, chest/hips
   lat ≤ 0.8. Junk collapse (mọi bone một điểm) trượt mọi differential
   ⇒ không mo nào latch được ⇒ module im lặng, thang pose/tracker gánh.
   Latch chỉ nhận layout qua full validation; cache per-Transform chỉ
   dùng mo đã latch; chưa latch → NO nhanh (thử latch rate 0.5 s).
   `FFBoneRealStatus` in mo hex + dy/lat + anchor.
2. **Tách PATH D khỏi "measured"**: `p.headBoneOK = (hbSrc 10–19)` —
   chỉ chain đọc thật mới được đánh dấu đo; PATH D vẫn lấp headPos
   (dot ESP, v61) + stamp headMeasAt (giữ lock reach cho pick gate/dwell)
   nhưng **không bao giờ lái aim** (cửa rung 4 đã đòi headBoneOK).
3. **Cửa sổ hold 0.45 s per-target** (`sMeasOkEnt`): trước đây grace là
   toàn cục — đo target A xong quay sang B (đầu = hằng số PATH D) vẫn
   qua cửa 0.45 s và aim vào đầu tổng hợp của B. Grace chỉ để sống sót
   qua source flapping của CÙNG một thân.
4. **Perf**: rung #R trong refreshHeadFor sample 10 Hz/body (8-slot);
   rung 0 của aim gọi thẳng full-rate. Compose ~70 reads × 30 Hz ×
   mọi body là phí vô nghĩa (#243/#245).

## Kỳ vọng log build 247

- `aimHead … src=9 … dy=1.2–1.4` (hoặc rung 5/6 posePos) — **không bao
  giờ `off=(0.00,1.60,0.00)` trong off=/tgtHeadH của aimHead nữa**.
- `real:` chỉ hiện khi geometry đa-bone khớp; nếu compose vẫn collapse
  → im lặng, `FFBoneRealStatus` = "real: not tried"/latch fail nhàng.
- `aim(245): NO measured head … aim holds` khi cả thang trượt — đúng
  luật "không lấy được toạ độ thì thôi".

---

# Build 248 — chẩn đoán log 20:56–20:57 và vá

## 247 đã hoạt động đúng

- Không còn `tgtHeadH=1.60` / `off=(0.00,1.60,0.00)` — PATH D không lái
  aim nữa; `headBox HIT src=30` chỉ còn là dot ESP (đúng v61).
- FFBoneReal v2 im lặng hoàn toàn trước junk (không một dòng `headReal:`
  — differential chặn đúng); bone2/bone3 xác nhận collapse vẫn còn
  (`chu1vs4`: mọi bone dy0.19/l0.73–1.15).
- Khi có đo thật aim bám đúng đầu: `hSrc=track/pose`, off dy bám stance
  (1.28–1.34 đứng / 0.76–1.08 DOWN), err 3–9°, wrote=1.

## Ba lý thuyết compose cho bone native ĐỀU CHẾT (không đào tiếp)

1. Fl0rk entry compose (mo × index): collapse — mọi bone một điểm
   đường chéo dy≈lat (log 20:29 + 20:56: xác nhận lần 2/3).
2. Parent-chain local TRS (pos=0xD0 rot=0xE0 scale=0xEC parent=0x90):
   FFBoneSolver #227/#228 đã chứng minh localPos đọc ra NaN/pointer-
   soup, compose rơi xuống chân `dy<0.1 ×50 → fa=closed`.
3. WinScan triplet trong native bone (+0x00..0x2000): 0 candidates
   (bone3 "(no hits)" mọi entity).

Nguồn đầu thật duy nhất còn sống: **pose wrapper chains**
(`+0x710>+0x104/+0x114`, `+0xF18>+0x4C`, `+0xBB8>+0x18C`) + **tracker
carry/late-match**. Lộ trình tiếp theo nếu cần phủ rộng hơn: SkinnedMesh
matrix buffer (Player+0x14B0, v61-retained).

## Lỗi log 20:56 và vá (build 248)

1. **Aim "đứng hình" trên mục tiêu đứng yên**: `spd=0.0` mà `hSrc=none`
   hold liên tục — chain rớt + tracker từ chối mẫu cũ, trong khi điểm đo
   1 s trước vẫn chính xác (thân không nhúc nhích). Vá rung 8: giữ
   **offset đã đo** (gồm cả lean) re-anchor lên feet sống, cửa sổ 0.45 s
   mọi tốc độ / **2.5 s khi speed < 0.5 m/s**, tái xác nhận trên cột thân
   (dy 0.28–2.35, lat<0.75) + family. Không phải fixed-height: offset là
   đo-per-body, quá 0.45 s là gate tốc độ.
2. **Leak table-point trong grace**: sau khi thang trượt, `prevHead` =
   điểm BẢNG refreshFrame để lại; grace 0.45 s có thể lái nó
   (`aimT=feet+1.34 hSrc=none`, 20:56:17). Vá: gate giờ là
   `sTrkSrc==0 ⇒ hold, ALWAYS` — rung 8 đã biến mọi khoảng trống thành
   điểm đo re-anchored, grace thừa và nguy hiểm → xoá.
3. **Bảng learn cao độ trôi** (h=1.75, đọc dy=1.90): guard hard
   `dy ∈ (0.30, 1.90)` cho mọi FFBoneLearnHeadHeight.

## Kỳ vọng log build 248

- Mục tiêu đứng yên: aim GIỮ lock và tiếp tục bám điểm đo cũ
  (`hSrc=8` hoặc `track`), không còn hàng loạt "NO measured head".
- Không bao giờ `aimT` = feet+hằng số khi `hSrc=none`.
- `aim(245): NO measured head — aim holds` chỉ khi mục tiêu DI CHUYỂN
  quá 0.45 s mà không có đo mới — đúng luật.

---

# Build 249 — chẩn đoán log 21:53–21:54 và vá

## 248 đã hoạt động (log xác nhận)

- Still-body hold: `Minhbikhung?` lock giữ, aim hội tụ
  err 6.3°→4.5°→1.6°→0.6°, `tgtHeadH=0.94` (ngồi — đo thật
  `hSrc=track`), 5 lock-line liên tục không rơi.
- Không leak bảng; tracker late-match chuẩn (`tLag=3.67` bù đúng —
  posePos đối chiếu khớp aimT trong 4 cm).

## Lỗ còn lại → vá

1. **Cache đo một chỗ (sAm) bị lock-switch ghi đè**: THỎBẢYMÀU đo
   21:53:20, quay lại 21:53:24 (spd=0.0) → hold 3 tick vì cache đã là
   của target khác. Vá #249: **sMeasCache per-entity 8 slot**
   (ent → offset đo + thời điểm) — still-body hold và jump-guard sống
   sót qua đổi target; không bao giờ phục vụ thân chưa từng đo.
2. **Cửa sổ still-body 2.5 → 5.0 s** — family-gate (|dy−expected|≤0.35)
   đã bảo vệ đổi stance nên offset cũ không thể lái sai chiều cao.
3. `hOK=0` cạnh `hSrc=track` (21:53:47): điểm đúng (posePos xác nhận),
   không cản lái (gate là sTrkSrc) — để lại theo dõi, chưa vá.

## Kỳ vọng log 249

- Đổi lock qua lại giữa vài mục tiêu đứng yên: aim bám lại ngay bằng
  offset đã đo (`hSrc=8`/`track`), không còn loạt "NO measured head".
- "aim holds" chỉ khi: thân DI CHUYỂN >0.45 s không có đo mới, hoặc
  quá 5 s đứng yên mà stance đổi (family reject), hoặc chưa từng đo.

---

## Build 250 — tọa độ đầu THẬT là toạ độ aim (theo yêu cầu 22:19), feed pump

**Yêu cầu mới của user (22:19, log 22:19–22:26):** *"aim phải hoạt động nhiều
lần hơn, hiện nay toàn bộ là lỗi aim ko hoạt động… tôi muốn aim đưa tâm tới
toạ độ đầu chứ ko phải đo độ lệch xong tuỳ chỉnh head point cho aim"*.

**Hai lỗi mà log 22:19 chỉ mặt:**

1. **Cache trống** — mọi `posePos HIT` (đo đầu thật, dy 1.28/1.34/1.02/1.11…)
   là của ESP pump (30 Hz, mọi thực thể) nhưng chỉ thang aim tự gọi rung mới
   ghi `sMeasCache` → lock vào body chưa-được-thang-aim-đo ⇒ rung 8 không có
   gì để giữ ⇒ `NO measured head — aim holds` hàng loạt (22:19:22–22:20:15).
   Trong khi đó **mọi đường đo của reader đều đi qua `ffHeadObserve`**
   (posePos #P/#R, hitbox PATH A) — per-entity `sTrk[].lastHead` đã giữ toạ
   độ đo được từ lâu (`ffAimLockHead`), thang aim không hề dùng.
2. **Lead cộng vào điểm aim** — `tgt += lead·dt` (EMA vận tốc) đẩy toạ độ
   đầu sang trước mặt địch = "tuỳ chỉnh head point" mà user cấm.

**Thay đổi (FFCheat.mm):**

- `FFMeasSlot` → lưu **toạ độ đầu** (`head`, `feet` kèm theo chỉ để phát
  hiện thân di chuyển) — không còn offset. `sMeasStore(ent, head, feet, at)`
  ở cả 5 site (rung 0/1/5/chain/loose) + guard nhảy (lưu `sHjFeet`).
- **Rung 8 viết lại**: nguồn = `sMeasCache` ∪ `ffAimLockHead` (pump),
  lấy MỚI NHẤT, phục vụ **nguyên toạ độ** (`t.headPos = hh8`, không re-anchor).
  Hợp lệ = tuổi < 5 s + cột thân (|lat| < 0.75 m với chân HIỆN TẠI — thân
  di chuyển thì toạ độ cũ tự rớt khỏi cột ⇒ hold) + dy 0.28–2.35 + family.
  Bỏ estimator tốc độ (cột chính là detector drift). Không bao giờ cao cố định.
- **Bỏ lead khỏi điểm aim** (`tgt += lx…` xoá) — `aimT = headBest` đúng
  nghĩa đen; EMA vận tốc giữ lại chỉ để log `lead=(…)`.

Kỳ vọng log sau: `NO measured head` giảm mạnh (mọi đo pump đều tới được
thang aim), `err` = sai số THẬT tới tọa độ đầu (không còn lead), aim giữ
nguyên toạ độ game cho tới khi có đo mới hơn.

---

## Build 251 — hết lag (sweep 250k reads/s), ESP trắng thon, dot = toạ độ đo, aim luôn với đầu thật

Log 22:47 (build 250) chỉ mặt 4 vấn đề:

**1. LAG — `perf: up=39–50ms reads=218k–252k/s`.** Thủ phạm: window sweep
`native+0x18..0x260` trong `ffHitBoxHead` (FFGameReader.mm) — ~94 reads ×
mọi ứng viên hitbox × mọi entity × mọi frame, **không bao giờ latch**
(`aabb=+0x0` trên mọi log line từ build 231→250). Fix: quét đúng MỘT lần
/process (`sAabbSwept`); sau đó mọi ứng viên đi nhánh tắt y hệt kết quả
cũ (sweep never latched). PATH A (10 chain proven) + +0x80 gánh hàm.

**2. "head pos cứ ở giữa box esp"** — dot cũ vẽ ước lượng (stance height
trên trục thân) khi không có đo; nhánh hollow-estimate xoá. Dot giờ CHỈ
vẽ toạ độ game đã đo (`ffLastHeadFor` mới — per-entity lastHead qua
`ffHeadObserve`): đặc = đo < 2.5 s, rỗng = 2.5–5 s, không có = không vẽ.
`aimHead`/aim dùng cùng nguồn. Ưu tiên `ffAimLockHead` cho mục tiêu khoá.

**3. "aim lúc được lúc không"** — hai gate quá chặt:
- Pick gate `headMeasAt` 0.8 s → **5.0 s** (pump đo mỗi body ~2–4 s ⇒
  lock không thể thành hình ~70% thời gian với cửa 0.8 s).
- Rung 8 bỏ **pose-family gate** — nó từ chối đầu thật ngồi/nằm
  (dy 0.77–1.10) khi pose byte còn đứng; toạ độ đo được trên cột THẬT là
  đầu, đúng yêu cầu "aim đầu thật vị trí thật". Giữ dy band 0.28–2.35 +
  cột |lat|<0.75 + tuổi <5 s.
- Hold line giờ in lý do: `hold[none/age/col/dy]=…`.

**4. ESP trắng thon** (user): box + snapline trắng 1.2 px (alive 0.95 /
knocked 0.65 / dead 0.35 alpha), dot vàng giữ nguyên, HP bar giữ màu.

An toàn không đổi: không toạ độ đo ⇒ giữ nguyên tâm (không fallback cao
cố định); aimT = toạ độ đầu (không lead, không re-anchor).

---

## Build 252 — cửa sổ toạ độ 15s + cột 2 tầng, giữ bút khi camera rách

Log 03:47 (build 251) xác nhận **perf hết lag**: `up=0.7–9.7ms reads=50–58k/s`
(từ 40–50ms/250k). Bộ đếm hold mới chỉ mặt duy nhất một lý do:
**`hold[none/age/col/dy]=0/283/0/0`** — toạ độ đo luôn tồn tại nhưng luôn
CŨ quá 5s khi thang aim cần. Đo theo BURST: có thân `posePos HIT` dày
(Tougn1M1), có thân 10–15s không có read nào (ᴋᴇɴꜱᴀᴛᴏʀᴜ: cả 5 chain
lat 20–56m rác). Khi đo rơi vào → cả pipeline chạy đúng ngay
(03:47:17 & 03:47:29 lock `hSrc=track`, err 8–11° → hội tụ).

**Thay đổi (252):**

1. **Rung 8: tuổi 5 → 15 s**, kiểm tra cột 2 tầng: <3s thì |lat|<0.75,
   ≥3s thì |lat|<0.60 (toạ độ cũ phải NGUYÊN trên thân — thân di chuyển
   thì tự rớt khỏi cột → giữ tâm đúng luật cấm). Thân đứng yên 15s đo
   một lần vẫn aim được liên tục; thân chạy vẫn tự giữ.
2. **Dot cùng chuẩn** (15s + cột 2 tầng): đặc <2.5s, rỗng 2.5–15s,
   không có thì không vẽ.
3. **GIỮ BƯT KHI CAMERA RÁCH (an toàn — cấm "aim vào chỗ khác"):**
   log 03:47:29 camera teleport 43m mà solve vẫn viết quat từ pivot cũ
   (`viewErr=155° dView=182°`). Guard mới: pivot nhảy >5m trong 1 tick
   ⇒ KHÔNG viết gì tick đó (`aim(252): steer held — camera pivot jumped`),
   tự chạy lại khi camera ổn định.

Kỳ vọng log sau: `hold[age]` giảm mạnh (thay bằng serve hoặc `col` với
địch chạy), hết các đoạn aim xoay ngược 155°, `steer held` chỉ xuất hiện
đúng lúc camera nhảy.

## Build 253 — two aim-coverage bugs the 04:13 log exposed ("chỉ có địch nào giết mình… aim lại ăn lại", "aim bị delay")

The 04:13–04:14 log (build 252) matched the complaint exactly: the head DOT
ate enemies, but the AIM served exactly one body per fight — the one just
measured ("thằng địch đấy") — and lagged its own engagements (`steer held` on
the first tick of every burst).

1. **Rung 8 only ran when the target was ALREADY cached.** The ladder header
   was `else if (sMeasFind(t.address))` — the whole pump consult
   (ffAimLockHead) lived INSIDE that condition. The 8-slot cache fills only
   for bodies you just fought, so for every other enemy the branch fell to
   the silent final else and the aim held. The `hold[none/age/col/dy]`
   counters were frozen at 0/0/0/0 because the counting else was INSIDE the
   never-taken branch. Fix: rung 8 is now the UNCONDITIONAL final else —
   `FFMeasSlot *ms8 = sMeasFind(...)` may be NULL and the body then consults
   the pump source (the per-aim tracker's last measured head, age < 15 s,
   dy 0.28–2.35, column two-tier 0.75/0.60 m). Every hold now counts.
2. **The torn-pivot guard mis-fired at engagement starts.** The aim idles
   between bursts (pick/engagement gates return before the pivot sample), so
   the previous pivot sample was seconds old — a normal walk while idle
   looked like a 5 m "teleport" and held the first steer tick of every
   attack (visible delay). Fix: the tear flag is only computed from
   CONTIGUOUS samples (< 0.15 s apart); across a gap it simply re-seeds.

Also verified from the log: the camera-far gate does `return` (no synth
steer), `hold[…]` zero at every hold line was branch-frozen (not no-holds),
and the tear guard DID stop the two real mid-fight teleports
(`cam moved` 38–72 m) at 04:14:21/23 — that protection stands.

## Build 254 — the session where the aim logged NOTHING (04:31 log), plus the coverage ceiling

The 04:31–04:33 log (100 s) contained ZERO aim lines while `posePos`
measured heads fine. Chain of causes, outermost first:

1. **Trigger pipeline dead ⇒ aim can never engage.** `readFireState`
   hard-returns NO while the `UIBaseScene` klass is unresolved
   (`fireDiag: klass=0` every 5 s this whole session) — trigFire AND
   trigAim stay 0, the engagement gate returns every tick, and the idle
   line itself required a previous trigger sample, so the aim logged
   NOTHING at all. The classScan found 2320 needle hits yet verified 0
   pairs (`firstNs=".Ln"` garbage): the runtime Il2CppClass points at a
   DIFFERENT #Strings occurrence of "UIBaseScene"/"GCommon" than the
   tdef does (duplicate strings), and the fixed `name@hit-8` layout
   assumption missed the real class among 2319 namespace hits. Fixes:
   ffStrAll enumerates EVERY exact occurrence of the name/ns strings as
   scan needles (≤4 each), and the partner-field check probes ±32 bytes
   of pointer slots BY CONTENT instead of one fixed offset. This same
   failure killed the roster (`rosterDiag k=0x0`) — both consumers
   revive together.
2. **Silence is now impossible.** `aim(254) idle:` prints every 2.5 s
   regardless of trigger history (names the fireDiag consequence),
   `aim(254): aim toggle OFF` prints when the master toggle gates the
   tick, and fireDiag's klass=0 line names the consequence outright.
3. **Coverage ceiling: 4 of 14 bodies measured.** The pooled pose buffer
   answers with ANOTHER body's head; the column gates correctly refuse
   to attribute it to the wrapper's owner and `latRej` (3666 reads/min)
   threw the real coordinates away while the cluster enemies only had
   the capsule synth (src=30, never aimable). Build 254's foreign-head
   credit: an off-column read is offered to the body it SITS OVER —
   unique column match ≤ 0.50 m (the ffHeadObserve envelope), plausible
   dy, alive enemy; two bodies sharing the column ⇒ drop, never guess.
   Real coordinates only — the credit synthesises nothing.
4. `espDraw n=` now counts EVERY drawn head dot (was: only the aim
   lock's dot), so `n=0` finally means "no dots on screen" instead of
   "no lock".

Also in this log: `cam moved` 53 m at 04:32:03 was absorbed with no
steer (torn-pivot guard now only fires on contiguous ticks — no false
holds seen), and perf stayed 0.4–4.7 ms / 32–51k reads/s.

## Build 255 — dump.cs decoded: what the pose chains REALLY are (no guessing, no faked points)

Deep re-read of dump.cs (2.2M lines) + BoneOffsets.md against the live
chain table. Every offset now has a NAME and a TYPE — nothing guessed.

### The Player field map (COW.GamePlay.Player @dump.cs:1336190, TypeDefIndex 34092)

| Offset | Field (obf) | Type | Meaning |
|---|---|---|---|
| 0x710 | NPIGAIENJIN | **FollowCamera** | per-player camera controller |
| 0x720 | HMLALBOMDAL | ITransformNode | GetHeadTF (fast head node) |
| 0xA98 | AEBHJNEMBIC | ITransformNode | get_HeadBoneTransform = **bone_Head** |
| 0xBB8 | NKMDDEENOEG | **JNHPMNJDKEN** | hitbox record A |
| 0xBC8 | GFNAKGHOBJL | **JNHPMNJDKEN** | hitbox record B (never probed before) |
| 0xBD8 | BNEBOGAOHLN | CapsuleCollider | body capsule (the height-only synth source) |
| 0xF18 | AHIECPJOJOL | **JNHPMNJDKEN** | hitbox record C |
| 0xF20 | BDIDJEBPDHD | **JNHPMNJDKEN** | hitbox record D |
| 0x14B0 | NGEEKNFCEBN | **SkinnedMeshRenderer[]** | mesh renderers (matrix-buffer project) |
| 0x1AB0 | LGKMHCJIDHA | Animator | animator (GetBoneTransform, HumanBodyBones.Head=10) |

- **FollowCamera (0x104 = LDIEOEOLHGE, 0x114 = FGCHDANKAHH)** — the two
  camera-controller Vector3s the old chain read = the camera follow point
  (~head height). Real game data; can follow a FOREIGN body when the
  camera tracks someone else (one observed cross-read source).
- **JNHPMNJDKEN : ObjectPoolCallbackBase** — a pooled hitbox record:
  GameObject@0x18, Collider@0x20, five Vector3s (IOOEGEGOKKM@0x28,
  FNGPECCEDNC@0x34, DMHAABEHJFF@0x40, **DBLKHBPJNBJ@0x4C**, IDLCMKAOCBK@0x74),
  **part-name string@0x90**. The empirical dy≈1.29 chain (+0xF18>+0x4C)
  reads DBLKHBPJNBJ = the record's world centre.

### THE smoking gun: the old "+0x18C/+0x1B4" chains were out-of-object reads

JNHPMNJDKEN ends at 0x90. And 0x18C = 0x140+0x4C, 0x1B4 = 0x140+0x74 —
**the next pool record's Vector3 fields**: i.e. ANOTHER body's hitbox
centre. That is exactly the "pooled pose buffer" cross-contamination
(latRej ~3600 rejected reads/min, heads served on the wrong body). All
such chains are DROPPED (255); only in-bounds fields run, and each
record's NAME string is read first: a name containing chest/spine/arm/
hand/leg/foot/ankle/toe/hip/neck/pelvis/weapon/root/hat/hair is NEVER
accepted as a head source; head/skull/face names are identity-verified;
unknown names fall back to the geometry gates (dy band + own-column).
The verdict + decoded name is logged once (`posePos: hitboxName +0x…`).

### Honesty labels

`headBox` logs now say `MEASURED` (PATH A, src 10–19) vs
`SYNTH (height-only, NEVER aims)` (PATH D capsule, src ≥ 30) — the
capsule point the user saw as "headBox HIT" is labelled for what it is.

### Next: the true bone_Head world position (probe shipped)

bone_Head = Player+0xA98 → node+0x10 → managed Transform → +0x10 =
native Transform. winScan proved the native OBJECT holds no world
triplet; the candidate is the TransformData block it points to. Build
255 ships a one-shot layout probe (`tform: … nat:[+0x0]=…` plus up to
three pointer targets with float views) — the next device log decodes
the native layout from real bytes instead of guesses, and the exact
bone_Head compose can then be written from evidence.

---

## Build 256 — THE HEAD SOLVED: the real bone_Head comes from the game's OWN transform arena (posExtIdx)

### The discovery (05:23 log line `posExt layout: nat+0x38/+0x40 OK (68.2,11.4,17.4)`)

`posExtIdx` (#107) is the repo's managed-Transform → **world position resolver that ALREADY WORKS** — it
produces the live camera eye and the composed camera rotation every tick. Its access chain:

    managed Transform → m_CachedPtr@0x10 (native) → nat+0x38: matrix ptr, nat+0x40: entry index
      → matrix+0x18 = TRS arena list, matrix+0x20 = parent-index array
      → entry i = 48B {pos(3f), quat(4f), scale(3f)}   → walk parent indices composing TRS = WORLD pos

**This is why every inline probe failed**: the local position is NOT stored inline in the native Transform
(the old dead-0xD0/localPos saga) — it lives in the shared **arena**, reached through the matrix indirection.
The old "Fl0rk compose collapses all bones to one diagonal point" verdict was against an inline reader with
wrong offsets, NOT against this resolver.

### The chain (dump.cs)

    Player+0xA98 AEBHJNEMBIC (bone_Head node; dict p.headNode via 0x16B8 fallback)
      → node+0x10 = managed Transform (TransformNode.<transform>k__BackingField — verified)
      → posExtIdx(arena walk) = the true animated skull world position
    + 0x25C0 NeckBone, 0x748 RootTF, 0x730 chest node — verification anchors

### Serve policy ("KHÔNG ĐOÁN" — the readings must prove themselves)

- head/neck/root resolved through the arena must be DISTINCT points (identical ⇒ collapsed index ⇒ drop)
- head above neck 0.01–1.20 m; root within 1.2 m of feet; head dy 0.28–2.35; lat ≤ 0.75
- at least ONE anchor (neck or root) must resolve — no head-only unverified serve
- REJECT lines log the full diagnostic (dy/lat/distinct/anchored/nGap/rGap) at 3–10 s cadence
- chest via node 0x730 (same arena, below-head check)
- ffRealBoneFor serves posExt FIRST (all consumers — rung 0, #R rung, aim probe), legacy
  FFBoneRealSolve only as fall-through. `boneHead: … src=posExt` replaces `headReal:` on success.

---

## Build 257 — THE ANIMATED HEAD HITBOX (dump.cs identity, evidence-gated serving)

### dump.cs deep-dive (the identity the user asked for — "chuỗi head offset thật", grounded, not geometry)

- **`Player+0x10D8 PEKMILBONFD : DanceGroupHitbox`** (dump.cs 1337059, class 1495229) — MonoBehaviour
  with **two CapsuleColliders: +0x28 IMDNCALKGBP / +0x30 AAAEIOPIKLM**. The class's own
  **`get_HeadCollider()`** proves ONE of them is the HEAD capsule, and `DanceGroupHitbox.Update()`
  re-places both capsules on the animated skeleton **EVERY FRAME** = the game's own headshot hitbox.
  This is the animated head the bone arena cannot give (#166–#173: skeleton entries are bind pose).
- **`EPKKBKAKNIP`** (dump.cs 1490113): `Default=0, Head=1, Body=2` — the part enum at
  **JNHPMNJDKEN+0x64** (IPHCIFLEPML). The obfuscated record names read NULL on device, but the game's
  own part tag is a NAME-GROUNDED identity channel: `+0x64==1` ⇒ the head hitbox record.
  `ffHitboxVerdictForOffset` now reads it FIRST (`hitboxTag … verdict=1 (EPKKBKAKNIP 1=Head 2=Body)`).
- JNHPMNJDKEN (1490124) re-read: 0x28/0x34 = capsule endpoints A/B (IOOEGEGOKKM/FNGPECCEDNC — the
  twin struct NHMHOBLNLBN confirms (v3, v3, float=radius@0x5C)); 0x40/0x4C = second pair
  (DMHAABEHJFF/DBLKHBPJNBJ = the world endpoints; +0x4C = the head-height end, dy 1.28–1.34).

### Serve policy ("KHÔNG ĐOÁN" — probe, prove, then read)

- Probe scans every float3 in each capsule's native window (direct + one pointer hop).
- A candidate is served ONLY after it proves itself on device: **moves WITH the body's feet across
  ≥3 distinct ticks** AND (agrees ≤0.30 m with a concurrent measured head at least once, OR sits
  unambiguously above the torso band dy≥0.95 when no measurement exists).
- Confirm picks the TOPMOST candidate (head above body-capsule centre), latches the offset globally
  (one collider native layout per build) and logs
  `danceHead: CONFIRMED f=0x.. nat+0x.. hop=.. — the animated head hitbox is now served`.
- Until then ffRealBoneFor falls through unchanged (legacy solve) — no fabrication, no guessing.
- Window dumps (`danceDump: f=0x.. nat=0x.. [0]=…`) print once per minute so the layout is auditable
  even if nothing confirms.

### Also in 257

- The #256 arena trio is REMOVED from ffRealBoneFor: the 06:17 log proved it resolves every bone to
  the avatar ROOT (REJECT dy=0.00 distinct=0 on every body) — the #166–#173 entry-0 collapse, again.
  ~80 reads/call saved.
- `headTrk(204)` stats are now PER-TARGET (`per-target=`): the old line aggregated every body, so
  `fresh=94% target=X` flattered a target whose own latch was empty (hold[none]=96 while the global
  number looked healthy).

---

# 258 — Đọc đúng log 11:44–11:47 (build 257): nhảy lock, pivot tự-bắn, và đường dance-head bị câm

## 11:44–11:47 — Ba lỗi hệ thống, KHÔNG phải lỗi aim

1. **Lock zombie trên entity đã recycle.** `aim: target position jump 94.2m
   rejected (kept -33.5,...)` rồi lock giữ Xúc Xích Xông Hói Thẳng 3 s với
   `hold[none]` 460→553 (`NO measured head ... aim holds`) — người dùng thấy
   "aim lúc được lúc không". **258**: guard nhảy vị trí >25 m hủy
   stickiness + dwell 0.5 s → địch đo được gần hơn接管 ngay.
2. **Torn-pivot guard tự bắn chính mình.** `aim(252): steer held — camera
   pivot jumped >5m` đúng tick sau cú snap 42°/tick CỦA AIM (nguồn eye
   proj↔camPose đảo trong 1 tick, hai nguồn cách nhau mét). **258**: chỉ so
   pivot cùng nguồn; đổi nguồn = re-seed, không torn. + `dView` wrap
   [-180,180] (artifact -305.6°).
3. **Đường dance-head CÂM.** 0 dòng `danceDump:`/`danceHead:` trong 3 phút —
   vì gate chẩn đoán đặt SAU các return null: không thể phân biệt "dance
   object null" / "capsule null" / "không có world triple". **258**:
   - `danceProbe:` in TOÀN BỘ chuỗi con trỏ (dance/capA/capB/single/list +
     số native) mỗi 60 s **kể cả khi mọi thứ null** — log sau sẽ tự nói;
   - quét thêm **0xBD8 CapsuleCollider + 0xC00 List<CapsuleCollider>**
     (natBox239 chứng minh alive, C1 extent 0.07,0.18 = đầu);
   - pointer hop sâu tới 2 (chuỗi PhysX actor);
   - sweep ngừng sau 6 lượt rỗng (`danceHead: sweep EXHAUSTED`) — không
     đốt CPU vô hạn.

## Bằng chứng 11:44 giữ nguyên
- lock err 12.1°→1.4°/0.1°, `hSrc=track hH=1.28/1.33/1.34` — bản thân
  việc ĐO đầu vẫn đúng; vấn đề là phủ đo (aim tick bị hold).
- posePos credited=2 / foreign=4424 / latRej=4424 — pool far-field rác.
- NatBox239 C0..C9 alive; C1 head-sized.

## Trạng thái: build 258 local xanh. Đầu THẬT = record chain (giữ nguyên);
hitbox/collider path mở rộng + có chẩn đoán; tuyệt đối không fabricate.

---

# 259 — Log 12:17–12:18 (build 258): dance đã phân định, giữ lock mượt, hết "steer held" oan

## Bốn fix 258 đều XÁC NHẬN chạy
- `danceProbe:` NỔ: `dance=0x0 capA=0x0 capB=0x0 single=0x145ABEDC0
  list=0x145ABF570 natives=12 cand=0 conf=0` — **DanceGroupHitbox KHÔNG
  tồn tại trên build game này**; 0xBD8/0xC00 sống (12 collider natives)
  nhưng **0 world-triple trong 6 lượt sweep** (direct + hop-1 + hop-2) —
  collider windows chỉ chứa local-frame extents. **Khóa hồ sơ: đường
  collider-native TẠM DỪNG (exhausted); đường đo đầu thật = record chains
  (0x710/0xBB8/0xF18/0xF20); avenue còn lại = SkinnedMeshRenderer@0x14B0
  matrix buffer.**
- Không còn `steer held — camera pivot` oan (fix nguồn-giống hoạt động).
- dView wrap đúng [-180,180].
- Không còn lock zombie trên entity recycle.

## Chất lượng đo đầu: TUYỆT VỜI khi có dữ liệu
lock err 11.6→4.0→0.4→0.0°, `hH=1.28–1.36` có lean thật
(`off=(0.24,1.36,0.04)`), bám mục tiêu chạy 4.3 m/s ở 49 m với err 0.9°.

## Vấn đề còn lại: hold[none]=651 (29% tick) — 3 nhóm
1. **Lock trên địch CHƯA TỪNG đo được** (TùngAn749h/quai123 — chains
   foreign, game chưa populate per-entity records) → hold ĐÚNG (cấm
   fabricate). Quyết định cũ: fix bằng coverage, KHÔNG đổi lock.
2. **Feet rác từ pump làm sập latch**: pump đọc feet của 0x1459C2000
   ở y=17.4 / lệch 50 m trong khi aim đọc đúng → guard >25 m cũ trips
   liên tục (`offOK=0 lastSrc=0`) → ffAimLockHead NO → rung 8 trắng.
3. **Head-jump guard (0.8 m/80 ms) zero sTrkSrc** giữa các tick đang đo
   tốt → hold burst ngay trong lúc bắn (log 12:18:23–25: lock line
   hSrc=track xen kẽ NO-measured).

## Fix 259
- **ffTrkAppendFeet two-strike teleport**: mẫu feet phân kỳ đầu tiên bị
  BỎ QUA (không vào ring, không đụng latch); mẫu thứ hai xác nhận vị
  trí nhảy → mới hủy latch (recycle thật). Kèm ngưỡng |dy| > 4 m.
- **Head-jump guard**: điểm giữ lại (sHjPrev) được kiểm cột sống
  (dy 0.28–2.35, lat <0.75) — đạt → tiếp tục phục vụ src=8 (không đóng
  băng camera); không đạt (teleport/recycle) → hold như cũ.
- **FFMEAS_SLOTS 8→24** (loại nghi vấn evict cache giữa 14–16 entity).
- **NO-measured line thêm cacheAge/trkAge** (-1 = nguồn trắng) — log sau
  tự phân biệt cache-miss vs tracker-reset vs gate.

## tin khác
fireDiag `sfOff=-1` (static fire-state không resolve; button fb/sb/cb
vẫn đọc được fire/ads) — để mục sau. posePos foreign=97% = chains trỏ
vị trí cũ/khác body — ring-match + col gate đang lọc đúng.

---

# 260 — Log 13:49–13:50 (build 259): chẩn đoán giải quyết bí ẩn — ring-match
# quá chặt vứt oan mọi đọc "muộn nhưng đúng"

## Chẩn đoán 259 NÓI RÕ nguyên nhân
MỌI dòng hold đều là `cacheAge=-1.00 trkAge=-1.00` → cả hai nguồn đo
TRẮNG HOÀN TOÀN (không phải evict, không phải gate): `headTrk fresh=0%
carried=0` trên từng mục tiêu. So sánh hai session:
- 12:17 (đánh nhau): `+0x710>+0x104 dy=1.34 lat=0.09` → fresh=88%, aim err 0.0°.
- 13:49 (chạy quanh): `+0x710>+0x104 dy=1.32 lat=2.28` (a_chau11 —
  ĐẦU THẬT CỦA CHÍNH NÓ, muộn ~0.9 s) → BỊ TỪ CHỐI → fresh=0%.
  Chuỗi khác trỏ vào ĐẦU NGƯỜI CHƠI (lat 45–88 m) hoặc cũ 10+ s.

## Fix 260
1. **Ring-match gate 0.28 → 0.45 m** (cả ffTrkLateMatch + tracker):
   điểm được so với FEET SAMPLE NÓ THUỘC VỀ — tại đó phần dư chỉ là
   lean (0.2–0.3) + drift mẫu (≤0.15) = 0.45. Đọc "muộn nhưng đúng"
   của body di chuyển được CREDIT thay vì vứt. Hàng xóm (≥0.9 m khỏi
   feet sample của ta) vẫn bị chặn; cổng #221 downstream giữ latch sạch.
2. **Two-strike teleport: thêm điều kiện Y** khi xác nhận (bug 259:
   2 feeder lệch Y cùng XZ bị coi là "xác nhận nhảy" → giết latch oan).
3. **Co-located credit guard** (ffHeadObserve): entity đọc feet trùng
   vị trí người chơi (<0.6 m) bị BỎ QUA — 13:50 credit ĐẦU CỦA CHÍNH
   MÌNH cho Hahn9S9u8L4u 49 lần vì posExt của nó trả về vị trí local.

## Hồ sơ coverage
Game cấp chuỗi per-entity LAZY (có khi trỏ shared camera = đầu local,
có khi cũ nhiều giây). Khi chuỗi CÓ đầu thật (kể cả muộn 1–3 s) → nay
được credit → aim chạy. Khi chuỗi foreign/cũ >3.9 s → hold ĐÚNG (cấm
fabricate). SMR matrix probe đọc `mat=0x0` — avenue cuối cần tra offset
trong dump.cs ở chu kỳ sau.

---

# 261 — Offset intel từ user: đường đọc MA TRẬN XƯƠNG CỦA GAME

User cung cấp config offset của tool ngoài — MỌI mục đối chiếu khớp với
offset ta đã tự chứng minh trên device (0x1C94 aim quat, 0x510 nick,
0xD8 local, 0x148 dict, 0x18/0x20/0x10 dict walk, 0x10 node hops) →
nguồn đáng tin. Nội dung MỚI:

1. **Node xương trực tiếp trên Player**: headNode 0x720, hip 0x728,
   shoulders 0x730/0x738, ankles 0x758/0x760, toes 0x768/0x770,
   hands 0x798/0x7A0, elbows 0x7A8/0x7B0.
2. **Layout transform-matrix**: node+0x10 (bodyPartTransNode) →
   transform; transform+0x38 transformMatrix, +0x40 transformIndex;
   matrixList +0x18, matrixIndices +0x20 — đúng layout posExt đã xác
   minh sống (`nat+0x38/+0x40 OK`).
3. Phụ trợ: knocked 0x13C8, playerSpeed 0x5D8, visibleObj 0xB78 +
   isVisible flags, viewMatrix 0x80/projMatrix 0xC0 trên camera.

## Build 261 — `ffBoneMatHeadFor` (đường đọc đầu thật qua ma trận xương)
- Ứng viên CẤU TRÚC (không quét window): r0 = T+0x38 inline (layout
  posExt); r1 = matrixList[idx*64] Matrix4x4 translation (floats 12–14);
  r2 = matrixList[idx*12] Vector3; r3/r4 = con trỏ @T+0x38 → M44/V3;
  r5 = managed+0x38.
- **Xác minh trước khi phục vụ** (giống #257): ứng viên phải di chuyển
  cùng feet ≥3 tick VÀ (đồng ý ≤0.35 m với head đo được ≥1 lần, HOẶC
  dy ≥0.95 khi không có gì đo) → CONFIRMED → serve qua cổng chuẩn.
- Probe `boneMatProbe:` mỗi 60 s KHÔNG BAO GIỜ câm (in node/T + từng
  recipe + dy) — log sau tự nói recipe nào sống.
- Gọi TRƯỚC dance capsule trong ffRealBoneFor (src=boneMatrix) —
  đây là xương SỌ thật của game, ưu tiên cao nhất.

## Ghi nhớ
Two-strike teleport đã thêm điều kiện Y (build 260). Nếu boneMat
CONFIRMED → aim đi theo đúng lỗ sọ do game tự tính mỗi frame — mục
tiêu "aim đầu thật vị trí thật" hoàn tất. Nếu exhausted → giữ record
chains như hiện tại.

---

# 262 — boneMat: chuỗi node ĐÚNG, cần đọc THÔ để mổ layout

Log 14:48 (build 261) — `boneMatProbe: node=0x142AFD240` **trùng khít**
`bone_Head` từ dict 0x16B8 (`bones: head=0x142AFD240`) → offset 0x720
và hop +0x10 CHÍNH XÁC. `t1=0x142AE4A60 T=0x288941870` đọc được.
Nhưng r0–r5 = "-": probe 261 lọc sanity TRƯỚC khi in → mất dấu dữ liệu
thô, không biết 0x38/0x40/0x18/0x20 chứa gì.

## Build 262
- **`ffBoneMatRaw` — dump KHÔNG LỌC** mỗi 60 s cho cả T lẫn t1: 6 float
  @+0x38, u32 idx @+0x40, list @+0x18, +0x20; nếu list+idx hợp lệ in
  M44r (hàng 12–14), M44c (cột 3,7,11), v12; nếu +0x38 là con trỏ in
  M44 qua con trỏ. Log sau tự chỉ đúng chỗ toạ độ đầu nằm.
- Ứng viên mở rộng: 2 base (T, t1) × 7 layout (inline, list*64 row,
  list*12, ptr*M44 row, ptr*V3, list*64 COL, ptr*M44 COL) — idx đọc
  **u32** (261 đọc u64 có thể sai). Xác minh trước khi phục vụ giữ
  nguyên.
- Lock 14:48–14:49 xác nhận aim phục vụ đúng khi CÓ đo (hSrc=track/pose,
  err 8–10°, wrote=1); hold[none] còn lại do cache >15 s hoặc chuỗi
  foreign — boneMat CONFIRMED sẽ lấp khoảng này.

## Ghi nhớ
`ffBoneMatRaw` output trong log sau = bằng chứng quyết định follow-up.

---

# 263 — boneMatProbe 262 LỘ DIỆN layout: +0x38 = CON TRỎ, +0x40 = IDX 42

Raw dump 15:06:44 (build 262):
- `T+0x38` in ra 3.05e21 + 0.00 = hai nửa 32-bit của CON TRỎ
  (0x163256810) — KHÔNG phải float. `ptr=… r=(3.05e21,0,nan)`:
  vật đằng sau là struct CON TRỎ, không phải ma trận phẳng.
- **`T+0x40 = idx 42`** — transformIndex THẬT (slot xương).
- `T+0x18=0x4F0AC, +0x20=0x2` nhỏ; `t1+0x20=0x15AAD2300` (con trỏ khác).

Công thức game: **slot = listBase + transformIndex × stride**.

## Build 263
- Combo cấu trúc: list source (+0x18/+0x20/+0x38/**+0x38 kép**) ×
  base (T/t1/node) × entry (M44 hàng m[12..14], M44 cột m[3,7,11],
  V3 stride 12/16/48, V3 @idx*64+48) — địa chỉ đúng `list+idx*stride`
  (sửa 1 bug tự bắt: `list+idx` rồi `*64`).
- Probe 263: QWORD thô +0x10..0x60 của node/t1/T + struct sau T+0x38
  + mẫu sống `list+idx*stride` (s64+48/s64+12/s12/s16) — log sau chỉ
  chính xác entry nào chứa toạ độ đầu.
- Xác minh trước khi phục vụ giữ nguyên (di chuyển cùng feet ≥3 tick,
  đồng ý ≤0.35 m với head đo HOẶC dy ≥0.95).

## Ghi nhớ
Aim 15:06–15:07 đã lock thật nhiều (hSrc=track, err 0.1–5°, wrote=1:
☂ViệtAnh05, Wl qthai, bí bon,'၄၃ʄ) — coverage khi có chuỗi là TỐT.
boneMat CONFIRMED sẽ lấp các mục hold[none] (cache >15 s / chuỗi
foreign 8178/9597 tick).

---

# 264 — QWORD dump 263 GIẢI MÃ toàn bộ: matrixList 108×48 + matrixIndices 108×4

Raw dump 15:37:57 (build 263) — cấu trúc TRẦN:
```
T+0x38 → S struct, T+0x40 = idx 42, T+0x30 → object CHUNG mọi transform
S+0x10 = 108 (số entry!)   S+0x18 → matrixList   S+0x20 → matrixIndices
S+0x28/0x30/0x48/0x50/0x60 → thêm buffer
Gap buffer: 5184 = 108×48 ← ma trận 3×4 affine 48-byte
            432  = 108×4  ← mảng index u32
```
Trùng khớp EXACT config user (matrixList +0x18, matrixIndices +0x20).
Sai lầm 261–263: đọc translation ở HÀNG cuối (m[12..14]) — ma trận
3×4 để translation ở CỘT w: floats **+12, +28, +44**.

## Build 264 — công thức đúng của game
`S=*(T+0x38); idx=*(u32)(T+0x40); realIdx=matrixIndices[idx];
matrix=matrixList[realIdx] (stride 48/64); triple=(+12,+28,+44)`
— 24 recipe cấu trúc (remap/raw idx × slot 0x18..0x60 × stride
48/64/12/16 × vị trí 12-28-44 / 48-52-56 / 0-4-8), prove-before-serve
giữ nguyên. Probe in `samp r48/r64` = toạ độ SỐNG của 2 hypothesis
đầu — log sau chỉ thẳng công thức sống.

## Ghi nhớ
Aim chain-based 15:37–15:38 vẫn ăn tốt (err 0.0–6°, hSrc=track).
boneMat CONFIRMED = đầu thật từ ma trận xương game tự tính — hoàn tất
mục tiêu. Nếu samp ra toạ độ đúng mà validate fail → nới band dfeet.

---

# 265 — samp 264: entry là LOCAL body-space — cần compose world = root + R·local

Samp 15:48:23 (build 264):
```
idx=42 remap=41 (matrixIndices[42]=41 — REMAP THẬT, chuỗi đúng)
r48@remap=(0.00,0.97,0.00)  r48@idx=(0.00,0.99,0.00)
```
Entry ma trận KHÔNG phải world — là offset LOCAL (x/z≈0). Soi nhanh:
feet(68.8,11.4,16.0) + (0,0.97,0) = (68.8,12.37,16.0) vs head đo
(68.83,12.78,15.96) — **x/z khớp 3cm**, y lệch 0.41 (có thể sai entry
— 41/42 có thể là hips/neck, head entry cần quét mới thấy).

## Build 265
- Probe: **12 float thô của entry 38–45** + **y-scan toàn bộ 108 entry**
  + mọi buffer S@idx — entry đầu (y≈1.34) sẽ hiện rõ trong log sau.
- **Compose candidates** (bước game tự làm): world = feet + local,
  world = feet + Ryaw(bone_Root quat @node+0xDC)·local × tri
  (3,7,11)/(9,10,11)/(0,1,2)/(4,5,6).
- **Siết chống giả lập**: compose BẮT BUỘC đồng ý ≤0.35 m với head đo
  được ≥1 lần (không có cửa thoát dy) — điểm compose không khớp head
  game tự đo thì KHÔNG bao giờ phục vụ.

## Ghi nhớ
Sweep 264 EXHAUSTED là đúng (entry local fail band world). Aim
chain-based vẫn phục vụ (locks err 1–12° hSrc=track). Log sau:
`bmE…` + `bmYScan` = bản đồ xương đầy đủ; nếu compose CONFIRMED →
nguồn đầu thật toàn thời gian.

---

# 266 — SỰ THẬT bmE: entry = local TRS — "y=1.00" là QUATERNION W, aim ngực bị GIẾT

Log 16:13–16:14 (build 265) giải mã xong:
- `bmE41: (-0.14,-0.01,0|0.34,0.04,-0.13,0.93|1,1,1,0)` — 48-byte entry =
  **[pos(3) pad | QUAT(4) | scale(3) pad]** — quaternions unit-norm, scale 111.
- Tri (12,28,44) = (pad, **quat.w**, pad) — quat.w ≈ 1.00 khi xương chưa xoay
  = **điểm phục vụ hằng số feet+(0,1.00,0) = AIM NGỰC** (mọi log aimHead
  off=(0.00,1.00,0.00) src=9). Toàn bộ "compose 264/265" là ảo giác quat.w
  ("feet+0.97 khớp head 3cm x/z" là cộng 0 — tất yếu).
- bmYScan 265 đọc +28 = quat.w (không phải pos.y) — đã sửa +4 (f[1]).

## Build 266 — FORWARD KINEMATICS chuỗi xương thật
- **ffBmFk**: đi chuỗi parent `t1=*(node+0x10) → parent=*(t1+0x90)`; mỗi cấp
  đọc entry local TRS qua `S=*(T+0x38); idx=*(u32)(T+0x40); ri=matrixIndices[idx]`;
  **world = feet + Σ R_parent·pos_local, R tích luỹ quaternion** — đúng cách
  engine dựng xương. Anchor bắt buộc: chuỗi phải kết thúc tại parent vô danh /
  không-resolve (entity transform) — truncate giữa xương = REJECT (không đoán).
- **Chống giả lập siết chặt**: FK BẮT BUỘC đồng ý ≤0.50 m với head đo được
  (≥2 tick rời) mới serve — compose không bao giờ được tin mù; sai thì HOLD.
- Xoá toàn bộ recipe-sweep (nguồn của hằng số ngực). Probe thêm `bmChain:` dump
  từng cấp (pos+quat) + `bmPY(localY)` bản đồ 108 entry thật.

## Cảnh báo người dùng
Build 265 đã aim vào **ngực** (hằng số feet+1.00) — đúng như bạn báo. Build
266 xoá nó hoàn toàn; nếu FK chuỗi xương khớp đo đạc → aim đi theo đầu thật
của game; nếu không khớp → giữ yên (không bao giờ aim sai).

---

# 267 — bmChain 266: walk parent sai đối tượng — FK 2 đường + chuỗi node TÊN

Log 19:17–19:18 (build 266):
- `bmChain: L0/ri41(-0.14,-0.01,0|q0.25,0,0.11,0.96) REJ(lv=1 anchor=1)` —
  chuỗi parent CHỈ 1 cấp. Nguyên nhân: `ffBoneMatT` đi node+0x10 → t1
  (managed) → t1+0x10 → T (native); trs sweep xác nhận **parent=+0x90 trên
  NATIVE (T)** — 266 walk `t1+0x90` (managed) → sai đối tượng.
- `bmPY(localY)` thật: entry 0=8.57 (armature root), 91=0.60, 6=0.36,
  43/44=∓0.08… — xương local offset nhỏ, chiều cao đầu TÍCH LUỸ qua chuỗi
  parent (bắt buộc FK, không có entry nào là "y đầu" tuyệt đối).
- Dict 18 node resolve ổn định (bone_Root…bone_Neck, bone_Head). Aim thật
  đang phục vụ qua track (hSrc=track dy 1.18–1.38) — hết hằng số ngực ✓.

## Build 267 — FK 6 ứng viên, đều chứng minh trước khi serve
- **c0**: walk parent trên NATIVE `T+0x90` (đúng trường trs xác nhận).
- **c1**: walk parent trên managed `t1+0x90` (giữ làm đối chứng).
- **c2–c5**: chuỗi node TÊN từ dict `Player+0x16B8`:
  bone_Root→bone_Hips→bone_Spine→bone_Neck→bone_Head;
  Root→Bip01→…; bone_Hips→…; bone_Spine→…
  (mỗi node đọc entry local TRS thật qua transformIndex → matrixIndices).
- Compose: `W = feet + Σ R·p_local` (R tích luỹ quaternion), anchor = entity.
- **Chứng minh**: ứng viên phải đồng ý ≤0.50 m với head đo được ≥2 tick rời
  mới serve; đo đạc tươi mà compose lệch >0.85 m → hạ cấp (teleport/respawn).
  Không ứng viên nào chứng minh → HOLD. Không bao giờ phục vụ điểm chưa chứng.
- Probe 60 s: `bmNode <tên>:` entry + local pos + quat (BẢN ĐỒ XƯƠNG đầy đủ),
  `bmWalkN/M:` chuỗi thực đi được, `bmPar:` con trỏ parent ở T+90 vs t1+90.

## Ghi nhớ
Đoạn aim trong log 266: hSrc=track err 0.4–11°, hằng số ngực đã biến mất,
hold khi chain foreign (headMiss lat 30–64 m) — đúng an toàn. 267 lấp lỗ
phủ đo (FK chứng minh) thay vì hạ chuẩn an toàn.

---

## Log 19:38–19:39 (build 267) — named chains ALMOST solve it; the ~0.68 m
## top level; build 268 = m_boneRoot + matrixIndices parent links

**Decisive observations (per-target and boneFK tables):**

1. **c0/c1 dead** (`hasPos=00`, walk ticks `w0=0`): BOTH parent-pointer
   walks (`T+0x90`, `t1+0x90`) resolve NOTHING — the pointer field is not
   a parent (confirmed by dump.cs: `TransformNode = {transform@0x10,
   m_rawChildren@0x18}` — children, not parent!).
2. **Named chains C2–C5 resolved EVERYWHERE** (`lkN` all 239/239) and
   **c3 (Root/Bip01/bone_Root/bone_Hips/bone_Spine/bone_Neck/bone_Head)
   composes within 0.04–0.13 m of the MEASURED head on X/Z** — but every
   chain is **short on Y by a near-constant ~0.68 m** (dy 0.66–0.78 vs
   measured dy 1.28–1.38). The named bones' local quats are RIGHT; the
   chain is MISSING its top level(s).
3. `bmPY` shows the tall entries: e0 y=8.57 (scene-root-ish, reject),
   **e91 y=0.60**, e6 y=0.36 — and note **91+6 ≈ 0.96 = hip dy 0.97**:
   the missing top level is real, named-root's local y ≈ 0.60–0.68.
4. `bmPar`: `T+0x18 = 0x1457C0390` — a real heap list pointer (consistent
   with `TransformNode.m_rawChildren`).
5. Match log: `hasMeas=0000000` — measurement sources (hitbox chains)
   returned nothing almost all match ("aimProbe: pairs +0x710>nil",
   trk "at>30" / dy≈-11 m = torn/stale), so the FK proof gate could not
   accrue (measAgree needs a measured head). Everything correctly HELD.
   ladder=0/39+31 proven exits.

**dump.cs groundwork (both anchors read):**

- `TransformNode (15937) = {transform @0x10, m_rawChildren(List<Transform>)
  @0x18}` — no parent field on the node.
- **`UIAvatarBoneNodeAdapter = {m_BoneNodeDic @0x10, m_boneRoot(Transform)
  @0x18, m_emptyNode @0x20, m_inited @0x28}`** — the bone-helper object
  (Player+0x16B8) layout matches EXACTLY: **helper+0x18 = the rig-root
  managed Transform** = the level ABOVE the named bones.
- The OLD Fl0rk `compose()` (ffBone2Diag) walks **`ti = matrixIndices[ti]`
  (int32, -1 = terminator)** — matrixIndices is a PARENT-LINK chain over
  the entries, not just a remap. Its results sat at dy 0.15–0.42 (the
  walk terminates early or the anchor differs) — never served.

## Build 268 — the grounded top level + the parent-link probe

`dd…` — all fixes grounded in dump.cs + the game's own links:

1. **`ffBmRootLevel`** — helper+0x18 (m_boneRoot) → managed Transform →
   entry = the rig-root local TRS (dump.cs UIAvatarBoneNodeAdapter).
2. **Candidates c6–c9 = m_boneRoot PREPENDED to the 4 named chains**
   (root→bone_Root→…→head; root→Root→Bip01→…→head; …). If the missing
   ~0.68 m is the rig-root's local offset, c7 composes to the measured
   head EXACTLY and the proof gate (2 ticks + measAgree 0.50 m + band)
   confirms before anything serves. FK_NCAND 6→10.
3. **REJtop widened** (±3.0 xz, y −2…4) — the proof gate is the real
   safety; the heuristic no longer blocks a legitimate top level.
4. **Probes**: `bmRoot:` (m_boneRoot entry TRS), `bmNodes:` (7-node
   one-liner), **`bmHop:`** (the matrixIndices parent-link chain from the
   head's own entry with every hop's TRS — the exact Fl0rk walk). Probe
   now ALSO fires **once per NEW entity** (capped 12) so any paste
   captures the skeleton map.

**Verification ladder (unchanged, anti-fabrication intact):** candidate
serves only after 2 distinct ticks of agreement AND measAgree (≤0.50 m vs
a live measured head, mAge<12) AND band (dy 0.28–2.35, lat ≤0.50); fresh
measured divergence demotes; fail → HOLD. No constants added: every level
is a game-produced local TRS composed through real quaternions.

**If 268's c6–c9 prove**: aim serves the true head everywhere chains
fail (FK needs measurements only to PROVE, not to serve). If not: the
bmHop chain (every hop's entry + terminator) pinpoints the exact walk
the game's own Fl0rk compose performs, next fix is mechanical.

---

## Log 20:07–20:08 (build 268) — THE SMOKING GUN: the game's own parent-link
## chain; build 269 = chain-up compose (the real FK)

**The `bmHop` line (20:08:03) revealed the ENTIRE skeleton data structure:**

```
e38(-0.04,0,0|…) → e37(-0.12,-0.02,0|…) → e9(neck) → e8 → e7(spine)
→ e6(hips, z=0.55) → e4(Bip01) → e3(bone_Root) → e2(Root, SCALE 1.49)
→ e0=(60.75,12.12,22.21 | yaw quat (0.14,-0.64,0,0.75)) → end -1
```

**Entry 0's local pos IS the entity's WORLD position** — measured on
device: e0.pos=(60.75,12.12,22.21) vs feet=(60.7,12.1,22.2), and
bmPY `0=12.12` == feet.y. **e0.quat = the world yaw.** The chain is:
matrixIndices[i] = the PARENT entry (int32, −1 = root); every entry is a
full TRS — pos + unit quat + SCALE (e2 carries s=1.49!). The head node's
own entry (T+0x40) starts the walk and it terminates in the WORLD itself.

**Why every earlier compose was short by ~0.68 m (fully explained):**
my named-chain compose went top-down from a feet anchor but (a) skipped
the Root level's **1.49 scale** and (b) never included the world level
e0 (position + yaw). Hand-computing the TRUE chain on the logged data
(bmHop values, scale included) gives head=(60.52,13.34,22.48) →
dy=1.22, dx=-0.23, dz=+0.27 — exactly the measured head range (log shows
measured dy 0.87–1.63, dx/dz up to ±0.4 depending on stance). The old
Fl0rk compose's rotation also had sign errors in y/z components.

**Also in this log:** measured heads FLOW now — `posePos +0x710>+0x104`
gives real heads with real X/Z (dy=1.37 dx=-0.09 dz=-0.01; dy=1.63
dx=0.41 dz=-0.15; DOWN stances dy=0.87–0.94), `hasMeas=1(0.0s)` appears
in boneFK, `posePos credited=74` (credit mechanism), and the aim LOCKED
and steered at real heads (`lock: ngthinhuyy>< … hSrc=track err=1.0deg
wrote=1 … aimT==headBest`). The FK candidates were the only wrong thing.

## Build 269 — ffBmChainUp: the game's own computation, zero constants

1. **`ffBmChainUp`** — starts at a node's own entry (T+0x40), applies
   each level's FULL TRS (pos + quat + **scale**) following
   `ti = matrixIndices[ti]` until −1. The result IS the bone's world
   position (the chain root carries the world transform). **No feet
   anchor, no fabricated constants — pure game data + standard quat
   math.** Terminal entry verified against the entity's own feet
   (≤2.0 m) so a foreign/unanchored list can never pass.
2. **Three independent candidates**: c0 = head node (Player+0x720),
   c1 = dict bone_Head node, c2 = second head transform (Player+0x718).
   Each goes through the unchanged proof gate (2 distinct ticks +
   measAgree ≤0.50 m vs a live measured head + band 0.28–2.35/lat≤0.75).
3. **Band fixes grounded in measured data**: removed the `hypot>0.012`
   requirement (real standing heads ARE exactly over the column —
   `dy=1.34 dx=0.00 dz=0.00 stand`); lat widened to 0.75 (LM/leaning
   heads measured at 0.44).
4. Fixed `ffBmNodeLevel` never writing `*outRi` (the ri0 probe artifact);
   new `bmUp0:/bmUp1:` probe lines log the chain-up result + level count
   + anchor distance.

**If c0–c2 prove against measured heads (they should match within
~0.05–0.15 m — same game data), the FK serves the TRUE head every tick,
for every proven enemy, independent of hitbox chains.** Any divergence
from a fresh measured head demotes it; unproven enemies HOLD (never a
wrong serve).

---

## Log 20:24–20:25 (build 269) — THE FK WORKS ON DEVICE; build 270 = aim-target
## ban enforced + proof-gate hardening for ALL enemies

**THE BREAKTHROUGH — the game's own skeleton math, validated on device:**

1. `bmUp0: OK lv=10 ad=0.00 head=(67.32,12.77,12.83) dy=1.29` — chain-up
   compose: 10 levels, world anchor EXACT (ad=0.00 m).
2. `boneFK: e=0x143826000 hasMeas=1(0.1s) c0=(...)dy1.26 ad0.00 a1/m1` —
   **a1/m1 = the composed head MATCHED a measured head on device.** The
   proof gate PASSED. `src=boneMatrix` then SERVED real heads:
   `boneHead: Tougn1M1@8k head=(1.90,9.51,86.03) dy=1.16 lat=0.25
   src=boneMatrix (headNode matrix)` — real X/Z lean (0.25–0.33 m), not a
   fake 0.00 column. Three serves in 25 s.
3. c0 == c1 identically on every entity (two independent head-node
   paths agree to 0.00 m) — the skeleton compose is CONFIRMED correct.
4. Transient anomalies (e.g. dy=0.11 during an animation transition) are
   rejected by the band check — no wrong serves observed.

**Remaining blockers found in the same log:**

- `cfg.aimBone` branch in the aim target (FFCheat.mm): `ab==1 → tgt =
  chestPos` (a 0.72×-synthesized point) and `ab==2 → worldPos+0.90` (a
  FIXED HEIGHT constant) — the literal "aim vào chest / chỗ cố định" the
  user BANNED. The lead was already neutralized (#250) and aimT==headBest
  in the logs, but this branch could steer the target to the chest.
- FkSlot table (8 slots, FIFO eviction) < 14 entities → proof progress
  wiped before the second agreeing tick (a1/m1 → a0/m0 cycling).
- measAgree window 12 s < the intermittent cadence of posePos
  measurements → second agreement tick often never landed.
- c2 (Player+0x718 chain) composed dy 0.66–0.86 = CHEST level — close
  enough to a crouched measured head (≤0.50 m) to risk false-proving.

## Build 270 — the ban enforced + proof that survives

1. **AIM TARGET = REAL HEAD, PERIOD (FFCheat.mm)**: the cfg.aimBone
   branch is DELETED — `tgt = best.headPos` unconditionally. No chest,
   no fixed height, no column — the user's explicit standing order. When
   no real head exists, the ladder holds (writes nothing).
2. **c2 candidate REMOVED** (chest-level false-prove risk). Only the two
   verified head-node paths remain.
3. **c0/c1 mutual cross-check**: the two paths must agree ≤0.25 m or
   neither proves (unusual skeleton → hold, never a wrong serve).
4. **FkSlot 8 → 32 + LRU eviction** (least-recently-updated): proof
   survives across 14+ entities.
5. **measAgree window 12 s → 30 s** — safe because the fresh-demote
   (<3 s, divergence >0.85 m) still demotes instantly, and a stale
   measurement of a MOVED enemy fails the 0.50 m distance anyway.

**Expected next log**: `boneFK … c0=(…)dy1.2x a2/m2` on many entities,
`boneHead … src=boneMatrix` serving per target, and aim locks whose
`aimT==headBest` is the true head (real lat 0.0–0.4 m) — the aim at the
REAL moving head on every enemy, with holds wherever no real head exists.

---

## Log 20:38–20:39 (build 270) — THE AIM TRACKS THE REAL MOVING HEAD;
## build 271 = structural proof (Tier B) so EVERY enemy gets it

**Build 270 confirmed working end-to-end on device:**

1. `boneFK: e=0x142A5D000 hasMeas=1 c0=(…)dy1.27 ad0.00 a4/m66` then
   `a30/m92` — the proof gate accrued massively (32-slot LRU + 30 s
   window worked). c2 = `-` everywhere (chest risk removed).
2. **The aim locks onto the REAL head and fires**: `aim(245) lock:
   yêu..ai,đây … aimT=[-8.5,13.4,85.4] headBest=[-8.5,13.4,85.4] …
   err=0.4deg … hSrc=meas` — crosshair ON the head at 0.4° error.
   `aimHead: Ôɴɢ ᴋẹッ … spd=3.4m/s … src=9` then lock lines with
   `aimT==headBest`, `f=1 a=1 wrote=1` while the enemy RAN at 3.4–3.5 m/s
   — the aim followed the real, moving head through stance changes
   (dy 1.12–1.44 real variation) and the user killed the engaged enemies.
   Safety gates all observed firing: head-jump rejection, eye-jump
   rejection, torn-pivot hold.

**The one remaining gap — enemies that never get measured heads:**
`boneFK: e=0x142ADA000 hasMeas=0 c0=(22.00,10.02,89.61)dy1.13 ad0.00
a0/m0` — a PERFECT compose starving at a0/m0, because the measured
reference (tracker sTrk) only ever holds the CURRENT aim target and
posePos answers "foreign" for most bodies (lat 23–79 m reads rejected).
The FK is the only per-entity true-head source, but Tier A demanded an
external measured head per entity — circular.

## Build 271 — Tier B: structural proof (real coordinates, never fabricated)

The composed point is NOT a simulation: it is THIS entity's own skeleton,
composed by the game's own algorithm, anchored at THIS entity's own
world transform (ad measured **0.00 m** on device), cross-checked by two
independent head-node paths (c0==c1, 0.00 m apart), inside the head band.
Tier B serves it ONLY when ALL of the following hold:

1. **Algorithm proven ON DEVICE**: the chain-up compose matched REAL
   measured heads (≥3 agreeing ticks each) on **≥2 distinct entities this
   session** ("confirmed on a second entity" bar) — `P%d` in the boneFK
   line. Observed this session: a4/m66, a30/m92, m99 — far past the bar.
2. **Per-entity structural proof**: world anchor ad ≤0.35 m (measured
   0.00; torn feet → ad huge → auto-hold), c0/c1 cross-check ≤0.25 m,
   head band (dy 0.28–2.35, lat ≤0.75), for **≥3 distinct ticks**
   (`sN%d` in the boneFK line).
3. **No contradiction**: any measured head within 30 s that disagrees
   >0.85 m blocks the serve AND resets the structural proof to 0 — a
   wrong serve remains worse than no serve. Corpses/knocked bodies whose
   composed dy falls outside the band never accrue (verified: corpses
   compose dy 0.07 → held).

Tier A (per-entity measured agreement) remains first choice; Tier B only
fills the hasMeas=0 starvation the measurement sources cannot cover.
Expected next log: `P2+ sN3+` with c0 serving on previously-starving
entities, and aim locks on ALL enemies with `hSrc=held/meas` and
`aimT==headBest`.


## Log 21:00–21:01 (build 271) — Tier B confirmed working

- `boneFK: … P4 sN99 c0=(…)dy1.29 ad0.00 a99/m99 c1=(…)a99/m99` on multiple
  entities — the structural-proof path serves on real skeleton data with
  zero contradiction; aim locks `aimT==headBest` err 0.3–2.8°, `hSrc=meas/held`;
  kills landed on Mèodden119 / top1tg8t9m2 / HoaDa8Y5S5Y7 / XuKa4F1n8.
- Perf baseline from the same log: `perf: up=0.84–13.56ms reads=30677–110775/s`
  — every read is one `vm_read_overwrite` syscall, and the two matrix-chain
  walks (`posExtIdx`, `ffBmChainUp`) issued 2 syscalls PER HOP. The diagnostic
  probes were ~85 % of log lines.

## Build 272 — PERFORMANCE (user request 21:02: faster reads + processing,
## ESP/aim 60 Hz smooth near GPU rate, tighter head tracking, remove
## redundant logic)

1. **Bulk walk + topology cache — `posExtIdx`** (the ESP position walk):
   the 48-byte TRS entries live in ONE contiguous `list` array and the parent
   links in ONE int array `idxs`. Cold resolve now reads the idxs block once +
   the list block once (2 syscalls vs ~25–40). The resolved topology
   (list/idxs pointers + parent-index chain, stable per living transform) is
   cached 1 s → a warm walk is **ONE vm_read** (was 2/hop). Compose math is
   byte-identical (`ffPosComposeBuf`); every original guard (quat norms,
   finite, |x|/|z| ≤ 2000, y band) still runs on the composed result — a stale
   or torn cache can only fail them and fall back to the original per-hop
   loop (kept verbatim). 24-slot cache, atomic_flag spinlock (ESP + aim queues
   walk concurrently); torn slot ⇒ failed read ⇒ fallback, never a wrong serve.
2. **Bulk walk + topology cache — `ffBmChainUp`** (the head-bone FK): same
   treatment, node-keyed 32-slot cache, `ffFkComposeBuf` byte-identical math
   (correct-sign rotation, terminal-vs-feet anchor ≤ 2.0 m kept). ~27 syscalls
   per call → ~1 warm. This is the path behind `boneFK … c0/c1`.
3. **Diagnostic gate `FFDiagVerbose()`** (FFOffsets.h, default 0 → compiler
   strips the calls): gated natBox239 ent/LOC, headBox SYNTH/cands, bone2/
   bone2V/bone3 sweeps, boneMatProbe + bmE/bmPY/bmNode×7/bmWalk*/bmPar/bmRoot/
   bmNodes/bmHop/bmUp0/1 (22 lines per new entity), chase#/TR-flt/NAT-flt,
   aimProbe (3-line dumps + hunts), boneMapDiag, corpse lines, aimPivot.
   Cadence cuts: viewDiag/espDraw+espK 2 s→5 s, aimCore/aimChk/aimView 4 s→8 s,
   aimFoc 5 s→10 s, aim-idle 2.5 s→4 s. KEPT at 1 Hz: aim lock + aimHead +
   headTrk (the verification lines) and the 10 s `perf:` line.
4. **Aim clock → GCD 60 Hz on FFAimQueue** (was NSTimer on the MAIN run loop,
   which jitters with drawRect/UIKit): same 60 Hz, same per-tick aim math and
   gains, fires with 1 ms leeway independent of the main thread; serial queue
   makes the old single-flight guard structural.
5. **ESP pump → 120 Hz GCD** (was 60 Hz) with frame-hash skip kept: static
   scene = one cheap hash per tick; moving scene = drawRect fed twice the data
   rate (half the latency on 60 Hz panels, true 120 on ProMotion). Compensated
   so the read budget does NOT grow: posDiv/hp/ads/warm divisors all doubled —
   same positions/HP per second, fresher presentation.
6. Redundant-logic audit: ffGraphHunt/ffNodeDump/ffHeadHunt already empty
   stubs (`FF_DIAG_BONES 0`); FFBoneReal has zero log calls; aimBone/c2 paths
   removed in 270 stayed removed.

Expectation on device: `perf: up=` drops well below 1 ms typical, `reads=`
falls by roughly an order of magnitude (warm cache) while ESP/aim run at
display rate; log volume down ~80 %; aim lock + aimHead + boneFK + perf lines
remain for verification.

## Log 21:45–21:47 (build 272) — diagnosis of the user's 7 bug reports

- **FOV ring wander**: `aimFoc: focK=1.05 (focal 359→377) … 0.98 (359→352)` — the
  sFocK self-calibration drifted the effective focal DURING play; scope
  transitions (`scope zoom on/off`, `scopeZoomHold` decay) moved the live
  focal/zoom the ring was computed from → "tự nhỏ lại, mở scope nhỏ xong từ
  từ hồi".
- **Aim dies permanently**: `fireDiag: sf=0x0 bad (klass=0x10BFAB430, sfOff=-1)`
  and `scene=0x0 bad` — readFireState returned NO forever and NEVER re-ran
  classScan (cached klass stayed non-zero) → trigger dead → engage gate never
  opens ("mất aim không ăn nữa luôn nhưng đa số vẫn ăn"). Post-death:
  `eye: y=652.66 src=pose pose=-1 … eyeOK=0` stuck forever — garbage world-Y
  passed the old `y<2000` bound.
- **Gray-dead state persists across rounds**: Mayarchas e=0x147C0B000 —
  `espDraw dead=1` + `alive-rej=1` the ENTIRE log while `boneFK … P4 sN99`
  proved its skeleton alive and it TELEPORTED with the team at the round
  change (21:45:57). Root cause: FFDeathLatchClearAll only fires on
  matchInstance change — ROUNDS within a match don't change it; the recycle
  byte + death latch are keyed by the pooled ADDRESS which survives rounds.

## Build 273 — the seven fixes (user request 21:47)

1. **FOV never changes during play**: `aimRadiusPxForFov` now LATCHES the hip
   focal once (re-latches only on resolution change) — the drawn ring and the
   aim cone are constant pixels from spawn to match end, scope open or not.
   sFocK adaptation + aimFoc log REMOVED (focal used exactly as read).
2. **Aim never dies again**: (a) readFireState SELF-HEALS — sf/scene bad →
   cached klass dropped, classScan re-resolves immediately; (b) ENGAGE ON FOV
   PRESENCE — the trigger gate moved AFTER the candidate scan: any measured
   enemy inside the FOV ring engages the aim by itself (fire/ADS still engage
   too); idle only when neither trigger nor in-FOV enemy exists.
3. **Eye garbage fixed at the root**: every world-Y sanity bound tightened
   2000→300 (map y observed 28–42 — garbage 652.66 can no longer plant); the
   eye keeps its last good value when the local body read is torn.
4. **Gray ESP / aim-reject across rounds fixed two ways**: (a) MOVEMENT IS
   PROOF OF LIFE — a latched-dead/recycle-flagged body whose position moves
   >1.2 m between pos ticks has its latch cleared + charDead=NO (and movement
   outranks a stale roster isDead byte for 3 s via FFDeathSlot.mvAliveAt);
   (b) ROUND-CHANGE DETECTOR — ≥2 bodies teleporting >25 m in one pos tick =
   new round → FFDeathLatchClearAll + charDead/alive/headMeas/posCache reset,
   fresh reads re-derive the real state within a tick.
5. **Tighter head lock**: center-hold deadband 2.5→1.2 px, snap floor
   1.0→0.6°, band gains 0.80→0.85 / 0.60→0.68, head-ladder cadence widened
   (<60 m every tick, <120 m every 2) — fresher heads, smaller residual.
6. **Touch/gyro interference filter**: while NOT firing, if the camera rotated
   >2.5° away from our last commanded value, a finger/gyro is on the view —
   the steer YIELDS 0.15 s and resumes from the current view instead of
   fighting the thumb (the fight was the shake). During fire it keeps steering
   (recoil excluded by design).
7. **Obsolete/heavy logic removed**: the ~500-char aimCore dead-status line
   (managed get_method MISSING / il2cpp syms / "external reader impossible" /
   "sweep done, 0 candidates" ×2 / "sw=closed … fa=closed") replaced by a
   one-liner; boneHead/bones: nodeDict/danceProbe/posePos-MISS/camLoop logs
   gated behind FFDiagVerbose; eye line 8/2 s→30/12 s; posePos summary 20→45 s.

## Log 22:13–22:14 (build 273) — verified + one rejected behaviour

- Working as designed: FOV ring constant (`fovPx=85`, `foc=359` the whole
  session), `deathLatch CLEARED by movement` lines, `round change: 2 bodies
  teleported — death latches + stale caches cleared`, trigger healthy
  (`fireDiag: fb=1 … cb=1 → fire=1` on real shots, `adsEdge ads=1` on scope),
  aim locking real heads err 0.1–2.9°, `perf: up=0.35–5.43ms reads=41–75k/s`.
- REJECTED by the user: build-273's engage-on-FOV-presence — the log shows
  `f=0 a=0 wrote=1` on every lock line (the aim steering the crosshair while
  simply running around). User order 22:15: "Sửa aim aim chỉ bắn hoặc mở
  scope thì mới aim".

## Build 274 — aim engages ONLY while firing or scoped

- Engage gate restored BEFORE the candidate scan, trigger-only:
  `engageTrig = trigFire || holdFire || (trigAim != 0)` — firing (incl. the
  0.15 s semi-auto burst hold) OR scope/ADS open (trigAim: m_bSighting /
  aim-button-held), scope UNCONDITIONAL (not behind aimOnAds — the user's
  order makes it a hard rule).
- When neither: `[reader ffSetAimLock:0]` releases the lock → the assist
  watchdog hands the game's own aim catch straight back (≤0.4 s) → no
  steering, no lock dot, no assist-yield while running around.
- Build-273's post-scan engage gate deleted (dead code under the trigger-only
  early return); 273's trigger self-heal, FOV latch, death-latch movement
  self-heal, round-change reset and eye bounds all retained.
- Idle line: `aim(254) idle: fire=%d ads=%d hold=%d — aim runs only while
  firing or scoped` (4 s cadence).

## Log 22:34–22:37 (build 274) — root causes found

The user was ALIVE and tapping fire (semi-auto: `holdFire` bridges each tap,
`Aim scan:` lines prove the engage gate opened on every tap) — and the aim
was killed EVERY time by two things visible in the log:

1. `Aim scan: … coneRej=1 … nearCone=e  dien  k15 d=172px` — the 78 px FOV
   ring rejected the real head at 85–232 px from the crosshair ("giới hạn
   lệch" the user ordered removed).
2. `aim(245): camera 113.8m from local body for 54s … camMoves=0 — aim
   gated` repeating for 216 s straight — the camera read froze at
   (118.3,5.1,119.9) mid-match (camera object destroyed/recreated by a
   death+respawn; `_camCalibrated` stayed YES so nothing re-ran calibrate),
   and the gate's own comment says a FROZEN read and a SPECTATING camera
   "need opposite handling" — but the code returned for both.
3. `aimHead: … spd=0.0m/s … lead=(1.60,0.23,4.43)` — tracker-ring garbage
   velocity kept a multi-metre "lead" alive on a standing enemy.
4. `deathLatch CLEARED by movement … moved=1.6m` + `dead=1` flapping — a
   single transient recycle/roster byte latched a live enemy dead.
5. `ESP boxes=0 ↔ boxes=1` with `oob=1` — the box top above the screen
   dropped the WHOLE box.

## Build 275 — head aim accuracy + deviation limit removed + ESP modernised

AIM (user: "Sửa aim để aim head chính xác chuẩn xác hơn, xoá bỏ giới hạn lệch"):
- Cone/deviation limit REMOVED from the candidate gate: any REAL measured
  head (measurement-or-hold rule untouched) that projects in front of the
  camera is lockable, wherever it sits on screen. The FOV ring stays a
  VISUAL only (size never changes in play — standing order). In-front guard
  added (behind-camera VP mirror coordinates are never locked — wrong serve
  is worse than no serve). `coneRej` in the scan log renamed `outRing`
  (diagnostic only).
- Large-residual acquisition: step cap raised to ~7°/tick while the error
  is >0.12·focal (small corrections keep the smooth cap) — fast, still smooth.
- aim(245) gate: FROZEN camera (camMoves=0) far from a LIVE body (hp>0,
  body moving) is a stale READ, not a spectate → `forceCameraReprobe`
  (recalibrates camera + VP — the log showed vpOff move 0x100→0x30C
  mid-match too) and the aim pivots on the live body instead of gating.
  Only a MOVING far camera (real spectate) or hp=0 still gates.
- Standing enemy → zero lead: if the aim point has not moved for 0.25 s the
  velocity EMA is zeroed regardless of the tracker ring (kills the
  `spd=0.0 lead=(1.60,0.23,4.43)` garbage and lets the center-hold engage).
- touchHold (273) fix: the game integrates only a fraction of each commanded
  step, so actual camera ≠ commanded BY DESIGN — the old >2.5° test flagged
  the aim's OWN steer as a finger and yielded constantly (the 22:13 log's
  "assist YIELDS while steering"). Now only camera motion that is NOT our own
  commanded direction yields.

ESP (user: "cải tiến code core esp và draw esp hiện đại logic thông minh mượt mà"):
- Smart box top: the box top is the REAL measured head when a fresh one
  exists (stand 1.34–1.91 m / crouch ~1.1 m / prone ~0.55–0.8 m); the old
  fixed +1.62 m remains only as fallback (never a made-up head).
- No blink: projection hiccup (non-finite / tiny / off-screen) keeps the
  last good box for 0.35 s via a per-player latch (espGrace counter in the
  log) instead of dropping it.
- Edge clamp: a box that still touches the screen is nudged into view
  (was: whole box dropped once the head left the screen by 100 px).
- Smoothing: box rect eases toward each new frame (α=0.5, >140 px jump =
  teleport → snap) — no more vibrating boxes.
- Death anti-flap (FFDeathDecide): latching dead now needs TWO consecutive
  dead observations (symmetric with the alive path) — a one-tick recycle/
  roster byte can no longer grey-out and revive a live enemy.
- Frozen-eye detector 4 m/2 s → 1.5 m/2 s (a walking player now triggers
  the derived-eye fallback instead of running on a frozen camera).

Build: clean, 0 errors 0 warnings; deb 161484 B.

## Build 276 — scope engage survives dead trigger reader + fire-state wipe-loop killed + close-range ESP no longer blanks (07:21 log)

Log [07:21:54–07:23:52] (275) was recorded in the training/lobby island — constant respawns, local HP flapping 0↔200, teleporting camera. Three root causes, all pinned by code forensics:

### P0 — aim dead the whole session despite 4 scope opens
`fireDiag: sf=0x0 bad (klass=0x1287BDCA8, sfOff=-1) — re-resolving` every 5 s, `classScan → 0x1287BDCA8` every 2 s, `rosterDiag k=0x0`, `aim(254) idle: fire=0 ads=0 hold=0` throughout, zero "Aim scan" lines. Mechanism: UIBaseScene.Instance is NULL outside a real match → FFStaticFieldsOfClass' Instance-name check fails → sSfOff stays −1, fallback klass+0xB8 reads 0 → the sf-bad AND scene==0 paths both WIPE `sFbKlass=0; sUIBKlass=0; sSfOff=-1; sFbLast=0` → classScan re-finds the same (correct!) klass 0x1287BDCA8 → stored → wiped again → infinite loop. Same loop started at 22:37:16 right after the 22:34 match ended — confirms the "Instance NULL outside a match" trigger. Matrix scope zoom WAS observable (`scope zoom on: Z=2.16`, scopeDiag `last=3.60`, ads=0) but engageTrig never saw it.

Fixes:
1. **FFCheat engageTrig** — `scopeByZoom = [reader scopedViewActive]` (focal > 1.02, derived from the observed VP matrix — a measured signal, per the user's unconditional "mở scope thì mới aim") → `engageTrig = trigFire || holdFire || trigAim || scopeByZoom`. Scope now engages aim even when the trigger reader is dead. Idle log gains `z=%.2f`.
2. **readFireState sf-bad** — validate the klass by its own name (K+8..+0x38 content == "UIBaseScene", same window classScan uses) before destroying it: valid → KEEP klass/sfOff, log once/15 s "UIBaseScene.Instance/static not ready … lobby/training? fire waits for the match, scope engage stays active", return NO; wrong name → wipe + rescan (genuine stale klass); unreadable → keep (fail-safe, worst case = old behavior).
3. **readFireState scene-bad** — `scene == 0` is the lobby/training gap, NOT a dead klass: keep klass + sfOff, log once/15 s, return NO. Only non-NULL garbage wipes + rescans. Recovery on first match frame is now instant (no 2 s loop), and rosterEnsure keeps its klass (rosterDiag k was 0x0 purely because of the wipe-loop).
4. **FFStaticFieldsOfClass** — one transient bad read no longer resets a working sSfOff (3 consecutive failures → re-probe); kCand extended {0xB8,0xB0,0xC0,0xA8,0xC8,0xD0,0xA0,0xD8,0x98,0xE0}.
5. klass=0 fireDiag message updated: "scope engage stays active".

### P1 — ESP blanking in close-range fights (`ESP blank: players=13 vpStale=0 why=2`)
why=2 = project() `z < 0.5` (behind / too close). When the camera pose was rejected (div>25°, why=7) the derived eye = localPos − fwd·8 (8 m BEHIND the player) — every enemy closer than 8 m projected behind the eye → blank/tiny. The code's own comment says the TPS camera orbits at 1.5–3.5 m → derived eye moved to 2.5 m.

### P2 — `deathLatch CLEARED by movement` spam (30+/2 min)
FFDeathSlot gains mvLogAt; the CLEARED log is throttled per entity to 1/5 s (unlatch behavior unchanged).

All standing invariants held: no fabricated coordinates, no lead offset on aim point, scope/fire-only engage (scope detection via measured zoom = the user's own unconditional scope order), visual-ring-only aimFov, wrong-serve-worse-than-no-serve.

## Build 277 — aim faster onto the head (esp. moving enemies) + aim ONLY at heads inside the FOV ring

10:01 log (276) showed the aim locking heads FAR outside the drawn ring — `scr=(6653,64) err=44.9deg`, `scr=(66,247) err=40.6deg`, `scr=(-135,208)`, `dist=39m` — and every lock started with a 15–45° residual. The game integrates our aim-quat write at ~4.6°/tick (aimChk: small commands land exactly, `dView=0.0`; large ones are clamped, `dView=33.2 / -82.8`), so catch speed was bounded by the STARTING residual, not by the loop. Both user asks are solved at the source:

1. **HEAD-IN-FOV-RING ONLY** (user: "aim chỉ aim với các địch có head ở trong vòng fov"). The ring is a HARD GATE again: a candidate is lockable only while its MEASURED head projects inside the same circle the overlay draws (fovPx from aimRadiusPxForFov — one function feeds both, hip space = same angle scoped or hip-fire). The current lock keeps a 1.15× anti-flicker band; a NEW lock must be strictly inside. The user's aimFov setting still drives the ring size (= this gate). Engage unchanged (fire/scope only) — the gate decides WHO, never WHEN. 275's "deviation limit gone" is refined: no angle-based deviation limit, but ring containment (explicit newest order) decides lockability. If no in-ring head exists while engaged → no steering (wrong-serve-worse-than-no-serve).
2. **FASTER CATCH** — with the gate the starting residual is ≤ ring radius (~7.5° half-angle) instead of 15–45°, so the game's own ~4.6°/tick view integration lands the crosshair in 1–3 ticks. Plus: **moving targets get full gain sooner** — when the MEASURED velocity EMA > 0.8 m/s the gain band thresholds halve, so a running enemy's re-opened residual closes at gain 1.0 within a few px (gain on the LIVE measured residual only — the #250 no-lead-on-aim-point ban stands; the point stays the measured head coordinate). And the per-tick step floor raised 2.9→5.7°/tick for configs with a low aimMaxTurnRate.
3. Gates log label `cone-rej` → `ring-rej` (now a real rejection count).

276 fixes confirmed live in this log: fireDiag healthy in-match (fb/cb=1 → fire=1), scope zoom engage works (scoped=1), "UIBaseScene.Instance/static not ready … klass kept" only in lobby, deathLatch throttled, why=2 ESP blanks gone at close range (boxes=13 drawn=13).

## Build 278 — steering rewritten (slew-shaped crosshair motion, snap pin, anti-jitter damping), ESP draw rewritten (adaptive smoothing + clean instant exit), head coordinate more accurate on running/jumping/prone/sitting enemies

User order: "Cải tiến viết lại cơ chế di chuyển tâm lại để aim mượt mà nhanh chóng nhanh hơn mạnh hơn ghim chặt hơn vào đầu nhiều hơn, viết lại cơ chế draw để cũng mượt mà sửa lại để vẽ không còn bị giật giật cũng như fix esp lúc ra khỏi khung hình esp bị vẽ dầy dầy dít vô và một tí sau mới biến mất chỉnh lại clean draw khi esp ra khỏi khung không để dầy dầy dít, fix aim chặt hơn mượt hơn không giật giật nữa cũng như sửa để aim khi nhảy lên bắn hay bắn nhưng kẻ đang ngồi hay đang chạy chặt hơn sửa cơ chế lấy toạ độ đầu chuẩn hơn chính xác hơn ngay cả khi địch nằm hay ngồi hay chạy, nhảy đều check ra đúng chính xác mượt mà hơn."

### 1. Crosshair movement rewritten (FFCheat aimTickWork)
- **Full-residual close**: the old band gains (0.68/0.85/1.0 with band-edge speed jerks) are gone. The commanded step is the FULL live screen residual every tick (gain 1.0, capped by maxStepRad). The game's own integration is the rate limiter (measured 0.1–0.6 of each commanded step, never overshooting — #209/#210), so full-residual is both fastest and never overshoots from our side.
- **SNAP pin**: inside the snap radius (0.6°) the loop lands exactly on the head in one tick and pins — no tail, no orbit ("ghim chặt hơn vào đầu"). The shaper resets at the pin.
- **SLEW shaping (the new movement mechanism)**: outside the snap radius the commanded angular step may only CHANGE by maxAccel per tick (≈5.7°/tick ramp, reversal 2× faster) — the crosshair accelerates and glides instead of jerking ("mượt mà").
- **Oscillation damping**: repeated residual sign flips while the target itself is still = the loop ringing against the game's assist/recoil → the step halves for 0.12 s ("không giật giật"). Step magnitude only — never a sign-convention flip.
- **Own-jump tightening**: while the user is airborne (|ownVy| > 1.5 m/s) the ramp tightens (0.6×) and damping triggers earlier (2 flips) — the jump camera-bob no longer shakes the aim ("nhảy lên bắn … chặt hơn").
- Pitch-sign self-heal now triggers on the live RESIDUAL angle (residRad278) instead of the applied step (which is rate-capped and could never exceed 25°).
- Lock log gains `res=%.1f snap=%d damp=%d` — the new mechanism is auditable.

### 2. Head coordinate accuracy (prone / sitting / running / jumping)
- **Rung-8 rigid-body translation**: the aim's measurement cache stores a MEASURED (head, feet) pair. If the body moved since the measurement, the head moved by the SAME displacement — head_now = head_meas + (feet_now − feet_meas), bounded (fresh <3 s, displacement ≤ 12 m/s × age + 0.5 m, hard cap 6 m). Previously the coordinate was served AS-IS and only while it still sat on the body's unmoved column — any real movement froze the aim (hSrc=held) → "địch chạy là không bám đầu". This is exact rigid-body geometry composed from real measured entries (explicitly allowed), no prediction, no synthesized point (#250 respected). Jump / stand-up / prone-down are covered because the translation includes Y; a failed bound falls back to the old as-is + column-gate behaviour (wrong serve worse than no serve).
- **Source-switch de-jump**: when the head source switches (meas ↔ chain ↔ held) and the delta is a small source offset (2 cm–0.6 m) on a slow/still target (<1.5 m/s), the new point blends 50/50 with the previous — the crosshair no longer twitches between sources ("mượt mà hơn, không giật giật"). Teleports and fast movers are never blended.

### 3. ESP draw rewritten (FFOverlay.mm)
- **CLEAN EXIT**: the 275 edge clamp (pinning boxes INTO view at ±40 px) is GONE — it stacked ghost boxes on the frame edge while an enemy walked off screen ("dầy dầy dít"). A box is drawn exactly where the projection puts it (CG clips at the edge); a box that no longer intersects the viewport is REMOVED INSTANTLY and its latch cleared — no 0.25 s lingering ("một tí sau mới biến mất"). Partially visible boxes (close-range head above the top edge) still draw — the #275 no-blink fix is preserved without clamping.
- **Latch rules**: blink window 0.35 → 0.25 s, and every failure path clears the latch when it cannot serve — a ghost rect can never come back.
- **Adaptive smoothing** ("vẽ không còn bị giật giật"): the box-rect ease alpha follows the box's own measured motion per update — still → 0.22 (rock-steady), walking → 0.45, running → 0.75 (tight tracking); the SIZE eases slower than the position so measured-head height changes glide instead of popping.

Standing invariants held: engage = fire/scope only, head-in-ring lock gate (#277) intact, no fabricated coordinates (translation composes real measured entries, bounded), no lead offset on the aim point (#250), FOV ring user-driven and unchanged during play.

## Build 279 (2026-12-24) — từ log 278 (11:12): aim chết trên địch rig tĩnh, view quay 140°, ESP blank theo đợt respawn

Log xác nhận 278 hoạt động: snap ghim tâm (`res=0.0 snap=1`, kẻ chạy 5.8–6.0 m/s err≈0), damp=0 (không dao động), slew kéo 15–16° về snap trong ~1 s, ESP thoát sạch (oob đếm, không bóng ma), scope-engage chạy (scoped=1 khóa khi không bắn), cam bám quat, tự lành cam đóng băng, keep-by-name fireDiag (không wipe). 4 lỗi còn lại đã sửa:

1. **Aim chết trên địch rig tĩnh (`NO measured head … hold[age]=59 cacheAge=22.56 trkAge=-1.00`)** — log chứng minh pump ĐO được đầu entity đó (`boneFK … hasMeas=1(0.0s)` cùng địa chỉ) nhưng rung-8 chỉ đọc ffAimLockHead (trống) + sMeasCache (hết hạn 15 s) → aim chết vĩnh viễn. Sửa: rung-8 giờ đọc thêm `[reader ffLastHeadFor:t.address head:&lh ageS:&age]` (giá trị đo per-entity của chính pump — cùng chuẩn measured-only, giữ nguyên cửa dy + cột). Cửa sổ nới: dịch chuyển age8<3→<10 s (biên tự scale theo tuổi); thêm tier đứng yên age<60 s với cột CHẶT hơn (l8<0.45 m) — phép thử cột chính là bộ phát hiện trôi, body đứng yên giữ tọa độ đo được thay vì hold mãi.
2. **View quay 140° sau dịch chuyển** — sau teleport 90 m, `camYawPitchYaw` trả ĐÚNG (0.0,0.0), cur bị neo vào identity rồi loop ghi `wrote=(140.9,-2.2) viewErr=140.9`. Sửa: mẫu (0,0) chính xác (float) = đọc torn → giữ neo cũ, HOLD write tick đó, log "aim: camera yaw/pitch read TORN (0,0) — anchor kept, write held". Cùng guard cho bộ phát hiện touch-hold.
3. **ESP blank theo đợt respawn (`tiny=13 why=2`)** — worldPos của corpse teleport → chiếu feet suy biến trong khi ĐẦU đo được vẫn chiếu đúng (dot vẫn hiện). Sửa: `FFESPRebuildFromHead` — khi box từ feet tiny/oob nhưng đầu đo được còn trong khung → dựng box neo tại điểm đầu, lấy width/height từ box đo gần nhất của entity (2 nguồn đo thật, không bịa tọa độ). Chỉ thoát thật (đầu ra khỏi khung) mới clear latch — thoát sạch giữ nguyên. Log `ESP blank` giờ in kèm nf/tiny/oob/grace (why=2 cũ là giá trị cũ).
4. **deathLatch CLEADED log ~35 dòng/90 s** — thêm cổng toàn cục 1 dòng/3 s + per-entity 8 s.
5. **Fire trong lobby/training: KHÔNG sửa được** — `fireDiag: UIBaseScene.Instance/static not ready (sfOff=-1)` chứng minh Instance thật sự NULL ở đó (trong trận thì đọc được, log 10:01 fb=1). Scope-engage (zoom ma trận) đã phủ mọi trường hợp ngắm; hip-fire trong lobby không thể kích hoạt aim — chấp nhận, không serve sai.

Bất biến: không tọa độ bịa (ffLastHeadFor = giá trị đo per-entity), cột giữ nguyên, Tier B không vào tracker/cache, không velocity-lead (#250), engage chỉ khi bắn/scope, vòng ring không đổi, sai còn hơn không serve (torn (0,0) → hold write), FOV không đổi trong chơi, filter cảm ứng nguyên.

## Build 280 (2026-12-24) — từ log 279 (11:43, phòng trống + 1 địch rig tĩnh)

Log 279 xác nhận sửa 279 phần nào: fire đọc được trong trận (fb=1 cb=1), scope-engage chạy (a=1), camOK=1, không còn quay 140° (torn guard không kích hoạt oan). 2 lỗi hiện rõ trong log — đã sửa:

1. **ESP vẽ hộp quanh CHÍNH MÌNH** — người chơi một mình trong phòng: `ESP boxes=1 players=1`, hộp duy nhất vẽ trên chính body người dùng (camera nằm trong body đó → tiny=1 liên tục). Danh sách `players` của reader chưa bao giờ lọc self — aim vẫn tự loại self từ trước (`self-rej`), ESP thì không. Sửa: vòng vẽ ESP bỏ qua `p.address == [reader localPlayer].address` (một chỗ — phủ cả hộp lẫn dot vì boxP dựng tại đây). Danh sách vẫn giữ entity local (pump đo đầu MÌNH qua nó + mắt aim đọc nó) — chỉ KHÔNG VẼ.

2. **Aim chết trên địch rig tĩnh — lần này do cổng chứng minh thuật toán** — log: `boneFK e=0x1509DE000 hasMeas=0 … c0=(601.43,1.82,218.98)dy1.25 ad0.00 a0/m0 … P1 sN99` — compose đầu của enemy rig tĩnh HOÀN HẢO (sN99 = 99 tick riêng biệt, hai đường node c0/c1 khớp 0.00 m, ad=0.00 = neo đúng chân entity, dy=1.25 trong dải) nhưng Tier B đòi `algoProven = sFkProofN >= 2` — phiên này chỉ có 1 entity có đầu đo THẬT (chính người chơi local, đo mỗi tick qua +0x710>+0x104, compose của chính nó khớp a99/m99 → P1) → chặn → `aim(245): NO measured head … hold[none]=247` trong khi người dùng scope ngay enemy đó ở cự ly 3 m. Sửa: `>= 2` → `>= 1` — người chơi local LUÔN được đo trong mọi phiên nên ≥1 = "thuật toán đã được kiểm chứng bằng một đầu đo thật trên thiết bị, phiên này". Mọi cổng per-entity giữ nguyên (structN≥3, crossOK≤0.25 m, dải đầu, ad neo chân, khối mâu thuẫn). Tọa độ vẫn là compose từ dữ liệu xương thật của CHÍNH entity đó — đúng lệnh "chỉ ghép toán từ số liệu đo thật".

Bất biến giữ nguyên: không tọa độ bịa, cột kiểm tra nguyên, Tier B không vào tracker/cache ngoài đường đã duyệt, không velocity-lead (#250), engage chỉ khi bắn/scope, cổng ring + hysteresis nguyên, FOV không đổi, filter cảm ứng nguyên.

## Build 281 (2026-12-24) — 3 complaint fixes from the build-280 real-match log

User's complaints (after installing 280): "Head pos vẫn chưa gắn dính và cập nhật
nhanh gần bằng các chuyển động thật cũng như khi địch ở xa aim khó bắn trúng đầu
nhất là khi địch chạy, aim bot vẫn có gì đó lỗi khi dùng aim bắn cận chiến aim cứ
bị hụt khó vào đầu tâm cứ rung rung".

Root causes found in the build-280 log [14:40:31–14:41:58] and fixed:

1. **ROTDIR channel poisoned by a garbage camera eye** (the big one). The
   engine integrates OFF_PLAYER_ROTATE_DIR every tick, and it was fed
   `dir = normalize(tgt − aimSrc)` — computed from the camera-read EYE. In
   the log the camPos read had re-probed onto the wrong object (`lock …
   eye=[-25.1,9.9,35.7]` vs `viewDiag … eye=(23,10,25)` — 50 m apart), so
   every tick wrote a rotate-direction pointing the wrong way while the quat
   channel pulled back → "tâm cứ rung rung / aim cứ bị hụt". Scoped stayed
   clean (div=0, camera follows the quat there) while hip fire shook —
   exactly matching the log. Fix: write the FORWARD of the quat we actually
   wrote (same quat→forward math as _eyeFwd, proven by the div=0 agreement)
   — both channels now consistent with the VP projection the residual came
   from, correct even when the eye read is garbage.
2. **Far-from-body gate killed VP-valid steering.** When the camPos read was
   far from the live body the gate returned "aim gated" — even with a valid
   VP matrix (vpOK=1 stale=0) the whole steer is computed from. Fix: a live
   VP is a bad READ, not a spectate — pivot on the live body and keep the
   loop running.
3. **Close-combat jitter ("tâm rung rung", "khó vào đầu").** The snap radius
   was a fixed ~3.8 px and even inside it the loop kept writing the tiny
   residual every tick; in close combat the head projects 20–150 px tall and
   the measured head bobs a few px per tick while running → full-gain servo
   chasing that bob = the rung. Fixes (real measured geometry only):
   (a) snap radius = max(old snapPx, 0.45 × the head's own projected pixel
   height, cap 48 px) and the pin is now REAL — zero writes while inside,
   exit hysteresis 1.5×; (b) proportional gain = clamp(residAng/headAng,
   0.30, 1.50) — gentle close (no overshoot/ring), strong far (catches
   runners).
4. **Head glued + fast.** Pump bone-rung throttle 0.10 s → 0.016 s per body
   (~60 Hz) so ESP dots/box tops/non-locked heads track runners per frame
   ("cập nhật nhanh gần bằng chuyển động thật"); and refreshHeadFor no longer
   leaks the stance TABLE into headPos when a rung fails (the previous
   measured point is restored with its TRUE old timestamp — every consumer
   still sees the honest age).

## Build 282 (2026-12-24) — build-281 feedback: hip-fire convergence, ESP stability, new-match readiness

User's 6 complaints after 281: aim still jitters and does not snap into the head
("cứ dật dật khó vào đầu"); ESP/head pos sometimes inflate + offset briefly then
return ("tự phình to ra lỗi lệch nhưng chỉ trong khoảng khắc lại trở về bth");
fix source lag / ESP core / draw smoother / optimize; new match sometimes dead
until toggled off/on ("chuyển sang trận mới có lúc lỗi không hề hoạt động phải
tắt đi bật lại"); faster scanning/reading so match entry is ready immediately
("vào trận là sẵn sang luôn không phải đợi quét địch"); aim tracking slow, keeps
shaking, cannot keep up with enemy heads ("tốc độ bám aim chậm cứ dật dật không
bắt kịp đc đầu địch").

Root causes in the build-281 log [16:00:14–16:01:35] and fixes:

1. **Hip-fire camera does not follow the write** — `aimChk: wrote=(44.7,8.7)
   readback=(44.7,8.7) cam=(31.7,-12.8) dView=-13.0`, `moved=63 still=63 of
   132` — the field holds our exact value but the camera sits 8–13° away and
   freezes half the ticks (the game rewrites the aim rotation every frame from
   its own camera state: touch drag / recoil recovery). Fixes: WRITE BURST
   (quat + rotdir + counter ×3 per tick while steering — our command is the
   live value most of the frame; the 281 true pin still writes nothing when on
   the head) + ACTUATOR OVERDRIVE: the measured k (sViewK, kView=0.38–0.61)
   reciprocal is now finally applied to the step (clamp [1.0,2.5]) — the #209
   fix that was estimated but never wired. Aim point stays the real measured
   head (#250).
2. **Head jump guard froze running heads** — the fixed 0.80 m/80 ms rejected
   real sprinting heads → aim point held → cannot keep up. Now the allowance
   comes from the body's OWN measured feet displacement in the same window
   (×1.6 + 0.45 m sway margin, cap 2.5 m).
3. **Pin radius was 3–5× too big** — 281 used headHeight (head ABOVE feet,
   1.05–1.4 m) instead of the skull size; now measured head-to-chest distance
   (fallback 0.30 m) → the pin is exactly ON the head.
4. **"ESP tự phình to" = torn VP focal** — the matrix read sometimes returns a
   scoped focal while hip (16:01:30: `ads=0 zoom=5.11 … m=[0.20,2.75,…]`),
   the old band accepted any focal 1.0–12 → every box jumped 2–5× scale for a
   frame. Now a focal jump in steady hip is a torn read → last good matrix
   held (one high read rejected, a sustained second read = real scope open).
5. **New-match dead module = garbage calibration accepted** — 16:01:01
   `CALIB OK … cam=(-49.5,18.9,-11.9)` 70 m from the live body (validN=0). Now
   a calibration >20 m from the live body is REJECTED (previous kept, retry at
   once) + INSTANT recalib from the last good layout offset (class-layout
   constant) at match entry.
6. **Scan cadence** — the scanner timer was recreated at 0.5 s (2 Hz) by
   startScan. Now always 0.05 s with a deadline gate: full rate for 4 s after
   the roster appears/jumps (match entry), 0.25 s steady (2× before).

## Build 283 (2026-12-24) — build-282 log: E6 rejection was right, its missing recovery was the regression

Evidence (user log 16:26:30–16:26:43, build 282, match entry then death):
- Infinite loop: every tick `cam resolved @0x58 (-49.5,18.9,-11.9)` →
  `CALIB REJECTED: … is 118.3m from the live body — keeping previous
  calibration, retrying at once` — 40 rejections in 12 s, chain tries
  302→341, ALWAYS the identical tuple `(-49.5,18.9,-11.9)` (the same
  garbage the 281 log ACCEPTED as `CALIB OK` — frozen data in freed memory).
- `chain: … Ltr=0x144E4F8A0 Lnat=0x289F05E20 Cnat=0x285F3DA10` constant —
  the same DEAD camera native re-resolved every try.
- `off=0x0 calib=0` → `ESP blank: players=14 … why=1 … tiny=4 oob=10`
  (brief boxes=1/2 drawn via VP but mostly culled) and `viewDiag: …
  pose=0 … eye=(0,0,0)` — the camera POSE read is dead → `if
  (!srcFromCamPose) return;` → AIM DEAD the whole match (no lock lines).
  Local body LIVE (`boneFK … c0=(58.62,12.68,35.48)`), VP FINE
  (`vpOK=1 stale=0 nat=0x1061B0210`).
- ROOT CAUSE found in code: the match-change reset in updatePlayers cleared
  `_camTrM/_camNat/…` but NOT `_camMgr/_camObj` — after a match change the
  chain walk kept reading the PREVIOUS match's freed CameraControllerManager
  and always resolved the dead camera native. E6's `_lastCalibAt = 0`
  retry-at-once then burned a full scan every frame re-proving the same
  garbage. (Also: forceCameraReprobe never cleared _camMgr/_camObj either.)

Fixes (build 283):
1. Match-change reset now clears `_camMgr = 0; _camObj = 0;` — resolve()
   re-finds the LIVE manager/camera of the new match.
2. `forceCameraReprobe` clears `_camMgr/_camObj` too.
3. CALIB REJECTED now: drops the WHOLE camera chain (mgr/object/transform/
   native/posOff) so the next calibrate re-walks from the live match;
   retry bounded at 0.5 s (`_lastCalibAt = now - 4.5`, was 0 = every
   frame); log rate-limited to once per 2 s; message states whether a
   previous calibration is being kept or the aim will pivot on the body.
4. Chain-walk native selection validates body-proximity at RESOLUTION
   time: candidate position read at the known class-layout offset (last
   accepted / 0x58) must be ≤25 m from the live body, else the candidate
   is skipped and the next controller is tried. Body unknown / read fails →
   behavior unchanged.
5. ESP head-anchored box: when `p.worldPos` is unreadable (zeros/NaN — the
   `why=1` blank window) the box is built on the MEASURED head
   (ffLastHeadFor, <3 s): top = real head, bottom = head − measured
   headHeight. boneFK/posePos compose without the camera position offset,
   so heads stay measurable through any calib gap. Normal path resumes the
   instant feet read returns.
6. Aim eye body-pivot: `if (!srcFromCamPose) return;` (the aim-killer
   behind `eye=(0,0,0)`) now pivots the aim eye on the LIVE BODY when the
   body is alive and the VP is live (`aimSrc = body + 1.2 m`, the same
   pivot the frozen-camera path uses). If the body or VP is also gone the
   old safe return still stands.

## Build 284 (2026-12-24) — build-283 log: the eye was the bug — camera position from the live VP matrix

User feedback + evidence (log 16:53:33–16:54:33, build 283):
- "Aim đặt tâm đến vị trí lệch so với vị trí head pos đánh dấu, khá lag khi dùng".
- The 283 fixes held (no more reject spam, aim alive, boxes drawn=14) but
  `CALIB: waiting camera native (try 42..53)` ran every 5 s all match and
  `viewDiag: … pose=0 … eye=(0,0,0)` — the camera POSITION never resolved,
  so the aim steered from the build-283 BODY pivot ("camera eye unreadable
  — pivoting the aim eye on the live body" every 2–3 s).
- Smoking gun: `aimChk: wrote=(136.2,8.5) … cam=(120.2,-5.9) dView=-16.0`
  at dist=5 m, but `dView=-0.2` at dist=65 m — the write channels are
  FINE; the direction is computed from the wrong eye. The third-person
  camera orbits the body at 1.5–3.5 m; steering from the BODY instead of
  the CAMERA shifts the direction by atan(eyeError/dist) — 15–25° at
  2–6 m, ~2° at 65 m. Hence the crosshair landing beside the drawn head
  marker (which the live VP projects correctly) and the steer never
  converging (lock churn → game-assist AllOn/AllOff storm every ~1 s →
  the felt lag).
- Why the transform chain never resolves: Match+0xE0 (CameraControllerManager)
  does not hold a live manager in this scene, so the controllers-array walk
  finds no valid native — while the camera OBJECT itself is ALIVE and read
  every frame: `vpNat=0x105039010 vpOff=0x100`, `vp=1/0/1` (VP matrix
  @camMain+0x100).

Fixes (build 284) — every number from real measured entries:
1. vpCameraEye: the camera position is ALREADY inside the VP matrix —
   the point C where clip.x=clip.y=clip.w=0 solves
   [m0 m4 m8; m1 m5 m9; m3 m7 m11]·C = −(m12,m13,m15) — the exact inverse
   of the projection vpProjectX draws the boxes with. Validated: finite,
   sane bounds, ≤20 m from the live body. No new offsets, no guessing.
2. refreshCamPos takes the VP-derived eye first and returns (the game's
   own matrix beats the frozen m_LocalPosition walk that caused #143).
   The aim's camEye/projEye now return the REAL camera position →
   srcFromCamPose=YES from the camera again → crosshair lands on the marked
   head, steer converges, lock churn and the assist storm die.
3. project() no longer returns why=1 while uncalibrated when a body-
   validated VP eye is <1 s old — closes the last `ESP blank … vpStale=1
   why=1` window (FFESPProject fallbacks work again).
4. calibrate: when the chain walk fails but the VP eye is valid, the
   retry slows 5 s → 30 s and logs once per 30 s ("VP eye live, retry
   slowed to 30 s") — no more endless scan bursts.
5. Assist watchdog: the game's catch is restored only after the lock has
   been gone for 0.5 s (was: any blip) — one yield per lock, one restore
   per real release. Anti flip-flop = anti shake.
6. Log honesty: the lock line now prints src=bodyPivot283 when the body
   pivot actually steered (was printed as camPose).

## Build 285 (2026-12-24) — build-284 log: the VP-eye inverse had a transpose bug

User feedback: "Lỗi lệch nặng esp cũng bật dật dật ẩn hiện aim lỗi nặng" +
log 17:26:13–17:27:11.

Evidence in the log (all three symptoms, one root cause):
- viewDiag eye jumped 20–30 m every 5 s: (69,13,-4) → (69,15,3) →
  (60,13,40) → (53,17,38) → (66,20,16) → (71,13,28), y up to 20.1 while
  the local body stood at ~(62–69, 12.8, 22–32) — the build-284 VP-derived
  eye was GARBAGE.
- Aim heavily broken: dView=-83.7/-63.5, viewErr=83.6deg, scr=(-9999,-9999)
  offScr=1, "eye jump 20m rejected", "steer held — pivot jumped >5m".
- ESP blinking: "camera read FROZEN 9.7m from LIVE body" every ~5 s →
  forceCameraReprobe → `_vpOK=NO _vpNat=0` → `espDraw: drawn=0 … vp=0/0/1
  … vpNat=0x0` → matrix re-found 1 s later → forever.
- "CALIB: waiting camera native (try 1)" + "CameraControllerManager
  late-resolved" spammed ~1/s.

Root cause (bug in build 284): the 3x3 inverse in vpCameraEye used the
COFACTOR matrix as-is instead of its TRANSPOSE — it solved M^T·C = b
instead of M·C = b. Verified numerically on a concrete example: old
pairing returns 0.40, true solution 0.36. Plus two validation holes the
log exposed: `_localPos` goes garbage (`bones: … lp0=(0.00,0.00,nan)`)
and the old hasLocal test then SKIPPED the distance gate entirely, and the
20 m gate was loose enough to pass eyes 15–20 m off the body.

Fixes (build 285):
1. vpCameraEye: correct adjugate (Cx uses Cof00/Cof10/Cof20, Cy Cof01/
   Cof11/Cof21, Cz Cof02/Cof12/Cof22 — the transpose). Verified by hand
   on a known 3x3 system. One-shot log `camEye285: VP eye (x,y,z) d=..m
   from live body` so the next log proves the eye directly.
2. Validation anchor: the local player's own worldPos (the +0x710 chain,
   live in every log — the aim's body-pivot eyes matched boneFK/posePos)
   first, _localPos second; nan/zero anchor → the eye is REFUSED (wrong
   serve is worse than no serve). Body-distance gate tightened 20 m → 10 m
   (TPS orbit 1.5–3.5 m; 10 m covers vehicle/glide/parachute).
3. forceCameraReprobe: never clears a healthy VP any more (clear only
   when already missing/stale) — a re-probe request can no longer blank
   the ESP; self-throttled to one per 2 s — no caller can spam it again.
4. New frozen-VP detector in beginFrameVP: bit-identical matrix for >2 s
   WHILE the live local body moved >2 m = dead camera object's leftover →
   junk → stale → re-probe. A standing player with a still camera is
   never flagged (the body must have moved).

## Build 286 (ESP blink + box offset — "fix lỗi triệt để")

User on build 285: "Fix esp cứ ẩn hiện dật dật esp còn có lúc vẽ lệch hẳn khỏi
ng địch xong lại bth fix lỗi triệt để". Build-285 log [17:51:13–17:52:31] proved
the 285 eye fixes (VP eye 1.3–3.0 m from body on every sample, aim converges
err=0.0–0.4deg) and exposed the exact mechanisms behind BOTH remaining defects.

Root causes found (each maps to specific log lines):
1. TORN VP MATRIX READS — the 16 floats were read one by one; the game
   rewrites them every frame, so a read could straddle the write and yield a
   matrix that passes every per-element check but projects garbage → boxes
   drawn metres off the enemy for a frame ("vẽ lệch hẳn khỏi ng địch xong
   lại bth") or collapsing to zero height ("ẩn hiện dật dật").
2. BOX BUILT FROM FEET, DOT AT HEAD — the box top was feet+topH while the
   dot was the projected measured head; when the feet read lagged/glitched
   (running, stance change, respawn) the box sat off the real head — log:
   dot=(16,7)px / (7,-19)px (dot 16–19 px above the box top).
3. VP BLACKOUT ON SCOPE TRANSITIONS — "VP: matrix lost for 1.5 s →
   re-probing" + "VP probe: no usable matrix yet" ~2 s dark on scope
   open/close; the 400 ms hold expired INSIDE the camera swap; every
   behind-camera enemy was mislabeled "tiny" and served by the 0.25 s latch
   ("tiny=13 oob=1 … why=2" while the fight was on screen).
4. SMOOTH-GLIDE ACROSS ZOOM CHANGES — FFESPBoxSmooth eased every box toward
   its new rect; on a scope change the true box JUMPS, so the whole set
   visibly glided across the screen ("dật dật" + "vẽ lệch").
5. FOV RING LATCH GARBAGE — the latch formed from whatever focal it first
   saw: log shows fov=100px (scoped focal ≈568) → fov=63px (hip ≈358)
   mid-match — a 37 % visible ring collapse, violating "fix fov không bao
   giờ bị biến đổi trong quá trình chơi".

Fixes (Sources/FFGameReader.mm + Sources/FFOverlay.mm):
- SEQLOCK double-read of the VP matrix in beginFrameVP — two back-to-back
  reads must match bit-for-bit; a difference = torn write → the last good
  matrix is held (kills offset-frames and zero-height-frames).
- Head-anchored box as the PRIMARY path: when a fresh measured head exists
  (ffLastHeadFor, <1.2 s) the box TOP is the projected measured head and
  the bottom is head minus this body's measured height (feet span / stance
  height / 1.62 fallback). Feet path only when no measurement exists. The
  dot now sits ON the box top by construction.
- Zoom-change snap: when effectiveZoom moves >0.04 between frames every box
  snaps to its new rect instead of gliding (scope transitions).
- Genuine exit vs hiccup classification: the (-9999,-9999) behind-camera
  sentinel with a HEALTHY VP = clean instant vanish (latch cleared, oob++);
  non-finite reads / stale-VP frames = hiccup → latch grace (now 0.5 s).
  Sub-2px with healthy VP = genuinely far → clean clear. Exits still vanish
  instantly (no delayed disappearance, no edge ghosts).
- VP blackout eliminated: last-good hold 0.40 → 1.0 s (covers a full
  camera swap); "acquire-while-stale" accepts any structurally sound matrix
  immediately during swaps ("VP re-acquired (scope transition) — boxes
  back"); probeVP re-acquires the REMEMBERED last-good slot first
  (survives the 1.5 s drop via _vpSeenNat286/_vpSeenOff286, log "[fast
  re-acquire]"); scoped matrices accepted structurally in usable() when no
  enemy sample projects in front yet.
- Scope-transition guards made measurement-only: torn-focal guard bypassed
  while stale (it was rejecting the re-acquisition, staleWhy=2); new
  scope-CLOSE rule — focal dropping from the scoped band requires two
  consecutive hip reads before adoption, judged from the focal HISTORY
  only (the ADS flag sticks at ads=1 while hip — never gate on it); focal
  tracking/zoom learning skipped for torn focals (r1Sane286 guard).
- FOV ring: the hip focal latch now forms ONLY from a validated hip read
  (effectiveZoom ≤1.02, r1 inside the hip band [1.35,1.95], fx ≈ fy —
  square-pixel geometry) and is IMMUTABLE for the match; a resolution
  re-form needs the new bounds stable >2 s. The latch persists across
  matches, so the ring (drawn AND the aim lock cone — same function) has
  one constant pixel radius per user setting, forever.

Expected in the next log: dot=(0,0)px offsets, no "VP: matrix lost" windows,
no tiny=13 behind-camera miscounts, fov= constant across the whole session,
boxes steady through scope open/close.

## Build 287 (Aim speed + smoothness — "mượt mà nhanh lẹ, hết dật dật")

User on build 286 + log [18:18:51–18:24:04]: "Cải thiện tốc độ cho tâm bám
theo đầu địch mượt mà nhanh hơn nữa fix lỗi dật dật khi aim hoạt động và di
chuyển tâm không còn dật dật khi tâm cố bám nữa mà mượt mà nhanh lẹ mượt mà
tốc độ tiệm cận tốc độ các chuyển động thật". The log confirms the 286 ESP fixes
(dot=(0,0)px, fovPx=79 constant, tiny=0, no "VP: matrix lost") and quantifies
the stutter itself: `aimView: … moved=59 still=98 of 166` — the crosshair stood
still on ~40% of ticks while actively tracking.

Four measured stutter sources, each mapped to log lines:
1. THE INVISIBLE TOUCH FREEZE — the #275 ownSteer test compared the camera's
   ABSOLUTE position against the ABSOLUTE position we commanded; the game
   integrates only ~47% of each commanded step (kView=0.47 in the log), so
   the camera always sits short of the command, the dot-product sign test
   always failed and the loop declared "finger on the view" — a 0.15 s FULL
   freeze (no quat write AND no camera write) every few ticks, never logged.
2. ASSIST AllOn↔AllOff CHURN — "assist restored (lock lost)" / "assist YIELDS
   while steering" flipped every 1–3 s as the lock switched between enemies;
   each flip re-engaged the game's body pull for a moment = visible shake.
3. THE TRUE PIN ON MOVING TARGETS — #281 pin = zero writes inside the snap
   radius; a moving head drifted inside the zone with no write until it
   crossed 1.5x, then the loop jumped — freeze-jump instead of tracking the
   enemy's real motion.
4. SCOPE-TRANSITION ESP BLINK (residual) — one blank per scope open
   (`vpStale=1 … nFinite=14 … grace=0` — the 0.5 s latch expired INSIDE the
   morph) and per scope close (`oob=14` — the held scoped matrix projected
   every on-screen enemy outside and the instant-clear wiped all boxes).

Fixes (Sources/FFCheat.mm + Sources/FFOverlay.mm):
- Touch filter rewritten on VELOCITY direction: the camera's per-tick motion
  is compared against the direction of OUR commanded step (the game's partial
  integration moves the view the way we commanded = ours). Threshold
  2.5→3°, hold 0.15→0.12 s, and a throttled log "aim(287): touch/gyro hold"
  so a real finger event is finally visible in the log.
- Assist restore requires BOTH no lock AND no enemy inside the ring for
  0.6 s (new sAimCandAt287 clock, zeroed the moment trigger+scope release).
  A target switch keeps the catch yielded continuously — no flip-flop during
  a fight — while a genuine release/lock-loss still restores promptly.
- Moving targets are GLIDED, not pinned: the target's measured speed (60 Hz
  feet velocity / tracker) > 0.30 m/s → small proportional writes continue
  inside the snap zone, so the crosshair follows the head's own real motion
  (no prediction — the aim point stays the measured head, #250 intact). A
  still target keeps the #281 true pin exactly (anti-rung preserved). The
  center-hold skip is likewise disabled for moving targets.
- Faster actuator: slew ramp 0.10→0.16 rad/tick (5.7→9.2°/tick²) and
  reversal response 2→2.5×; per-tick step floor 5.7→8.0°/tick (quicker
  catch-up on target switches); camera-channel loop gain 1.0→1.25 (closed
  only ~half the residual per frame, kView≈0.47 — it visibly trailed).
- ESP scope-transition residual: the box latch window is now a parameter —
  2.5 s while the VP matrix is stale (scope-open morph), 0.5 s when healthy;
  and for 0.4 s after any zoom change the oob path serves the latch instead
  of clearing (the enemy did not leave the frame — the matrix was mid-morph).
  Genuine exits still vanish instantly ("gone means gone" untouched).

Expected in the next log: aimView moved≈still with viewErr converging in
1–2 samples, no assist AllOn/AllOff flip during fights ("assist held yielded"),
err dropping fast on target switches, ESP never blanking on scope flips.

## Build 288 (Misc overhaul — fast fire / fast revive / speed run / no recoil, on the 287 base)

User order: "xoá hết khôi phục mã nguồn về commit của run 51582365372, từ đó fix
lỗi vẽ ESP dật dật như đã làm, fix lại aim nhanh hơn mượt hơn tiệm cận chuyển
động thật và thêm fast fire fast revive speed run các chức năng trong mục
misc". Verified on GitHub: run 51582365372 IS build 287 (head_sha 400561d8… =
current HEAD), so the ESP/aim fixes of 286/287 are already the base — nothing
existed after it to roll back (tree was clean at 400561d; confirmed with the
user: keep287 + fix ALL existing Misc + balanced values). ESP/aim code is
untouched in this build; the work is the MISC engine, which had never been
fixed since its 2026-12-19 port.

Root causes found by auditing FFFeatures (all silent in the field — the
engine status was never logged anywhere):
1. SPEED RATCHET — Player.Speed was re-read every 100 ms tick and multiplied
   again (base × mult × mult …) until it hit the 30 cap; the slider was
   meaningless after ~1 s. Fix: multiply the SNAPSHOT base only.
2. RELOAD SCALE REVERSED — BuffWeaponReloadScale was written 0.05. Every
   *Scale field in PlayerAttributes multiplies the stat it names
   (RunSpeedUpScale, BuffWeaponMoveSpeedScale) and FFEX's working build wrote
   3.0/5.0 to speed these timers up: it is a reload-SPEED scale, so 0.05 made
   reloading ~20x SLOWER with "Fast Fire" on. Fix: snapshot-relative ×10,
   clamped ≤20, skipped entirely when the snapshot read is not sane; the
   status line logs orig->want so the device log proves the direction.
3. RESTORE TO THE WRONG OBJECT — on a player/match change, old snapshot
   values were written into the NEW attribute block (the new object kept
   getting the old object's originals, the old object kept the patch). Fix:
   restore always addresses the snapshot's own objects, and an object change
   restores the old set before the new set is snapshotted.
4. GROUP RESTORE MISSING — patches were only restored when ALL toggles went
   off; turning Speed off while Fast Fire stayed on left the speed patch
   alive forever. Fix: per-group restore on each group's own off-transition
   (speed/fire/medkit/revive/recoil tracked independently).
5. NO RECOIL WAS A DEAD TOGGLE — cfg.noRecoil existed in the menu since the
   port but no code ever read it. Fix: runtime discovery — enumerate
   PlayerAttributes fields with Recoil/Scatter in the name (via the existing
   IL2CPP field-enum pointers), drive every *Scale match to 0 with exact
   raw-byte snapshot/restore, and log every discovered field. No guessed
   offset: if the class has no such field, the log says NONE honestly.
6. MENU TOGGLE BUG — toggleClicked treated an untouched state entry as OFF,
   so a toggle saved ON (loaded from NSUserDefaults) showed ON but its first
   tap set it ON again ("bấm không ăn"). Fix: seed from the live config
   getter on first tap. Sliders also gained a live numeric readout (Speed
   Run x 1.0–4.0 previously showed no value).

Offsets are now resolved BY NAME at runtime (FFClassByName +
FFGetFieldOffset for PlayerAttributes/GameModeSetting/Player fields),
falling back to the hardcoded v1.135.2 dump offsets only when name
resolution fails — the diag log line shows name/hard per field, so offset
drift after a game update becomes visible instead of silent. Balanced
values (user choice): speed slider 1–4 default 2.0 (Player.Speed ≤30);
fast fire = ShootNoReload + ReloadNoConsumeAmmoclip + reload orig×10;
fast revive = RescueAssistTimeRatio orig×0.25 (floor 0.05) +
TrapRescureTimeMS orig/10 (floor 10 ms) — strongly reduced, never 0, and
never written blind (a zero/garbage snapshot read skips the write).

Diagnostics (new, throttled 5 s while any Misc feature is on, plus a
once-per-match probe line): "feat288 spd=… fire=… rev=… nr=… bits=0x… |
runOrig=… relOrig=…->… spdOrig=… ratioOrig=…->… trapOrig=…->… recoil=…" and
"feat288 diag: run=0x…(name|hard) reload=… | recoilFields=[…] recoilTargets=n".
Expected on device: bits confirm the writes (spd bits 0x3, fire 0x1C, med
0x20, rev 0xC0, nr 0x100); attr/gms non-zero; recoil field names listed from
the real class. FFFeaturesRestoreAll also runs on cheat stop now.

## Build 289 (2026-12-26) — device-test fixes for the three 288 complaints

Device log of build 288 reported: (1) Misc features not visible/toggleable,
(2) aim slow/jittery, not catching the real head, (3) ESP offset + frozen.

1. **MISC INVISIBLE — root cause: `FFMenu` was never presented.** The real
   menu is `FFMainVC` in `FFEntry.m`, which had no Misc rows at all; the
   #288 toggles lived in `FFMenu.mm`, a view nothing ever puts on screen.
   Fix: a real MISC section in `FFEntry.m` (Speed Hack + Speed x slider,
   Fast Fire, Fast Medkit, Fast Revive, No Recoil), all wired to the
   already-persisted `FFConfig` fields, seeded from the live config in
   `loadConfig` (buildUI runs before load). The whole panel now sits in a
   UIScrollView so the section does not push the log off small screens.
2. **REVIVE `gms=0x0` — root cause: wrong match source.** `FFCheat` fed
   `FFFeatures` (and aim assist) `[FFGame shared].matchInstance`, which is
   0 in the reader path. The reader (`FFGameReader`) re-reads
   CurrentMatchGame every tick. Fix: new `currentMatchInstance` accessor;
   `matchNow`/`matchG` prefer it (FFGame value kept as fallback).
3. **SPEED snapshot invalid (`spdOrig=-1`)**: sanity lower bound 0.5
   rejected legit slow-base values, and a field that read insane at
   snapshot time (match loading) stayed invalid forever. Fix: bound
   widened to 0.05 + per-tick HEAL of missing fields, but only while their
   group was never applied (after an apply the live value is ours).
4. **AIM lag on the real-bone path (src=9)**: the measurement branch zeroed
   the tracker every tick, so `sTrkHave` was never set → no lead, and
   `tgtMoving287` stayed false → moving heads sat in the snap pin with zero
   writes until the residual blew past 1.5x (lag, then jump). Fix: velocity
   from consecutive measured head samples of the same body (EMA 0.35,
   deadband 0.20 m/s, spike/teleport drops the estimate); camLoop gain
   1.25 -> 1.45 (kView~0.5 still leaves loop gain < 1).
5. **ESP offset/frozen through scope swaps**: on a camera swap the VP slot
   moves to a different native object; re-acquiring took seconds (usable()
   gauntlet / async pass-2) while the 1.0 s hold kept serving the PRE-swap
   matrix (offset boxes) and then boxes froze on the latch for up to 2.5 s.
   Fix: a 4-slot ring of recently-good (nat,off) pairs tried first in
   `probeVP` (hip + scope cameras live in a small pool); hold window
   1.0 s -> 0.60 s; unhealthy-VP latch serve 2.5 s -> 1.6 s.
6. **NO RECOIL honest hunt**: PlayerAttributes has no Recoil/Scatter field
   at all. Needles widened (Spread/Dispersion) and a one-time class scan
   (new il2cpp image/class enumeration in FFCore) reports where the fields
   live: `recoilClasses=[Class.field@off …]` in the diag line. Driving
   still targets PlayerAttributes fields only (the object we hold).
Diag prefix bumped feat288 -> feat289 in FFFeatures/FFCheat.
Watch on device: `feat289 … gms=0x…` non-zero, spdOrig valid, bits
0x3/0x1C/0x20/0xC0 as toggled; aim `src=9 trk=1` with non-zero spd on
movers; `aimView` still-ticks drop on moving targets; ESP survives
scope open/close without the 1.5 s matrix-lost gap.

## Build 290 (2026-12-26) — stream-rate aim tracking

User (289 device log): "aimbot crosshair-to-head speed = the head-pos read
speed". The 289 log still showed aimView moved/still splits like 19/198,
47/282 with turn 0.04-0.69 deg/tick while targets moved at 2-4 m/s: the
crosshair froze inside the snap pin and jumped at the 1.5x exit.
Root causes: (a) moving-classification depended on EMA velocity with a
0.30 m/s gate (deadbanded bone vel misses slow real motion); (b) the
inside-snap glide (0.85x residual) had NO actuator overdrive, so the
camera (kView~0.5) landed only ~43% of the step — trailing the stream;
(c) the identical-quat skip could swallow small per-tick steps.
Fixes (all in the deep steer block, FFCheat.mm):
- **Sample-stream classification**: a THIS-tick freshly measured head
  (any rung except held=8/none=0) that moved >1 cm from the last
  commanded sample counts as MOVING now (baseline re-anchors on move,
  body change, or 0.1 s so slow motion accumulates past the noise floor).
  EMA gate lowered 0.30 -> 0.15 m/s when tracker-fresh.
- **Glide overdrive**: inside-snap glide multiplies by clamp(1/kView,
  1, 2.5) like the outside-snap path — the camera lands on the sample.
- **Slew boost on moved samples**: maxAccel x2 while sampleMoved290.
- **Write-through**: sampleMoved290 clears the identical-quat skip;
  pin/center-hold stand down via tgtMoving287; torn-pivot/touch holds
  still override. Static/held heads keep the exact #281 pin behavior.
Diag prefix feat289 -> feat290. Watch on device: aimView still-fraction
collapses on moving targets, turn/tick rises to stream rate, res stays
near 0 without the snap-exit jumps; static targets unchanged (pinned).

## Build 291 (2026-12-26) — the #290 stream signal was wired to the wrong body

User (290 device log): "aim vẫn dật dật khi cố bắt kịp đầu địch". aimView
still-ticks still 60-75% while targets moved 2-4 m/s, so the #290
write-through was not engaging. Root cause found by inspection:
`headFresh290` tested `sTrkSrc`, which the refresh pump writes for the
LAST body it processed in its candidate loop — usually not the locked
`best`. On most locked ticks it read held(8) → sampleMoved stayed NO →
pin/identical-skip kept swallowing steps. Same flaw in the
`sTrkHave ? 0.15 : 0.30` gate choice.
Fix: classify motion from the locked body's own aim-point stream.
`tgt` at that point is this tick's picked measured head for `best`
(fresh rung / tracker / #278 translated cache); if it displaced >2.5 cm
from the baseline sample (baseline re-anchors on move, body change, or
0.1 s so slow strafes accumulate past the noise floor) the head moved
NOW → moving (glide + write-through + slew boost + identical-skip
bypass, all #290 machinery unchanged). EMA gate flattened to 0.20 m/s.
Static aim points keep the exact #281 pin. Diag feat290 -> feat291.
Watch on device: aimView still-fraction on moving targets should
collapse; turn/tick tracks the target's real angular speed smoothly
instead of freeze-then-jump.

## Build 292 (2026-12-26) — ESP blank/flicker + head flash on jump + No Recoil (dump-verified)

User (291 device log): ESP lúc đóng băng/lúc mất hẳn rồi hiện lại; head
pos nhấp nháy khi địch nhảy, không theo kịp tốc độ; No Recoil không
hoạt động (`recoil=NONE` mọi dòng feat291, không có dòng recoilClasses).

(1) ESP blank bursts (`why=2 oob=13/14 grace=0` xen kẽ `boxes=5-7`):
overlay phân loại "genuine exit" bằng `vpOK && !vpStale` — nhưng cửa
sổ junk-HOLD 0.60 s giữ `_vpStale=NO` trong khi `_vpCur` vẫn là ma trận
trước camera-swap ⇒ mọi địch sentinel "sau lưng" ⇒ instant-clear toàn
bộ (flicker). Thêm: nhánh read-fail trong beginFrameVP return sớm mà
không bao giờ set stale ⇒ ma trận đóng băng sống mãi; `pivot jumped
>5m` không hết hạn hold. Fix: gate mới `vpFresh292` (ma trận được
accept <0.20 s) cho instant-clear; dead-slot read-fail stamp stale sau
0.60 s; frozen-detector 2.0 s/2 m → 0.6 s/1 m; pivot jump >5 m hết hạn
hold ngay. Trong hold/frozen/stale, latch grace 1.6 s giữ box; ma trận
sống thật vẫn vanish tức thì khi địch ra khỏi khung.

(2) Head pos nhấp nháy khi nhảy / chậm tốc độ: `lastHead` là điểm tuyệt
đối lúc đo; địch chạy/nhảy rời cột của nó trong ~0.1 s ⇒ gate lệch cột
của dot loại điểm ⇒ chớp tắt giữa các lần đo. Thêm `ffHeadDotFor`:
plant offset ĐÃ ĐO (head−feet) lên feet hiện tại (cùng định danh rigid
#278) cho box-top + dot; aim giữ nguyên `ffLastHeadFor` (#250). Credit
ring cho head "foreign" thêm ffTrkLateMatch theo lịch sử feet (291:
foreign=7386 credited=139 — read trễ của mover/jumper không bao giờ
khớp cột hiện tại).

(3) No Recoil: dump.cs (83 MB, mới giải nén) chứng minh
`BuffWeaponScatterScale` @Attr+0x118 (+0x120/0x128/0x130) là interface
REFERENCE (ODCGOPGCDFF), không phải float. Code cũ ghi 4-byte zero vào
nửa thấp của pointer — snapshot sanity từ chối ⇒ `recoil=NONE` mãi
(may mắn là không hỏng pointer). Fix: drive giá trị BÊN TRONG object
được trỏ — LGHPMAKCEDJ float@0x10; accumulator JGANGHNCJEN/JHFGNHNJHLM
floats@0x18..0x28 — snapshot/restore raw nguyên vẹn, tick ghi lại mỗi
0.5 s, diag `nrObj=Klass=value` trong dòng feat292 (đắt giá trị thật
trước khi zero). Offset ref resolve theo tên từ PlayerAttributes với
fallback dump 0x118/0x120/0x128/0x130.

Watch on device: ESP qua scope-swap/pivot không còn blank hàng loạt
(grace>0 thay vì oob khi chuyển cảnh; oob tức thì chỉ còn khi ma trận
sống và địch thật sự ra khung), head dot bám địch nhảy/chạy liên tục,
feat292 hiện `recoil=ON nrObj=...` và tâm bắn không còn tản khi bật
No Recoil.

## Build 293 (2026-12-26) — ESP cross-check + recoil klass-pointer + fast-fire interval + fast-fall + silent (raw quat) + độn thổ/kéo địch

User (292 log 14:08 + yêu cầu mới): thêm silent aim (theo "mã nguồn
dylib kia"), nhảy dù nhanh, cứu nhanh hơn, nạp đạn nhanh hơn, độn thổ,
kéo địch theo tâm, ghost; fix lỗi dame của fast fire + no recoil.
Lưu ý: workspace KHÔNG có mã dylib kia (uploads/ chỉ có dump.7z +
BoneOffsets.md) — silent/ghost làm theo cấu trúc dump + cơ chế sẵn có,
muốn silent thật cần binary dylib đó (xem cuối mục).

- ESP vẫn blank ở 292 dù vpFresh=true (`oob=14 grace=0`, `stale=0`):
  ma trận được ACCEPT nhưng sai (slot ring sai/transpose lọt shape
  check). Fix: cross-check row3-forward của ma trận vs aim-quat
  forward `_eyeFwd` (>35° = junk → hold/fallback) ngay trong
  beginFrameVP; spike oob hàng loạt ép re-probe có validate
  (`ffForceVPReprobe292`, throttle 2 s) thay vì blank tự tin.
- No Recoil: `p_il2cpp_class_get_name` trả NULL trên máy
  (`nrObj=:?=1.000`) ⇒ nhận diện impl bằng CLASS POINTER
  (FFClassByName LGHPMAKCEDJ/JGANGHNCJEN/JHFGNHNJHLM); impl lạ =
  diag-only, KHÔNG ghi (đoán layout accumulator cho object nhỏ =
  ghi tràn heap — nghi phạm số 1 của "lỗi dame"). Log 292 còn có
  `nr=0` — No Recoil đang TẮT trong phiên đó.
- Fast Fire: drive FireIntervalScaleBuffECA object (Attr+0x270,
  JGANGHNCJEN) về 0.40 qua đường buff của game; reload ×10→×6
  (flicker trạng thái reload = nghi phạm dame). Diag `fi=orig->0.40`.
- Nhảy dù nhanh: `FallingSpeedUpScale` Attr+0x2C4 ×4 (dump+header).
- Cứu nhanh: trap /10→/20, ratio ×0.25→×0.1 (sàn 0.02).
- Silent Aim (toggle mới trong menu thật): lưu quat của game lúc bắt
  đầu burst, tắt camLoop + rotDir (camera không xoay), chỉ kênh quat
  thô mang lời giải đi bắn, trả quat nguyên vẹn khi idle. Kênh managed
  SetAimRotation chết (external reader, #237). Hiệu quả phụ thuộc
  việc đạn spawn đọc quat hay camera-forward — log máy sẽ chốt.
- Độn thổ + Kéo địch: ghi RAW vào hierarchy-list entry mà posExt
  compose từ (list + idx*48), delta-apply + verify bằng read-back
  (`ffWritePos layout ... verified`). Độn thổ: pin y=-60, xz tự do,
  tắt thì trả vị trí cũ. Kéo: địch gần tâm nhất bay tới
  eye + forward*3m khi đang bắn (ngắm lên = địch lên cao).
- Ghost: KHÔNG làm — external reader không có field vị trí-replicated
  riêng để đóng băng (mọi Vector3 của Player đều obfuscated, đường
  gửi cần hook). Cần user upload binary/mã dylib kia để lấy offset
  hàm send + hướng bắn thật cho silent/ghost.

Watch on device: bật đủ Misc (log 292 nr=0/fire=0 là đang tắt) —
`feat293 ... recoil=ON nrObj=LGHP/ACC=... fi=1.00->0.40 fall=1/...`;
ESP qua chuyển cảnh không blank hàng loạt kèm dòng
`VP: mass sentinel/oob spike — forcing re-probe`; silent: tâm đứng
yên mà đạn vào đầu; underground/pull có dòng log xác nhận ghi được.

## Build 294 (2026-12-26) — pull giữ khoảng cách, độn thổ nông chống crash, nhảy dù qua GMS band, damage đúng nghĩa FFEX, recoil nhận diện class bằng tên đọc từ bộ nhớ

User (293 log + fix list): pull chỉ dời địch chứ không đổi khoảng
cách; nhảy dù nhanh vô tác dụng; độn thổ chỉ cần nông 1 chút và crash
khi tắt; dame của no recoil + fast fire vẫn lỗi; clone fork FFEX
(mkiw1464-debug/hshshhzhzhzbz) xem cơ chế silent aim.

- **Pull Enemy**: thay điểm cố định 3 m trước mắt bằng phép quay cầu
  quanh mắt: offset địch được xoay theo pitch/yaw của tâm trên cùng
  một bán kính — khoảng cách giữ nguyên chính xác, ngắm lên địch lên
  cao, ngắm xuống địch chìm (sàn: không quá 4 m dưới đường đất của nó).
- **Nhảy dù nhanh**: `FallingSpeedUpScale` một mình không có tác dụng
  trong trạng thái dù. Thêm dải tốc độ skydiving của GameModeSetting
  (`SkyDivingMin/MaxVSpeed` @GMS+0x94C/0x950 theo dump) ×3, snapshot/
  restore cùng nhóm. Diag `sky=<MaxVSpeed gốc>`.
- **Độn thổ**: nông 1.0 m dưới đường bề mặt lúc bật (thay y=-60 tuyệt
  đối); guard theo địa chỉ entity (địch chết/respawn = bỏ cờ, không
  ghi nữa); tắt thì trồi lên theo chiều cao bề mặt tại xz hiện tại —
  hết crash kiểu rơi xuống void / ghi lên entity đã tái sinh. Cache
  layout trong ffWritePos cũng khóa theo entity + chặn ghi ra void.
- **Damage**: fork FFEX chứng minh "Fast Fire" của họ ghi thẳng
  `DamageAdditionScale` @Attr+0x15C = 3.0 — đó là trường dame mà
  fast fire của mình trước giờ không đụng tới. Nay Fast Fire gồm:
  DamageAdditionScale ×3 (snapshot-relative) + fire-interval object
  0.40 + 2 bool cũ, và **bỏ hẳn ghi reload-scale** (flicker trạng
  thái reload = nghi phạm làm hụt dame). Diag `dmg=orig->want`.
- **No Recoil**: FFClassByName chết trên bản external reader (log
  293: cả 4 impl đều `:?0x140CEAF10`) ⇒ đọc TÊN class thẳng từ bộ nhớ
  game (name-ptr trong 0x38 byte đầu Il2CppClass — đúng cách
  readFireState validate UIBaseScene) rồi mới khớp LGHP/ACC; apply
  chỉ ghi float giá trị đã cache (off[0]) thay vì zero cả 5 float
  (trước đây vô tình zero luôn các field cận của accumulator).
- **Silent aim**: fork FFEX tải về cho thấy silent của họ chỉ là
  "tìm thấy target rồi KHÔNG di chuyển aim" (stub, không có code
  chuyển hướng đạn lúc bắn trong fork) — cùng ý tưởng với bản
  raw-quat save/restore của mình ở 293. Giữ nguyên, test trên máy
  là chốt.

Watch on device: bật Fast Fire + No Recoil + Fast Parachute —
`feat294 ... recoil=ON nrObj=JGANGHNCJEN=1.000... fi=1.00->0.40
dmg=1.00->3.00 sky=...`; nhảy dù thấy nhanh hơn rõ rệt; pull địch
dời lên/xuống theo tâm mà khoảng cách không đổi; độn thổ nông và
tắt không crash.
