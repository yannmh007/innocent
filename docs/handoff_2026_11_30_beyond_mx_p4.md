# Handoff, 29 Nov 2026: beyond MX — session 4 (P1 on the phones)

Follows docs/handoff_2026_11_29_beyond_mx_p3.md (its §1, §4 and §5 still
hold). Work branch `claude/extract-github-release-oteqr5` (fast-forward
pushes); live is still 1.64.90+403. Read first: CLAUDE.md, this file,
BACKLOG §0 (the newest entry), skills `device-labs`, `release`.

## 0. The owner's answers (29 Nov)

- Session 4 carries the work, not session 3 (whose 08:06 reminder had
  pushed the fifty-ninth to sixty-first itself: two sessions on one branch
  — see §5).
- After the fifty-ninth and sixty-first: **fix first, then release** — the
  film's SurfaceView placed by a transform (scale/translation, no layout
  pass), proven on the emulator, then Test Lab on 30 Nov (the pinch, and
  the OPPO's seek as an A/B in one run), then "release" when the owner
  says so.

## 1. Test Lab, 29 Nov (the day's five, all spent)

Fifty-ninth 46241271699 (realme RE58C2 Android 15, OPPO OP573DL1 Android
14; tests 1-2), Sintel on ExoPlayer, 60 Hz. App CPU (% of one core) and
Flutter's frames a second:

| look | realme app % | realme fps | OPPO app % | OPPO fps |
|---|---|---|---|---|
| film on its own SurfaceView (`now`, 4 windows) | 33 · 41p · 42 · 53 | 0-0.1 | 54 · 36p · 76* · 36 | 0-0.1 |
| film on the texture, see-through window (`tex`) | 62 · 85p · 78 | 23.6-24.8 | 52 · 47p · 57 | 23.7-25.0 |
| film on the texture, the old opaque window (1.64.90) | 59 | 24.8 | 63 | 23.8 |
| controls up: SurfaceView / texture | 50 / 73 | 4.9 / 27.7 | 41 / 59 | 4.5 / 25.7 |
| decoder dialog: SurfaceView (tint) / texture (glass) | 42 / 70 | 0.3 / 24.7 | 86* / 51 | 0.2 / 25.0 |
| pinch: SurfaceView / texture | **154** / 97 | 50.7 / 58.5 | 67 / 85 | **20.6** / 58.4 |

p = main thread profiled. * the app's main thread 24-29 % and DartWorker
8-10 % in that window (other work, not the film; session 3 read it as the
60-s read-ahead, the line measured 8-9 Mbit/s). On the SurfaceView the
film costs only the decoder (MediaCodec 11-15 %, ExoPlayer 10 %, binder
6-8 %): Flutter's raster thread 0 %, the main thread 1-2 %.

- Moves: to the SurfaceView 34-249 ms (the first 157/249), to the texture
  13-67 ms; paused (Mirror) 18/50 ms and 13/43 ms. No `exo dropped` line
  on either phone (Media3 reports drops at a pause; ≥ 10 are logged): fewer
  than 10 frames dropped over the first ~180 s and eleven moves.
- The Screenshot shortcut by PixelCopy: 1.4 / 1.5 MB PNG into the gallery.
- FOUND: a pinch over the SurfaceView (a layout pass a step) — the realme
  154 %, the OPPO 20.6 fps. Fixed by the transform (§2).
- FOUND, not changed: with the controls up over the SurfaceView, one frame
  of 135-167 ms (both phones, and the fifty-seventh's lab `sv` too): the
  first frame after Flutter has drawn nothing for a while; on the texture
  the worst is 26 ms. A viewer's tap shows the controls ~150 ms late.

Sixtieth 46244300146 (realme, test 3), libmpv on a local 720p file:
texture 47 % (Flutter 24.9 fps), controls 84 % (23.3); `mpvsv` (GL on a
SurfaceView) 40 % (Flutter 0 fps), controls 43 % (13.9 fps, worst 120 ms,
one `vo/gpu/aimagereader: Waiting for frame timed out`). `mpvembed` NOT
measured: the lab's six re-sets against media_kit were spent on `mpvsv`
and never reset, so its hwdec change went back to media_kit's texture
(Flutter 24.7 fps, its ImageReader 290 frames in 12 s): the 49 % is libmpv
on the texture again. Fixed (lab only, a1840ada).

Sixty-first 46246697930 (tests 4-5): P0 on the SurfaceView build — realme
and OPPO 16 PASS 0 FAIL 1 SKIP each, six autojumps (stall ~204 ms, the
tick). FOUND: on the OPPO the picture after a seek (`exo picture after
seek`) 718-2082 ms (median ~830) against 246-588 (~440) on 1.64.90's
texture in the fifty-sixth; the realme 46-578 against 57-486. Two runs,
not an A/B: the `seek:` steps measure it in one (§3).

## 2. What changed (branch, not live)

| Part | Where | What |
|---|---|---|
| The film placed by a transform | `ExoStreamEngine.kt` `layoutFilm`, `filmAt` | The SurfaceView laid out once over Flutter's view (changes only with it: a turn, PiP), moved by pivot 0,0 + scale + translation — the RenderThread's alone (RenderNode's position listener, Android N+). filmShot and the stats' `filmRect` read the transform's rectangle. |
| Undone | `film_surface.dart`, `player_screen.dart` | 9142465f's `fingers` rule (two fingers sent the film to the texture). |
| Lab | `smooth_lab.dart` `seek:LOOK:N`, `_labAct` `seek@SHARE` | N jumps with that surface, spread by the golden ratio (never the same place twice); `LAB seek …` beside `exo picture after seek`. |
| Lab | `media_kit_player_service.dart` `labMpvSurface` | The new output and the re-set count known before the hwdec change; a line when the six are spent. |

Tests: flutter analyze no errors; flutter test 2205 passed (here); branch
Build 46252249105 (0263e56a) green: Analyze, tests, the JVM seal, signed
arm64 and 32-bit APKs, every library on a 16 KB page.

Device lab P1-E14 46250041369: the transform proven on the emulator's
screen pixels (shots_measure): every film box where its rectangle says
and as P1-E8's layout put it — Fit 0,896 1080x608; Crop -1593,0 4267x2400
(the screen full); 100 % 220,1020 640x360; Stretch 0,0 1080x2400; zoom
1.61x -329,711 1737x977 (on screen 0,712 1080x976); pan -539,711; Fit
again after the pinches; black outside the film each time. SurfaceFlinger:
the film's layer z -2 at 0,896, its 640x360 buffer scaled. The Screenshot
of the zoomed, panned film by PixelCopy: 399x361, the part on screen at
the film's resolution. A pinch over the SurfaceView 6.0 / 5.7 fps (raster
p50 140 ms, the main thread 3 %) against the texture's 15.1 / 16.1 — P1-E6
on the layout pass read 3.0 (raster p50 289) against 14.8: twice the
frames, but the emulator composes slowly either way; the phones decide
(the sixty-second). Seeks (the new A/B): picture 384 / 331 / 63 / 82 ms on
the SurfaceView, 529 / 372 / 152 / 222 on the texture — no SurfaceView
cost on the emulator. No crash, no ANR.

## 3. Test Lab, 30 Nov after 08:00 UTC (five tests)

Count the day's tests in cloud.env's dated comments first; ONE session
pushes them (§5).
1. **Sixty-second** (realme + OPPO, tests 1-2): the transform and the seek
   A/B. `STREAM_SMOOTH="play:film:now:20 play:film:tex:20 pinch:now:8
   pinch:tex:8 pinch:now:8 pinch:tex:8 do:zoom do:pan do:shot do:fit
   seek:now:3 seek:tex:3 seek:now:3 seek:tex:3 seek:now:3 seek:tex:3
   play:controls:now:12 play:film:opaque:20"`. Read: pinch fps and app %
   now against tex (the fifty-ninth: 50.7/20.6 fps on the layout pass);
   the nine `exo picture after seek` of each look on the OPPO; the
   Screenshot of a zoomed, panned film.
2. **Sixty-third** (realme, test 3): libmpv `mediacodec_embed`, as the
   sixtieth without `mpvsv`: `STREAM_SMOOTH="play:film:now:10 local
   play:film:now:20 play:controls:now:12 play:film:mpvembed:20
   play:controls:mpvembed:12 play:film:mpvembedprof:12"`, DEVICES
   "RE58C2,35". It took if Flutter draws ~0 fps there and no `NOT set
   again` line. If it still goes back to the texture: session 3's way
   (checked in third_party/media_kit_video …/real.dart:215 — media_kit
   puts its own surface and vo back only when its configured `vo` is
   `gpu`): a VideoController made with `VideoControllerConfiguration(vo:
   'mediacodec_embed', hwdec: 'mediacodec')`, then the lab's `wid`;
   mediacodec_embed into media_kit's own texture is worth a number too.
3. **Sixty-fourth** (realme + OPPO, tests 4-5): P0 on the candidate
   (`STREAM_SMOOTH=""`, `STREAM_AUTOJUMPS="0.10 0.20 0.63 0.54 0.83
   0.93"`): 16 PASS 1 SKIP expected.
If the OPPO's seek is slower on the SurfaceView in the sixty-second's A/B
too, find why before the release (the decoder's output on a SurfaceView
on that phone; Media3's first frame) — the owner decides.

## 4. Open

- The release (when the owner says "release"): skill `release` (P1 ships;
  PlayerLab.kt, the `seek@`/`_labAct`, SmoothLab and the lab members do
  not — the list is in the skill).
- On a phone only (handoff p3 §4): system PiP, a turn while playing,
  background and back, a paid film (FLAG_SECURE), the in-app PiP window.
- FOUND, not changed: the decoder dialog's title icon 2.6:1 over a white
  frame on the texture's glass (p3 §4); the ~150 ms first frame of the
  controls over the SurfaceView (§1).

## 5. Two sessions on one branch (29 Nov)

Session 3's reminder (send_later, 08:06 UTC) woke it while the owner
opened session 4 with the same task: both read the handoff, session 3
pushed first (08:07), session 4's identical push was refused (not a fast
forward) and nothing was spent twice. A note to session 3 waited for its
turn to end; a `priority: now` message stopped it. Rule (CLAUDE.md, Test
Lab): before a push to cloud.env, fetch and read its newest dated comment
— another session may have counted the day already.

## 6. The owner's steps (after the release)

As handoff p3 §5 step 2 (a)-(i), and (j): a pinch zoom and a two-finger
pan over a playing film — the film follows the fingers smoothly, as on
1.64.90.

## 7. The prompt for the next session

```
Innocent player — "MX ထက် ပိုကောင်းအောင်" session 5: transform နဲ့ seek
A/B ကို ဖုန်းပေါ်မှာ သက်သေပြပြီး release ပြင်ဆင်ပါ။
docs/handoff_2026_11_30_beyond_mx_p4.md ကို အရင်ဖတ်ပါ (CLAUDE.md, BACKLOG §0
newest entry, skill device-labs, release)။ Work branch:
claude/extract-github-release-oteqr5 (fast-forward push)။
1. Test Lab (08:00 UTC နောက်၊ cloud.env ရဲ့ နောက်ဆုံး comment ကို အရင်ဖတ်):
   handoff §3 အတိုင်း 62nd (transform + seek A/B, realme+OPPO), 63rd
   (libmpv mediacodec_embed, realme), 64th (P0)။
2. ရလဒ်ဇယား (pinch fps/app %, OPPO seek ရဲ့ picture after seek now vs tex,
   mediacodec_embed ကုန်ကျစရိတ်)။
3. ကျွန်တော့် ဆုံးဖြတ်ချက် ယူပါ; release ကို "release" လို့ ပြောမှ။
4. အဆုံးမှာ မြန်မာလို report, ဇယား, ဖုန်းမှာ စမ်းရမယ့် အဆင့်, handoff နဲ့ prompt။
```
