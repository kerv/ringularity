# SR116 ring firmware

Firmware for the SR116 recorder ring (Bluetrum AB202x, RISC-V, updated over a
Dialog-SUOTA-compatible BLE service).

| File | What it is | MD5 |
|---|---|---|
| `V139_wrap.bin` | **Latest experimental**: V137 + a recording continues past the end of the audio storage by starting the next file at the beginning (if those files were already uploaded). Reports firmware version 139. Tested: two recordings ran past the 60-minute storage limit (62:55 and 63:35) with every piece synced. One unexplained stop was seen on this build, during a recording in which the ring was also held for push-to-talk; the app now ignores holds while the ring records. | `1b6754b5ea4edec5ba10f7019833dcff` |
| `V137_upload.bin` | Tested: V136 + upload wait while recording cut from 200 ms to 50 ms (`0x1000c1e6`). Reports firmware version 137. Tested: a 5-minute file uploads in 1 min 39 s during a recording (4 min 46 s before), with no audible or measurable audio loss. | `62057d2d968276a3eb1cde93bdef2205` |
| `V136_keepalive.bin` | Tested: V135 + the second keep-alive limit (15 s while audio is active) raised to 60 s. Reports firmware version 136. | `41f29b741cbb08b5d71a677948f48466` |
| `V135_split.bin` | Experimental: V134 + gapless 5-minute file splits for long/all-day recording + 60 s keep-alive watchdog. Reports firmware version 135. | `f14946508af0e100ec0270167278d203` |
| `V134_long.bin` | **Latest stable custom build**: V133 + no 30-minute recording limit (records until storage is full, ~1 h). Reports firmware version 134. | `da61d20c357d252d02e079a30f563540` |
| `V133_4tap.bin` | Custom build: stock V132 + 4-tap recording toggle. Reports firmware version 133. | `0ced341335bf74af5013130e215f2142` |
| `stock/A5DA1001_V132.bin` | **Not in this repo** (vendor's file; `firmware/stock/` is git-ignored). Vendor firmware V132 for the sister model A5DA1001, exactly as published. Base image for the custom build and the **recovery image** — keep your own copy here. | `67d966cf2f5c5c69395b7251f175d383` |
| `tools/unpack_ab202x_pot.py` | Unpacks a SUOTA `.bin` (decrypts + decompresses) into the plaintext flash image, app, boot code and updater. | |
| `tools/pack_ab202x_pot.py` | Repacks an unpacked directory into a flashable `.bin`, recomputing every checksum. | |
| `tools/patch_v133_4tap.py` | Applies the 4-tap patch to an unpacked V132. | |
| `tools/patch_v134_long.py` | Applies the recording-limit patch to an unpacked V133. | |
| `tools/patch_v135_split.py` | Applies the split + watchdog patch to an unpacked V134. | |
| `tools/patch_v136_keepalive.py` | Applies the second keep-alive patch to an unpacked V135. | |
| `tools/patch_v137_upload.py` | Applies the upload-wait patch to an unpacked V136. | |
| `tools/patch_v139_wrap.py` | Applies the storage wrap patch to an unpacked V137. | |
| `tools/patch_v138_clk24.py` | Failed experiment, kept for the record. | |

The ring originally shipped with firmware 152 (model A5DAA001). No image of
that firmware exists, so **there is no way back to it**; V132 is the recovery
point.

## What the custom build changes

Stock V132 logs a 4-tap gesture and does nothing with it. `V133_4tap` makes
**4 taps start or stop a recording on the ring** (up to the ring's 30-minute
limit), with the same LED feedback as hold-to-record.

- A 60-byte routine at `0x10023e40` (unused alignment padding before
  `0x10024000`) reads the audio status (`0x100058a8`, bit `0x10` = recording),
  calls the ring's own start/stop function (`0x100059fa` with 9 or 10) and
  the LED feedback helper (`0x10017414`).
- The 4-tap handler's first instruction (`lui a0,0x10038` at `0x10017778`)
  becomes `jal ra,0x10023e40`; the routine restores `a0` so the original
  "4_click" log still works.
- The reported version constant at `0x10006a58` changes from 132 to 133.

### V134: no 30-minute limit

Stock V132 stops an on-ring recording at 1,800,000 ms (the check at
`0x10005c3a`). V134 raises that to 4 hours, so in practice a recording runs
until the audio storage is full. That storage is a fixed flash area
(`0x20000`–`0x754000`, about 7.2 MB), which holds **about 62 minutes of audio in
total**, shared by every recording still on the ring, so sync often. When it
fills, the firmware closes the recording through its normal stop path, so
nothing is lost. A one-hour file downloads in about 7–8 minutes.

### V135 (experimental): gapless splits, relaxed keep-alive

Goal: leave the ring recording for hours while the app pulls finished pieces
in the background, so the 62-minute storage never fills.

- The encoder loop calls the "auto close" check (`0x10005c24`) after every
  frame it writes. Its threshold is now 5 minutes, and instead of stopping
  the recording it calls a routine at `0x10023e7c` that closes the current
  file (`0x10013ce0`) and opens the next one (`0x10013c2a`). Those two
  functions only touch storage state, so the mic and encoder keep running
  and the next frame goes into the new file. Every on-ring recording is
  split this way.
- If a new file cannot be opened (storage full, 32 files waiting on the
  ring, battery under 15%), the recording stops through the normal path.
- The keep-alive watchdog (`0x1000a5c8`) waits 60 s instead of 5 s, so the
  app pings every 20 s instead of every 2 s.

Tested on the ring (17-minute recording): files are cut at exactly 5:00
and upload while the recording continues, at about 1/7 of the idle speed
(4 min 46 s per 5-minute file against 39 s). Whether a fraction of a second
is lost at a split is not yet measured.

V135 missed a second watchdog limit: 15 s while audio is active
(`0x1000a632`). An upload was cancelled 16 s after the app's last ping.
V136 raises it to 60 s as well; on V135 the app pings every 6 s.

### Battery while recording, and a failed experiment

Recording costs about 12% of the battery per hour whether or not a phone is
connected (measured with the link down for most of an hour), so the cost is
the microphone, clock and encoder, not the radio. Idle while connected is
about 2% per hour.

Stock firmware raises the system clock when a recording starts ("voice start
clk=48M", index 2 at `0x10017d26`). `tools/patch_v138_clk24.py` kept it at
the normal clock (index 1): recordings then fail to start. No V138 image is
provided.

Nothing on the boot path is touched. Do not place code at the end of the app
image: `0x1003be00` onward is a data/config block, not padding.

## Rebuilding

Needs Python 3, `capstone` (`pip install capstone`, used by the patch script
to check the instructions it replaces and the ones it writes) and your own
copy of the vendor image at `stock/A5DA1001_V132.bin` (check the MD5 above).

```sh
python3 tools/unpack_ab202x_pot.py stock/A5DA1001_V132.bin -o /tmp/v132
mkdir /tmp/v133 && cp /tmp/v132/updater_*.bin /tmp/v133/
python3 tools/patch_v133_4tap.py /tmp/v132 /tmp/v133
python3 tools/pack_ab202x_pot.py stock/A5DA1001_V132.bin /tmp/v133 \
    -o V133_4tap.bin --recompute-flash-crcs --version 1.133
python3 tools/unpack_ab202x_pot.py V133_4tap.bin -o /tmp/check   # all "match=True"
```

The result is byte-identical to the committed `V133_4tap.bin`. V134 builds on
top of it:

```sh
python3 tools/unpack_ab202x_pot.py V133_4tap.bin -o /tmp/v133b
mkdir /tmp/v134 && cp /tmp/v133b/updater_*.bin /tmp/v134/
python3 tools/patch_v134_long.py /tmp/v133b /tmp/v134
python3 tools/pack_ab202x_pot.py stock/A5DA1001_V132.bin /tmp/v134 \
    -o V134_long.bin --recompute-flash-crcs --version 1.134
```

V135 builds on V134 the same way (`patch_v135_split.py`, `--version 1.135`),
and V136 on V135 (`patch_v136_keepalive.py`, `--version 1.136`).

Always pass `--recompute-flash-crcs` after editing the flash image: the
unpacker does not check the per-sector CRC table or region CRCs, so an image
can unpack cleanly and still be rejected by the ring.

## Flashing

The app flashes `sr116_fw.bin` from its external files folder:

```sh
adb push V134_long.bin \
    /sdcard/Android/data/com.example.flutter_application_1/files/sr116_fw.bin
```

Then in the app: Settings → Advanced → Firmware & diagnostics → **Check
firmware file**, then **Flash firmware…** (needs at least 50% battery; takes
about two minutes). The ring reboots and reconnects; the firmware version in
the same section should read 134.

To go back to stock V132, push `stock/A5DA1001_V132.bin` to the same path and
flash it the same way. This works as long as the ring still boots and
connects over Bluetooth.

After flashing a build with a different HID layout, forget the ring in
Android's Bluetooth settings and pair it again, or tap gestures will not
reach the phone.
