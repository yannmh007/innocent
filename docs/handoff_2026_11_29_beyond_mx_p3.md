# Handoff, 28 Nov 2026 (afternoon): beyond MX — session 3 (P1 in production)

Follows docs/handoff_2026_11_29_beyond_mx_p2.md (its §1-§3 still hold).
Work branch `claude/extract-github-release-oteqr5` (fast-forward pushes);
live is still 1.64.90+403 — nothing of sessions 1-3 is in an APK on a phone
yet. Read first: CLAUDE.md, this file, BACKLOG §0 (the newest entry),
skills `device-labs`, `ui-design`, `release`.

## 0. The owner's answers

- 28 Nov (session 2): P1 = the film on Android's SurfaceView, the dialogs'
  glass a tint alone (as MX); Display's colour filters and mirror/flip
  fall back to the texture.
- Asked this session (§5): the tint's strength over the film (82 %), and
  whether to go on to Test Lab and then the release. Not answered when
  this was written.

## 1. What was built (branch, not live)

| Part | Where | What |
|---|---|---|
| The window | `PlayerWindow.kt`, MainActivity.onCreate | Flutter's own SurfaceView gets an alpha format (TRANSPARENT) and the media-OVERLAY layer before the window first shows it (FragmentLifecycleCallbacks.onFragmentViewCreated) — no recreate, no blink, nothing switched while the app runs. The film's SurfaceView (media layer) lies under it. Every screen paints its own background, so nothing else changes (an empty pixel was black and stays black). `seeThrough` false (film stays on the texture) if the surface was already in a window or a lab asked for `labOpaque`. |
| The film surface | `ExoStreamEngine.kt` `filmSurface/filmPlace/filmShot` | A SurfaceView at index 0 of the content root; ExoPlayer moved with setVideoSurfaceHolder / setVideoSurface; each move waits for the first frame on the new surface (AnalyticsListener.onRenderedFirstFrame by output) before the other goes (`film` events); paused, a seek nudges a frame after 1.6 s (never needed in the labs: 11-116 ms paused); setFixedSize to the film; placed from Flutter's rectangle (px), centred whole while the window's size is not the measured one (a turn, PiP); secure with the window's FLAG_SECURE (made again when it changes: `secureChanged`); dropped on a new Activity (`windowChanged`). Screenshot: PixelCopy of the part on screen, PNG at the film's resolution. |
| Frame rate | `DisplayVote.kt` | While the film is on its own surface Media3 votes there (FIXED_SOURCE, seamless only, the film's rate × speed, none while paused); Flutter's surface asks only for the touch. |
| Dart engine | `exo_engine.dart` | `useSurface` (once per change; a PLAYING film with no frame on its surface in 5 s keeps the texture for good: `surfaceRefused`), `placeFilm` (deduped), `filmShot`, `onSurface`. ExoVideo: `filmHost` (the player draws only the landing picture over the film; the in-app PiP window black until the film is back on the texture), `aspect`. |
| The player | `player_screen.dart`, `film_surface.dart` | `filmSurfaceAllowed`: picture shown, size known, no mirror/flip, Display neutral, the route fully in. Rect from video_geometry.dart (`_placeFilm`, after the frame). Background transparent only while the film shows there. Night mode: a black 60 % layer (`nightShadeArgb`) on both surfaces, no colour matrix. Screenshot shortcut: PixelCopy when on the surface. |
| The glass | `player_ui.dart` | `PlayerUi.filmBehind` → PlayerGlass without BackdropFilter, tint `glassTintOverFilm` 82 % (0xD1). 72 % and 77 % left the decoder dialog's icon at 2.6-3.0:1 over a white or busy frame (player_legibility_test scenes `decoder`, `decoder-film`). |
| FOUND, fixed | `media_kit_player_service.dart`, ExoVideo | Aspect ratio (4:3, 21:9 …) never reached a catalogue film's picture on the texture: the subtitles moved to the chosen shape, the film kept its own. Now both surfaces take it. |
| Lab | `smooth_lab.dart`, `run.sh`, `shots_measure.py` | Looks `tex` (1.64.90's texture), `opaque` (the old window: one recreate), `mpvembed`; steps `do:WHAT`, `shot:NAME` (in step with run.sh by lab_shot_ack), `pinch:`, `page:` (does not work: the lab opens the player from home). run.sh: lab_grants before the smooth flow, per-shot output layers, shots_measure numbers. |

Tests: test/film_surface_test.dart (18); the whole suite 2200 passed here
(before the last small changes), flutter analyze no errors, check.py
green; branch Build 46139477473 (91350077) green: Analyze, tests, both
APKs; Stream bench 46135660575 green.

## 2. The device lab (API 34 emulator, Big Buck Bunny)

| Run | What it showed |
|---|---|
| P1-E6 46135660574 | Every move landed: on the surface 225-1225 ms after the ask, back on the texture 17-670 ms; paused 17/111 ms. Screenshot by PixelCopy 358 KB into the gallery. Flutter 0 frames over the film (app 6 %); decoder dialog 0.5 fps / 16 % on the surface against 6.0 fps / 70 % on the texture; controls 0 vs 10.5 fps; a pinch 3.0 fps (on the surface each step moves the SurfaceView) vs 14.8. libmpv mediacodec_embed: no picture (below). |
| P1-E7 46138677180 | SurfaceFlinger: the film's SurfaceView z -2 under Flutter's (z -1, not opaque), the window above; the film's buffer 640x360 YUV scaled by the display. |
| P1-E8 46141172899 | The SurfaceView exactly where computed (`LAB shot` lines, 1080x2400 upright): Fit 0,896 1080x608; Crop -1593,0 4267x2400; 100 % 220,1020 640x360; Stretch 0,0 1080x2400; zoom 1.61x -329,711 1737x977; pan -80 dp → -539,711. Both Screenshot paths into the gallery: PixelCopy 640x360 (the film's own pixels), Flutter's layer 823x1829. |
| P1-E9, E10 | Night mode and the mirror read nothing in the screencaps — on the texture too. |
| P1-E11 46148611527 | WHY: Android's permission dialog (GrantPermissionsActivity + a dim layer) sat over the app in every shot — the smooth flow cleared the app and never granted its permissions. Same in the old opaque window. Every emulator smooth run on API 34 (P1-E1 … E11) was measured under that dialog (the app inactive); Test Lab grants all permissions, so the phones' numbers stand. |
| P1-E12 46151148580 | With the permissions granted, the screencaps show the app (output layers: the film's SurfaceView, Flutter's, the window — nothing over them). On the SurfaceView: the film exactly in its rectangle (box 0,896 1080x608, the bars black 0); the decoder dialog over it (the middle 162 → 43); the controls (bands 0 → 6); Night mode (the film 133 → 37); Crop over the whole screen. The same on the texture and in the old opaque window. App CPU, the film on the texture in the see-through window 41 % / 21.5 fps against 44 % / 22.2 fps in the opaque one: the see-through surface costs nothing the app can measure. |

libmpv `mediacodec_embed`: libmpv.so 1.1.11 carries vo_mediacodec_embed,
but media_kit's AndroidVideoController puts its own Surface and `vo=gpu`
back on every new video-params (third_party/media_kit_video …/real.dart),
and on the API 34 emulator `vo=gpu` fails (EGL) and turns the video
track off. The lab now sets its output again after each (up to six): it
must be measured on the realme (Test Lab), where GL works. In production a
libmpv SurfaceView would need that controller changed. libmpv's position
changes 11.6-16.5 times a second even without a picture (`LAB mpvpos`):
why the controls over `mpvsv` drew 25 fps on the realme.

## 3. Test Lab — the day's five were spent before this session

28 Nov's five (since 08:00 UTC) were spent by session 2 (fifty-sixth to
fifty-eighth). The plan for 29 Nov after 08:00 UTC (a reminder is set in
this session for 08:06 UTC):
1. **Fifty-ninth** (realme + OPPO, tests 1-2): P1 production, cloud.env
   `STREAM_SMOOTH="play:film:now:20 play:film:tex:20 play:controls:now:12
   play:controls:tex:12 play:film:nowprof:12 play:film:texprof:12
   play:decoder-still:now:8 play:decoder-still:tex:8 pinch:now:6
   pinch:tex:6 play:film:now:4 shot:fit do:night shot:night do:night
   do:pause do:mirror do:mirror do:play do:shot play:film:now:20
   play:film:tex:20 play:film:opaque:20"` (the last: the old opaque window,
   one recreate — what the see-through surface costs). Read: app %, Flutter
   fps, `exo film` move times, dropped frames around a move, the screenshot.
2. **Sixtieth** (realme, test 3): libmpv, `STREAM_SMOOTH="play:film:now:10
   local play:film:now:20 play:controls:now:12 play:film:mpvsv:20
   play:controls:mpvsv:12 play:film:mpvembed:20 play:controls:mpvembed:12
   play:film:mpvembedprof:12"`, DEVICES="RE58C2,35". Compare with the
   fifty-eighth (texture 46-52 %, mpvsv 41 %).
3. **Sixty-first** (realme + OPPO, tests 4-5): P0 on the production build
   (STREAM_SMOOTH="", STREAM_AUTOJUMPS="0.10 0.20 0.63 0.54 0.83 0.93"), as
   the fifty-sixth: 16 PASS 1 SKIP expected.
Each push: a dated comment counting the day's tests; check.py gates it.

## 4. Open

- The release (when the owner says "release"): skill `release`; the list
  of what ships and what not is updated there (P1 ships; PlayerLab.kt and
  the lab members do not — MainActivity's `PlayerLab.register` and the
  `PlayerLab.recreating` lines come out of the release tree).
- On a phone, not provable in the labs: system PiP (the SurfaceView in the
  PiP window), a turn of the phone while playing, background and back, a
  paid film (FLAG_SECURE: the film's surface secure too), the in-app PiP
  window (film back on the texture).
- FOUND, not changed (the owner's look): the decoder dialog's title icon
  (accent blue) reads 2.6:1 over a white or colourful frame on the
  texture's glass (needs 3:1); over the film's tint it reads 3.1.
- `page:` steps: the lab opens the player from home, so there is no page
  to fling behind it — the see-through cost is read as `tex` against
  `opaque` instead.

## 5. The owner's steps

1. Now: look at the dialog picture (before: the film blurred under 72 %;
   after: the film on its SurfaceView under 82 %, no blur) over a white, a
   busy and a colourful frame, and answer: 82 % as shown, or another.
2. After Test Lab (29 Nov) and a release you ask for, on the phone with a
   catalogue film: (a) ⋮, CC, the decoder dialog over the film — readable,
   no blur; (b) the screen button through Fit, Stretch, Crop, 100 %; a
   pinch zoom and a two-finger pan; (c) turn the phone while it plays;
   (d) Mirror, then Display → Brightness, then both off — the film never
   goes black; (e) Night mode — the film dimmer, the subtitles not;
   (f) the Screenshot shortcut — Gallery → Pictures/Innocent holds the
   frame; (g) Home and back, the system PiP window, Back with PiP on (the
   small window in the app); (h) Display → Aspect ratio 4:3 — the picture
   changes shape (it did not before on catalogue films); (i) a paid film
   with a screen recorder — black, as before.

## 6. The prompt for the next session

```
Innocent player — "MX ထက် ပိုကောင်းအောင်" session 4: P1 production ကို
ဖုန်းပေါ်မှာ သက်သေပြပြီး release ပြင်ဆင်ပါ။
docs/handoff_2026_11_29_beyond_mx_p3.md ကို အရင်ဖတ်ပါ (CLAUDE.md, BACKLOG §0
newest entry, skill device-labs, ui-design, release)။ Work branch:
claude/extract-github-release-oteqr5 (fast-forward push)။
1. Test Lab (08:00 UTC နောက်): handoff §3 အတိုင်း 59th (P1, realme+OPPO),
   60th (libmpv mpvsv/mpvembed, realme), 61st (P0) — cloud.env comment မှာ
   ဒီနေ့ test အရေအတွက် ရေတွက်ပါ။
2. ရလဒ်ဇယား (app CPU, Flutter fps, move times, dropped frames)၊ libmpv
   mediacodec_embed ရဲ့ ကုန်ကျစရိတ်။
3. ကျွန်တော့် ဆုံးဖြတ်ချက် ယူပါ; release ကို "release" လို့ ပြောမှ။
4. အဆုံးမှာ မြန်မာလို report, ဇယား, ဖုန်းမှာ စမ်းရမယ့် အဆင့်, handoff နဲ့ prompt။
```
