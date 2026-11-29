import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../../core/ui/device_profile.dart';
import '../../../core/localization/app_strings.dart';
import '../../../core/services/adb/adb_service.dart';
import '../../../core/services/hardware_keys/hardware_keys_service.dart';
import '../../../core/services/haptic/haptic_service.dart';
// v1.61: PipService is named directly by the teardown snapshot field.
// core_providers.dart imports it, but Dart imports are not transitive —
// naming the type here requires its own import.
import '../../../core/services/pip/pip_service.dart';
import '../../../core/services/subtitles/subtitle_formats.dart';
import '../../../core/services/thumbnail/thumbnail_cache.dart';
import 'film_surface.dart';
import 'floating_pip_provider.dart';
import '../../../core/di/preferences_provider.dart';
import '../../network_stream/presentation/network_stream_screen.dart';
import '../../music/presentation/music_providers.dart';
import '../../user_data/user_data_providers.dart';
import '../../local_browser/domain/video.dart';
import '../../local_browser/presentation/widgets/video_option_menu.dart'
    show VideoInfoDialog;

import '../../../core/di/core_providers.dart';
import '../../../core/services/diagnostics/playback_log.dart';
import '../../video_hub/data/cache/stream_cache_server.dart';
import '../../../core/services/diagnostics/semantics_dump.dart';
import '../../../core/services/file_transfer/file_transfer_service.dart';
import '../../../core/router/routes.dart';
import '../../shell/shell_screen.dart';
import '../../../core/services/preferences/player_settings_service.dart';
import '../../../core/services/preferences/extra_settings_service.dart';
// v1.63: the subtitle tune panel calls setSubtitleScale /
// setSubtitleVerticalPos, which live on the concrete service rather than
// on the VideoPlayerService interface.
import '../../../core/services/video_player/models/subtitle_track_info.dart';
import '../../../core/services/video_player/video_player_service.dart';
import '../../../core/services/video_player/exo_engine.dart';
import '../../../core/services/video_player/media_kit_player_service.dart';
import '../../../core/services/video_player/stall_diagnosis.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/utils/system_insets.dart';
import '../../equalizer/presentation/audio_effect_sheet.dart';
import '../../settings/presentation/subtitle_text_screen.dart';
import '../../settings/presentation/subtitle_layout_screen.dart';
import '../../settings/presentation/settings_player_screen.dart';
import '../../me/presentation/help_screen.dart';
import '../../updater/presentation/app_update_screen.dart';
import 'aspect_ratio_mode.dart';
import 'player_provider.dart';
import 'player_stats_overlay.dart';
import 'shortcut_item.dart';
import 'video_adjust.dart';
import '../domain/error_text.dart';
import '../domain/speed_format.dart';
import 'widgets/account_mark.dart';
import 'widgets/brightness_indicator.dart';
import 'widgets/bookmarks_sheet.dart';
import 'widgets/custom_speed_dialog.dart';
import 'widgets/cut_sheet.dart';
import 'widgets/decoder_dialog.dart';
import 'widgets/display_settings_sheet.dart';
import 'widgets/gesture_overlay.dart';
import 'widgets/gestures_help_overlay.dart';
import 'widgets/kids_lock_overlay.dart';
import 'widgets/lock_overlay.dart';
import 'widgets/more_menu_panel.dart';
import 'lab/smooth_lab.dart';
import 'widgets/player_error_card.dart';
import 'widgets/player_ui.dart';
import 'widgets/playing_queue_sheet.dart';
import 'widgets/resume_dialog.dart';
import 'widgets/seek_indicator.dart';
import 'widgets/shortcut_row.dart';
import 'widgets/sleep_timer_dialog.dart';
import 'widgets/speed_indicator.dart';
import 'widgets/speed_card.dart';
import 'widgets/customise_top_bar.dart';
import 'widgets/ab_repeat_bar.dart';
import 'widgets/speed_slider.dart';
import 'widgets/zoom_indicator.dart';
import 'widgets/skip_markers_sheet.dart';
import 'widgets/subtitle_tune_panel.dart';
import 'widgets/loop_menu_sheet.dart';
import 'widgets/subtitle_panel.dart';
import 'widgets/track_selection_sheet.dart';
import 'widgets/volume_indicator.dart';
import 'widgets/player_toast.dart';
import '../../../core/services/secure_screen/secure_screen_service.dart';
import '../../../core/services/video_player/stream_renewal.dart';
// The ONE dependency this screen takes on the catalogue feature, and it is a
// reporter that takes two strings and an event sender. Nothing about titles,
// entitlement or playback authorisation crosses this line.
import '../../../core/utils/media_address.dart';
import '../../video_hub/data/api/playback_reporter.dart';
import '../../video_hub/presentation/video_hub_provider.dart';
import '../../video_hub/presentation/watch_points_provider.dart';
import 'up_next.dart';
import 'widgets/up_next_card.dart';
import 'gestures/subtitle_band.dart';
import 'subtitles/player_subtitles.dart';
import 'ladder_preview_loader.dart';
import 'video_geometry.dart';
import 'widgets/gesture_hud.dart';
import '../../../core/ui/share_media.dart';
import '../../../core/ui/app_sheet.dart';
import '../../video_hub/presentation/account_provider.dart' show apiClientProvider;
import '../data/online_subtitles.dart';
import 'widgets/online_subtitles_sheet.dart';

class PlayerScreen extends ConsumerStatefulWidget {
  final String videoUri;
  final String title;

  /// True when this video is playing FROM the Private Folder vault.
  /// Privacy rule: a private video must never keep playing once the app
  /// leaves the foreground — background play, system PiP and floating PiP
  /// are all suppressed, and any lifecycle change that isn't `resumed`
  /// hard-pauses immediately. So even if the OS keeps the media session
  /// alive, a locked/backgrounded private video is silent and hidden.
  final bool isPrivate;

  /// Block screenshots and screen recording for this playback, WITHOUT the
  /// rest of the vault's behaviour.
  ///
  /// Separate from [isPrivate] on purpose: that flag also suppresses
  /// background play, system PiP and floating PiP, which paid catalogue
  /// content should still get. Only the capture protection is shared.
  final bool secureScreen;

  /// The URI is a one-off address, not a stable identity for this video.
  ///
  /// True for a signed, expiring stream URL. Nothing about this playback may
  /// be written down: no resume point, no crash marker, no history entry.
  /// Keying any of those on a string that changes every time would mean resume
  /// never works AND that catalogue titles surface on the Local tab, in front
  /// of the age gate instead of behind it.
  final bool ephemeral;

  /// The catalogue title this playback belongs to, or null.
  ///
  /// THE ONLY THING THIS SCREEN KNOWS ABOUT THE VIDEO HUB, and it is opaque:
  /// a string to put in an event, never looked up, never rendered. Null for a
  /// local file, the vault and music — so a viewer's own library reports
  /// nothing, which is deliberate and not an oversight. See [PlaybackReporter].
  final String? titleId;

  /// The album clip, when this is one rather than the title's main film.
  final String? assetId;

  /// Where to begin, for a stream the Movies feature has a position for
  /// (WatchPoint). The player keeps no resume point for a stream itself.
  final Duration? startAt;

  const PlayerScreen({
    super.key,
    required this.videoUri,
    required this.title,
    this.isPrivate = false,
    this.secureScreen = false,
    this.ephemeral = false,
    this.titleId,
    this.assetId,
    this.startAt,
  });

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen>
    with WidgetsBindingObserver {
  /// Reports where this viewer got to, for catalogue playback only.
  ///
  /// Null for everything else, and every use below is guarded — so a local
  /// file costs one null check and nothing else.
  PlaybackReporter? _reporter;
  Timer? _reportTimer;

  /// A finger holds the subtitle (a move, a line swipe, a pinch): its line
  /// shows a box until the finger lifts, as MX greys it (reference lab
  /// 46047544023). Only the subtitle layer listens.
  final ValueNotifier<bool> _subtitleHeld = ValueNotifier<bool>(false);

  /// The player screen on top: the one whose film the shared controller
  /// plays. A screen pushed over another (an "open with", the lab's intent, a
  /// play that reached the player while one was open) takes the controller
  /// over, and the one below is SUPERSEDED (15 Nov 2026, the device lab's
  /// reopen flow, 43675629684): it went on reporting the new film's position
  /// against its own title every 30 s (BBB at 8 s of a 653 s film), wrote it
  /// into its own resume point, and never sent its summary. Now it says its
  /// last as the newcomer arrives, and touches nothing shared after: not the
  /// controller's callbacks, not the lifecycle, not the wakelock, the PiP
  /// callbacks or the system UI the screen on top now owns.
  static _PlayerScreenState? _onTop;
  bool _superseded = false;

  bool _videoDisplayEnabled = true;

  /// The subtitle track libmpv chose itself, asked as the CC panel opens
  /// (the panel marks it when the viewer has not chosen one).
  SubtitleTrackInfo? _engineSubTrack;
  final GlobalKey _videoBoundaryKey = GlobalKey();
  final HardwareKeysService _hwKeys = HardwareKeysService();
  /// Subtitle timing currently in force, in ms.
  ///
  /// v1.63.1 — this used to be hard-initialised to 0 and never read the saved
  /// value, so the panel opened showing "+0.0s" even when
  /// `IntSetting.subtitleDefaultSync` was applying a real offset to libmpv on
  /// every file. The number on screen and the number in the engine disagreed,
  /// and the first tap of "+" jumped the subtitle by the whole hidden offset.
  /// It is seeded from the setting in initState now.
  int _subtitleDelayMs = 0;

  /// Shortcut tap feedback: briefly show a small dark label inside the
  /// player instead of a SnackBar (MX Player style).
  final ValueNotifier<String?> _overlayMsg = ValueNotifier(null);
  Timer? _overlayTimer;

  /// Every passing message over the film (see [PlayerToastController]):
  /// dark, near the top, never over the seek bar and the buttons.
  final PlayerToastController _toast = PlayerToastController();

  /// Clears the notice over the picture (see [PlayerNotice]) after a while.
  Timer? _noticeTimer;

  /// Phase 41: timestamp of the last back-button press. Used by the
  /// "Double-tap the back button" setting (Settings → Player → Interface)
  /// to require two presses within 2 seconds before actually closing.
  DateTime? _lastBackPressAt;

  /// Whether the user's settings permit holding the screen awake at all.
  bool _keepScreenOnAllowed = true;

  /// Whether we are currently holding it. Tracked so we only cross the
  /// platform channel when the answer actually changes — calling
  /// enable()/disable() on every frame would be its own small drain.
  bool _wakelockHeld = false;

  // v1.61 — TEARDOWN STATE. See [dispose] for the crash this comes from.
  //
  // `State.mounted` cannot be trusted here. It is `_element != null`, and the
  // element is only nulled AFTER dispose() returns — so a dispose() that threw
  // part-way leaves `mounted` reporting true forever, on a State that is
  // finished. The device log showed exactly that: three lifecycle callbacks
  // arriving on a dead screen, each logging `mounted=true`. This flag is set
  // on the first line of dispose() and cannot lie.
  bool _disposed = false;

  // Snapshot taken in [deactivate], while `ref` is still usable, because
  // dispose() must not touch `ref` at all.
  bool _floatingPipActiveAtTeardown = false;

  /// The controller's open count when this screen began to go. A different
  /// count at dispose() means another player screen has opened a video in
  /// between (Up next), and stopping "this" playback would stop that one.
  int? _openGenerationAtTeardown;
  PlayerController? _controllerAtTeardown;
  PipService? _pipServiceAtTeardown;

  /// Hide or show the status and navigation bars, per Settings → Screen.
  ///
  /// `edgeToEdge` for the "off" case rather than `manual`: the video keeps
  /// drawing full-bleed and the bars simply sit on top, which is what "don't
  /// hide them" should look like in a player.
  void _applySystemUiMode() {
    final full = ref
        .read(playerSettingsProvider)
        .get(PlayerSetting.screenFullScreen);
    SystemChrome.setEnabledSystemUIMode(
      full ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
    );
  }

  /// Rotation mode for the on-screen rotate button: 0 follows the device,
  /// 1 pins portrait, 2 pins landscape.
  ///
  /// Seeded from the user's default-orientation setting so the first tap moves
  /// to the next mode rather than to whatever the code assumed.
  int _rotationMode = 0;

  /// The orientation the rotate button's round began in ([nextRotationMode]).
  Orientation? _rotationStart;

  void _applyRotationMode({bool announce = false}) {
    switch (_rotationMode) {
      case 1:
        _setOrientations(const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ]);
        if (announce) _showOverlay(AppStrings.of(context).pssPortrait);
        break;
      case 2:
        _setOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        if (announce) _showOverlay(AppStrings.of(context).pssLandscape);
        break;
      default:
        // Hand control back to the device. This is the state the old button
        // could never reach.
        _setOrientations(const [
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        if (announce) _showOverlay(AppStrings.of(context).pssAutoRotation);
    }
  }

  /// Armed when the app goes `inactive` with background play on; fires only
  /// if we have not come back. See didChangeAppLifecycleState.
  Timer? _bgDetachTimer;

  /// Settings → Player → Controls → "Lock screen on rotation". Remembers the
  /// last orientation so a change can be detected; another switch that had a
  /// description and no reader.
  Orientation? _lastOrientation;

  /// Hold the screen awake only while there is something to watch.
  ///
  /// "Something to watch" deliberately includes buffering and the initial
  /// load: a video copying over ADB can take a while, and the screen going
  /// dark mid-copy would look like a hang. It excludes plain pause, which is
  /// the case that used to cost a whole battery.
  void _applyKeepScreenOn(PlayerState state) {
    final shouldHold = _keepScreenOnAllowed &&
        (state.isPlaying ||
            state.isBuffering ||
            state.loadingMessage != null ||
            state.resumeDialogOpen);
    if (shouldHold == _wakelockHeld) return;
    _wakelockHeld = shouldHold;
    if (shouldHold) {
      // ignore: discarded_futures
      WakelockPlus.enable();
    } else {
      // ignore: discarded_futures
      WakelockPlus.disable();
    }
  }
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The route's own animation: the film leaves its surface as the screen
    // starts to go (the route under it is drawn from then on).
    final a = ModalRoute.of(context)?.animation;
    if (!identical(a, _routeAnimation)) {
      _routeAnimation?.removeStatusListener(_routeStatus);
      _routeAnimation = a;
      a?.addStatusListener(_routeStatus);
      _routeIn = a == null || a.status == AnimationStatus.completed;
    }
  }

  @override
  void initState() {
    super.initState();
    PlayerToastController.current = _toast;
    if (const bool.fromEnvironment('INNOCENT_LAB')) {
      SmoothLab.open = _labOpen;
      SmoothLab.close = _labClose;
      SmoothLab.playing = _labPlaying;
      SmoothLab.mpvSurface = (embed) async {
        final svc = ref.read(videoPlayerServiceProvider);
        return svc is MediaKitPlayerService &&
            await svc.labMpvSurface(embed: embed);
      };
      SmoothLab.mpvPositionEvents = () {
        final svc = ref.read(videoPlayerServiceProvider);
        return svc is MediaKitPlayerService ? svc.labMpvPositionEvents() : 0;
      };
      SmoothLab.act = _labAct;
      SmoothLab.audio = (item, v) async {
        final svc = ref.read(videoPlayerServiceProvider);
        if (svc is! MediaKitPlayerService) return;
        switch (item) {
          case 'delay':
            await svc.setAudioDelayMs(v);
          case 'stereo':
            await svc.setStereoMode(v);
          case 'night':
            await svc.setNightMode(v == 1);
          case 'off':
            await svc.setAudioDisabled(v == 1);
          case 'gain':
            await svc.setAudioGain(v / 100);
        }
      };
      ExoEngine.labNative.addListener(_labNativeChanged);
      ExoEngine.labTexture.addListener(_labNativeChanged);
    }
    // Can this phone afford the menus' frosted glass? (Asked once.)
    // ignore: discarded_futures
    PlayerUi.probeGlass();
    final below = _onTop;
    if (below != null && !identical(below, this) && below.mounted) {
      below._supersede();
    }
    _onTop = this;
    _startReporting();
    // ignore: discarded_futures
    _refreshStableInsets();
    // A SNACKBAR FROM THE SCREEN BEHIND DOES NOT FOLLOW THE VIEWER IN. Seen on
    // a real Galaxy A03s in Test Lab: "added to bookmarks" from the title page
    // sat over the player's controls. The messenger is the app's, so it
    // outlives the route change; it is dismissed once the player is up.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    });
    // v1.63.1: seed the subtitle timing from the saved value, so the tune
    // panel opens showing what libmpv is actually doing. See the field's note.
    try {
      _subtitleDelayMs =
          ref.read(extraSettingsProvider).getInt(IntSetting.subtitleDefaultSync);
    } catch (_) {
      // A settings read must never be the reason a video will not open.
    }
    // immersiveSticky (not plain immersive): the nav/status bars stay hidden
    // for a fullscreen video, a swipe reveals them only transiently, and —
    // crucially — this mode reasserts itself after a screen-off/on cycle.
    // Plain `immersive` is cleared by that cycle, which briefly brings the
    // nav bar back while the player's controls are still laid out for a
    // full-bleed screen, so Prev/Play/Next overlapped the Home/Back keys.
    // Settings → Player → Screen → "Full screen: hide system status bar and
    // navigation bar during playback." The switch had a description and no
    // reader, so the bars were always hidden. Some people genuinely want the
    // clock and battery visible while watching; that is the option.
    _applySystemUiMode();
    // Phase 12: Apply orientation preference.
    // Phase 42: respect the Phase 41 Settings → Player → Screen toggles too.
    // The Phase 41 [PlayerSetting.screenAutoRotation] and [screenKeepOn]
    // toggles are what the user actually sees in Settings; the legacy
    // [preferencesProvider] flags are the older mechanism. We honour the
    // Phase 41 setting (defaults to on) AND require the legacy one to also
    // be on, so neither surface alone can silently disable rotation/wakelock.
    final prefs = ref.read(preferencesProvider);
    final playerSettings = ref.read(playerSettingsProvider);
    final autoRotate = prefs.autoRotate &&
        playerSettings.get(PlayerSetting.screenAutoRotation);
    final keepScreenOn =
        prefs.keepScreenOn && playerSettings.get(PlayerSetting.screenKeepOn);
    // Audit fix (standard high-quality): apply user's preferred
    // default orientation if explicitly set. 'system' falls through
    // to the existing autoRotate logic. The string values map to
    // single-orientation `setPreferredOrientations` calls so the
    // device respects the choice regardless of physical rotation.
    final orientationPref = ref
        .read(extraSettingsProvider)
        .getStr(StringSetting.defaultPlayerOrientation);
    if (orientationPref == 'landscape') {
      _setOrientations(
          const [DeviceOrientation.landscapeLeft]);
    } else if (orientationPref == 'landscapeReverse') {
      _setOrientations(
          const [DeviceOrientation.landscapeRight]);
    } else if (orientationPref == 'portrait') {
      _setOrientations(
          const [DeviceOrientation.portraitUp]);
    } else if (autoRotate) {
      _setOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
        DeviceOrientation.portraitUp,
      ]);
    } else {
      _setOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
    // Seed the rotate button's cycle to match what we just applied, so the
    // first tap advances from where the user actually is instead of jumping.
    if (orientationPref == 'portrait') {
      _rotationMode = 1;
    } else if (orientationPref == 'landscape' ||
        orientationPref == 'landscapeReverse') {
      _rotationMode = 2;
    } else {
      _rotationMode = autoRotate ? 0 : 2;
    }
    // Phase 12: Apply keepScreenOn preference
    // Phase 42: use the combined flag (Phase 41 setting + legacy pref).
    //
    // BATTERY FIX — this used to turn the screen wake lock on here and off
    // only in dispose(), so the display was pinned awake for the entire time
    // the player was open whether or not anything was playing. Pausing a film
    // and setting the phone down left the screen lit until the battery went,
    // which on a phone is the most expensive mistake in this whole audit —
    // the display draws more than the decoder does. The lock now follows
    // playback: see [_applyKeepScreenOn], driven from build().
    _keepScreenOnAllowed = keepScreenOn;
    if (keepScreenOn) {
      // The file is still loading at this point (an Android/data copy can take
      // a while), so hold it until the first playback state arrives.
      WakelockPlus.enable();
      _wakelockHeld = true;
    }
    // Phase 15: Media keys only (volume keys removed - they should control system volume)
    // Phase 45: respect Settings → Audio → "Media buttons" — when off,
    // the headset / Bluetooth media keys do nothing in our player so
    // they fall back to whatever the system thinks should handle them.
    _hwKeys.enable(
      onMediaKey: (action) {
        // Re-read at call time so a settings change mid-playback takes
        // effect immediately.
        final mediaButtonsOn = ref
            .read(playerSettingsProvider)
            .get(PlayerSetting.mediaButtons);
        if (!mediaButtonsOn) return;
        final controller = ref.read(playerControllerProvider.notifier);
        switch (action) {
          case MediaKeyAction.playPause:
            controller.playOrPause();
            break;
          case MediaKeyAction.play:
            controller.play();
            break;
          case MediaKeyAction.pause:
            controller.pause();
            break;
          case MediaKeyAction.forward:
            controller.seekRelative(10);
            break;
          case MediaKeyAction.rewind:
            controller.seekRelative(-10);
            break;
          case MediaKeyAction.next:
            controller.playNextInFolder();
            break;
          case MediaKeyAction.previous:
            controller.playPreviousInFolder();
            break;
          case MediaKeyAction.headphonesDisconnected:
            // Settings → Audio → "Pause on headset disconnected". The switch
            // had no reader, so this pause was unconditional. It is the right
            // default — nobody wants a video blasting out of the loudspeaker
            // on a bus — but it is a choice, and the setting exists to make it.
            if (!ref
                .read(playerSettingsProvider)
                .get(PlayerSetting.audioPauseOnHeadsetDisconnect)) {
              break;
            }
            controller.pause();
            // Also stop any music in the queue — same reason.
            try {
              ref.read(musicAudioServiceProvider).pause();
            } catch (e) { if (kDebugMode) debugPrint('player_screen.best-effort: $e'); }
            break;
        }
      },
    );
    WidgetsBinding.instance.addObserver(this);
    // Vault playback must not be screenshot-able or appear in the recents
    // preview. The vault SCREEN already holds a claim while it is mounted and
    // the player is pushed on top of it, so this is strictly belt-and-braces
    // — but the player can also be reached from a resume shortcut, and the
    // ref-counted service makes an extra claim free.
    if (widget.isPrivate || widget.secureScreen) {
      // ignore: discarded_futures
      SecureScreenService.instance.acquire();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Opening a video in the fullscreen player supersedes any floating PiP
      // window — e.g. the user picked a NEW video while one was still floating.
      // Clear it here so the player and the floating overlay never render the
      // same libmpv output as two windows at once. hideForExpand (not close)
      // leaves the libmpv instance running; openVideo below retargets it.
      // (The expand-to-player path already clears it, so this is a no-op there.)
      final notifier = ref.read(playerControllerProvider.notifier);
      // Expanding back out of the in-app floating window? Then this is the
      // SAME playback session, still running in the same libmpv instance, and
      // reopening the file would throw away the very thing that made the
      // little window worth having. Two independent locks have to agree before
      // we skip the open: the floating window must have handed this exact uri
      // over moments ago, AND the controller must still have that file live.
      // Compare against what is ACTUALLY playing, not the address this screen
      // was constructed with: after a stream renewal they are different
      // strings for the same video, and requiring the original would refuse
      // the adopt and reopen a dead url.
      final live = notifier.activeUri;
      final handoff = ref
          .read(floatingPipProvider.notifier)
          .consumeHandoff(live ?? widget.videoUri);
      final adopt = handoff &&
          !widget.isPrivate &&
          live != null &&
          (live == widget.videoUri || widget.ephemeral);
      if (adopt) {
        // The picture may be detached (screen was off while floating), so put
        // it back; everything else — position, tracks, subtitles, history —
        // is already exactly where the user left it.
        // ignore: discarded_futures
        notifier.setBackgroundAudioMode(false);
        return;
      }
      ref.read(floatingPipProvider.notifier).hideForExpand();
      // Whoever opened this video may have said what comes next (Up next).
      notifier.onFinished = _takeOverEnd;
      notifier.openVideo(widget.videoUri,
          title: widget.title,
          isPrivate: widget.isPrivate,
          ephemeral: widget.ephemeral,
          startAt: widget.startAt);
    });

    // Phase 45: Android system Picture-in-Picture.
    //
    // When the user presses Home / swipes-up AND the "Background/PIP
    // mode" setting is on AND the video is currently playing, Android
    // gives us `onUserLeaveHint` BEFORE the activity actually pauses.
    // We use that window to enter PiP, so playback continues in a
    // small floating window — the experience MX Player users expect.
    //
    // Settings → Player → PiP → "Use custom PiP" lets the user pick
    // the in-app floating overlay instead. We honor both: when custom
    // PiP is on we activate the FloatingPipProvider, otherwise we ask
    // Android for real system PiP.
    //
    // `onPipModeChanged` fires after the system PiP entered/exited so
    // we can hide our top/bottom bars (PiP shows its own controls).
    final pipSvc = ref.read(pipServiceProvider);
    pipSvc.onUserLeaveHint = () {
      // Phase 45 (audit): MX Player V3 `sticky_video` is a 3-mode
      // setting:
      //   'stop'       — pause and exit (no background activity)
      //   'background' — keep audio + screen-off playback running
      //   'pip'        — enter Picture-in-Picture (default)
      // Re-read at call time so flicking the setting takes effect
      // immediately even mid-session.
      final st = ref.read(playerControllerProvider);
      final ps = ref.read(playerSettingsProvider);
      final mode = ref
          .read(extraSettingsProvider)
          .getStr(StringSetting.stickyVideo);
      if (mode == 'stop' || !st.isPlaying) return;
      if (mode == 'background') {
        // Keep audio playing via the foreground service; no PiP.
        // The BackgroundPlaybackService is already wired and starts
        // automatically when bgPlayAudio is true.
        return;
      }
      // mode == 'pip' (default).
      // Also honour the legacy bgPipMode toggle so users who never
      // visited the new dropdown but had bgPipMode off still get the
      // old "do nothing on home" behaviour.
      final bgPip = ps.get(PlayerSetting.bgPipMode);
      if (!bgPip) return;
      // Leaving the app → System Picture-in-Picture, so the video keeps
      // playing in a small window OVER other apps / the launcher. (The
      // in-app floating overlay is deliberately NOT used here: it can only
      // draw inside Innocent, so it would vanish the instant the app goes to
      // background — pointless when the user's whole intent is to watch while
      // using another app. The in-app overlay remains the behaviour of the
      // on-screen PiP *button*, for floating within the app.)
      // Set the transition flag BEFORE asking Android to enter PiP so the
      // upcoming `paused` lifecycle callback skips the auto-pause. Safety
      // timeout clears it in case Android never sends onPipModeChanged.
      _pipTransitionInFlight = true;
      Future.delayed(const Duration(seconds: 3), () {
        if (mounted) _pipTransitionInFlight = false;
      });
      // Aspect from the first video track (native clamps illegal ratios).
      int w = 16;
      int h = 9;
      if (st.videoTracks.isNotEmpty) {
        final v = st.videoTracks.first;
        final vw = v.width ?? 0;
        final vh = v.height ?? 0;
        if (vw > 0 && vh > 0) {
          w = vw;
          h = vh;
        }
      }
      // Source rect = the on-screen video bounds, for a smooth morph into
      // the PiP window instead of a hard cut.
      Rect? srcRect;
      final ro = _videoBoundaryKey.currentContext?.findRenderObject();
      if (ro is RenderBox && ro.hasSize) {
        srcRect = ro.localToGlobal(Offset.zero) & ro.size;
      }
      pipSvc.enterPip(
        width: w,
        height: h,
        isPlaying: st.isPlaying,
        sourceRect: srcRect,
      );
    };
    pipSvc.onPipModeChanged = (inPip) {
      // Toggle controls visibility through the controller so timers
      // and other state are kept consistent. Also write the state
      // flag so the lifecycle handler knows we're in real PiP and
      // must NOT pause the player when the activity backgrounds.
      final controller = ref.read(playerControllerProvider.notifier);
      controller.setInSystemPip(inPip);
      // Phase 45: PiP confirmed (or exited) — clear the transition flag.
      _pipTransitionInFlight = false;
      if (inPip) {
        // System PiP shows the picture, so whatever the background path may
        // have released on the way in has to come back. Cheap and idempotent
        // when nothing was detached — and the safety net for any ordering
        // where the detach still wins the race into PiP.
        // ignore: discarded_futures
        controller.setBackgroundAudioMode(false);
        // Hide top/bottom bars while in PiP — the system shows its
        // own minimal controls there. An open panel goes too: Customise
        // Items keeps the controls up, and its edit view was drawn whole
        // in the small window (the 1.64.89 review).
        controller.closePanel();
        controller.hideControls();
      } else {
        // Restore controls when the user expands back out of PiP.
        controller.showControls();
      }
    };
    // The play/pause button inside the PiP window taps this. Toggle
    // playback, then push the new state back so the PiP icon flips.
    pipSvc.onPipPlayPause = () {
      final controller = ref.read(playerControllerProvider.notifier);
      final playing = ref.read(playerControllerProvider).isPlaying;
      if (playing) {
        controller.pause();
      } else {
        controller.play();
      }
      // ignore: discarded_futures
      pipSvc.setPipPlaying(!playing);
    };
    // The back / forward buttons inside the PiP window.
    pipSvc.onPipSeek = (seconds) {
      // ignore: discarded_futures
      ref.read(playerControllerProvider.notifier).seekRelative(seconds);
    };
    // A player opened onto a film already playing (back from the floating
    // window) arms PiP-on-leave at once rather than at the next play/pause.
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncAutoPip());
  }

  /// Android 12+: keep system auto-enter PiP armed while a film plays and
  /// leaving the app is set to mean PiP, so a home swipe morphs the picture
  /// into the window (Android's recommended path, and AEP's "smooth, no
  /// pause" requirement) instead of the late manual entry from
  /// onUserLeaveHint, which the gesture-navigation animation outruns.
  /// Disarmed when paused, in a Private Folder video, or when leaving the
  /// app means "stop" or "background audio".
  bool _autoPipArmed = false;
  void _syncAutoPip() {
    if (!mounted || !Platform.isAndroid) return;
    final st = ref.read(playerControllerProvider);
    final mode =
        ref.read(extraSettingsProvider).getStr(StringSetting.stickyVideo);
    final want = !widget.isPrivate &&
        st.isPlaying &&
        !st.inSystemPip &&
        mode != 'stop' &&
        mode != 'background' &&
        ref.read(playerSettingsProvider).get(PlayerSetting.bgPipMode);
    if (!want && !_autoPipArmed) return;
    int w = 16, h = 9;
    if (st.videoTracks.isNotEmpty) {
      final v = st.videoTracks.first;
      if ((v.width ?? 0) > 0 && (v.height ?? 0) > 0) {
        w = v.width!;
        h = v.height!;
      }
    }
    Rect? src;
    final ro = _videoBoundaryKey.currentContext?.findRenderObject();
    if (ro is RenderBox && ro.hasSize) {
      src = ro.localToGlobal(Offset.zero) & ro.size;
    }
    _autoPipArmed = want;
    // ignore: discarded_futures
    ref.read(pipServiceProvider).setAutoEnterPip(want,
        width: w, height: h, sourceRect: src, isPlaying: st.isPlaying);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState appState) {
    super.didChangeAppLifecycleState(appState);
    // Recorded before every early return below, because "which gate turned it
    // away" is exactly the question four rounds of guessing could not answer.
    PlaybackLog.add('lifecycle ${appState.name} mounted=$mounted');
    // v1.61: the real guard. `mounted` below is kept as a second check but it
    // is NOT sufficient on its own — see [_disposed].
    if (_disposed) return;
    // Under a newer player screen this one plays nothing: the one on top
    // pauses, keeps or detaches the film (see [_onTop]).
    if (_superseded) return;
    // If this player is already being torn down, do nothing — otherwise a
    // late resume callback could re-assert immersiveSticky just as the user
    // lands back on the main shell, hiding the nav bar there. (The shell
    // separately re-asserts edge-to-edge on resume as a backstop.)
    if (!mounted) return;
    // Phase 13: Background play handling.
    // Phase 45 refinements:
    // 1. ALSO keep playing if we're in real Android Picture-in-Picture
    //    (the system pauses our Activity but PiP keeps the surface
    //    visible, so audio + video should continue).
    // 2. RACE WINDOW: when the user presses Home with bgPipMode on,
    //    Android sends `inactive` → `paused` → onPictureInPictureModeChanged.
    //    Our `inSystemPip` flag only flips on the third callback, so a
    //    naive paused-check would pause the player just before PiP
    //    starts and the user would see a black PiP window. To avoid
    //    that we honor the `_pipTransitionInFlight` flag set by the
    //    onUserLeaveHint handler — it's true ONLY for a short window
    //    after a Home press, never for phone-sleep / incoming-call /
    //    app-switch events which should still pause.
    // 3. AppLifecycleState.inactive is the transient state between
    //    foreground and PiP / phone-sleep; never pause on this one.
    final playerState = ref.read(playerControllerProvider);
    final isBackgroundPlay = playerState.isBackgroundPlay;
    final inSystemPip = playerState.inSystemPip;
    final controller = ref.read(playerControllerProvider.notifier);

    // Before any branch below can return: what watching was like so far,
    // kept on the phone in case the app is closed from the background and
    // this screen never gets to send it (PlaybackReporter.stashSummary).
    if (appState == AppLifecycleState.paused ||
        appState == AppLifecycleState.hidden) {
      try {
        // ignore: discarded_futures
        _reporter?.stashSummary(controller.qoe.toMeta(DateTime.now()));
      } catch (e) {
        PlaybackLog.add('summary keep failed: $e');
      }
    }

    // Privacy override: a Private Folder video is ALWAYS paused the moment
    // we lose the foreground — no background play, no PiP exemption.
    if (widget.isPrivate) {
      if (appState != AppLifecycleState.resumed) {
        controller.pause();
      }
      return;
    }

    if (appState == AppLifecycleState.paused ||
        appState == AppLifecycleState.hidden) {
      _bgDetachTimer?.cancel();
      if (!isBackgroundPlay && !inSystemPip && !_pipTransitionInFlight) {
        controller.pause();
        // And no session left to start it again unseen.
        controller.endSession();
      } else if (isBackgroundPlay &&
          !inSystemPip &&
          !_pipTransitionInFlight) {
        // A real background transition, and the surface is about to go.
        // Detach the video output now so the audio thread has nothing left to
        // wait on. Not done in system PiP: there the surface stays alive and
        // the whole point is that the picture keeps showing.
        //
        // BUG FIX (v1.54) — `_pipTransitionInFlight` was honoured by the pause
        // branch above but not by this one, and the two need it for the same
        // reason. Pressing Home with PiP enabled sends `paused` BEFORE
        // onPictureInPictureModeChanged, so `inSystemPip` is still false here
        // and the detach fired on its way into PiP: audio playing over a black
        // PiP window, with nothing to put the picture back afterwards.
        // ignore: discarded_futures
        controller.setBackgroundAudioMode(true);
      }
      // Otherwise the player keeps running (BG play / system PiP /
      // PiP-imminent after a Home press with bgPipMode on).
    } else if (appState == AppLifecycleState.inactive) {
      // `inactive` is ambiguous. It covers a PiP transition and a screen-off
      // (which on some devices never goes on to `paused`), but ALSO a pulled
      // notification shade or a permission dialog — moments when the video is
      // still partly on screen and detaching it would black the picture out
      // for no reason.
      //
      // So `inactive` only ARMS the detach. If we are still not resumed a
      // moment later this really was a background transition and the detach
      // runs; if the user let the shade go and we are back, the timer is
      // cancelled and nothing ever flickered.
      if (isBackgroundPlay && !widget.isPrivate && !inSystemPip) {
        _bgDetachTimer?.cancel();
        // v1.51 — ask Android instead of guessing.
        //
        // The 1.2 s timer below is still the right answer for a notification
        // shade (come back within a second and the picture never flickers),
        // but it is the wrong answer for a screen-off, where every millisecond
        // spent waiting is a millisecond libmpv spends filling a buffer queue
        // nothing is draining. PowerManager.isInteractive() separates the two
        // cases in a single, cheap round trip, so the shade keeps its grace
        // period and the screen-off gets none.
        //
        // (The native ACTION_SCREEN_OFF broadcast normally beats this to it
        // and the detach is already done by the time we get here — this is
        // the belt to that pair of braces, for OEM builds that delay or
        // suppress the broadcast.)
        // ignore: discarded_futures
        _detachNowIfScreenOff();
        _bgDetachTimer = Timer(const Duration(milliseconds: 1200), () {
          if (!mounted) return;
          final st = ref.read(playerControllerProvider);
          if (!st.isBackgroundPlay || st.inSystemPip) return;
          // ignore: discarded_futures
          ref
              .read(playerControllerProvider.notifier)
              .setBackgroundAudioMode(true);
        });
      }
    } else if (appState == AppLifecycleState.resumed) {
      _bgDetachTimer?.cancel();
      // Back in foreground → restore normal audio/video coupling so the
      // picture is in sync again.
      // ignore: discarded_futures
      controller.setBackgroundAudioMode(false);
      // The media session again, if leaving ended it (a TV's).
      controller.resumeSession();
      // Re-apply immersive mode — but ONLY if this player is still the
      // top-most route. If the user backed out to the shell while the app
      // was in the background, re-asserting immersive here would hide the
      // main screen's nav bar (the bug being fixed). Guarding on
      // ModalRoute.isCurrent keeps immersive scoped to the player, while the
      // shell restores edge-to-edge for itself.
      final playerIsTop = ModalRoute.of(context)?.isCurrent ?? true;
      if (playerIsTop) {
        _applySystemUiMode();
      }
      // No automatic resume; user controls playback explicitly. Also
      // clear the PiP-imminent flag if we ended up back in foreground
      // without entering PiP (e.g. user cancelled the gesture).
      _pipTransitionInFlight = false;
    }
  }

  /// Resolve an ambiguous `inactive` by asking the platform whether the
  /// display is actually off, and detach immediately when it is.
  Future<void> _detachNowIfScreenOff() async {
    final bg = ref.read(backgroundPlaybackServiceProvider);
    final on = await bg.isInteractive();
    if (on) return; // shade / dialog — let the grace timer decide.
    if (!mounted) return;
    final st = ref.read(playerControllerProvider);
    if (!st.isBackgroundPlay || st.inSystemPip || widget.isPrivate) return;
    _bgDetachTimer?.cancel();
    await ref
        .read(playerControllerProvider.notifier)
        .setBackgroundAudioMode(true);
  }

  /// Phase 45: true between an `onUserLeaveHint` (Home press with
  /// bgPipMode on) and the subsequent `onPictureInPictureModeChanged`
  /// — the few hundred ms where Android has paused our Activity but
  /// PiP hasn't formally entered yet. Without this flag we'd pause
  /// playback on the intermediate `paused` callback and the user
  /// would see a black PiP window. Cleared automatically on
  /// `resumed` (cancelled PiP) or in `onPipModeChanged` (PiP entered).
  bool _pipTransitionInFlight = false;

  /// The bars' and cutout's insets even while hidden; see [StableInsets].
  EdgeInsets _stable = EdgeInsets.zero;

  Future<void> _refreshStableInsets() async {
    final v = await StableInsets.read();
    if (!mounted) return;
    if (const bool.fromEnvironment('INNOCENT_LAB')) {
      // Each side by name: a release build prints an EdgeInsets as
      // "Instance of 'EdgeInsets'".
      final pad = MediaQuery.maybeOf(context)?.padding ?? EdgeInsets.zero;
      debugPrint('LAB insets stable l=${v.left} t=${v.top} r=${v.right} '
          'b=${v.bottom} padding l=${pad.left} t=${pad.top} r=${pad.right} '
          'b=${pad.bottom} bar=${SystemInsets.bottomBar}');
    }
    if (v != _stable) setState(() => _stable = v);
  }

  /// Where the controls may go — MX's geometry, measured on its
  /// screenshots of the same phone:
  ///  * portrait: under the status bar, above the navigation bar (reserved
  ///    even while hidden, so Prev/Play/Next never sit under Back/Home);
  ///  * landscape: clear of the status bar at the top and of the side nav
  ///    bar and camera cutout at the sides. The old layout used only what
  ///    Flutter reports, which is zero for a hidden bar, so in landscape the
  ///    controls ran edge to edge and the bottom row kept the PORTRAIT nav
  ///    bar's height under it.
  EdgeInsets _controlsInsets(BuildContext context) {
    final mq = MediaQuery.of(context);
    if (mq.orientation == Orientation.landscape) {
      return EdgeInsets.fromLTRB(
        math.max(mq.padding.left, _stable.left),
        math.max(mq.padding.top, _stable.top),
        math.max(mq.padding.right, _stable.right),
        math.max(mq.padding.bottom, _stable.bottom),
      );
    }
    return EdgeInsets.only(
      top: mq.padding.top,
      bottom: math.max(math.max(mq.padding.bottom, _stable.bottom),
          SystemInsets.bottomBar),
    );
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // New orientation, new insets — read now and again once the rotation
    // has settled (the window's insets can arrive a frame after the size).
    // ignore: discarded_futures
    _refreshStableInsets();
    Future<void>.delayed(const Duration(milliseconds: 400), () {
      // ignore: discarded_futures
      if (mounted) _refreshStableInsets();
    });
    // Settings → Player → Controls → "Lock screen on rotation: automatically
    // lock screen when device rotates."
    //
    // Rotating is the moment a phone is most likely to be in a hand, a bag or
    // a lap, so it is also the moment a stray touch is most likely — which is
    // the whole reason MX Player offers this. The switch had no reader.
    if (!mounted) return;
    // The WINDOW's new size, not MediaQuery's: this runs before the rebuild,
    // so MediaQuery still holds the old shape — every turn was read as the
    // orientation it came from, and the lock came one rotation late
    // (test/player_controls_test.dart).
    final size = View.maybeOf(context)?.physicalSize;
    if (size == null || size.isEmpty) return;
    final now =
        size.width >= size.height ? Orientation.landscape : Orientation.portrait;
    final was = _lastOrientation;
    _lastOrientation = now;
    if (was == null || was == now) return;
    if (!ref
        .read(playerSettingsProvider)
        .get(PlayerSetting.ctlLockOnRotation)) {
      return;
    }
    final controller = ref.read(playerControllerProvider.notifier);
    if (!ref.read(playerControllerProvider).isLocked) {
      controller.toggleLock();
    }
  }

  /// Show the "enable Picture-in-picture permission" guidance at most once per
  /// app session (static → survives player re-opens) so we nudge the user
  /// toward the fix without nagging on every PiP tap.
  static bool _pipPermPromptedThisSession = false;

  /// The next video, while its card is up (see [UpNextCard]).
  UpNextOffer? _upNext;

  /// Completed by dispose(), for [_playUpNext].
  Completer<void>? _gone;

  /// The film ended: if its opener said what comes next, show the card and
  /// tell the controller the end is handled.
  bool _takeOverEnd() {
    if (!mounted) return false;
    final offer = UpNext.offerFor(widget.videoUri);
    if (offer == null) return false;
    setState(() => _upNext = offer);
    return true;
  }

  /// Closes this player and opens the next video. The opener's function
  /// pushes a fresh player for it, with its own grant, resume point and Up
  /// next.
  Future<void> _playUpNext({required bool byItself}) async {
    if (byItself) {
      UpNext.noteUnattended();
    } else {
      UpNext.noteChosen();
    }
    final offer = UpNext.take(widget.videoUri);
    setState(() => _upNext = null);
    if (offer == null || !mounted) return;
    _stopAudioIfLeaving();
    final gone = _gone = Completer<void>();
    if (context.canPop()) context.pop();
    // This State is closing; the code below runs on after it, which is the
    // point: it waits until the teardown has run, so nothing of it can land
    // on the next player.
    await gone.future
        .timeout(const Duration(seconds: 3), onTimeout: () {});
    await offer.play();
  }

  /// Begins reporting progress, for catalogue playback only.
  ///
  /// NOTHING HAPPENS FOR A LOCAL FILE, and that is the first check rather than
  /// a filter further down: a viewer's own library is not the catalogue's
  /// business, and the cheapest way to guarantee that is for the reporter
  /// never to exist.
  ///
  /// The EventSender is read ONCE and held, rather than read from `ref` on
  /// each tick. Two reasons: the timer outlives at least one rebuild, and
  /// `dispose()` may not touch `ref` at all — see the long note on
  /// [deactivate] — so holding the object is what lets the teardown below
  /// send its last event.
  /// A newer player screen has the controller ([_onTop]). What this
  /// screen's playback was like and where it stopped go out NOW: the
  /// newcomer resets the measurement and opens its own film right after.
  void _supersede() {
    if (_superseded) return;
    _superseded = true;
    _reportTimer?.cancel();
    _reportTimer = null;
    PlaybackLog.add('player: a newer player screen took over; this one has said its last');
    final reporter = _reporter;
    if (reporter == null) return;
    try {
      final svc = ref.read(videoPlayerServiceProvider);
      final at = svc.position;
      final of = svc.duration;
      reporter.reportSummary(
          ref.read(playerControllerProvider.notifier).qoe.toMeta(DateTime.now()),
          position: at,
          duration: of);
      reporter.finish(position: at, duration: of);
      _rememberPoint(at, of, last: true);
    } catch (e) {
      PlaybackLog.add('superseded report failed: $e');
      try {
        reporter.finish();
      } catch (_) {}
    }
  }

  /// The playback's last events, as this screen closes ([deactivate]).
  void _reportLast() {
    try {
      final svc = ref.read(videoPlayerServiceProvider);
      // What watching was like, just before the last progress row.
      try {
        _reporter?.reportSummary(
            ref.read(playerControllerProvider.notifier).qoe.toMeta(DateTime.now()),
            position: svc.position,
            duration: svc.duration);
      } catch (e) {
        PlaybackLog.add('summary report failed: $e');
      }
      _reporter?.finish(position: svc.position, duration: svc.duration);
      _rememberPoint(svc.position, svc.duration, last: true);
    } catch (e) {
      // Still finish, with whatever the reporter already saw.
      PlaybackLog.add('final report failed: $e');
      try {
        _reporter?.finish();
      } catch (_) {}
    }
  }

  /// Hands the controller's callbacks back as this screen closes.
  void _releaseCallbacks() {
    // Hand the callback back before this screen goes. The controller outlives
    // the screen, so a callback left pointing at a finished reporter would
    // attribute the NEXT video's start-up time to the previous title — and a
    // finished reporter drops it, so the new one would be missing instead.
    try {
      ref.read(playerControllerProvider.notifier).onFirstFrame = null;
      ref.read(playerControllerProvider.notifier).onStall = null;
      ref.read(playerControllerProvider.notifier).onLadderStall = null;
      ref.read(playerControllerProvider.notifier).onPlaybackError = null;
      ref.read(playerControllerProvider.notifier).onFinished = null;
    } catch (_) {
      // Nothing to release if the provider is already gone.
    }
  }

  void _startReporting() {
    final id = widget.titleId;
    if (id == null || id.isEmpty) return;
    try {
      _reporter = PlaybackReporter(
        ref.read(eventSenderProvider),
        titleId: id,
        assetId: widget.assetId,
      );
    } catch (e) {
      // Analytics must never be the reason a video will not open, which is
      // the same rule the subtitle-timing read above follows.
      PlaybackLog.add('reporter init failed: $e');
      return;
    }
    // The controller measures the black screen; only this screen knows which
    // title it belonged to. The callback is the seam between them, and it is
    // why the player — which also plays local files, music and vault content
    // — never has to learn what a title id is.
    try {
      final ctrl = ref.read(playerControllerProvider.notifier);
      // One viewing of this title, reopens and renewals included: the
      // summary sent at the end covers all of it (PlaybackQoe).
      ctrl.qoe.reset();
      ctrl.onFirstFrame = (took) => _reporter?.reportOpen(took);
      // The same seam, for the same reason: the controller measures WHY
      // playback stopped and only this screen knows which title it was.
      ctrl.onStall = (reason) => _reporter?.reportStall(reason.toMeta());
      // On the ladder, measured as the stall ends; the line's speed as the
      // proxy last read it travels with it (the proxy is this feature's).
      ctrl.onLadderStall = (meta) {
        final kbps = StreamCacheServer.networkKbps.value;
        _reporter?.reportStall(<String, dynamic>{
          ...meta,
          if (kbps != null && kbps > 0) 'have_kbps': kbps,
        });
      };
      ctrl.onPlaybackError = (code) => _reporter?.reportError(code);
    } catch (e) {
      PlaybackLog.add('open timing not wired: $e');
    }
    _reportTimer = Timer.periodic(PlaybackReporter.reportEvery, (_) {
      if (!mounted) return;
      _reportProgress();
    });
  }

  /// One progress sample, from the ENGINE rather than from the UI state.
  ///
  /// `state.position` is rounded to whole seconds for the scrubber and only
  /// updates when the widget rebuilds, which it does not while the controls
  /// are hidden — so sampling it would report a position frozen at whenever
  /// the overlay last faded out.
  void _reportProgress() {
    final reporter = _reporter;
    if (reporter == null || _superseded) return;
    try {
      final svc = ref.read(videoPlayerServiceProvider);
      reporter.report(svc.position, svc.duration);
      _rememberPoint(svc.position, svc.duration);
    } catch (e) {
      PlaybackLog.add('progress report failed: $e');
    }
  }

  /// Where this catalogue video stands, kept by the Movies feature so the
  /// film reopens here (see WatchPoint). The player itself still writes
  /// nothing down for a stream.
  void _rememberPoint(Duration position, Duration duration,
      {bool last = false}) {
    final id = widget.titleId;
    if (id == null || id.isEmpty || position <= Duration.zero) return;
    final points = ref.read(watchPointsProvider.notifier);
    final assetId = widget.assetId;
    final finished = last &&
        PlaybackReporter.completed(
            furthestS: position.inSeconds, durationS: duration.inSeconds);
    void write() => points.record(
          titleId: id,
          assetId: assetId,
          position: position,
          duration: duration,
          finished: finished,
        );
    // THE LAST POINT IS WRITTEN JUST AFTER (15 Nov 2026). It is taken as the
    // screen leaves (deactivate) or as a newer player arrives (initState of
    // that one): both while the tree is changing, where a provider must not
    // change — Riverpod refuses it in a debug build, and listeners told then
    // can draw a half-changed tree. The notifier is the app's, so it is
    // there after this screen is not.
    if (last) {
      Future<void>.microtask(write);
    } else {
      write();
    }
  }

  /// v1.61 — the last moment `ref` is legal.
  ///
  /// Riverpod's ConsumerStatefulElement marks itself disposed inside
  /// `unmount()`, and `unmount()` is what calls `State.dispose()`. So EVERY
  /// `ref.read` in dispose() throws, always — it is not a race. `deactivate()`
  /// runs before unmount, so the values dispose() needs are taken here and
  /// dispose() never touches `ref` again.
  @override
  void deactivate() {
    // FIRST, and inside its own guard: this is the last event of the
    // playback, and it carries where the viewer actually stopped — the single
    // most valuable row the log collects. Losing it to an unrelated snapshot
    // failure below would lose the answer to "does this title hold people".
    // A superseded screen said its last as the newer one arrived, and the
    // engine and the controller's callbacks are that one's now ([_supersede]).
    if (!_superseded) {
      _reportLast();
      _releaseCallbacks();
    }
    try {
      _floatingPipActiveAtTeardown = ref.read(floatingPipProvider).isActive;
      _controllerAtTeardown = ref.read(playerControllerProvider.notifier);
      _openGenerationAtTeardown = _controllerAtTeardown?.openGeneration;
      _pipServiceAtTeardown = ref.read(pipServiceProvider);
    } catch (e) {
      // Never let a snapshot failure stop the teardown that follows it.
      PlaybackLog.add('deactivate snapshot failed: $e');
    }
    super.deactivate();
  }

  /// WHAT THIS IS RECOVERING FROM (v1.61, from a device crash log).
  ///
  /// dispose() used to call `ref.read(floatingPipProvider)` on its 34th line.
  /// That throws — see [deactivate] — so everything after it never ran:
  /// playback was never stopped, libmpv was never destroyed, the PiP callbacks
  /// kept pointing into a dead widget, the wakelock stayed held, the
  /// orientation lock was never lifted, `super.dispose()` never happened, and
  /// `WidgetsBinding.instance.removeObserver(this)` never happened either — so
  /// the finished screen stayed subscribed to lifecycle events and kept
  /// throwing on each one. The log showed three of those, then a second video
  /// being opened on top of a libmpv nobody owned, then the process aborting
  /// in native code.
  ///
  /// Two rules follow, and they are the point of this method:
  ///   1. NO `ref` HERE. Use the [deactivate] snapshot.
  ///   2. EVERY STEP IS INDEPENDENT. Each is wrapped, so one failure can cost
  ///      at most its own line — never the rest of the teardown.
  @override
  void dispose() {
    // FIRST, before anything that could throw. A leaked observer is the one
    // failure that outlives the screen and keeps firing forever.
    _disposed = true;
    _subtitleHeld.dispose();
    if (const bool.fromEnvironment('INNOCENT_LAB') &&
        SmoothLab.open == _labOpen) {
      SmoothLab.open = null;
      SmoothLab.close = null;
      SmoothLab.playing = null;
      SmoothLab.audio = null;
      SmoothLab.act = null;
    }
    if (const bool.fromEnvironment('INNOCENT_LAB')) {
      ExoEngine.labNative.removeListener(_labNativeChanged);
      ExoEngine.labTexture.removeListener(_labNativeChanged);
    }
    // The film back on the texture (the in-app picture-in-picture window
    // may go on playing it), the route's listener off.
    _step('filmSurface', () {
      _fingersDone?.cancel();
      _routeAnimation?.removeStatusListener(_routeStatus);
      final e = _filmEngine;
      _filmEngine = null;
      // ignore: discarded_futures
      _filmSizeSub?.cancel();
      e?.onSurface.removeListener(_filmChanged);
      // ignore: discarded_futures
      e?.useSurface(false);
      // After the tree is unlocked (a glass elsewhere rebuilds on it), and
      // only if no other player screen has taken over.
      scheduleMicrotask(() {
        if (_onTop == null) PlayerUi.filmBehind.value = false;
      });
    });
    if (identical(_onTop, this)) _onTop = null;
    if (PlayerToastController.current == _toast) {
      PlayerToastController.current = null;
    }
    try {
      WidgetsBinding.instance.removeObserver(this);
    } catch (_) {}
    _step('remoteFocus', () {
      _remoteFocus.dispose();
      _playFocus.dispose();
    });
    _step('overlayTimer', () => _overlayTimer?.cancel());
    _step('noticeTimer', () => _noticeTimer?.cancel());
    // The final event has already gone out in deactivate(), where `ref` was
    // still legal. All that is left here is the timer, which would otherwise
    // keep firing into a dead widget every thirty seconds.
    _step('reportTimer', () => _reportTimer?.cancel());
    _step('overlayMsg', () => _overlayMsg.dispose());
    _step('toast', () => _toast.dispose());
    // Release the screen-capture claim taken in initState. Paired exactly:
    // the service counts holders, so a missed release here would leave the
    // whole app capture-blocked until it restarted.
    if (widget.isPrivate || widget.secureScreen) {
      // ignore: discarded_futures
      SecureScreenService.instance.release();
    }
    // Decide whether playback should survive leaving this screen.
    // It should ONLY survive when the floating PiP window is taking over —
    // that window is a live widget that renders this playback and can stop it.
    //
    // THE PILE-UP FIX (v1.55). This used to keep playing for background-play
    // too, and that is where every voice in the pile came from.
    //
    // libmpv's threads belong to the PROCESS, not to the Dart isolate. Nothing
    // in Flutter tears them down: `mpv_destroy` only runs if someone calls
    // dispose. So playback that outlives the player screen is playback that
    // nobody owns — and when the engine is destroyed (swipe the app away) the
    // isolate goes with it while those native threads keep running. Relaunching
    // builds a NEW engine, a NEW isolate and a NEW libmpv, which cannot even
    // see the orphan: statics do not survive an isolate. So it plays alongside
    // it. Do that a few times and every video you have opened is singing at
    // once, and only Force Stop — killing the process — clears them, exactly as
    // reported.
    //
    // MX Player draws this line in the same place: background play means the
    // audio keeps going while the APP is in the background — screen off, Home,
    // another app — not that it keeps going after you have closed the video.
    // Backing out of the player closes the video. So it stops here, and libmpv
    // is once again owned by something that can stop it for its whole life.
    final keepPlaying = _floatingPipActiveAtTeardown;
    if (!keepPlaying) {
      _step('stopPlayback', () {
        final notifier = _controllerAtTeardown;
        if (notifier == null) {
          // Nothing else can stop libmpv once this screen is gone, so a lost
          // snapshot is worth a line in the log rather than silence.
          PlaybackLog.add('TEARDOWN: no controller snapshot — playback NOT stopped');
          return;
        }
        if (_openGenerationAtTeardown != null &&
            notifier.openGeneration != _openGenerationAtTeardown) {
          PlaybackLog.add('TEARDOWN: a newer video took over — not stopped');
          return;
        }
        // Stop the audio-only foreground service if it was started, then
        // hard-stop the player so no audio lingers in the background.
        notifier.stopBackgroundPlaybackService();
        // ignore: discarded_futures
        notifier.stopPlayback();
      });
    }
    // Phase 45: unregister the PiP listeners we set in initState — the
    // PipService is a singleton kept alive by Riverpod, so leaving the
    // callbacks pointing into a disposed State would invoke methods on
    // a dead widget tree.
    _step('pipCallbacks', () {
      // A superseded screen's callbacks were replaced by the screen on top.
      if (_superseded) return;
      final pipSvc = _pipServiceAtTeardown;
      // Only drop the PiP callbacks if we're NOT handing off to the floating
      // window. When the user pops the player into the in-app floating window,
      // the floating overlay installs its OWN handlers (so leaving the app
      // from there enters system PiP); clearing here would wipe them.
      if (pipSvc != null && !_floatingPipActiveAtTeardown) {
        pipSvc.onUserLeaveHint = null;
        pipSvc.onPipModeChanged = null;
        pipSvc.onPipPlayPause = null;
        pipSvc.onPipSeek = null;
        // Leaving the player for the library must not PiP the library.
        // ignore: discarded_futures
        if (_autoPipArmed) pipSvc.setAutoEnterPip(false);
      }
    });
    // (removeObserver has already run, on the first line.)
    _step('systemUi', () {
      // The screen on top still plays full screen, in its orientation.
      if (_superseded) return;
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      // On a phone the app is portrait-locked and only the player may rotate,
      // so leaving it must restore portrait — otherwise the whole app stays
      // stuck in landscape after backing out of a rotated video. Tablets and
      // TVs go back to following the device (DeviceProfile).
      // ignore: discarded_futures
      DeviceProfile.applyAppOrientation();
    });
    // AUDIT FIX — this used to run unconditionally, including when the user
    // had just popped the video into the in-app floating window. That window
    // keeps rendering VIDEO inside the app, so releasing the screen wakelock
    // let the display time out and sleep on top of a playing picture. Keep it
    // held while the floating player is alive; its own teardown releases it.
    _step('bgDetachTimer', () => _bgDetachTimer?.cancel());
    _step('wakelock', () {
      // One wakelock for the app: the screen on top's film needs it.
      if (!_floatingPipActiveAtTeardown && _wakelockHeld && !_superseded) {
        _wakelockHeld = false;
        // ignore: discarded_futures
        WakelockPlus.disable();
      }
    });
    _step('hwKeys', () {
      if (!_superseded) _hwKeys.disable();
    });
    // Recorded so the NEXT crash log can say whether teardown finished. A
    // missing line here is the signal that something threw in a place still
    // not covered.
    PlaybackLog.add('player teardown done keepPlaying=$keepPlaying');
    // Up next waits for this: the next video opens only once this one is
    // fully torn down (its stop(), PiP callbacks and orientation are this
    // screen's, and would otherwise land on the new player).
    _gone?.complete();
    super.dispose();
  }

  /// Run one teardown step in isolation.
  ///
  /// The whole failure this release fixes was one throwing line taking the
  /// other thirty with it, so each step gets its own guard and its own name in
  /// the log. The name is what makes the next log readable: "teardown step
  /// stopPlayback failed" says immediately which resource leaked.
  void _step(String name, void Function() body) {
    try {
      body();
    } catch (e) {
      PlaybackLog.add('TEARDOWN step $name failed: $e');
      if (kDebugMode) debugPrint('player_screen teardown $name: $e');
    }
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  String _fmtTimerBadge(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Set<ShortcutItem> _activeSet(PlayerState state) {
    final s = <ShortcutItem>{};
    if (state.loopMode != LoopMode.off || state.isLoopEnabled) s.add(ShortcutItem.loop);
    if (state.isMuted) s.add(ShortcutItem.mute);
    if (state.isShuffleEnabled) s.add(ShortcutItem.shuffle);
    if (state.isMirrorMode) s.add(ShortcutItem.mirrorMode);
    if (state.isVerticalFlip) s.add(ShortcutItem.verticalFlip);
    if (state.isNightMode) s.add(ShortcutItem.nightMode);
    if (state.isBackgroundPlay) s.add(ShortcutItem.backgroundPlay);
    if (state.playbackSpeed != 1.0) s.add(ShortcutItem.playbackSpeed);
    if (state.sleepTimer.isActive) s.add(ShortcutItem.sleepTimer);
    if (state.abPointA != null) s.add(ShortcutItem.abRepeat);
    return s;
  }

  Future<void> _captureScreenshot(BuildContext context) async {
    // A vault film or a protected one is not screenshot-able (FLAG_SECURE,
    // SecureScreenService): the shortcut must not copy its picture out
    // either — before 27 Nov 2026 it saved a plain PNG of it.
    if (widget.isPrivate || widget.secureScreen) {
      _showOverlay(AppStrings.of(context).plScreenshotOff);
      return;
    }
    try {
      // The film on its own SurfaceView (P1): Flutter's layer holds nothing
      // of it, so the frame comes by PixelCopy, at the film's resolution.
      final film = _filmEngine;
      Uint8List? shot;
      if (film != null && film.onSurface.value) {
        shot = await film.filmShot();
        PlaybackLog.add('screenshot: the film\'s own surface '
            '(${shot == null ? 'no picture' : '${shot.length} B'})');
        if (!context.mounted) return;
      }
      ByteData? byteData;
      if (shot != null) {
        byteData = ByteData.sublistView(shot);
      } else {
        final boundary = _videoBoundaryKey.currentContext?.findRenderObject()
            as RenderRepaintBoundary?;
        if (boundary == null) {
          _showSnack(context, AppStrings.of(context).plScreenshotFailed);
          return;
        }
        final image = await boundary.toImage(pixelRatio: 2.0);
        byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      }
      if (byteData == null) {
        PlaybackLog.add('screenshot: no picture');
        // `toImage` / `toByteData` above are both awaits, so match the
        // `context.mounted` guard this method already uses on its success and
        // error paths. The screenshot has failed either way; the only question
        // is whether there is still a Scaffold to say so in.
        if (context.mounted) {
          _showSnack(context, AppStrings.of(context).plScreenshotFailed);
        }
        return;
      }
      // The view's own bytes: a channel's answer can sit inside a larger
      // buffer.
      final bytes = byteData.buffer
          .asUint8List(byteData.offsetInBytes, byteData.lengthInBytes);
      final ts = DateTime.now().millisecondsSinceEpoch;

      // Into the phone's gallery (Pictures/Innocent), where a viewer looks
      // for a screenshot: Android 10 and later take the picture into
      // MediaStore without a permission. It went to the app's own
      // documents folder, which nothing on the phone shows: "Saved:
      // screenshot_….png" and no way to find it (27 Nov 2026).
      try {
        // The gallery names it after its title (MediaStore DISPLAY_NAME).
        final name = 'Innocent_$ts';
        await PhotoManager.editor.saveImage(bytes,
            filename: '$name.png', title: name, relativePath: 'Pictures/Innocent');
        PlaybackLog.add('screenshot: in the gallery (${bytes.length} B)');
        if (!context.mounted) return;
        _showOverlay(AppStrings.of(context).plSavedGallery);
        return;
      } catch (e) {
        // Android 9 and older (no permission to write there): the app's
        // own folder, as before.
        PlaybackLog.add('screenshot: not in the gallery '
            '(${e.runtimeType}); the app\'s own folder');
      }
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/screenshot_$ts.png');
      await file.writeAsBytes(bytes);

      if (!context.mounted) return;
      _showOverlay(AppStrings.of(context).plSaved(p.basename(file.path)));
    } catch (e) {
      PlaybackLog.add('screenshot: failed (${e.runtimeType})');
      if (!context.mounted) return;
      _showSnack(context, AppStrings.of(context).plScreenshotError(e));
    }
  }

  Future<void> _enterPip(BuildContext context) async {
    // The on-screen PiP button. Its behaviour follows the "Use custom PiP"
    // setting:
    //   • ON  (default) → in-app floating overlay: the video shrinks into a
    //     draggable window and we drop back to the screen the user came from
    //     (e.g. the Movies folder), staying INSIDE Innocent.
    //   • OFF           → Android system PiP: the video floats over other
    //     apps / the launcher.
    // (Leaving the app entirely always uses system PiP — see onUserLeaveHint
    //  — because the in-app overlay can't draw outside Innocent.)
    final useCustom =
        ref.read(playerSettingsProvider).get(PlayerSetting.useCustomPip);
    ref.read(playerControllerProvider.notifier).closePanel();
    if (useCustom) {
      // Continuing over OTHER apps (once the user leaves Innocent from the
      // floating window) relies on the system Picture-in-picture permission.
      // It's ON by default on stock Android but some OEMs ship it OFF / the
      // user can revoke it — in which case the hand-off silently fails. The
      // first time in a session we notice it's off, point the user at the
      // Settings toggle instead of failing quietly.
      if (!_pipPermPromptedThisSession) {
        final allowed = await ref.read(pipServiceProvider).isPipAllowed();
        if (!allowed && context.mounted) {
          _pipPermPromptedThisSession = true;
          final goToSettings = await _showPipPermissionDialog(context);
          if (goToSettings == true) {
            await ref.read(pipServiceProvider).openPipSettings();
            return;
          }
        }
      }
      // The permission check and its dialog above are awaits, so the player
      // screen can be gone by now. Do NOT open the floating window in that
      // case: it would leave a video hovering over a screen the user has
      // already left, with no player behind it to expand back into. Bailing
      // out entirely is the decided behaviour — a PiP the user asked for is
      // worth less than one they cannot get rid of.
      if (!context.mounted) return;
      ref.read(floatingPipProvider.notifier).activate(
            // THE LIVE ADDRESS, NOT THE ONE WE WERE BORN WITH.
            //
            // `widget.videoUri` is immutable, but a renewed stream is playing
            // from a DIFFERENT url than the one this screen was pushed with.
            // Handing the little window the original means it carries a dead
            // address, and expanding back fails the adopt check below — so the
            // player reopens a url that expired, and playback restarts from
            // zero on a link that cannot work.
            ref.read(playerControllerProvider.notifier).activeUri ??
                widget.videoUri,
            _title,
            secure: widget.isPrivate || widget.secureScreen,
            ephemeral: widget.ephemeral,
          );
      if (context.canPop()) {
        _lockPortraitOnExit();
        context.pop();
      }
      return;
    }
    // System PiP path.
    final st = ref.read(playerControllerProvider);
    int w = 16;
    int h = 9;
    if (st.videoTracks.isNotEmpty) {
      final v = st.videoTracks.first;
      final vw = v.width ?? 0;
      final vh = v.height ?? 0;
      if (vw > 0 && vh > 0) {
        w = vw;
        h = vh;
      }
    }
    Rect? srcRect;
    final ro = _videoBoundaryKey.currentContext?.findRenderObject();
    if (ro is RenderBox && ro.hasSize) {
      srcRect = ro.localToGlobal(Offset.zero) & ro.size;
    }
    final pipSvc = ref.read(pipServiceProvider);
    final entered = await pipSvc.enterPip(
      width: w,
      height: h,
      isPlaying: st.isPlaying,
      sourceRect: srcRect,
    );
    // If the device can't do system PiP, fall back to the in-app overlay so
    // the button always does *something* useful.
    if (!entered && context.mounted) {
      ref.read(floatingPipProvider.notifier).activate(
            // THE LIVE ADDRESS, NOT THE ONE WE WERE BORN WITH.
            //
            // `widget.videoUri` is immutable, but a renewed stream is playing
            // from a DIFFERENT url than the one this screen was pushed with.
            // Handing the little window the original means it carries a dead
            // address, and expanding back fails the adopt check below — so the
            // player reopens a url that expired, and playback restarts from
            // zero on a link that cannot work.
            ref.read(playerControllerProvider.notifier).activeUri ??
                widget.videoUri,
            _title,
            secure: widget.isPrivate || widget.secureScreen,
            ephemeral: widget.ephemeral,
          );
      if (context.canPop()) {
        _lockPortraitOnExit();
        context.pop();
      }
    }
  }

  /// One-time-per-session prompt explaining that over-apps playback needs the
  /// system Picture-in-picture permission, with a shortcut into Settings.
  /// Returns true if the user chose to open Settings.
  Future<bool?> _showPipPermissionDialog(BuildContext context) {
    final s = AppStrings.of(context);
    return showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        backgroundColor: AppColors.darkSurface,
        title: Text(
          s.pipOverAppsTitle,
          style: const TextStyle(color: Colors.white, fontSize: 18),
        ),
        content: Text(
          s.pipOverAppsBody,
          style: const TextStyle(
            color: AppColors.darkOnSurfaceMuted,
            fontSize: 14,
            height: 1.4,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(true),
            child: Text(
              s.openSettings,
              style: const TextStyle(color: AppColors.accentBlue),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _pickExternalSubtitle(BuildContext context) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: SubtitleFormats.pickerExtensions,
      );
      if (result == null || result.files.isEmpty) return;
      final path = result.files.single.path;
      if (path == null) return;

      final controller = ref.read(playerControllerProvider.notifier);
      await controller.loadExternalSubtitle(path);

      if (!context.mounted) return;
      _showSnack(context, AppStrings.of(context).plLoaded(p.basename(path)));
    } catch (e) {
      if (!context.mounted) return;
      _showSnack(context, AppStrings.of(context).plSubtitlePickError(e));
    }
  }

  Future<void> _addBookmark(BuildContext context) async {
    // NOT FOR A SIGNED STREAM OR A PRIVATE FOLDER FILM (review, 12 Nov): a
    // bookmark stores the address and the title in the ordinary list and
    // in backups — the stream's credential, or a hidden film's name.
    if (widget.ephemeral) {
      _showSnack(context, AppStrings.of(context).plOwnPageOnly);
      return;
    }
    if (widget.isPrivate) {
      _showSnack(context, AppStrings.of(context).plPrivateNoBookmark);
      return;
    }
    // Quick-add bookmark at current position, then show sheet
    final state = ref.read(playerControllerProvider);
    // Engine position: the UI copy is rounded to whole seconds and is only
    // refreshed while something on screen is showing it.
    final live = ref.read(videoPlayerServiceProvider).position;
    final position = live > Duration.zero ? live : state.position;
    await ref.read(bookmarksProvider.notifier).add(
          videoUri: _videoUri,
          videoTitle: _title,
          position: position,
        );
    if (!context.mounted) return;
    final h = position.inHours;
    final m = position.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = position.inSeconds.remainder(60).toString().padLeft(2, '0');
    final timeStr = h > 0 ? '$h:$m:$s' : '$m:$s';
    _showSnack(context, AppStrings.of(context).plBookmarkAddedAt(timeStr),
        kind: PlayerToastKind.success);
  }

  Future<void> _showBookmarks(BuildContext context) async {
    final controller = ref.read(playerControllerProvider.notifier);
    await BookmarksSheet.show(
      context,
      ref,
      videoUri: _videoUri,
      onSeek: (pos) => controller.seek(pos),
    );
  }

  Future<void> _toggleFavourite(BuildContext context) async {
    // EPHEMERAL PLAYBACK CANNOT BE SAVED OR SENT.
    //
    // The address is a signed, short-lived credential, not a location. Writing
    // it into a favourite or a playlist stores a key that stops working, and
    // sharing it hands a stranger the paid stream for as long as the signature
    // lasts — which defeats the entire reason the URL is signed. The +289
    // audit closed the resume and history paths and MISSED these four, which
    // is the same bug wearing four more hats.
    if (widget.ephemeral) {
      _showSnack(context, AppStrings.of(context).plOwnPageOnly);
      return;
    }
    // Audit: haptic on a binary toggle gives the user immediate
    // tactile confirmation the action registered, even before the
    // snackbar slides in.
    HapticService.medium();
    final added = await ref
        .read(favouritesProvider.notifier)
        .toggle(_videoUri);
    if (!context.mounted) return;
    final t = AppStrings.of(context);
    _showSnack(context, added ? t.addedToFavourites : t.removedFromFavourites,
        kind: added ? PlayerToastKind.success : PlayerToastKind.info);
  }

  Future<void> _addToPlaylist(BuildContext context) async {
    // EPHEMERAL PLAYBACK CANNOT BE SAVED OR SENT.
    //
    // The address is a signed, short-lived credential, not a location. Writing
    // it into a favourite or a playlist stores a key that stops working, and
    // sharing it hands a stranger the paid stream for as long as the signature
    // lasts — which defeats the entire reason the URL is signed. The +289
    // audit closed the resume and history paths and MISSED these four, which
    // is the same bug wearing four more hats.
    if (widget.ephemeral) {
      _showSnack(context, AppStrings.of(context).plOwnPageOnly);
      return;
    }
    final playlists = ref.read(playlistsProvider);
    if (playlists.isEmpty) {
      _showSnack(context, AppStrings.of(context).plNoPlaylists);
      return;
    }
    final picked = await showAppModalBottomSheet<String>(
      context: context,
      backgroundColor: AppColors.darkSurface,
      // Named, not `_`: the tile below pops THIS sheet to return the chosen
      // playlist id. Under Dart 3.7 semantics `_` stops binding, so the name
      // has to be real — see the note in docs/upgrade_plan.md §4a.
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(AppStrings.of(context).addToPlaylist,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const Divider(height: 1, color: Colors.white12),
            ...playlists.map(
              (pl) => ListTile(
                leading: const Icon(Icons.playlist_play, color: Colors.white),
                title: Text(pl.name, style: const TextStyle(color: Colors.white)),
                subtitle: Text(
                  '${pl.videoUris.length} videos',
                  style: const TextStyle(
                    color: AppColors.darkOnSurfaceMuted,
                    fontSize: 12,
                  ),
                ),
                onTap: () => Navigator.of(sheetCtx).pop(pl.id),
              ),
            ),
          ],
        ),
      ),
    );
    if (picked == null || !context.mounted) return;
    await ref
        .read(playlistsProvider.notifier)
        .addVideo(picked, _videoUri);
    if (!context.mounted) return;
    // `firstWhere` with no `orElse` THROWS. The sheet above is async, so a
    // playlist deleted from another screen while it was open would have taken
    // the player down on an otherwise successful add. Same defect as the one
    // fixed in the multi-select bar; this copy was missed.
    final matches = playlists.where((p) => p.id == picked);
    final name = matches.isEmpty ? '' : matches.first.name;
    _showSnack(context, AppStrings.of(context).addedToPlaylist(1, name));
  }

  Future<void> _shareVideo(BuildContext context) async {
    // EPHEMERAL PLAYBACK CANNOT BE SAVED OR SENT.
    //
    // The address is a signed, short-lived credential, not a location. Writing
    // it into a favourite or a playlist stores a key that stops working, and
    // sharing it hands a stranger the paid stream for as long as the signature
    // lasts — which defeats the entire reason the URL is signed. The +289
    // audit closed the resume and history paths and MISSED these four, which
    // is the same bug wearing four more hats.
    if (widget.ephemeral) {
      _showSnack(context, AppStrings.of(context).plOwnPageOnly);
      return;
    }
    try {
      await shareMedia(_videoUri, subject: _title);
    } catch (e) {
      if (!context.mounted) return;
      _showSnack(context, '${AppStrings.of(context).shareFailed}: $e');
    }
  }

  /// Add the currently-playing video to the in-app Transfer queue and jump to
  /// the Transfer tab, so the user can send the exact file they're watching.
  Future<void> _transferVideo(BuildContext context) async {
    // EPHEMERAL PLAYBACK CANNOT BE SAVED OR SENT.
    //
    // The address is a signed, short-lived credential, not a location. Writing
    // it into a favourite or a playlist stores a key that stops working, and
    // sharing it hands a stranger the paid stream for as long as the signature
    // lasts — which defeats the entire reason the URL is signed. The +289
    // audit closed the resume and history paths and MISSED these four, which
    // is the same bug wearing four more hats.
    if (widget.ephemeral) {
      _showSnack(context, AppStrings.of(context).plOwnPageOnly);
      return;
    }
    try {
      final uri = _videoUri;
      String path;
      // Android/data (adb://) videos can't be read by the LAN server — pull a
      // local copy first, exactly like the Transfer picker does. Everything
      // else uses its real filesystem path.
      if (uri.startsWith('adb://')) {
        final src = uri.substring('adb://'.length);
        final pulled = await AdbService.instance.pullForPlayback(src);
        if (pulled.startsWith('ERROR')) {
          if (!context.mounted) return;
          _showSnack(context,
              AppStrings.of(context).plAdbToSend);
          return;
        }
        path = pulled;
      } else {
        path = uri.startsWith('file://') ? Uri.parse(uri).toFilePath() : uri;
      }
      int size = 0;
      try {
        size = await File(path).length();
      } catch (e) { if (kDebugMode) debugPrint('player_screen.best-effort: $e'); }
      if (!context.mounted) return;
      final file = SharedFile(
        id: '${path.hashCode}',
        path: path,
        displayName:
            _title.isNotEmpty ? _title : p.basename(path),
        sizeBytes: size,
      );
      ref.read(transferProvider.notifier).addFiles([file]);
      // Land on the Transfer tab (index 2 → Send mode) with the file queued.
      ref.read(shellTabIndexProvider.notifier).state = 2;
      context.go(Routes.transfer);
    } catch (e) {
      if (!context.mounted) return;
      _showSnack(context, AppStrings.of(context).plTransferFailed(e));
    }
  }

  void _showInfo(BuildContext context) {
    // Show the SAME rich dialog as the library's "Properties" action, so the
    // in-player Information button surfaces file / media / playback details
    // instead of just the URI. We assemble a Video from what the player knows
    // (uri, title, duration, and the active video track's dimensions); the
    // dialog itself fills in exact size, on-disk path, date and resume
    // position by reading the file. `overPlayer` uses a translucent scrim so
    // the video stays faintly visible behind the dialog.
    final state = ref.read(playerControllerProvider);
    final vt = state.videoTracks.isNotEmpty ? state.videoTracks.first : null;
    // The folder is assembled ONLY for something on this device. For a
    // stream the same arithmetic produced the signed R2 address — host,
    // bucket and key path — and handed it to a dialog that renders whatever
    // it is given. The dialog now refuses such a string on its own (see
    // `media_address.dart`), and this stops building one in the first place:
    // two independent places have to fail before an address can be shown.
    final remote = isRemoteAddress(_videoUri);
    final path = _videoUri.startsWith('file://')
        ? Uri.parse(_videoUri).toFilePath()
        : _videoUri;
    final folder = (!remote && path.contains('/'))
        ? path.substring(0, path.lastIndexOf('/'))
        : '';
    final video = Video(
      id: _videoUri,
      uri: _videoUri,
      title: _title,
      folderPath: folder,
      duration: state.duration,
      sizeBytes: 0, // dialog resolves exact bytes from disk
      width: vt?.width ?? 0,
      height: vt?.height ?? 0,
      mimeType: null,
      dateAdded: null,
    );
    VideoInfoDialog.show(context, video, overPlayer: true);
  }

  /// v1.63: timing, size and position, adjusted against the running picture.
  ///
  /// This replaced a sheet that offered timing alone. Size and position were
  /// reachable only from Settings — three screens from the one moment anybody
  /// notices they are wrong. Each change is written straight to libmpv AND
  /// persisted, so it survives the next video rather than being a temporary
  /// nudge the user has to make again.
  // LAB BUILDS ONLY (INNOCENT_LAB): the smoothness lab's hands on the
  // player (lab/smooth_lab.dart) — each menu opened the way its button
  // opens it.
  Future<bool> _labOpen(String menu) async {
    if (!mounted) return false;
    final c = ref.read(playerControllerProvider.notifier);
    switch (menu) {
      case 'controls':
        c.showControls();
      case 'more':
        c.openMoreMenu();
      case 'morepage':
        c.openMoreMenu();
        await Future<void>.delayed(const Duration(milliseconds: 600));
        return SmoothLab.tap((w) =>
            w is PanelTile && w.icon == Icons.chevron_right_rounded);
      case 'cc':
        _openSubtitlePanel();
      case 'audio':
        unawaited(_showAudioTracks(context));
      case 'queue':
        unawaited(_openPlayingQueue(context));
      case 'display':
        unawaited(DisplaySettingsSheet.show(context));
      case 'eq':
        unawaited(showAudioEffectSheet(context, initialTab: 1));
      case 'sleep':
        c.openSleepTimerDialog();
      case 'decoder':
        // A dialog on frosted glass (P1: its blur over the texture beside
        // the tint alone over a SurfaceView).
        c.openDecoderDialog();
      case 'bookmarks':
        unawaited(_showBookmarks(context));
      case 'shortcuts':
        c.showControls();
        if (!ref.read(playerControllerProvider).shortcutsExpanded) {
          c.toggleShortcutsExpanded();
        }
      default:
        return false;
    }
    return true;
  }

  /// LAB: SmoothLab's `do:WHAT` — what a viewer does, through the
  /// controller as the gestures and shortcuts do it.
  Future<String> _labAct(String what) async {
    if (!mounted) return 'no screen';
    final c = ref.read(playerControllerProvider.notifier);
    AspectRatioMode mode() => ref.read(playerControllerProvider).aspectRatioMode;
    switch (what) {
      case 'fit':
      case 'stretch':
      case 'crop':
      case 'original':
        final want = AspectRatioMode.values.byName(what);
        if (mode() == AspectRatioMode.custom) c.resetZoom();
        // Settings → Player → "Quick zoom" (on by default) leaves Stretch
        // out of the cycle: off while the lab cycles to it.
        final settings = ref.read(playerSettingsProvider.notifier);
        final quick =
            ref.read(playerSettingsProvider).get(PlayerSetting.quickZoom);
        if (want == AspectRatioMode.stretch && quick) {
          await settings.setValue(PlayerSetting.quickZoom, false);
        }
        for (var i = 0; i < 6 && mode() != want; i++) {
          c.cycleAspectRatio();
        }
        if (want == AspectRatioMode.stretch && quick) {
          await settings.setValue(PlayerSetting.quickZoom, true);
        }
        c.hideControls();
        return mode().name;
      case 'zoom':
        for (var i = 0; i < 24; i++) {
          c.onPinchUpdate(1.02);
        }
        c.onPinchEnd();
        return 'custom ${ref.read(playerControllerProvider).videoScale.toStringAsFixed(2)}x';
      case 'pinch+':
        _fingersMove();
        c.onPinchUpdate(1.02);
        return 'pinch';
      case 'pinch-':
        _fingersMove();
        c.onPinchUpdate(1 / 1.02);
        return 'pinch';
      case 'pinchend':
        c.onPinchEnd();
        _fingersLift();
        return 'pinch end';
      case 'pan':
        c.onPanDelta(const Offset(-80, 30), MediaQuery.sizeOf(context));
        final o = ref.read(playerControllerProvider).videoOffset;
        return 'offset ${o.dx.round()},${o.dy.round()}';
      case 'mirror':
        c.toggleMirrorMode();
        return 'mirror ${ref.read(playerControllerProvider).isMirrorMode}';
      case 'flip':
        c.toggleVerticalFlip();
        return 'flip ${ref.read(playerControllerProvider).isVerticalFlip}';
      case 'night':
        c.toggleNightMode();
        return 'night ${ref.read(playerControllerProvider).isNightMode}';
      case 'filter':
        final a = ref.read(videoAdjustProvider.notifier);
        a.state = a.state.isNeutral
            ? a.state.copyWith(brightness: 0.3)
            : const VideoAdjust();
        return 'colour ${ref.read(videoAdjustProvider).isNeutral ? 'neutral' : 'filtered'}';
      case 'pause':
        await c.pause();
        return 'paused';
      case 'play':
        await c.play();
        return 'playing';
      case 'shot':
        await _captureScreenshot(context);
        return 'screenshot asked';
      case 'controls':
        c.showControls();
        return 'controls up';
      case 'dialog':
        c.openDecoderDialog();
        return 'decoder dialog open';
      case 'close':
        await _labClose();
        return 'closed';
    }
    return 'unknown';
  }

  Future<void> _labClose() async {
    if (!mounted) return;
    final c = ref.read(playerControllerProvider.notifier);
    final route = ModalRoute.of(context);
    Navigator.of(context).popUntil((r) => r == route || r.isFirst);
    c.closePanel();
    if (ref.read(playerControllerProvider).sleepTimerDialogOpen) {
      c.closeSleepTimerDialog();
    }
    if (ref.read(playerControllerProvider).shortcutsExpanded) {
      c.toggleShortcutsExpanded();
    }
    // What a shortcut the lab tapped left on (SmoothLab.functions), back
    // as the film opened.
    final st = ref.read(playerControllerProvider);
    if (st.decoderDialogOpen) c.closeDecoderDialog();
    if (st.isKidsLocked) c.toggleKidsLock();
    if (st.isLocked) c.toggleLock();
    if (st.isNightMode) c.toggleNightMode();
    if (st.isMirrorMode) c.toggleMirrorMode();
    if (st.isVerticalFlip) c.toggleVerticalFlip();
    if (st.isShuffleEnabled) c.toggleShuffle();
    if (st.isMuted) await c.toggleMute();
    if (st.isBackgroundPlay) c.toggleBackgroundPlay();
    if (st.loopMode != LoopMode.off) c.setLoopMode(LoopMode.off);
    if (st.playbackSpeed != 1.0) await c.setSpeed(1.0);
    if (st.abPointA != null) c.clearABRepeat();
    c.hideControls();
  }

  /// LAB: libmpv on a SurfaceView behind the window — the player's
  /// background is left see-through (SmoothLab's `mpvsv`, PlayerLab.kt).
  bool get _labNativeFilm =>
      const bool.fromEnvironment('INNOCENT_LAB') && ExoEngine.labNative.value;

  // ─── THE FILM ON ITS OWN SURFACE (P1 in production, 28 Nov 2026) ─────
  //
  // A catalogue film (ExoPlayer) plays on Android's own SurfaceView under
  // Flutter's see-through surface, as MX draws it: the display composes
  // it, and Flutter draws only when the controls change (Test Lab
  // 46124628533: app CPU realme 61 → 39 %, OPPO 52 → ~42 % of a core; a
  // dialog over it 89/69 → 37-38 %). The owner chose it on 28 Nov 2026,
  // with the dialogs' glass a tint alone. The screen asks for it while
  // nothing it shows needs the picture inside Flutter — Display's colour
  // filters and the mirror or flip go back to the texture while on (the
  // owner's word); Night mode is a black layer, which works on both — and
  // places it where video_geometry.dart puts the picture. Everything over
  // the film (subtitles, the account's code, the controls, menus) stays
  // Flutter's.

  /// The engine asked to put its film on its own surface by this screen.
  ExoEngine? _filmEngine;
  StreamSubscription<Size?>? _filmSizeSub;

  /// This screen's route is fully in (not opening, not leaving).
  bool _routeIn = true;

  /// Two fingers zoom or move the picture (and a moment after): the film
  /// rides the texture meanwhile (film_surface.dart).
  bool _fingers = false;
  Timer? _fingersDone;

  void _fingersMove() {
    _fingersDone?.cancel();
    _fingersDone = null;
    if (!_fingers && mounted) setState(() => _fingers = true);
  }

  void _fingersLift() {
    _fingersDone?.cancel();
    _fingersDone = Timer(const Duration(milliseconds: 400), () {
      _fingersDone = null;
      if (_fingers && mounted) setState(() => _fingers = false);
    });
  }
  Animation<double>? _routeAnimation;

  /// The film's frame is on its SurfaceView and this screen shows it:
  /// the player's background is then left see-through.
  bool get _filmShows =>
      _routeIn && (_filmEngine?.onSurface.value ?? false);

  void _filmChanged() {
    if (!mounted) return;
    PlayerUi.filmBehind.value = _filmShows;
    setState(() {});
  }

  void _routeStatus(AnimationStatus status) {
    final now = status == AnimationStatus.completed;
    if (now == _routeIn) return;
    _routeIn = now;
    _filmChanged();
  }

  /// Whether the film may lie on its own surface now: an ExoPlayer film,
  /// its size known, the picture shown, nothing that needs Flutter's
  /// texture on, this screen in.
  bool _filmWanted(PlayerState state, ExoEngine? engine) {
    if (engine == null || engine.surfaceRefused) return false;
    if (const bool.fromEnvironment('INNOCENT_LAB') &&
        ExoEngine.labTexture.value) {
      return false;
    }
    return filmSurfaceAllowed(
      videoShown: _videoDisplayEnabled,
      sizeKnown:
          ref.read(playerControllerProvider.notifier).displayVideoSize != null,
      mirror: state.isMirrorMode,
      flip: state.isVerticalFlip,
      colourNeutral: ref.read(videoAdjustProvider).isNeutral,
      routeIn: _routeIn,
      fingers: _fingers,
    );
  }

  /// After a frame: the engine asked for what [_filmWanted] says, and an
  /// engine this screen no longer plays given its film back.
  void _syncFilm(ExoEngine? engine, bool want) {
    final old = _filmEngine;
    if (!identical(old, engine)) {
      old?.onSurface.removeListener(_filmChanged);
      // ignore: discarded_futures
      old?.useSurface(false);
      // ignore: discarded_futures
      _filmSizeSub?.cancel();
      _filmEngine = engine;
      engine?.onSurface.addListener(_filmChanged);
      // Its size makes the film placeable (and its rectangle).
      _filmSizeSub = engine?.sizeStream.listen((_) {
        if (mounted) setState(() {});
      });
      PlayerUi.filmBehind.value = _filmShows;
    }
    if (engine != null && engine.surfaceAsked != want) {
      // ignore: discarded_futures
      engine.useSurface(want);
    }
  }

  /// The film's SurfaceView where the picture is: [picture] in the video
  /// layer's own coordinates, sent in the physical pixels of Flutter's view.
  void _placeFilm(ExoEngine engine, Rect picture) {
    if (!mounted) return;
    final box = _videoBoundaryKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    final view = View.of(context);
    final dpr = view.devicePixelRatio;
    final at = box.localToGlobal(Offset.zero);
    final px = Rect.fromLTWH(
      (picture.left + at.dx) * dpr,
      (picture.top + at.dy) * dpr,
      picture.width * dpr,
      picture.height * dpr,
    );
    // ignore: discarded_futures
    engine.placeFilm(px, view.physicalSize);
  }

  void _labNativeChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _labPlaying(bool play) async {
    if (!mounted) return;
    final c = ref.read(playerControllerProvider.notifier);
    final now = ref.read(playerControllerProvider).isPlaying;
    if (play && !now) await c.play();
    if (!play && now) await c.pause();
  }

  void _showSubtitleDelay(BuildContext context) {
    final extras = ref.read(extraSettingsProvider);
    final svc = ref.read(videoPlayerServiceProvider);
    // The panel is a modal route, so the system bars come back while it is up
    // and the player is no longer the top route. Immersive is re-applied when
    // it closes — the lifecycle path at `playerIsTop` only fires on an app
    // resume, which does not happen for an in-app sheet.
    // ignore: discarded_futures
    SubtitleTunePanel.show(
      context,
      initialDelayMs: _subtitleDelayMs,
      initialScale: extras.getInt(IntSetting.subtitleScale) / 100.0,
      initialVerticalPos: extras.getInt(IntSetting.subtitleVerticalPos),
      onDelayChanged: (ms) {
        if (mounted) setState(() => _subtitleDelayMs = ms);
        // Persist, like size and position do. A timing fix that evaporates
        // when the file closes is a fix the user has to make again for the
        // next episode of the same badly-synced series.
        // ignore: discarded_futures
        extras.setInt(IntSetting.subtitleDefaultSync, ms);
        // Best-effort by design: libmpv refuses unknown properties on some
        // builds, and a subtitle nudge must never be able to interrupt
        // playback.
        try {
          svc.setSubtitleDelay(Duration(milliseconds: ms));
        } catch (_) {}
      },
      onScaleChanged: (scale) {
        try {
          if (svc is MediaKitPlayerService) svc.setSubtitleScale(scale);
        } catch (_) {}
        // ignore: discarded_futures
        extras.setInt(IntSetting.subtitleScale, (scale * 100).round());
      },
      onVerticalPosChanged: (pos) {
        try {
          if (svc is MediaKitPlayerService) svc.setSubtitleVerticalPos(pos);
        } catch (_) {}
        // ignore: discarded_futures
        extras.setInt(IntSetting.subtitleVerticalPos, pos);
      },
    ).whenComplete(() {
      if (mounted) _applySystemUiMode();
    });
  }

  void _showCustomSpeed(BuildContext context) {
    final state = ref.read(playerControllerProvider);
    CustomSpeedDialog.show(
      context,
      currentSpeed: state.playbackSpeed,
      onSpeedSet: (speed) {
        ref.read(playerControllerProvider.notifier).setSpeed(speed);
      },
    );
  }

  /// Phase 15: Loop menu (long-press Next button)
  void _showLoopMenu(BuildContext context) {
    LoopMenuSheet.show(context);
  }

  void _onShortcutTap(BuildContext context, ShortcutItem item) {
    final controller = ref.read(playerControllerProvider.notifier);
    controller.showControls();
    switch (item) {
      case ShortcutItem.mute:
        // Phase 45: compute the toast based on the current state BEFORE
        // calling toggleMute — that function awaits libmpv/system volume
        // before updating the isMuted flag, so reading it immediately
        // after would show the old value.
        {
          final wasMuted = ref.read(playerControllerProvider).isMuted;
          controller.toggleMute();
          _showOverlay(wasMuted ? AppStrings.of(context).plUnmuted : AppStrings.of(context).plMuted);
        }
        break;
      case ShortcutItem.loop:
        // As MX 3.4.3's (the reference lab, run 45857557804): Off → All
        // (the repeat icon on the accent disc) → One (repeat-one) → Off.
        // It was Off → One → All. A toast names the mode.
        {
          final cur = ref.read(playerControllerProvider).loopMode;
          final next = cur == LoopMode.off
              ? LoopMode.all
              : cur == LoopMode.all
                  ? LoopMode.one
                  : LoopMode.off;
          controller.setLoopMode(next);
          final label = next == LoopMode.off
              ? AppStrings.of(context).loopOff
              : next == LoopMode.one
                  ? AppStrings.of(context).loopOne
                  : AppStrings.of(context).loopAll;
          _showOverlay(label);
        }
        break;
      case ShortcutItem.shuffle:
        controller.toggleShuffle();
        // Phase 45: toast feedback.
        {
          final on = ref.read(playerControllerProvider).isShuffleEnabled;
          _showOverlay(on ? AppStrings.of(context).plShuffleOn : AppStrings.of(context).plShuffleOff);
        }
        break;
      case ShortcutItem.mirrorMode:
        controller.toggleMirrorMode();
        // Phase 45: toast feedback.
        {
          final on = ref.read(playerControllerProvider).isMirrorMode;
          _showOverlay(on ? AppStrings.of(context).plMirrorOn : AppStrings.of(context).plMirrorOff);
        }
        break;
      case ShortcutItem.verticalFlip:
        controller.toggleVerticalFlip();
        // Phase 45: toast feedback.
        {
          final on = ref.read(playerControllerProvider).isVerticalFlip;
          _showOverlay(on ? AppStrings.of(context).plFlipOn : AppStrings.of(context).plFlipOff);
        }
        break;
      case ShortcutItem.nightMode:
        controller.toggleNightMode();
        // Phase 45: toast feedback.
        {
          final on = ref.read(playerControllerProvider).isNightMode;
          _showOverlay(on ? AppStrings.of(context).plNightOn : AppStrings.of(context).plNightOff);
        }
        break;
      case ShortcutItem.backgroundPlay:
        // Phase 45: toggle + toast so the user knows what changed. The
        // headphone icon is "audio continues playing when the app is in
        // background or the screen is off". The actual continuation is
        // handled by `didChangeAppLifecycleState` reading
        // `state.isBackgroundPlay` and skipping the auto-pause.
        controller.toggleBackgroundPlay();
        {
          final on = ref.read(playerControllerProvider).isBackgroundPlay;
          _showOverlay(on ? AppStrings.of(context).plBgOn : AppStrings.of(context).plBgOff);
        }
        break;
      case ShortcutItem.playbackSpeed:
        // As MX 3.4.3's "1X" (the reference lab, run 45862946745): the
        // speed card (SpeedCard), not a step through five speeds.
        controller.openSpeedPanel();
        break;
      case ShortcutItem.screenRotation:
        // Auto → Portrait → Landscape → Auto, the way MX Player's does.
        //
        // The previous version read the current orientation and flipped to the
        // other one, which meant it could only ever PIN the device: the first
        // tap overrode the phone's own auto-rotate and nothing in the player
        // could hand it back. Anyone who straightened out one awkward clip was
        // then stuck with a fixed orientation for every video that session.
        //
        // And the first tap always turns the picture: from "follow the
        // phone" it pins the orientation the screen is NOT in. Auto →
        // Portrait did nothing visible on a phone held upright, or with its
        // rotation locked — the commonest start — and took a second tap to
        // reach landscape.
        final next = nextRotationMode(
            _rotationMode, MediaQuery.orientationOf(context), _rotationStart);
        _rotationMode = next.mode;
        _rotationStart = next.start;
        _applyRotationMode(announce: true);
        break;
      case ShortcutItem.customiseItems:
        // As MX 3.4.3's (the reference lab, run 45862946745): a card
        // choosing the top bar's icons (CustomiseTopBarCard). The
        // shortcuts themselves are chosen in ⋮, as in MX's.
        controller.openCustomisePanel();
        break;
      case ShortcutItem.screenshot:
        _captureScreenshot(context);
        break;
      case ShortcutItem.sleepTimer:
        controller.openSleepTimerDialog();
        break;
      case ShortcutItem.equalizer:
        // MX Player–style audio effects panel as a bottom sheet that slides
        // up over the video. Equalizer opens on the Equalizer tab.
        showAudioEffectSheet(context, initialTab: 1);
        break;
      case ShortcutItem.audioEffect:
        // Same panel, opened on the Audio Effect tab (Bass Boost /
        // Virtualizer dials).
        showAudioEffectSheet(context, initialTab: 0);
        break;
      case ShortcutItem.abRepeat:
        // As MX 3.4.3's (the reference lab, run 45862946745): the A-B bar
        // under the row (ABRepeatBar), its A and B set the points. It was
        // a cycle of three taps with a toast each.
        setState(() => _abBarOpen = true);
        break;
    }
  }

  void _showSnack(BuildContext context, String msg,
      {PlayerToastKind kind = PlayerToastKind.info}) {
    _toast.show(msg, kind: kind);
  }

  /// Where a passing message sits: under the top bar and the shortcut row
  /// while they are up, near the top edge when they are not. Never at the
  /// bottom, where the seek bar and the buttons are.
  double _toastTop(PlayerState state, int shortcuts) {
    final insets = _controlsInsets(context);
    if (!_chromeUp(state)) return insets.top + 16;
    final barOnTop = ref.read(extraSettingsProvider).getStr(StringSetting.toolbarPosition) != 'bottom';
    if (!barOnTop) return insets.top + (shortcuts > 0 ? 100 : 16);
    // The bar is 56 high; the shortcut row's centre is 59 below the bar's
    // top and the row 56 high (LAYER 4, LAYER 6).
    return insets.top + (shortcuts > 0 ? 59 + 28 + 12 : 56 + 10);
  }

  /// Show a brief dark text badge in the player (MX Player style shortcut feedback).
  /// Replaces SnackBar for shortcut actions so the feedback stays inside the player.
  void _showOverlay(String msg) {
    _overlayMsg.value = msg;
    _overlayTimer?.cancel();
    // Two seconds at the foot, as MX's toasts (Android's short one; the
    // reference lab, run 45862946745): it was 1.2 s in the middle.
    _overlayTimer = Timer(const Duration(milliseconds: 2000), () {
      if (mounted) _overlayMsg.value = null;
    });
  }

  // The app is portrait-only; only the player may rotate to landscape.
  // dispose() also restores portrait, but it runs AFTER the route
  // transition, so the destination screen can briefly build in landscape
  // (and on some devices the post-dispose call is unreliable). Calling
  // this synchronously at every exit point flips orientation BEFORE
  // navigation, so the previous screen rebuilds already in portrait.
  void _lockPortraitOnExit() {
    // The app's own policy: portrait on a phone, the device's choice on a
    // tablet or a TV (DeviceProfile).
    // ignore: discarded_futures
    DeviceProfile.applyAppOrientation();
  }

  /// Every orientation request the player makes goes through here. A TV
  /// cannot rotate and must never be asked for portrait.
  void _setOrientations(List<DeviceOrientation> o) {
    if (DeviceProfile.isTv) return;
    // ignore: discarded_futures
    SystemChrome.setPreferredOrientations(o);
  }

  /// Retry, and REPLACE the address first if it can be replaced.
  ///
  /// The button used to reopen `widget.videoUri` verbatim, which is correct
  /// for a file and useless for a short-lived signed stream URL: once the
  /// signature has expired every retry fails identically, and the user is left
  /// pressing a button that cannot work. Asking for a fresh URL is a new
  /// server request, so entitlement is re-decided rather than extended.
  Future<void> _retryPlayback(PlayerController controller) async {
    final current = controller.activeUri ?? _videoUri;
    if (StreamRenewal.canRenew(current)) {
      final fresh = await StreamRenewal.renew(current);
      if (!mounted) return;
      if (fresh != null) {
        await controller.openVideo(fresh,
            title: _title,
            isPrivate: widget.isPrivate,
            ephemeral: true);
        return;
      }
    }
    if (!mounted) return;
    await controller.openVideo(_videoUri,
        title: _title,
        isPrivate: widget.isPrivate,
        ephemeral: widget.ephemeral);
  }

  /// Single source of truth for "the user wants to leave the player" — used by
  /// BOTH the on-screen back arrow and the phone's hardware/gesture back
  /// button, so they behave identically. Handles Kids Lock and the optional
  /// double-tap-to-exit setting, and — crucially — pops the route ITSELF
  /// Immediately silence playback when leaving the player, using the SAME
  /// keep-playing rule as dispose() (PiP taking over, or background-play on for
  /// a non-private video). Called at the moment we commit to popping so audio
  /// stops on the same frame as the back press — not after the route animation.
  void _stopAudioIfLeaving() {
    if (!mounted) return;
    // Same rule as dispose() — see the long note there. Only the floating
    // window may carry playback out of this screen.
    final pipActive = ref.read(floatingPipProvider).isActive;
    final keepPlaying = pipActive;
    if (keepPlaying) return;
    try {
      ref.read(playerControllerProvider.notifier).stopPlaybackImmediate();
    } catch (e) {
      if (kDebugMode) debugPrint('player_screen.best-effort: $e');
    }
  }

  /// The Quality menu: Auto, each streaming copy, Original.
  ///
  /// Picking one reopens the film on that copy at the same moment and is
  /// remembered for the next film. Auto (the default) follows the connection
  /// and steps down on a stall; any other choice is kept as chosen.
  Future<void> _showQualitySheet(BuildContext context) async {
    final menu = StreamRenewal.quality.value;
    if (menu == null || menu.options.isEmpty) return;
    final s = AppStrings.of(context);
    // On the ladder engine the rung on screen is ExoPlayer's, read live.
    final svc = ref.read(videoPlayerServiceProvider);
    final live = svc is MediaKitPlayerService ? svc.ladderRung : null;
    final playing = live != null ? '${live}p' : menu.playing;
    final picked = await showAppModalBottomSheet<String>(
      context: context,
      backgroundColor: AppColors.darkSurface,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                s.playerQuality,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700),
              ),
            ),
            for (final o in menu.options)
              ListTile(
                key: ValueKey('quality-${o.id}'),
                dense: true,
                leading: Icon(
                  o.id == menu.selected
                      ? Icons.check_rounded
                      : Icons.circle_outlined,
                  color: o.id == menu.selected
                      ? AppColors.accentBlue
                      : Colors.white24,
                  size: 20,
                ),
                title: Text(
                  o.id == 'auto' && playing != null
                      ? '${o.label} ($playing)'
                      : o.label,
                  style: const TextStyle(color: Colors.white, fontSize: 14.5),
                ),
                subtitle: o.id == 'auto'
                    ? Text(s.playerQualityAutoHint,
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 12))
                    : (o.detail == null
                        ? null
                        : Text(o.detail!,
                            style: const TextStyle(
                                color: Colors.white54, fontSize: 12))),
                onTap: () => Navigator.of(sheet).pop(o.id),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    // The film plays on while the chosen copy's next seconds arrive (the
    // warm switch), which can take a few seconds on a slow line: say so, or
    // a second tap reads as "nothing happened".
    final strings = AppStrings.of(this.context);
    final controller = ref.read(playerControllerProvider.notifier);
    final label = menu.options.where((o) => o.id == picked).firstOrNull?.label ?? picked;
    // A switch already under way: say so, rather than "could not switch".
    if (controller.switchingQuality) {
      _toast.show(strings.playerQualitySwitching, kind: PlayerToastKind.busy);
      return;
    }
    if (picked == menu.selected) return;
    _toast.show(strings.playerQualitySwitchingTo(label), kind: PlayerToastKind.busy);
    final ok = await controller.switchQuality(picked);
    if (!mounted) return;
    _toast.show(
      ok ? strings.playerQualityNow(label) : strings.playerQualityFailedTo(label),
      kind: ok ? PlayerToastKind.success : PlayerToastKind.warning,
    );
  }

  /// rather than relying on PopScope's `canPop` flipping (which never happened
  /// because the flag was set without a rebuild, so the phone back button
  /// used to just re-show the toast forever and never actually exit).
  void _handleBackRequest() {
    if (!mounted) return;
    final state = ref.read(playerControllerProvider);
    // Kids Lock: swallow the back entirely and nudge how to unlock.
    if (state.isKidsLocked) {
      _toast.show(AppStrings.of(context).kidsLockHoldHint, kind: PlayerToastKind.info, icon: Icons.lock_rounded);
      return;
    }
    // A MENU OR DIALOG DRAWN INSIDE THE PLAYER IS NOT A ROUTE, so Back reaches
    // here with it still open. Close it, as Back does on every Android
    // screen: it used to close the film behind it instead — open ⋮, press
    // Back to put the menu away, and the film was gone
    // (test/player_controls_test.dart).
    final controller = ref.read(playerControllerProvider.notifier);
    if (state.sleepTimerDialogOpen) {
      controller.closeSleepTimerDialog();
      return;
    }
    if (state.decoderDialogOpen) {
      controller.closeDecoderDialog();
      return;
    }
    if (state.openPanel != SidePanel.none) {
      controller.closePanel();
      return;
    }
    // MX's A-B bar is the player's own, not a panel: Back puts it away
    // too, as every other surface in the player (the 1.64.89 review).
    if (_abBarOpen && _chromeUp(state)) {
      setState(() => _abBarOpen = false);
      return;
    }
    if (_errorShown(state)) {
      controller.dismissError();
      return;
    }
    final requireDouble =
        ref.read(playerSettingsProvider).get(PlayerSetting.doubleTapBack);
    final now = DateTime.now();
    final withinWindow = _lastBackPressAt != null &&
        now.difference(_lastBackPressAt!) < const Duration(seconds: 2);
    if (!requireDouble || withinWindow) {
      _lockPortraitOnExit();
      // Silence audio the INSTANT we commit to leaving (unless PiP is taking
      // over or background-play is on) — waiting for dispose() let audio bleed
      // through behind the previous screen for a moment. dispose() still does
      // the authoritative async teardown.
      _stopAudioIfLeaving();
      if (context.canPop()) context.pop();
      return;
    }
    // First press of a double-tap exit → arm the window + hint.
    _lastBackPressAt = now;
    _toast.show(AppStrings.of(context).pressBackAgain, kind: PlayerToastKind.info);
  }

  /// The track libmpv chose itself, when the viewer has not chosen one:
  /// the menus mark it instead of nothing (or "None" over subtitles that
  /// are showing).
  Future<T?> _engineTrack<T>(
      List<T> tracks, String kind, String Function(T) idOf) async {
    final svc = ref.read(videoPlayerServiceProvider);
    if (svc is! MediaKitPlayerService) return null;
    try {
      final id = await svc.currentTrackId(kind);
      if (id == null) return null;
      for (final t in tracks) {
        if (idOf(t) == id) return t;
      }
    } catch (e) {
      PlaybackLog.add('current track not read: $e');
    }
    return null;
  }

  Future<void> _showAudioTracks(BuildContext context) async {
    final state = ref.read(playerControllerProvider);
    final controller = ref.read(playerControllerProvider.notifier);
    if (state.audioTracks.isEmpty) {
      _showSnack(context, AppStrings.of(context).plNoAudioTracks);
      return;
    }
    final current = state.currentAudioTrack ??
        await _engineTrack(state.audioTracks, 'audio', (t) => t.id);
    if (!context.mounted) return;
    final mk = ref.read(videoPlayerServiceProvider);
    final s = AppStrings.of(context);
    // The swipe's ceiling (player_controller_gestures.dart): 200 %, or the
    // viewer's own booster level when higher.
    final boostMax = (100 *
            math.max(2.0,
                ref.read(preferencesProvider).audioVolumeBoost.clamp(1.0, 4.0)))
        .round();
    final gainPct = math.max(100, mk.outputVolumePct.round());
    await TrackSelectionSheet.showAudio(
      context,
      tracks: state.audioTracks,
      current: current,
      // MX's other ♪ items, the owner's choice (27 Nov 2026): Disable,
      // Stereo mode, Volume boost, Night sound.
      disabled: mk.audioDisabled,
      onDisable: () {
        // ignore: discarded_futures
        mk.setAudioDisabled(true);
        _toast.show(s.audDisable,
            kind: PlayerToastKind.success, icon: Icons.volume_off_rounded);
      },
      stereoLabel: StereoModeSheet.label(s, mk.stereoMode),
      onStereo: () {
        if (!context.mounted) return;
        // ignore: discarded_futures
        StereoModeSheet.show(context,
            mode: mk.stereoMode,
            onPick: (m) {
              // ignore: discarded_futures
              mk.setStereoMode(m);
              _toast.show(StereoModeSheet.label(s, m),
                  kind: PlayerToastKind.success, icon: Icons.headphones);
            }).whenComplete(() {
          if (mounted) _applySystemUiMode();
        });
      },
      boostLabel: '$gainPct %',
      onBoost: () {
        if (!context.mounted) return;
        // ignore: discarded_futures
        AudioBoostSheet.show(context,
            initialPct: gainPct,
            maxPct: boostMax,
            // ignore: discarded_futures
            onChanged: (pct) => mk.setAudioGain(pct / 100)).whenComplete(() {
          if (mounted) _applySystemUiMode();
        });
      },
      night: mk.nightMode,
      onNight: (on) async {
        final ok = await mk.setNightMode(on);
        if (!ok && on) _toast.show(s.audNightNo, icon: Icons.nightlight_round);
      },
      // Phase 45 (audit): wrap the selection callback so the user sees a
      // brief toast confirming what they just switched to — MX Player
      // shows this as "Audio: <track name>" in the same position as
      // the gesture indicator. Without it the user has no idea whether
      // the tap registered.
      onSelect: (track) async {
        await controller.selectAudioTrack(track);
        // In the player's own message place, not the app's snackbar: that
        // one sat on the seek bar and the buttons for four seconds.
        if (track != null && context.mounted) {
          _toast.show(AppStrings.of(context).plAudio(track.displayName),
              kind: PlayerToastKind.success, icon: Icons.music_note);
        }
      },
      // MX's ♪ has its Synchronization under the tracks: the owner took it
      // (26 Nov 2026). The value is Settings > Audio's; the player applies
      // it as it changes (player_provider.dart, IntSetting.audioDelay).
      delayMs: ref.read(extraSettingsProvider).getInt(IntSetting.audioDelay),
      onDelay: () {
        if (!context.mounted) return;
        final extras = ref.read(extraSettingsProvider.notifier);
        // ignore: discarded_futures
        AudioSyncSheet.show(
          context,
          initialMs:
              ref.read(extraSettingsProvider).getInt(IntSetting.audioDelay),
          // ignore: discarded_futures
          onChanged: (ms) => extras.setInt(IntSetting.audioDelay, ms),
        ).whenComplete(() {
          if (mounted) _applySystemUiMode();
        });
      },
    );
  }

  /// The film playing now and its title: after Next, the queue or Up next,
  /// not the one this screen was opened with. Everything that acts on
  /// "this film" (bookmarks, favourite, share, cut, info, Retry, the seek
  /// bar's previews, the title on the top bar) used `widget.videoUri` and
  /// `widget.title`, so after Next it acted on the first film of the
  /// evening (12 Nov 2026).
  String get _videoUri =>
      ref.read(playerControllerProvider.notifier).libraryUri ??
      widget.videoUri;
  String get _title =>
      ref.read(playerControllerProvider.notifier).currentTitle ?? widget.title;

  /// The film as a file on the phone (its hash for an online subtitle
  /// search), or null for a stream or a content:// address.
  static File? _localFile(String uri) {
    if (uri.startsWith('/')) return File(uri);
    if (uri.startsWith('file://')) {
      try {
        return File(Uri.parse(uri).toFilePath());
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  /// CC: the panel, the track showing marked — the viewer's choice, else
  /// the one libmpv picked itself, asked once as the panel opens.
  void _openSubtitlePanel() {
    final controller = ref.read(playerControllerProvider.notifier);
    controller.openSubtitleMenu();
    setState(() => _engineSubTrack = null);
    final state = ref.read(playerControllerProvider);
    if (state.currentSubtitleTrack != null) return;
    // ignore: discarded_futures
    _engineTrack(state.subtitleTracks, 'sub', (t) => t.id).then((t) {
      if (!mounted || t == null) return;
      setState(() => _engineSubTrack = t);
    });
  }

  /// A menu, a dialog or the error card is over the picture.
  bool _menuOpen(PlayerState state) =>
      state.openPanel != SidePanel.none ||
      state.decoderDialogOpen ||
      state.sleepTimerDialogOpen ||
      // The question, not the passing "continuing from where you stopped"
      // card: the film is already playing under that one.
      (state.resumeDialogOpen && state.resumeIsAskMode) ||
      _errorBlocks(state);

  /// The error card is up (Settings → Player → "Suppress error message"
  /// keeps the error, and shows nothing).
  bool _errorShown(PlayerState state) =>
      state.errorMessage != null &&
      !ref.read(playerSettingsProvider).get(PlayerSetting.suppressError);

  /// The error stopped the film, so the card takes the screen. While the
  /// film still moves (a line libmpv logged and survived), the card stays
  /// out of the way and the controls in reach: the engine-stuck verdict was
  /// this same false alarm (review of 12 Nov).
  bool _errorBlocks(PlayerState state) =>
      _errorShown(state) &&
      (state.errorMessage == kPlayerEngineStuck ||
          !state.isPlaying ||
          state.isBuffering);

  /// The top bar, the shortcut row and the bottom controls are on screen.
  /// ONE LAYER AT A TIME (skill ui-design): under an open menu they step
  /// aside — the clock, ♪, "Default" and the seek bar showed through ⋮
  /// and the subtitle panel (owner's screenshots, 12 Nov 2026).
  bool _chromeUp(PlayerState state) =>
      (state.controlsVisible || _customising(state)) &&
      !state.isLocked &&
      (!_menuOpen(state) || _customising(state)) &&
      !_routeOnTop;

  /// MX's Customise Items is open: its card over the controls, which stay
  /// (dimmed film, dashed boxes) so the viewer sees what each choice is.
  bool _customising(PlayerState state) =>
      state.openPanel == SidePanel.customise && !state.inSystemPip;

  /// A sheet or dialog route the player opened (audio, loop, bookmarks,
  /// aspect ratio…) is over it: the controls step aside under it too.
  /// ModalRoute.of makes the screen rebuild when that changes.
  bool get _routeOnTop => !(ModalRoute.of(context)?.isCurrent ?? true);

  /// Phase 45 (audit refined): show the MX Player V3 explicit aspect
  /// ratio picker. 12 options matching the decompiled
  /// `aspect_ratios_landscape` array — Default / 1:1 / 4:3 / 16:9 /
  /// 16:10 / 21:9 / 64:27 / 2.21:1 / 2.35:1 / 2.39:1 / 5:4 / Custom.
  /// Picking persists via [StringSetting.aspectRatioOverride] so it
  /// applies on every subsequent play.
  Future<void> _showAspectRatioPicker(BuildContext context) async {
    final extras = ref.read(extraSettingsProvider);
    final current = AspectRatioOverride.fromString(
        extras.getStr(StringSetting.aspectRatioOverride));
    final controller = ref.read(playerControllerProvider.notifier);
    // A grid of the twelve ratios, the chosen one in the accent: all of
    // them on screen at once, held sideways too (a list of twelve radios
    // ran off it).
    final picked = await showDialog<AspectRatioOverride>(
      context: context,
      builder: (dctx) => PlayerRouteDialog(
        title: AppStrings.of(context).aspectRatioTitle,
        icon: Icons.aspect_ratio_rounded,
        maxWidth: 420,
        child: PanelGrid(
          columns: 3,
          children: [
            for (final r in AspectRatioOverride.values)
              PanelChoiceChip(
                label: r.labelIn(AppStrings.of(context)),
                selected: r == current,
                onTap: () => Navigator.of(dctx).pop(r),
              ),
          ],
        ),
      ),
    );
    if (picked != null && context.mounted) {
      await controller.setExplicitAspectRatio(picked);
      if (context.mounted) {
        _toast.show(AppStrings.of(context)
            .plAspect(picked.labelIn(AppStrings.of(context))),
            kind: PlayerToastKind.success, icon: Icons.aspect_ratio);
      }
    }
  }

  /// The playing queue: what Next plays through, the film's folder.
  Future<void> _openPlayingQueue(BuildContext context) async {
    final controller = ref.read(playerControllerProvider.notifier);
    controller.closePanel();
    final q = await controller.folderQueue();
    if (!context.mounted) return;
    await PlayingQueueSheet.show(
      context,
      currentTitle: _title,
      queue: [for (final v in q.videos) v.title],
      durations: [for (final v in q.videos) v.duration],
      currentIndex: q.current < 0 ? 0 : q.current,
      onPick: q.videos.isEmpty
          ? null
          : (i) =>
              controller.openVideo(q.videos[i].uri, title: q.videos[i].title),
    );
  }

  /// The top bar's optional icons (MX's Customise Items).
  Set<TopBarItem> _topBarItems() => TopBarItem.parse(ref
      .watch(extraSettingsProvider)
      .getStr(StringSetting.playerTopBar));

  List<MoreMenuItemData> _buildMoreMenuItems(BuildContext context) {
    final controller = ref.read(playerControllerProvider.notifier);
    final s = AppStrings.of(context);
    // As MX's ⋮ (the owner, 26 Nov 2026: "11 tiles and More"; reference
    // lab 45857557804): its ten in its order, then "More ›" (MoreMenuPanel).
    // Upright MX puts its ♪ and CC first (its top bar keeps only HW and ⋮);
    // Innocent keeps them on the top bar too. Sideways they are here when
    // Customise Items took them off the bar, so they stay reachable.
    final upright =
        MediaQuery.orientationOf(context) == Orientation.portrait;
    final onBar = _topBarItems();
    return [
      if (upright || !onBar.contains(TopBarItem.audio))
        MoreMenuItemData(
          label: s.audioTrack,
          category: MoreMenuCategory.playback,
          icon: Icons.music_note,
          onTap: () {
            controller.closePanel();
            _showAudioTracks(context);
          },
        ),
      if (upright || !onBar.contains(TopBarItem.subtitle))
        MoreMenuItemData(
          label: s.subtitle,
          category: MoreMenuCategory.playback,
          icon: Icons.subtitles_outlined,
          onTap: _openSubtitlePanel,
        ),
      MoreMenuItemData(
        label: s.playingQueue,
        category: MoreMenuCategory.playback,
        icon: Icons.queue_music,
        onTap: () => _openPlayingQueue(context),
      ),
      MoreMenuItemData(
        label: s.aspectRatioMenu,
        category: MoreMenuCategory.playback,
        icon: Icons.aspect_ratio,
        onTap: () {
          controller.closePanel();
          // Phase 45 (audit refined): open the 12-ratio explicit
          // picker dialog (matches MX Player V3). The previous
          // behavior (cycle 4 modes) is still available via the
          // dedicated bottom-bar button.
          _showAspectRatioPicker(context);
        },
      ),
      MoreMenuItemData(
        label: s.displaySettings,
        category: MoreMenuCategory.playback,
        icon: Icons.tune,
        onTap: () {
          controller.closePanel();
          DisplaySettingsSheet.show(context);
        },
      ),
      MoreMenuItemData(
        label: s.bookmark,
        category: MoreMenuCategory.edit,
        icon: Icons.bookmark_outline,
        onTap: () async {
          controller.closePanel();
          await _addBookmark(context);
          if (!context.mounted) return;
          await _showBookmarks(context);
        },
      ),
      MoreMenuItemData(
        label: s.cut,
        category: MoreMenuCategory.edit,
        icon: Icons.content_cut,
        onTap: () {
          controller.closePanel();
          CutSheet.show(context, ref);
        },
      ),
      MoreMenuItemData(
        label: s.favourite,
        category: MoreMenuCategory.library,
        icon: Icons.favorite_outline,
        onTap: () {
          controller.closePanel();
          _toggleFavourite(context);
        },
      ),
      MoreMenuItemData(
        label: s.addToPlaylistMenu,
        category: MoreMenuCategory.library,
        icon: Icons.playlist_add,
        onTap: () {
          controller.closePanel();
          _addToPlaylist(context);
        },
      ),
      MoreMenuItemData(
        label: s.information,
        category: MoreMenuCategory.info,
        icon: Icons.info_outline,
        onTap: () {
          controller.closePanel();
          _showInfo(context);
        },
      ),
      MoreMenuItemData(
        label: s.share,
        category: MoreMenuCategory.action,
        icon: Icons.share,
        onTap: () {
          controller.closePanel();
          _shareVideo(context);
        },
      ),
      MoreMenuItemData(
        label: s.tutorial,
        category: MoreMenuCategory.info,
        icon: Icons.help_outline,
        onTap: () {
          controller.closePanel();
          // A TV has no touch screen: its tutorial is the remote's keys.
          if (DeviceProfile.isTv) {
            _showKeys(context);
          } else {
            GesturesHelpOverlay.show(context);
          }
        },
      ),
    ];
  }

  /// ⋮'s "More ›" page, as MX's: its Tools and its Help, in words. What
  /// Innocent had beyond MX's ten tiles is here, with Innocent's own
  /// settings, help and update check where MX has its own.
  List<MorePageSection> _buildMorePage(BuildContext context) {
    final controller = ref.read(playerControllerProvider.notifier);
    final svc = ref.read(videoPlayerServiceProvider);
    final s = AppStrings.of(context);
    void open(Widget page) {
      controller.closePanel();
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
    }

    return [
      MorePageSection(
        label: s.pmTools,
        rows: [
          MorePageRow(
            title: s.kidsLock.replaceAll('\n', ' '),
            onTap: () {
              controller.closePanel();
              controller.toggleKidsLock();
              _toast.show(AppStrings.of(context).kidsLockOnMsg, kind: PlayerToastKind.success, icon: Icons.lock_rounded);
            },
          ),
          MorePageRow(
            title: s.tabTransfer,
            onTap: () {
              controller.closePanel();
              _transferVideo(context);
            },
          ),
          MorePageRow(
            title: s.networkStream,
            onTap: () {
              controller.closePanel();
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const NetworkStreamScreen()),
              );
            },
          ),
          MorePageRow(
            title: s.subtitleDelayMenu.replaceAll('\n', ' '),
            onTap: () {
              controller.closePanel();
              _showSubtitleDelay(context);
            },
          ),
          MorePageRow(
            title: s.skipMarkers,
            onTap: () {
              controller.closePanel();
              SkipMarkersSheet.show(context);
            },
          ),
          MorePageRow(
            title: s.customSpeed.replaceAll('\n', ' '),
            onTap: () {
              controller.closePanel();
              _showCustomSpeed(context);
            },
          ),
          // The decoder for this film, wherever the top bar's HW is (a
          // narrow bar, or Customise Items took it off); and picture-in-
          // picture when the bottom row's is hidden (the 1.64.89 review).
          if (!(svc is MediaKitPlayerService && svc.playingLadder))
            MorePageRow(
              title: s.pmDecoder,
              onTap: () {
                controller.closePanel();
                controller.openDecoderDialog();
              },
            ),
          if (!_topBarItems().contains(TopBarItem.pip))
            MorePageRow(
              title: s.pmPip,
              onTap: () => _enterPip(context),
            ),
          MorePageRow(
            title: s.settingsTitle,
            onTap: () => open(const SettingsPlayerScreen()),
          ),
        ],
      ),
      MorePageSection(
        label: s.help,
        rows: [
          MorePageRow(title: s.faq, onTap: () => open(const HelpScreen())),
          MorePageRow(
            title: s.pmCheckUpdates,
            onTap: () => open(const AppUpdateScreen()),
          ),
        ],
      ),
    ];
  }

  /// The video in the current screen mode (video_geometry.dart): laid out
  /// whole (or filled, for Stretch), then zoomed about the centre and moved
  /// by the pan. Nothing is wrapped at Fit with no pan — a transform layer
  /// at identity still costs the compositor on every frame.
  Widget _screenModeVideo(VideoPlayerService svc, PlayerState state) {
    // Rebuilt when the engine moves in or out of a ladder (ExoPlayer): the
    // film's own surface follows it (P1).
    if (svc is MediaKitPlayerService) {
      return ValueListenableBuilder<bool>(
        valueListenable: svc.onLadder,
        builder: (_, __, ___) => _screenModeLayout(svc, state),
      );
    }
    return _screenModeLayout(svc, state);
  }

  Widget _screenModeLayout(VideoPlayerService svc, PlayerState state) {
    return LayoutBuilder(builder: (context, c) {
      final view = Size(c.maxWidth, c.maxHeight);
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final controller = ref.read(playerControllerProvider.notifier);
      controller.setViewport(view, dpr);
      final scale = screenModeScale(
        mode: state.aspectRatioMode,
        view: view,
        video: controller.displayVideoSize,
        devicePixelRatio: dpr,
        customScale: state.videoScale,
      );
      // P1: the film on its own SurfaceView where the picture is, or back
      // on the texture — after this frame, so the rectangle is the one on
      // screen (the layer's place in Flutter's view).
      final engine = svc is MediaKitPlayerService ? svc.filmEngine : null;
      final want = _filmWanted(state, engine);
      final picture = pictureRect(
        view,
        pictureSize(
            mode: state.aspectRatioMode,
            view: view,
            video: controller.displayVideoSize,
            scale: scale),
        state.videoOffset,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (engine != null && want) _placeFilm(engine, picture);
        _syncFilm(engine, want);
      });
      final video = _wrapVideoTransforms(
          svc.buildVideoWidget(
              fit: state.aspectRatioMode.boxFit, filmHost: true),
          state);
      if (scale == 1.0 && state.videoOffset == Offset.zero) return video;
      return Transform.translate(
        offset: state.videoOffset,
        child: Transform.scale(scale: scale, child: video),
      );
    });
  }

  /// The subtitle on the part of the picture that is on screen.
  Widget _subtitleLayer(MediaKitPlayerService svc, PlayerState state) {
    return LayoutBuilder(builder: (context, c) {
      final view = Size(c.maxWidth, c.maxHeight);
      final controller = ref.read(playerControllerProvider.notifier);
      final video = controller.displayVideoSize;
      final scale = screenModeScale(
        mode: state.aspectRatioMode,
        view: view,
        video: video,
        devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
        customScale: state.videoScale,
      );
      final picture = pictureRect(
        view,
        pictureSize(
            mode: state.aspectRatioMode,
            view: view,
            video: video,
            scale: scale),
        state.videoOffset,
      );
      return PlayerSubtitles(
        service: svc,
        picture: picture,
        padding: _subtitlePadding(state),
        held: _subtitleHeld,
      );
    });
  }

  /// The account's code (AccountMark), on the part of the picture that is
  /// on screen — the same rectangle the subtitles are placed in.
  Widget _accountMarkLayer(PlayerState state) {
    return LayoutBuilder(builder: (context, c) {
      final view = Size(c.maxWidth, c.maxHeight);
      final video = ref.read(playerControllerProvider.notifier).displayVideoSize;
      final scale = screenModeScale(
        mode: state.aspectRatioMode,
        view: view,
        video: video,
        devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
        customScale: state.videoScale,
      );
      return AccountMark(
        picture: pictureRect(
          view,
          pictureSize(
              mode: state.aspectRatioMode,
              view: view,
              video: video,
              scale: scale),
          state.videoOffset,
        ),
      );
    });
  }

  Widget _wrapVideoTransforms(Widget child, PlayerState state) {
    Widget result = child;
    if (state.isMirrorMode || state.isVerticalFlip) {
      result = Transform(
        alignment: Alignment.center,
        transform: Matrix4.diagonal3Values(
          state.isMirrorMode ? -1.0 : 1.0,
          state.isVerticalFlip ? -1.0 : 1.0,
          1.0,
        ),
        child: result,
      );
    }
    // Display Settings (video_adjust.dart): one colour matrix. Night mode
    // is a black layer over the picture since P1 (film_surface.dart's
    // nightShade: the same 40 %, and it dims a film on its own SurfaceView
    // too, which no colour matrix in Flutter reaches).
    final adjust = ref.watch(videoAdjustProvider);
    final colour = adjust.isNeutral ? null : adjust.matrix;
    if (colour != null) {
      result = ColorFiltered(
        colorFilter: ColorFilter.matrix(colour),
        child: result,
      );
    }
    return result;
  }

  // ─── A TV REMOTE (and a keyboard) ──────────────────────────────────────
  //
  // On Android TV the only input is a D-pad: up/down/left/right, a centre
  // "select" key and Back. Flutter moves focus between buttons with the
  // arrows by itself, but a full-screen video with its controls hidden has no
  // button to move between — so the player listens itself:
  //   centre / Enter / Space → play or pause (and show the controls)
  //   left / right           → seek 10 s back / forward
  //   up / down              → show the controls, focus on Play/Pause
  // While the controls are up, the arrows move between the buttons as on any
  // screen; when they hide again, focus comes back here.
  // Skipped by the arrows' traversal: it covers the whole screen, so a
  // D-pad's "down" took it for the nearest node below a panel's row and
  // left the panel (CC: from the first track to here, never reaching the
  // second, Online or "Settings ▾"; 26 Nov 2026, player_controls_test). It
  // still takes focus when asked (the controls hide, a key comes here).
  /// MX's A-B bar is open (its shortcut, 26 Nov 2026).
  bool _abBarOpen = false;

  final FocusNode _remoteFocus =
      FocusNode(debugLabel: 'player-remote', skipTraversal: true);
  final FocusNode _playFocus = FocusNode(debugLabel: 'player-play');

  KeyEventResult _onRemoteKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final state = ref.read(playerControllerProvider);
    if (state.isLocked || state.isKidsLocked) return KeyEventResult.ignored;
    final anywhere = _keyAnywhere(event);
    if (anywhere != null) return anywhere;
    // Only when nothing inside the player has focus: a focused button or the
    // seek bar handles its own keys (the slider seeks with left/right).
    if (!node.hasPrimaryFocus) return KeyEventResult.ignored;
    final controller = ref.read(playerControllerProvider.notifier);
    final k = event.logicalKey;
    // A panel or dialog is open (more menu, subtitles, sleep timer, the
    // error card…): the remote is for it, not for seeking the video behind
    // it. Step into it.
    if (_menuOpen(state)) {
      if (k == LogicalKeyboardKey.arrowLeft ||
          k == LogicalKeyboardKey.arrowRight ||
          k == LogicalKeyboardKey.arrowUp ||
          k == LogicalKeyboardKey.arrowDown ||
          k == LogicalKeyboardKey.select ||
          k == LogicalKeyboardKey.enter) {
        node.nextFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.space ||
        k == LogicalKeyboardKey.gameButtonA) {
      if (event is KeyRepeatEvent) return KeyEventResult.handled;
      // ignore: discarded_futures
      controller.playOrPause();
      controller.showControls();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowLeft) {
      // ignore: discarded_futures
      controller.seekRelative(-10);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight) {
      // ignore: discarded_futures
      controller.seekRelative(10);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowDown) {
      controller.showControls();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _playFocus.canRequestFocus) _playFocus.requestFocus();
      });
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Keys that act wherever focus is in the player — a focused button does
  /// not take them, so they come up to here: a TV remote's and a keyboard's
  /// media keys (the TV quality guideline: play/pause, fast-forward, rewind
  /// must work), Esc (leaves a menu, then the player), and the letters a
  /// desktop player answers to (K J L, M, comma and full stop, [ ], ?).
  /// Null: not one of them. 12 Nov 2026, docs/devices_2026_11.md.
  KeyEventResult? _keyAnywhere(KeyEvent event) {
    final controller = ref.read(playerControllerProvider.notifier);
    final s = AppStrings.of(context);
    final k = event.logicalKey;
    final once = event is KeyDownEvent;
    KeyEventResult act(void Function() f, {bool repeats = false}) {
      if (once || repeats) f();
      return KeyEventResult.handled;
    }

    void speedBy(double step) {
      final now = ref.read(playerControllerProvider).playbackSpeed;
      final next = ((now + step) * 4).round().clamp(1, 16) / 4;
      // ignore: discarded_futures
      controller.setSpeed(next);
      _toast.show(s.plSpeed(formatSpeed(next)),
          kind: PlayerToastKind.info, icon: Icons.speed_rounded);
    }

    if (k == LogicalKeyboardKey.mediaPlayPause || k == LogicalKeyboardKey.keyK) {
      return act(() {
        // ignore: discarded_futures
        controller.playOrPause();
        controller.showControls();
      });
    }
    if (k == LogicalKeyboardKey.mediaPlay) {
      return act(() {
        // ignore: discarded_futures
        controller.play();
        controller.showControls();
      });
    }
    if (k == LogicalKeyboardKey.mediaPause || k == LogicalKeyboardKey.mediaStop) {
      return act(() {
        // ignore: discarded_futures
        controller.pause();
        controller.showControls();
      });
    }
    if (k == LogicalKeyboardKey.mediaFastForward || k == LogicalKeyboardKey.keyL) {
      // ignore: discarded_futures
      return act(() => controller.seekRelative(10), repeats: true);
    }
    if (k == LogicalKeyboardKey.mediaRewind || k == LogicalKeyboardKey.keyJ) {
      // ignore: discarded_futures
      return act(() => controller.seekRelative(-10), repeats: true);
    }
    if (k == LogicalKeyboardKey.mediaTrackNext) {
      // ignore: discarded_futures
      return act(() => controller.playNextInFolder());
    }
    if (k == LogicalKeyboardKey.mediaTrackPrevious) {
      // ignore: discarded_futures
      return act(() => controller.playPreviousInFolder());
    }
    if (k == LogicalKeyboardKey.keyM) {
      return act(() async {
        await controller.toggleMute();
        if (!mounted) return;
        final muted = ref.read(playerControllerProvider).isMuted;
        _toast.show(muted ? s.plMuted : s.plUnmuted,
            kind: PlayerToastKind.info,
            icon: muted ? Icons.volume_off_rounded : Icons.volume_up_rounded);
      });
    }
    if (k == LogicalKeyboardKey.comma || k == LogicalKeyboardKey.period) {
      // ignore: discarded_futures
      return act(() => controller.frameStep(forward: k == LogicalKeyboardKey.period),
          repeats: true);
    }
    if (k == LogicalKeyboardKey.bracketLeft) return act(() => speedBy(-0.25));
    if (k == LogicalKeyboardKey.bracketRight) return act(() => speedBy(0.25));
    if (k == LogicalKeyboardKey.contextMenu) return act(controller.openMoreMenu);
    if (k == LogicalKeyboardKey.escape) return act(_handleBackRequest);
    if (k == LogicalKeyboardKey.slash && HardwareKeyboard.instance.isShiftPressed ||
        k == LogicalKeyboardKey.question) {
      return act(() => _showKeys(context));
    }
    return null;
  }

  /// "?": the keys the player answers to, for a keyboard or a remote.
  void _showKeys(BuildContext context) {
    final s = AppStrings.of(context);
    final rows = <(String, String)>[
      ('Space · K · ⏯', s.plKeyPlay),
      ('← → · J L · ⏪ ⏩', s.plKeySeek),
      ('⏮ ⏭', s.plKeyNext),
      ('M', s.plKeyMute),
      (', .', s.plKeyFrame),
      ('[ ]', s.plKeySpeed),
      ('☰', s.plKeyMenu),
      ('Esc', s.plKeyClose),
      ('?', s.plKeyHelp),
    ];
    // ignore: discarded_futures
    showDialog<void>(
      context: context,
      builder: (dctx) => PlayerRouteDialog(
        title: s.plKeysTitle,
        icon: Icons.keyboard_rounded,
        maxWidth: 460,
        actions: [
          PlayerDialogButton(
            label: s.close,
            onPressed: () => Navigator.of(dctx).pop(),
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (keys, what) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                child: Row(
                  children: [
                    SizedBox(
                      width: 150,
                      child: Text(
                        keys,
                        style: const TextStyle(
                          color: PlayerUi.textPrimary,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(child: Text(what, style: PlayerUi.body)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  int _labSemDumps = 0;

  @override
  Widget build(BuildContext context) {
    // Controls hidden → focus back on the player itself, so the remote's
    // keys reach [_onRemoteKey] instead of a button nobody can see.
    ref.listen<bool>(
        playerControllerProvider.select((s) => s.controlsVisible), (_, v) {
      // Lab: what TalkBack is told about the controls once they are drawn.
      // Semantics is built only while an accessibility client (TalkBack,
      // uiautomator) is connected, so wait for it, up to 15 s.
      if (PlaybackLog.labTrace && v && _labSemDumps < 4) {
        _labSemDumps++;
        final n = _labSemDumps;
        var ticks = 0, onTicks = 0;
        Timer.periodic(const Duration(milliseconds: 250), (t) {
          ticks++;
          onTicks = SemanticsBinding.instance.semanticsEnabled ? onTicks + 1 : 0;
          if (!mounted ||
              ticks > 60 ||
              !ref.read(playerControllerProvider).controlsVisible) {
            t.cancel();
          } else if (onTicks >= 2) {
            t.cancel();
            labDumpSemantics('controls $n after ${ticks * 250} ms');
          }
        });
      }
      if (v || !mounted || _remoteFocus.hasPrimaryFocus) return;
      // Never out of a panel or a dialog — one may hold a text field the
      // viewer is typing in.
      if (_menuOpen(ref.read(playerControllerProvider))) return;
      _remoteFocus.requestFocus();
    });
    return Focus(
      focusNode: _remoteFocus,
      autofocus: true,
      onKeyEvent: _onRemoteKey,
      child: _buildPage(context),
    );
  }

  Widget _buildPage(BuildContext context) {
    // Where the phone starts, so the first turn counts (didChangeMetrics).
    _lastOrientation ??= MediaQuery.orientationOf(context);
    final svc = ref.watch(videoPlayerServiceProvider);
    // Everything but the playing position (PlayerState.look): the seek bar
    // and its times follow the film on their own (LAYER 7), so a second of
    // the film no longer rebuilds the screen and an open menu (27 Nov 2026:
    // 707 elements a tick under ⋮). A lab's `base` look rebuilds it as
    // 1.64.89 did (SmoothLab).
    final PlayerState state;
    if (PlayerUi.labTick && const bool.fromEnvironment('INNOCENT_LAB')) {
      state = ref.watch(playerControllerProvider);
    } else {
      ref.watch(playerControllerProvider.select((s) => s.look));
      state = ref.read(playerControllerProvider);
    }
    final controller = ref.read(playerControllerProvider.notifier);
    final topBar = _topBarItems();

    // Screen wake lock follows playback rather than the player's lifetime.
    _applyKeepScreenOn(state);

    // Phase 41: when "Back to list" is on, completing a video flips
    // [playbackCompleted] in state. Pop back to the file list once that
    // happens.
    // A notice says what the player did about a problem; it goes away by
    // itself, and never sits in front of a tap (see the layer below).
    ref.listen<PlayerNotice?>(
        playerControllerProvider.select((s) => s.notice), (prev, next) {
      _noticeTimer?.cancel();
      if (next == null) return;
      _noticeTimer = Timer(
        Duration(
            seconds: next == PlayerNotice.incompleteFile ||
                    next == PlayerNotice.hardwareUnavailable
                ? 9
                : 5),
        () {
          if (mounted) controller.clearNotice();
        },
      );
    });

    // Re-arm (or disarm) PiP-on-leave as playback starts and stops, and
    // when the film's shape becomes known.
    ref.listen<(bool, bool, int)>(
        playerControllerProvider.select(
            (s) => (s.isPlaying, s.inSystemPip, s.videoTracks.length)),
        (_, __) => _syncAutoPip());

    ref.listen<PlayerState>(playerControllerProvider, (prev, next) {
      if (prev?.playbackCompleted == next.playbackCompleted) return;
      if (next.playbackCompleted && context.mounted) {
        _lockPortraitOnExit();
        context.pop();
      }
    });

    // Phase 45: when Settings → Player → Screen toggles flip while a
    // video is playing, push the change to the system immediately.
    // Without this the user has to back out of the player and re-open
    // for "Auto-rotation" / "Keep screen on" to take effect.
    ref.listen<PlayerSettings>(playerSettingsProvider, (prev, next) {
      // Auto-rotation
      final prevAutoRot =
          prev?.get(PlayerSetting.screenAutoRotation) ?? true;
      final nextAutoRot = next.get(PlayerSetting.screenAutoRotation);
      if (prevAutoRot != nextAutoRot) {
        final legacyAutoRot = ref.read(preferencesProvider).autoRotate;
        if (legacyAutoRot && nextAutoRot) {
          _setOrientations([
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
            DeviceOrientation.portraitUp,
          ]);
        } else {
          _setOrientations([
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]);
        }
      }
      // Keep screen on
      // Full screen applies live — flipping it should not need a re-open.
      if (prev == null ||
          prev.get(PlayerSetting.screenFullScreen) !=
              next.get(PlayerSetting.screenFullScreen)) {
        _applySystemUiMode();
      }
      final prevKeep = prev?.get(PlayerSetting.screenKeepOn) ?? true;
      final nextKeep = next.get(PlayerSetting.screenKeepOn);
      if (prevKeep != nextKeep) {
        final legacyKeep = ref.read(preferencesProvider).keepScreenOn;
        // Update the permission and let _applyKeepScreenOn decide; toggling
        // the lock directly here would fight the playback-driven logic.
        _keepScreenOnAllowed = legacyKeep && nextKeep;
        _applyKeepScreenOn(ref.read(playerControllerProvider));
      }
    });

    // PDF page 4: When collapsed only essentials show; when expanded ALL shortcuts available
    final visibleShortcutList = state.shortcutsExpanded
        ? ShortcutItem.available()
        : ShortcutItem.available()
            .where((i) => state.visibleShortcuts.contains(i))
            .toList();

    final blockGestures = state.isLocked ||
        state.isKidsLocked ||
        state.openPanel != SidePanel.none ||
        state.decoderDialogOpen ||
        state.sleepTimerDialogOpen ||
        // Only the question waits for an answer; the passing card leaves a
        // tap on the picture to show the controls, as any other moment.
        (state.resumeDialogOpen && state.resumeIsAskMode);

    // Phase 42: also enforce "Double-tap the back button" on the SYSTEM back
    // gesture/button, not only the on-screen back arrow. Daily users on
    // Android most often close videos with the system back, so without this
    // wrap they could skip the protection entirely.
    // (The double-tap / Kids Lock decision now lives in _handleBackRequest,
    //  shared by the phone back button and the on-screen arrow.)
    return PopScope(
      // Always intercept: we decide in the handler whether to actually leave
      // (single vs double-tap, Kids Lock) and pop the route ourselves. This
      // is what makes the phone's back button exit the player — the old code
      // gated on `canPop` flipping to true, which never happened.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _lockPortraitOnExit();
          return;
        }
        _handleBackRequest();
      },
      child: Scaffold(
        // The film on its own SurfaceView lies under this screen (P1).
        backgroundColor: _labNativeFilm || _filmShows
            ? Colors.transparent
            : AppColors.playerBackground,
        body: Stack(
        children: [
          // === LAYER 1: Video (with screenshot boundary) ===
          Positioned.fill(
            child: RepaintBoundary(
              key: _videoBoundaryKey,
              child: Container(
                color: _labNativeFilm || _filmShows
                    ? Colors.transparent
                    : Colors.black,
                child: _videoDisplayEnabled && svc.isInitialized
                    // One Stack whether Night mode is on or not: the
                    // picture's element (libmpv's Video keeps state) stays.
                    ? Stack(fit: StackFit.expand, children: [
                        _screenModeVideo(svc, state),
                        if (state.isNightMode)
                          const IgnorePointer(
                            child: ColoredBox(color: Color(nightShadeArgb)),
                          ),
                      ])
                    : (svc.isInitialized
                        ? const Center(
                            child: Icon(
                              Icons.music_note,
                              color: Colors.white24,
                              size: 80,
                            ),
                          )
                        : const Center(child: CircularProgressIndicator())),
              ),
            ),
          ),

          // === LAYER 1b: Subtitles — over the video, outside its zoom ===
          if (_videoDisplayEnabled &&
              svc.isInitialized &&
              svc is MediaKitPlayerService)
            // Rebuilt when a sheet opens or closes: the subtitle goes over
            // an upright one (_subtitlePadding).
            Positioned.fill(
              child: ValueListenableBuilder<int>(
                valueListenable: PlayerUi.openSheets,
                builder: (_, __, ___) => _subtitleLayer(svc, state),
              ),
            ),

          // === LAYER 1c: The account's code, on a paid film only ===
          // Over the picture, under every control. Not the vault: those are
          // the viewer's own files.
          if (widget.secureScreen && _videoDisplayEnabled && svc.isInitialized)
            Positioned.fill(child: _accountMarkLayer(state)),

          // === LAYER 2: Buffering ===
          // Phase 41: gated by "Loading circle animation" (Settings →
          // Player → Misc). When off, the buffering UI is suppressed.
          if (state.isBuffering &&
              state.activeIndicator == null &&
              ref
                  .watch(playerSettingsProvider)
                  .get(PlayerSetting.loadingCircle))
            const Center(
              child: CircularProgressIndicator(color: AppColors.accentBlue),
            ),

          // Loading text for a long, non-network load (chiefly copying an
          // Android/data video out over ADB before playback). Sits under the
          // spinner so the wait reads as progress, not a frozen screen.
          if (state.loadingMessage != null && state.isBuffering)
            Positioned(
              left: 0,
              right: 0,
              bottom: MediaQuery.of(context).size.height * 0.18,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 14, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Text(
                    state.loadingMessage!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),

          // Tier-1 caption under the spinner. WHICH SENTENCE IT SHOWS IS
          // THE WHOLE POINT: while the stream is still opening this says so
          // and nothing more, because start-up latency is not evidence of a
          // slow link — it is a signed URL, a TLS handshake and a moov atom,
          // and it happens at full speed. Only once a frame has been shown
          // does a refill mean the connection cannot keep up, and only then
          // does the wifi-off icon and the "slow connection" wording appear.
          // Getting this backwards sent people to restart their router over
          // a delay their router never caused.
          if (state.slowNetworkHintVisible && state.isBuffering)
            Positioned(
              left: 0,
              right: 0,
              bottom: MediaQuery.of(context).size.height * 0.18,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 14, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                          state.isOpening
                              ? Icons.play_circle_outline
                              // THE THIRD CASE, and it is measured rather
                              // than assumed. `stallCause` is filled from
                              // libmpv's own numbers at the moment playback
                              // stopped: a full buffer with the decoder
                              // dropping frames is the device failing to
                              // keep up, not the link, and the wifi-off icon
                              // over that is a lie in a picture.
                              : state.stallCause == StallCause.decode
                                  ? Icons.memory
                                  : Icons.wifi_off,
                          size: 16,
                          color: Colors.white70),
                      const SizedBox(width: 8),
                      Text(
                        state.isOpening
                            ? AppStrings.of(context).openingVideo
                            : state.stallCause == StallCause.decode
                                ? AppStrings.of(context).videoTooHeavy
                                : AppStrings.of(context).slowBuffering,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // === LAYER 3: Gestures ===
          if (!blockGestures)
            Positioned.fill(
              // The picture itself, for TalkBack: "Video, double tap to show
              // or hide the controls" — it was a nameless full-screen node.
              child: Semantics(
                label: AppStrings.of(context).playerSurface,
                onTapHint: AppStrings.of(context).playerSurfaceHint,
                // A mouse (a Chromebook, a phone on a desk): moving it shows
                // the controls, the pointer hides with them, and a
                // right-click opens ⋮ (docs/devices_2026_11.md).
                child: Listener(
                onPointerDown: (e) {
                  if (e.kind == PointerDeviceKind.mouse &&
                      e.buttons & kSecondaryMouseButton != 0) {
                    controller.openMoreMenu();
                  }
                },
                // The wheel is the volume, as in desktop players: a notch
                // (64 dp of scroll) is 5 %, a trackpad's small steps in
                // proportion. Through the swipe's own path, so the
                // indicator, the booster above 100 % and the lock hold
                // (13 Nov, Phase 2 item 5). Something scrolling above the
                // film takes its wheel first (the resolver).
                onPointerSignal: (e) {
                  if (e is! PointerScrollEvent) return;
                  GestureBinding.instance.pointerSignalResolver.register(e,
                      (ev) {
                    final dy = (ev as PointerScrollEvent).scrollDelta.dy;
                    if (dy != 0) controller.onVolumeDelta(-dy / 64 * 0.05);
                  });
                },
                child: MouseRegion(
                cursor: state.controlsVisible
                    ? MouseCursor.defer
                    : SystemMouseCursors.none,
                onHover: (_) {
                  if (ref.read(playerControllerProvider).controlsVisible) {
                    controller.bumpControlsTimer();
                  } else {
                    controller.showControls();
                  }
                },
                child: GestureOverlay(
                onTap: controller.toggleControls,
                onDoubleTapRewind: controller.onDoubleTapRewind,
                onDoubleTapForward: controller.onDoubleTapForward,
                onDoubleTapCenter: controller.onDoubleTapCenter,
                onBrightnessDelta: controller.onBrightnessDelta,
                onVolumeDelta: controller.onVolumeDelta,
                onSeekStart: controller.onSeekStart,
                onSeekUpdate: controller.onSeekUpdate,
                onSeekEnd: controller.onSeekEnd,
                onLongPressStart: controller.onLongPressStart,
                onLongPressEnd: controller.onLongPressEnd,
                onLongPressMoveGlobal: controller.onLongPressDragSpeed,
                onPinchUpdate: (d) {
                  _fingersMove();
                  controller.onPinchUpdate(d);
                },
                onPinchEnd: () {
                  controller.onPinchEnd();
                  _fingersLift();
                },
                // docs/player_gestures.md — MX's other gestures.
                onDoubleTapStacked: (forward, count) => controller
                    .onDoubleTapStacked(forward: forward, count: count),
                onPan: (delta, view) {
                  _fingersMove();
                  controller.onPanDelta(delta, view);
                },
                onSpeedStart: controller.onSpeedGestureStart,
                onSpeedSteps: controller.onSpeedGestureSteps,
                onSpeedEnd: controller.onSpeedGestureEnd,
                onSubtitleMove: controller.onSubtitleMoveDelta,
                onSubtitleScale: controller.onSubtitleScaleDelta,
                onSubtitleStep: controller.onSubtitleStep,
                onSubtitleEnd: () {
                  _subtitleHeld.value = false;
                  controller.onSubtitleGestureEnd();
                },
                onSubtitleGrab: () => _subtitleHeld.value = true,
                subtitleBand: _subtitleBand,
                duration: state.duration,
                panEnabled: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.ctlZoomPan),
                twoFingerSpeedEnabled: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.ctlTwoFingerSpeed),
                subtitleGesturesEnabled: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.ctlSubtitleGestures),
                // Phase 45: respect the user's per-gesture toggles from
                // Settings → Controls. Each gate is independent so the
                // user can, e.g., keep brightness swipe but disable
                // volume swipe.
                brightnessSwipeEnabled: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.ctlSwipeBrightness),
                volumeSwipeEnabled: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.ctlSwipeVolume),
                seekSwipeEnabled: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.ctlSwipeSeek),
                pinchZoomEnabled: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.ctlPinchZoom),
                longPressSpeedEnabled: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.ctlLongPressSpeed),
              ),
              ),
              ),
              ),
            ),

          // === LAYER 3b: Customise Items: the film dimmed under the
          // controls, as MX's edit view ===
          if (_customising(state))
            const Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(color: PlayerUi.scrim),
              ),
            ),

          // === LAYER 4: Top bar ===
          // Audit fix (standard high-quality): toolbar position
          // toggleable. When set to 'bottom', the bar sits just
          // above the playback controls (~120 px from bottom edge)
          // so its buttons fall within the thumb-arc of a one-handed
          // grip. Default 'top' is the conventional position.
          if (_chromeUp(state))
            Builder(builder: (ctx) {
              final pos = ref
                  .read(extraSettingsProvider)
                  .getStr(StringSetting.toolbarPosition);
              return Positioned(
                top: pos == 'bottom' ? null : 0,
                bottom: pos == 'bottom' ? 120 : null,
                left: 0,
                right: 0,
                // A layer of its own: the bottom row's tick (or anything
                // else under it) does not paint its words again.
                child: PlayerUi.ownLayer(_TopBar(
                insets: _controlsInsets(context),
                title: _title,
                decoderLabel: state.decoder == DecoderType.defaultMode
                    ? AppStrings.of(context).plDecoderDefault
                    : state.decoder.label,
                sleepTimerRemaining: state.sleepTimer.remaining,
                // Phase 41: respect "Double-tap the back button" (Settings →
                // Player → Interface). When enabled, the first press shows
                // a snackbar and only the second press within 2 seconds
                // actually closes the player.
                onBack: _handleBackRequest,
                onAudio: () => _showAudioTracks(context),
                onSubtitle: _openSubtitlePanel,
                onDecoder: svc is MediaKitPlayerService && svc.playingLadder
                    ? null
                    : controller.openDecoderDialog,
                onMore: controller.openMoreMenu,
                items: _topBarItems(),
                onQueue: () => _openPlayingQueue(context),
                editing: _customising(state),
                // Phase 45 (audit): PiP icon is in the TOP bar (MX V3 parity).
                onQuality: () => _showQualitySheet(context),
                activeUri:
                    ref.read(playerControllerProvider.notifier).activeUri,
                fmtTimer: _fmtTimerBadge,
                hasMultipleAudioTracks: state.audioTracks.length > 1,
                // One subtitle is already a choice (on or off); one audio
                // track is not.
                hasMultipleSubtitleTracks: state.subtitleTracks.isNotEmpty,
                showTitle: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.styleShowTitle),
                showClock: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.styleShowClock),
                // NEVER for an ephemeral or capture-protected stream. The
                // whole string is the credential for a signed URL — drawing it
                // on screen puts the token in every screenshot, every screen
                // recording and every over-the-shoulder glance, which is the
                // one thing FLAG_SECURE was acquired to prevent.
                sourceLabel: ref
                            .watch(playerSettingsProvider)
                            .get(PlayerSetting.styleShowSourceUrl) &&
                        !widget.ephemeral &&
                        !widget.secureScreen &&
                        (_videoUri.startsWith('http') ||
                            _videoUri.startsWith('rtmp') ||
                            _videoUri.startsWith('rtsp'))
                    ? _videoUri
                    : null,
              )),
            );
          }),

          // === LAYER 5: Speed indicator ===
          // Only a speed other than 1X needs saying, and not while the
          // shortcut row is on screen showing it as its "1.5X" item.
          if (!_menuOpen(state) &&
              !_routeOnTop &&
              state.playbackSpeed != 1.0 &&
              !(_chromeUp(state) &&
                  visibleShortcutList.contains(ShortcutItem.playbackSpeed)))
            Positioned(
              // Clear of the camera cutout, as the controls are.
              left: _controlsInsets(context).left + 16,
              top: _controlsInsets(context).top +
                  (MediaQuery.of(context).orientation == Orientation.portrait
                      ? 124
                      : 80),
              child: SpeedIndicator(speed: state.playbackSpeed),
            ),

          // === LAYER 6: Shortcut row ===
          // Not under Customise Items' card: MX's edit view has none.
          if (_chromeUp(state) &&
              !_customising(state) &&
              visibleShortcutList.isNotEmpty)
            Positioned(
              // Landscape: clear of the cutout and side nav bar, as MX is.
              left: _controlsInsets(context).left,
              right: _controlsInsets(context).right,
              // MX (controls.py, runs 45805693393 and 45885319037): the
              // row's centre 74.7 dp under the status bar sideways, 82.8
              // upright (the row is 56 high; it was 59 below both ways).
              top: _controlsInsets(context).top +
                  (MediaQuery.orientationOf(context) == Orientation.landscape
                      ? 46.8
                      : 54.8),
              child: Listener(
                // MX Player parity: any touch on the shortcut strip —
                // scrolling through the icons to find one, or a slow
                // press while deciding — keeps the controls alive. These
                // are passive observers (deferToChild + no event consumed),
                // so the row's own taps and horizontal scroll still work;
                // they just bump the auto-hide timer on every pointer.
                behavior: HitTestBehavior.deferToChild,
                onPointerDown: (_) => controller.bumpControlsTimer(),
                onPointerMove: (_) => controller.bumpControlsTimer(),
                child: ShortcutRow(
                visibleItems: visibleShortcutList,
                activeItems: _activeSet(state),
                expanded: state.shortcutsExpanded,
                pinned: state.visibleShortcuts,
                onItemTap: (item) => _onShortcutTap(context, item),
                onToggleExpand: controller.toggleShortcutsExpanded,
                // MX Player styling: every shortcut on a disc, both ways;
                // the speed shortcut shows a "1X"/"1.5X" label; Audio
                // Effect shows a red dot when an effect is engaged.
                currentSpeed: state.playbackSpeed,
                // Audio Effect "active" indicator (red dot) — MX Player
                // shows it when an audio effect is engaged. We read the
                // persisted master toggle the EQ/Audio-Effect sheet writes
                // (PlayerSetting.audioEffectsEnabled); the shortcut row
                // rebuilds with player state, so toggling EQ and returning
                // reflects here.
                audioEffectActive: ref
                    .read(playerSettingsProvider)
                    .get(PlayerSetting.audioEffectsEnabled),
                loopMode: state.loopMode,
              ),
              ),
            ),

          // === LAYER 7: Bottom controls ===
          // Hide the player's play/pause + seek bar while the Sleep Timer
          // dialog is open — its own STOP/START row sits at the bottom and
          // would otherwise overlap (and block taps on) these controls.
          if (_chromeUp(state))
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              // The one part of the screen that follows the playing
              // position: rebuilt by its tick alone (PlayerState.look), and
              // in a layer of its own, so the tick repaints the seek bar and
              // its times, not the top bar's words (whose blurred halos
              // Impeller draws anew whenever a word is painted again).
              child: PlayerUi.ownLayer(Consumer(builder: (_, ref, __) => _BottomControls(
                insets: _controlsInsets(context),
                onEnterPip: () => _enterPip(context),
                showScreenMode: topBar.contains(TopBarItem.screenMode),
                showPip: topBar.contains(TopBarItem.pip),
                editing: _customising(state),
                playFocus: _playFocus,
                position: ref.watch(
                    playerControllerProvider.select((s) => s.position)),
                duration: state.duration,
                isPlaying: state.isPlaying,
                aspectRatioMode: state.aspectRatioMode,
                showSeekBar: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.navShowSeekBar),
                showPrevNext: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.navShowPrevNext),
                // Master switch AND the per-surface one, matching how the two
                // settings are worded.
                previewEnabled: ref
                        .watch(playerSettingsProvider)
                        .get(PlayerSetting.previewSeek) &&
                    ref
                        .watch(playerSettingsProvider)
                        .get(PlayerSetting.navSeekBarPreview),
                previewOnNetwork: ref
                    .watch(playerSettingsProvider)
                    .get(PlayerSetting.previewSeekNetwork),
                onSeek: controller.seek,
                onScrubStart: controller.beginScrub,
                onScrubEnd: () {
                  // ignore: discarded_futures
                  controller.endScrub();
                },
                onPlayPause: controller.playOrPause,
                onSeekRelative: controller.seekRelative,
                onLock: controller.toggleLock,
                // MX's screen button; the new mode's name shows over the
                // video for a moment (LAYER 9).
                onCycleAspectRatio: controller.cycleAspectRatio,
                onToggleFullscreenFill: controller.toggleFullscreenFill,
                formatDuration: _fmt,
                onPrevious: controller.onBackwardButton,
                onNext: controller.onForwardButton,
                onShowLoopMenu: () => _showLoopMenu(context),
                onFrameStep: (forward) =>
                    controller.frameStep(forward: forward),
                // Phase 45: video URI for scrub preview thumbnails.
                videoUri: _videoUri,
                // Audit fix (A1): forward slider drag activity to the
                // controller so the auto-hide timer resets on each
                // touch — controls don't vanish mid-scrub.
                onUserActivity: controller.showControls,
              ))),
            ),

          // === LAYER 7b: Shortcut feedback overlay (dark text badge) ===
          // Suppressed while the Sleep Timer dialog owns the screen, so a
          // shortcut toast fired moments earlier can't linger over it.
          if (!state.sleepTimerDialogOpen)
            Positioned(
            top: 0, left: 0, right: 0, bottom: 0,
            child: IgnorePointer(
              child: ValueListenableBuilder<String?>(
                valueListenable: _overlayMsg,
                builder: (_, msg, __) {
                  if (msg == null) return const SizedBox.shrink();
                  // At the foot, centred, as MX's toasts ("Night Mode",
                  // "Background playback enabled."): Android's, 24 dp up
                  // (reference lab 45886561831), over the bottom row.
                  return Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: EdgeInsets.only(
                          bottom: 24 + MediaQuery.paddingOf(context).bottom,
                          left: 24,
                          right: 24),
                      child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
                      decoration: BoxDecoration(
                        color: const Color(0x9E000000), // black ~62%
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        msg,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    ),
                  );
                },
              ),
            ),
          ),

          // === LAYER 8: Lock overlay ===
          if (state.isLocked) LockOverlay(onUnlock: controller.toggleLock),

          // === LAYER 8b: Kids Lock overlay (v0.49) — sits above the
          // gesture layer and controls so it swallows every touch. ===
          if (state.isKidsLocked)
            KidsLockOverlay(
              onUnlock: () {
                controller.toggleKidsLock();
                _toast.show(AppStrings.of(context).kidsLockOffMsg, kind: PlayerToastKind.success, icon: Icons.lock_open_rounded);
              },
            ),

          // === LAYER 9: Gesture indicator ===
          if (state.doubleTapRipple != null)
            Positioned.fill(
              child: DoubleTapRippleView(ripple: state.doubleTapRipple!),
            ),
          if (state.activeIndicator != null)
            _buildIndicator(state.activeIndicator!),
          // Out of the semantics tree: the button already carries the same
          // name, and two of them would leave a screen reader (and the lab's
          // Maestro) guessing which one is the button.
          if (state.screenModeToast != null && state.activeIndicator == null)
            ExcludeSemantics(
              child: GestureValueText(
                value: state.screenModeToast!.labelIn(AppStrings.of(context)),
                caption: state.screenModeToast == AspectRatioMode.custom
                    ? AppStrings.of(context).zmCustomHint
                    : null,
                valueSize: 26,
              ),
            ),

          // === LAYER 10: Side panels ===
          if (state.openPanel == SidePanel.customise)
            Positioned.fill(
              child: CustomiseTopBarCard(
                initial: _topBarItems(),
                // 2.6 dp under the top bar, as MX's (run 45886561831).
                top: _controlsInsets(context).top +
                    (MediaQuery.orientationOf(context) == Orientation.landscape
                        ? 48
                        : 56) +
                    2.6,
                onApply: (items) {
                  // ignore: discarded_futures
                  ref.read(extraSettingsProvider.notifier).setStr(
                      StringSetting.playerTopBar, TopBarItem.write(items));
                  controller.closePanel();
                },
                onCancel: controller.closePanel,
              ),
            ),
          if (state.openPanel == SidePanel.speed)
            Positioned.fill(
              child: SpeedCard(
                speed: state.playbackSpeed,
                onSpeed: controller.setSpeed,
                onEdit: () {
                  controller.closePanel();
                  _showCustomSpeed(context);
                },
                onDismiss: controller.closePanel,
              ),
            ),
          if (state.openPanel == SidePanel.more)
            MoreMenuPanel(
              items: _buildMoreMenuItems(context),
              moreSections: _buildMorePage(context),
              videoDisplayEnabled: _videoDisplayEnabled,
              visibleShortcuts: state.visibleShortcuts,
              onVideoDisplayToggle: (v) =>
                  setState(() => _videoDisplayEnabled = v),
              onShortcutsToggle: (v) {
                if (v) {
                  controller
                      .updateVisibleShortcuts(ShortcutItem.available().toSet());
                } else {
                  controller.updateVisibleShortcuts({});
                }
              },
              onShortcutToggle: (item) {
                final next =
                    Set<ShortcutItem>.from(state.visibleShortcuts);
                if (next.contains(item)) {
                  next.remove(item);
                } else {
                  next.add(item);
                }
                controller.updateVisibleShortcuts(next);
              },
              onDismiss: controller.closePanel,
            ),

          if (state.openPanel == SidePanel.subtitle)
            SubtitlePanel(
              tracks: state.subtitleTracks,
              current: state.currentSubtitleTrack ?? _engineSubTrack,
              onSelectTrack: (track) async {
                controller.closePanel();
                await controller.selectSubtitleTrack(track);
                // In the player's own message place: the choice made,
                // or that subtitles are now off.
                if (!context.mounted) return;
                _toast.show(
                  track == null
                      ? AppStrings.of(context).subtitleOff
                      : AppStrings.of(context).plSubtitle(track.displayName),
                  kind: PlayerToastKind.success,
                  icon: Icons.subtitles_outlined,
                );
              },
              onOpen: () {
                controller.closePanel();
                _pickExternalSubtitle(context);
              },
              onDelay: () {
                controller.closePanel();
                _showSubtitleDelay(context);
              },
              onTextStyle: () {
                controller.closePanel();
                Navigator.of(context).push(
                  MaterialPageRoute(
                      builder: (_) => const SubtitleTextScreen()),
                );
              },
              onLayout: () {
                controller.closePanel();
                Navigator.of(context).push(
                  MaterialPageRoute(
                      builder: (_) => const SubtitleLayoutScreen()),
                );
              },
              onOnlineSubtitles: () {
                controller.closePanel();
                // P5 (28 Nov 2026): found and loaded in the app, through
                // the subtitles-online function (it holds OpenSubtitles'
                // key). Until then a search address was shared to a
                // browser. Loaded into libmpv: a catalogue film plays on
                // ExoPlayer, whose own subtitles come with the film.
                final svc = ref.read(videoPlayerServiceProvider);
                if (svc is MediaKitPlayerService && svc.playingLadder) {
                  _toast.show(AppStrings.of(context).osOwnVideos,
                      icon: Icons.subtitles_outlined);
                  return;
                }
                unawaited(OnlineSubtitlesSheet.show(
                  context,
                  client: OnlineSubtitles(ref.read(apiClientProvider)),
                  filmName: _title,
                  file: _localFile(_videoUri),
                  onLoad: controller.loadExternalSubtitle,
                ));
              },
              onDismiss: controller.closePanel,
            ),

          // === LAYER 11: Decoder dialog ===
          if (state.decoderDialogOpen)
            DecoderDialog(
              current: state.decoder,
              // Phase 45 (audit): toast the new decoder so the user
              // sees confirmation. Switching decoder is non-instant
              // (libmpv re-opens the file) so the visible confirmation
              // helps the user understand why the screen briefly went
              // black.
              onSelect: (type) {
                controller.selectDecoder(type);
                final label = type == DecoderType.defaultMode
                    ? AppStrings.of(context).plDecoder(AppStrings.of(context).plDecoderDefault)
                    : type == DecoderType.hwPlus
                        ? AppStrings.of(context).plDecoder('HW+')
                        : type == DecoderType.hw
                            ? AppStrings.of(context).plDecoder('HW')
                            : AppStrings.of(context).plDecoder('SW');
                _toast.show(label,
                    kind: PlayerToastKind.success, icon: Icons.memory);
              },
              onDismiss: controller.closeDecoderDialog,
            ),

          // === LAYER 12: Sleep timer dialog ===
          if (state.sleepTimerDialogOpen)
            SleepTimerDialog(
              currentRemaining: state.sleepTimer.remaining,
              onSelect: (opt, playToEnd) =>
                  controller.selectSleepTimer(opt, playToEnd: playToEnd),
              onDismiss: controller.closeSleepTimerDialog,
            ),

          // === LAYER 13: Resume banner / dialog ===
          // Phase 45 (audit): 'ask' mode shows a centered modal; 'resume'
          // mode shows a transient bottom toast (legacy behaviour).
          if (state.resumeDialogOpen && state.pendingResumePosition != null)
            ResumeDialog(
              savedPosition: state.pendingResumePosition!,
              isAskMode: state.resumeIsAskMode,
              onResume: ({required bool useByDefault}) {
                controller.resumeFromSaved();
                if (useByDefault) {
                  // Phase 45 (audit): "Use by default" → persist the
                  // resume_last setting so this becomes the new behaviour.
                  ref
                      .read(extraSettingsProvider.notifier)
                      .setStr(StringSetting.resumeLast, 'resume');
                }
              },
              onStartOver: ({required bool useByDefault}) {
                controller.startOverFromBeginning();
                if (useByDefault) {
                  ref
                      .read(extraSettingsProvider.notifier)
                      .setStr(StringSetting.resumeLast, 'startover');
                }
              },
            ),

          // === LAYER 12b: Debug stats (Settings → Player → Debug) ===
          // Three switches that had descriptions and no overlay to control.
          //
          // A collection-if rather than a Builder. Either works — Builder
          // creates no render object, so a Positioned inside one still finds
          // the Stack as its parent — but the collection-if skips an element
          // entirely when the switches are off, which is the usual case.
          if (ref.watch(playerSettingsProvider)
                  .get(PlayerSetting.devShowBufferInfo) ||
              ref.watch(playerSettingsProvider)
                  .get(PlayerSetting.devShowDecoderInfo) ||
              ref.watch(playerSettingsProvider).get(PlayerSetting.devShowFps))
            PlayerStatsOverlay(
              showBuffer: ref
                  .watch(playerSettingsProvider)
                  .get(PlayerSetting.devShowBufferInfo),
              showDecoder: ref
                  .watch(playerSettingsProvider)
                  .get(PlayerSetting.devShowDecoderInfo),
              showFps: ref
                  .watch(playerSettingsProvider)
                  .get(PlayerSetting.devShowFps),
            ),

          // === LAYER 13a: Zoom indicator (pinch-to-zoom) ===
          if (state.zoomIndicatorValue != null)
            ZoomIndicator(value: state.zoomIndicatorValue!),

          // === LAYER 13aa: AB Repeat badge ===
          // Phase 45 (audit): when AB-repeat is engaged, show a small
          // pill near the bottom-left that displays the loop range.
          // Users sometimes forget they set A-B and wonder why the
          // video is looping — this badge makes the state visible.
          // With MX's A-B bar on screen its buttons carry the times.
          if (state.abPointA != null && !(_abBarOpen && _chromeUp(state)))
            Positioned(
              // Above the seek bar and clear of the cutout. The window's own
              // padding is zero in full screen, so in portrait the badge
              // sat on the seek bar, which stands on the navigation bar's
              // reserved space (_controlsInsets).
              left: _controlsInsets(context).left + 16,
              bottom: _controlsInsets(context).bottom + 110,
              child: IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: AppColors.accentBlue,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    state.abPointB == null
                        ? 'A · ${_fmt(state.abPointA!)}'
                        : 'A → B · ${_fmt(state.abPointA!)} - ${_fmt(state.abPointB!)}',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),

          // === LAYER 13ab: MX's A-B bar, under the shortcut row, right ===
          if (_abBarOpen && _chromeUp(state))
            Positioned(
              right: _controlsInsets(context).right + 12,
              top: _controlsInsets(context).top +
                  (MediaQuery.orientationOf(context) == Orientation.landscape
                      ? 46.8
                      : 54.8) +
                  (visibleShortcutList.isEmpty
                      ? 0
                      : (state.shortcutsExpanded ? 96 : 56)),
              child: ABRepeatBar(
                pointA: state.abPointA,
                pointB: state.abPointB,
                format: _fmt,
                onA: () {
                  controller.showControls();
                  controller.setABPointA();
                },
                onB: () {
                  controller.showControls();
                  if (controller.setABPointB()) {
                    _showOverlay(AppStrings.of(context).plAbOn);
                  }
                },
                onClose: () {
                  controller.clearABRepeat();
                  setState(() => _abBarOpen = false);
                },
              ),
            ),

          // === LAYER 13b: Speed slider (long-press) ===
          if (state.speedSliderVisible)
            Positioned(
              top: _controlsInsets(context).top + 30,
              left: 0,
              right: 0,
              child: SpeedSlider(
                currentSpeed: state.playbackSpeed,
                onSpeedChanged: (speed) {
                  controller.setSpeed(speed);
                },
              ),
            ),

          // === LAYER 14: Error banner (Phase 13: with retry) ===
          // Phase 41: if "Suppress error message" is on (Settings → Player),
          // hide the banner entirely so the user isn't blocked. We still
          // keep the error in state so Decoder dialog / logs can see it.
          if (state.errorMessage != null &&
              !ref
                  .watch(playerSettingsProvider)
                  .get(PlayerSetting.suppressError))
            PlayerErrorCard(
              modal: _errorBlocks(state),
              top: _toastTop(state, visibleShortcutList.length) -
                  _controlsInsets(context).top,
              // Not "Playback failed" over a film that is still playing.
              title: _errorBlocks(state)
                  ? AppStrings.of(context).playbackFailed
                  : AppStrings.of(context).plPlaybackProblem,
              message: state.errorMessage == kPlayerEngineStuck
                  ? AppStrings.of(context).playerEngineStuck
                  : state.errorMessage == kPlayerDamagedStretch
                      ? AppStrings.of(context).playerDamagedStretch
                      : scrubPlaybackError(state.errorMessage!),
              retryLabel: AppStrings.of(context).retry,
              backLabel: AppStrings.of(context).goBack,
              onRetry: () {
                controller.dismissError();
                // ignore: discarded_futures
                _retryPlayback(controller);
              },
              onBack: () {
                _lockPortraitOnExit();
                _stopAudioIfLeaving();
                Navigator.of(context).pop();
              },
              onDismiss: controller.dismissError,
            ),

          // === LAYER 14b: Up next — what plays after this one ===
          if (_upNext != null)
            Positioned(
              right: 16 + MediaQuery.paddingOf(context).right,
              bottom: 96 + MediaQuery.paddingOf(context).bottom,
              child: UpNextCard(
                title: _upNext!.title,
                // Settings → Player → "Play next automatically": off means
                // the card waits for a tap.
                autoplay: ref.read(preferencesProvider).autoPlayNext,
                askFirst: UpNext.askStillWatching,
                onPlay: _playUpNext,
                onClose: () => setState(() => _upNext = null),
              ),
            ),

          // === LAYER 15: Notice — what the player did about a problem ===
          // The same dark pill as every passing message, in the same place;
          // a passing message, while it shows, has the floor.
          if (state.notice != null && state.errorMessage == null)
            Positioned(
              top: _toastTop(state, visibleShortcutList.length),
              left: 16,
              right: 16,
              child: IgnorePointer(
                child: ValueListenableBuilder<PlayerToastData?>(
                  valueListenable: _toast,
                  builder: (context, passing, _) => passing != null
                      ? const SizedBox.shrink()
                      : Center(
                          child: PlayerToastPill(
                            data: PlayerToastData(
                              _noticeText(context, state),
                              kind: PlayerToastKind.info,
                              icon: state.notice == PlayerNotice.switchedToSoftware ||
                                      state.notice == PlayerNotice.hardwareUnavailable
                                  ? Icons.memory
                                  : state.notice == PlayerNotice.engineRestarted
                                      ? Icons.restart_alt
                                      : Icons.downloading,
                            ),
                          ),
                        ),
                ),
              ),
            ),

          // === LAYER 16: Passing messages (PlayerToastController) ===
          if (!state.sleepTimerDialogOpen)
            PlayerToastView(
              controller: _toast,
              top: _toastTop(state, visibleShortcutList.length),
            ),
        ],
      ),
      ),
    );
  }

  String _noticeText(BuildContext context, PlayerState state) {
    final t = AppStrings.of(context);
    final at = state.noticeTime == null ? '' : _fmt(state.noticeTime!);
    switch (state.notice) {
      case PlayerNotice.incompleteFile:
        return t.playerNoticeIncomplete(at);
      case PlayerNotice.seekHeld:
        return t.playerNoticeSeekHeld(at);
      case PlayerNotice.switchedToSoftware:
        return t.playerNoticeSoftware;
      case PlayerNotice.hardwareUnavailable:
        return t.playerNoticeHwUnavailable;
      case PlayerNotice.engineRestarted:
        return t.playerNoticeEngineRestarted;
      case null:
        return '';
    }
  }

  Widget _buildIndicator(GestureIndicator indicator) {
    switch (indicator.type) {
      case IndicatorType.brightness:
        return BrightnessIndicator(value: indicator.value!);
      case IndicatorType.volume:
        return VolumeIndicator(value: indicator.value!);
      case IndicatorType.seek:
        final svc = ref.read(videoPlayerServiceProvider);
        return SeekIndicator(
          delta: indicator.delta!,
          targetPosition: indicator.target!,
          preview: svc is MediaKitPlayerService && svc.seekPictures
              ? _LadderSwipePreview(service: svc, at: indicator.target!)
              : null,
        );
      case IndicatorType.speed:
        final v = indicator.value!;
        return GestureValueText(
          value: '${formatSpeed(v)}x',
          caption: AppStrings.of(context).scSpeed,
        );
      case IndicatorType.subtitleSize:
        return GestureValueText(
          value: '${(indicator.value! * 100).round()}%',
          caption: AppStrings.of(context).gtSubtitle,
        );
      case IndicatorType.subtitlePosition:
        return GestureValueText(
          value: '${indicator.value!.round()}%',
          caption: AppStrings.of(context).gtSubtitle,
        );
    }
  }

  /// Where the subtitle on screen is, for the subtitle gestures; null when
  /// none is showing (docs/player_gestures.md).
  Rect? _subtitleBand(Size size) {
    final svc = ref.read(videoPlayerServiceProvider);
    if (svc is! MediaKitPlayerService) return null;
    final lines = svc.subtitleLines;
    final main = lines.isNotEmpty ? lines[0].trim() : '';
    if (main.isEmpty) return null;
    final state = ref.read(playerControllerProvider);
    final controller = ref.read(playerControllerProvider.notifier);
    final video = controller.displayVideoSize;
    final scale = controller.effectiveVideoScale;
    final picture = pictureRect(
      size,
      pictureSize(
          mode: state.aspectRatioMode, view: size, video: video, scale: scale),
      state.videoOffset,
    );
    return subtitleGeometry(
      view: size,
      picture: picture,
      look: svc.subtitleLook.value,
      padding: _subtitlePadding(state),
    ).touchBand('\n'.allMatches(main).length + 1);
  }

  /// Where the subtitle may go: inside the system bars, and above the seek
  /// bar and buttons while they are up — as YouTube lifts its captions
  /// over its controls. Sideways the picture reaches the bottom edge, so the
  /// text sat on the play button (lab, run 37281576125).
  EdgeInsets _subtitlePadding(PlayerState state) {
    final pad = MediaQuery.paddingOf(context);
    final size = MediaQuery.sizeOf(context);
    // Under an open menu the controls step aside (_chromeUp), so the
    // subtitle does not keep their lift: sideways it sat across the
    // panel's rows (the reference lab, run 45035203039).
    final menuUp =
        state.openPanel != SidePanel.none || PlayerUi.openSheets.value > 0;
    final controlsUp = state.controlsVisible &&
        !state.isLocked &&
        !state.sleepTimerDialogOpen &&
        !menuUp;
    var bottom = controlsUp
        ? math.max(pad.bottom, _controlsInsets(context).bottom + 108)
        : pad.bottom;
    // A PANEL OR SHEET UP, UPRIGHT: the subtitle goes over it, as MX lifts
    // its own over an open panel (reference lab, 22 Nov 2026), so the
    // film's words stay readable while a menu is open. Sideways it stays
    // where it is (so does MX's).
    if (state.openPanel == SidePanel.speed) {
      // MX's speed card at the foot (SpeedCard: 17 dp up, ~130 tall): the
      // subtitle just above it, both ways; it lay across the card's
      // numbers (reference lab, run 45870615457).
      bottom = math.max(pad.bottom, pad.bottom + 17 + 140);
    } else if (size.height > size.width && menuUp) {
      bottom = math.max(bottom, PlayerUi.panelExtent(size) + 8);
    }
    return EdgeInsets.only(top: pad.top, bottom: bottom);
  }
}

class _TopBar extends StatelessWidget {
  /// Where the controls may go (see `_controlsInsets`).
  final EdgeInsets insets;
  final String title;
  final String decoderLabel;
  final Duration? sleepTimerRemaining;
  final VoidCallback onBack;
  final VoidCallback onAudio;
  final VoidCallback onSubtitle;
  /// Null when the decoder cannot be chosen: a film on the ladder plays on
  /// ExoPlayer, which picks its own hardware decoder, and the choice only
  /// ever reached libmpv — a button that did nothing.
  final VoidCallback? onDecoder;
  final VoidCallback onMore;

  /// Which of its optional icons it carries (MX's Customise Items), and
  /// the playing queue's, which is on it only when chosen.
  final Set<TopBarItem> items;
  final VoidCallback? onQueue;

  /// Customise Items is open: each optional icon in MX's dashed box.
  final bool editing;

  /// The Quality menu. Drawn only while [StreamRenewal.quality] has a menu
  /// for what is playing — a catalogue film with streaming copies.
  final VoidCallback? onQuality;

  /// What is playing, so a menu left over from another film is not shown.
  final String? activeUri;
  final String Function(Duration) fmtTimer;
  /// Phase 44: MX Player V3 parity — small dot on the audio/subtitle
  /// icons when the file actually has multiple of that kind of track, so
  /// the user knows there's something to switch to.
  final bool hasMultipleAudioTracks;
  final bool hasMultipleSubtitleTracks;

  /// Settings → Player → Style → "Show title" and "Show system clock".
  /// Both had a label, a description and a saved value that nothing read.
  final bool showTitle;
  final bool showClock;

  /// Settings → Player → Style → "Show source URL": display the path or URL
  /// under the title for network playback. Useful when several streams look
  /// alike, and another switch that had a description and no reader.
  final String? sourceLabel;

  const _TopBar({
    required this.insets,
    required this.title,
    required this.decoderLabel,
    required this.sleepTimerRemaining,
    required this.onBack,
    required this.onAudio,
    required this.onSubtitle,
    required this.onDecoder,
    required this.onMore,
    this.items = TopBarItem.defaults,
    this.onQueue,
    this.editing = false,
    this.onQuality,
    this.activeUri,
    required this.fmtTimer,
    this.hasMultipleAudioTracks = false,
    this.hasMultipleSubtitleTracks = false,
    this.showTitle = true,
    this.showClock = false,
    this.sourceLabel,
  });

  // Under Customise Items' card a D-pad must not reach these (the card
  // blocks touches, not focus; the 1.64.89 review).
  @override
  Widget build(BuildContext context) =>
      ExcludeFocus(excluding: editing, child: _build(context));

  // The Quality pill's presence changes what fits: the bar is laid out
  // again whenever the menu does.
  Widget _build(BuildContext context) => onQuality == null
      ? _bar(context, null)
      : ValueListenableBuilder<QualityMenu?>(
          valueListenable: StreamRenewal.quality,
          builder: (context, menu, _) => _bar(context, menu),
        );

  Widget _bar(BuildContext context, QualityMenu? menu) {
    // A portrait bar under 400 dp (most phones held upright, the owner's
    // 384 dp one too) has room for a readable title or the clock, not
    // both, now that audio and subtitles are on it: the title wins.
    final size = MediaQuery.sizeOf(context);
    final upright = size.width < size.height;
    final narrow = upright && size.width < 400;
    // MX 3.4.3's bar (reference lab 45885319037 on the owner's phone, and
    // 45828625924 on a 10" tablet): sideways 48 dp high, ← 56 wide, the
    // title 4 dp after it, ♪ CC HW and ⋮ 48 each; upright 56 high, the
    // title 16 dp after ←, ⋮ 56 wide. Upright MX keeps only HW there, ♪
    // and CC in ⋮; Innocent keeps them on the bar too, one tap (the lab's
    // decision table: Innocent's better, keep), and in ⋮ as MX's.
    // What the bar must hold beside its optional icons: ←, ⋮, the Quality
    // pill on a catalogue stream, the clock, the sleep badge. The 1.64.89
    // review: on 360 and 412 dp phones held upright the pill was not
    // counted, and ⋮ ran off the bar.
    final s = AppStrings.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    final pill = menu != null &&
        menu.options.isNotEmpty &&
        (activeUri == null || menu.uri == activeUri);
    double textWidth(String t, TextStyle st) {
      final tp = TextPainter(
        text: TextSpan(text: t, style: st),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      final w = tp.width;
      tp.dispose();
      return w;
    }
    final pillLabel = !pill
        ? ''
        : menu.options
                .where((o) => o.id == menu.selected)
                .map((o) => o.label)
                .firstOrNull ??
            s.plAuto;
    const pillStyle = TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600);
    var pillWidth =
        !pill ? 0.0 : textWidth('$pillLabel · 1080p', pillStyle) + 18 + 8 + 12;
    var pillShort = false;
    var clockWidth = showClock && !narrow
        ? textWidth('00:00',
                const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)) +
            12
        : 0.0;
    final sleepWidth = sleepTimerRemaining != null
        ? textWidth(fmtTimer(sleepTimerRemaining!),
                const TextStyle(fontSize: 12)) +
            38
        : 0.0;
    final width = size.width - insets.left - insets.right;
    // ♪ and CC stay on the bar whatever its width (the owner, 27 Nov:
    // "CC as Innocent's"); the decoder and the queue only while the title
    // keeps 64 dp. On a narrow bar MX's margins give way first: the gap
    // after ← and ⋮'s extra 8.
    final core = [TopBarItem.audio, TopBarItem.subtitle]
        .where(items.contains)
        .toList();
    var backWidth = 56.0;
    var gap = upright ? 16.0 : 4.0;
    var moreWidth = upright ? 56.0 : 48.0;
    double fixed() =>
        backWidth +
        gap +
        moreWidth +
        pillWidth +
        clockWidth +
        sleepWidth +
        48.0 * core.length;
    if (width - fixed() < 64) {
      gap = 0;
      moreWidth = 48;
    }
    // Then the clock (the phone's own shows the time), then ←'s extra 8.
    if (width - fixed() < 64) clockWidth = 0;
    if (width - fixed() < 0) backWidth = 48;
    // Last, the pill keeps its choice and drops Auto's live rung (a 320 dp
    // phone held upright at a large font).
    if (pill && width - fixed() < 0) {
      pillShort = true;
      pillWidth = textWidth(pillLabel, pillStyle) + 18 + 8 + 12;
    }
    final extraRoom = width - fixed() - 64;
    final extras = [TopBarItem.decoder, TopBarItem.queue]
        .where((i) =>
            items.contains(i) &&
            (i != TopBarItem.decoder || onDecoder != null) &&
            (i != TopBarItem.queue || onQueue != null))
        .take((extraRoom / 48).floor().clamp(0, 2))
        .toList();
    final shown = {...core, ...extras};
    // Its ground: black, at least 50 % under the words, thinning out below
    // (BarShade: over a white film the title read 2.2:1 on the old
    // gradient).
    return BarShade(
      fromTop: true,
      child: Container(
      // Landscape keeps the back arrow and the menu clear of the status bar,
      // the side nav bar and the camera cutout, as MX does.
      padding: EdgeInsets.only(
        top: insets.top,
        left: insets.left,
        right: insets.right,
      ),
      child: SizedBox(
        height: upright ? 56 : 48,
        child: Row(
          children: [
            IconButton(
              tooltip: MaterialLocalizations.of(context).backButtonTooltip,
              icon: const Icon(Icons.arrow_back, color: Colors.white),
              constraints: BoxConstraints(minWidth: backWidth, minHeight: 48),
              onPressed: onBack,
            ),
            SizedBox(width: gap),
            Expanded(
              // Each text in the controls is its own TalkBack node: loose,
              // they all joined one full-screen node with the subtitle
              // (lab run 37308309328), read as one sentence wherever the
              // finger landed.
              child: showTitle
                  ? Semantics(
                      container: true,
                      header: true,
                      child: Text(
                // Phase 18: Strip common video file extensions for cleaner display
                // (MX Player parity — Picsart 06-50-457 reference).
                _stripExtension(title),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  height: 1.2,
                ),
                // Phase 17: 2-line wrap (MX Player parity, V1 t=20)
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
                    )
                  // Title hidden: keep the Expanded so the icons on the right
                  // stay where they are instead of sliding across the bar.
                  : const SizedBox.shrink(),
            ),
            // Settings → Style → "Show source URL". Only rendered when there
            // is a source worth showing, so a local file does not get a second
            // line repeating the path already in the title.
            if (sourceLabel != null && sourceLabel!.isNotEmpty)
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Semantics(
                    container: true,
                    child: Text(
                    sourceLabel!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white54,
                      fontSize: 11,
                    ),
                  ),
                  ),
                ),
              ),
            // Settings → Style → "Show system clock".
            if (clockWidth > 0)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Semantics(
                  container: true,
                  child: const _TopBarClock(),
                ),
              ),
            // Sleep timer remaining badge
            if (sleepTimerRemaining != null)
              Semantics(
                container: true,
                child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 4),
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.accentBlue.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.timer_outlined,
                        color: AppColors.accentBlue, size: 14),
                    const SizedBox(width: 4),
                    Text(
                      fmtTimer(sleepTimerRemaining!),
                      style: const TextStyle(
                        color: AppColors.accentBlue,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              ),
            // AUDIO AND SUBTITLES, IN BOTH ORIENTATIONS: the owner's MX
            // (2026-10 screenshots, portrait and landscape) has ← title …
            // ♪ CC HW ⋮. They were landscape-only, on the word that the More
            // menu had them — it never did, so in portrait a film's
            // subtitles and its other audio could not be chosen at all
            // (test/player_controls_test.dart). The dot: more than one track
            // to choose from. PiP is on the bottom row, as in MX.
            if (shown.contains(TopBarItem.queue) && onQueue != null)
              EditSlot(
                editing: editing,
                child: IconButton(
                  icon: const Icon(Icons.queue_music, color: Colors.white),
                  tooltip: AppStrings.of(context)
                      .playingQueue
                      .replaceAll('\n', ' '),
                  onPressed: onQueue,
                ),
              ),
            if (shown.contains(TopBarItem.audio))
              EditSlot(
                editing: editing,
                child: _IconWithDot(
                  icon: Icons.music_note,
                  tooltip: AppStrings.of(context).audioTrack,
                  showDot: hasMultipleAudioTracks,
                  onPressed: onAudio,
                ),
              ),
            if (shown.contains(TopBarItem.subtitle))
              EditSlot(
                editing: editing,
                child: _IconWithDot(
                  icon: Icons.subtitles_outlined,
                  tooltip: AppStrings.of(context).subtitle,
                  showDot: hasMultipleSubtitleTracks,
                  onPressed: onSubtitle,
                ),
              ),
            // QUALITY, where YouTube keeps it: one tap from the picture, in
            // both orientations. Shows what was chosen — "Auto", "720p",
            // "Original" — so the viewer can see the state without opening
            // the menu.
            if (onQuality != null)
              ValueListenableBuilder<QualityMenu?>(
                valueListenable: StreamRenewal.quality,
                builder: (context, menu, _) {
                  if (menu == null ||
                      menu.options.isEmpty ||
                      (activeUri != null && menu.uri != activeUri)) {
                    return const SizedBox.shrink();
                  }
                  final chosen = menu.options
                      .where((o) => o.id == menu.selected)
                      .map((o) => o.label)
                      .firstOrNull;
                  return TextButton.icon(
                    key: const ValueKey('player-quality'),
                    onPressed: onQuality,
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: const Size(40, 40),
                    ),
                    icon: const Icon(Icons.high_quality_outlined, size: 18),
                    // On Auto, what Auto has chosen beside it — "Auto · 480p",
                    // as YouTube's menu says it — live as the rung changes.
                    label: ValueListenableBuilder<int?>(
                      valueListenable: MediaKitPlayerService.rungOnScreen,
                      builder: (context, live, _) {
                        final now = menu.selected == 'auto' && !pillShort
                            ? (live != null ? '${live}p' : menu.playing)
                            : null;
                        return Text.rich(
                          TextSpan(children: [
                            TextSpan(text: chosen ?? AppStrings.of(context).plAuto),
                            if (now != null && now.isNotEmpty)
                              TextSpan(
                                text: ' · $now',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                          ]),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        );
                      },
                    ),
                  );
                },
              ),
            if (onDecoder != null && shown.contains(TopBarItem.decoder))
              EditSlot(
                editing: editing,
                child: TextButton(
                  onPressed: onDecoder,
                  // 48 wide, as MX's HW (it was up to 56).
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    minimumSize: const Size(48, 48),
                    maximumSize: const Size(48, 48),
                  ),
                  // "HW+" is three letters; "Default" in Thai is eleven, and
                  // it took the title's room. Never wider than this: a longer
                  // word is set smaller.
                  // Inside MX's 40.5 dp edit box, as its "HW".
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 38),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        decoderLabel,
                        maxLines: 1,
                        // A button sets its own text style, not merged with
                        // FilmInk's: the halo is named here.
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          shadows: PlayerUi.ink,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            IconButton(
              icon: const Icon(Icons.more_vert, color: Colors.white),
              constraints: BoxConstraints(minWidth: moreWidth, minHeight: 48),
              onPressed: onMore,
              tooltip: AppStrings.of(context).moreOptions,
            ),
          ],
        ),
      ),
      ),
    );
  }
}

/// Phase 18: Strip common video file extensions from displayed title
/// (MX Player parity — they hide .mp4/.mkv/.avi etc.).
String _stripExtension(String title) {
  const exts = [
    '.mp4', '.mkv', '.avi', '.mov', '.wmv', '.flv', '.webm',
    '.m4v', '.3gp', '.ts', '.mpg', '.mpeg', '.f4v',
  ];
  final lower = title.toLowerCase();
  for (final ext in exts) {
    if (lower.endsWith(ext)) {
      return title.substring(0, title.length - ext.length);
    }
  }
  return title;
}

/// v1.63.2: frame-step buttons OFF by default — owner's decision, 31 Aug 2026.
///
/// The feature works (verified on device: the buttons appear while paused and
/// step correctly). It is hidden because two extra icons sitting either side
/// of play/pause crowd the one control everybody reaches for, and stepping
/// frames is a rare need in a phone media player.
///
/// TO BRING IT BACK: change `false` to `true` on the line below. Nothing else.
/// Every layer underneath is untouched and still wired — `onFrameStep` here,
/// `frameStep()` in player_controller_playback.dart, and `frameStep()` in
/// media_kit_player_service.dart. There is no other entry point to remove.
///
/// Deliberately `final`, not `const`: a `const false` lets the analyzer fold
/// the condition and report the button code as dead, which would add noise to
/// the Analyzer tab that analysis_options.yaml works hard to keep readable.
const bool _kShowFrameStepButtons = false;

class _BottomControls extends ConsumerStatefulWidget {
  /// Where the controls may go (see `_controlsInsets`).
  final EdgeInsets insets;

  /// Picture-in-picture — the last button on the row, as in MX.
  final VoidCallback onEnterPip;

  /// MX's Customise Items: the screen mode ("Zoom") and picture-in-picture
  /// ("Popup Window") shown or not, and in dashed boxes while it is open.
  final bool showScreenMode;
  final bool showPip;
  final bool editing;

  /// Play/Pause, which a TV remote lands on when the controls come up.
  final FocusNode? playFocus;
  final Duration position;
  final Duration duration;
  final bool isPlaying;
  final AspectRatioMode aspectRatioMode;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onPlayPause;
  final ValueChanged<int> onSeekRelative;
  final VoidCallback onLock;
  final VoidCallback onCycleAspectRatio;
  /// Phase 45 (audit): MX Player V3 bottom row has a "fullscreen-fill"
  /// toggle (NOT PiP — PiP is in the top bar now). Tapping flips
  /// between fit (letterbox) and crop (fill screen).
  final VoidCallback onToggleFullscreenFill;
  final String Function(Duration) formatDuration;
  // Phase 15: Prev/Next instead of ±10s; long-press next → loop menu
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final VoidCallback onShowLoopMenu;

  /// v1.63: step exactly one frame. `true` = forward.
  ///
  /// The buttons only appear while PAUSED. Stepping a playing video is
  /// meaningless, and two extra icons in the transport row at all times
  /// would crowd the control everyone actually reaches for.
  final ValueChanged<bool> onFrameStep;
  /// Phase 45: video URI for scrub preview thumbnails. When null
  /// (e.g. network streams where we can't generate previews via
  /// MediaMetadataRetriever) the preview is hidden but seek still works.
  final String? videoUri;

  /// Audit fix (A1): called on every user touch of the slider so the
  /// parent can reset its auto-hide-controls timer. Without this, a
  /// long scrub past the 4-second hide threshold would let the
  /// controls disappear mid-drag — frustrating.
  final VoidCallback? onUserActivity;

  /// Settings → Player → Navigation → "Show seek bar" and "Show
  /// previous/next buttons", and Settings → Player → "Preview while seeking" /
  /// "Seek bar preview". All four had descriptions and no reader.
  final bool showSeekBar;
  final bool showPrevNext;
  final bool previewEnabled;
  final bool previewOnNetwork;

  /// Start / end of a seek-bar drag.
  ///
  /// AUDIT FIX — the controller already had a keyframe-seek "snappy scrub"
  /// mode, but it was reachable only from the swipe-to-seek gesture. Dragging
  /// the bar itself — the way most people seek — still asked libmpv for a
  /// frame-exact landing on every throttled step, which is what made long
  /// drags stutter and flash the buffering spinner instead of previewing.
  final VoidCallback? onScrubStart;
  final VoidCallback? onScrubEnd;

  const _BottomControls({
    required this.insets,
    required this.onEnterPip,
    this.showScreenMode = true,
    this.showPip = true,
    this.editing = false,
    this.playFocus,
    required this.position,
    required this.duration,
    required this.isPlaying,
    required this.aspectRatioMode,
    required this.onSeek,
    required this.onPlayPause,
    required this.onSeekRelative,
    required this.onLock,
    required this.onCycleAspectRatio,
    required this.onToggleFullscreenFill,
    required this.formatDuration,
    required this.onPrevious,
    required this.onNext,
    required this.onShowLoopMenu,
    required this.onFrameStep,
    this.videoUri,
    this.onUserActivity,
    this.onScrubStart,
    this.onScrubEnd,
    this.showSeekBar = true,
    this.showPrevNext = true,
    this.previewEnabled = true,
    this.previewOnNetwork = false,
  });

  @override
  ConsumerState<_BottomControls> createState() => _BottomControlsState();
}

/// Whether [uri] is played over a network: http(s) — the stream proxy's
/// loopback address included — rtmp or rtsp.
bool _isStream(String? uri) =>
    uri != null &&
    (uri.startsWith('http') || uri.startsWith('rtmp') || uri.startsWith('rtsp'));

/// The rotate button's next mode (0 follows the phone, 1 pins portrait, 2
/// pins landscape) and the orientation its round began in.
///
/// From following the phone it pins the orientation the screen is not in,
/// so one tap always turns the picture; then the orientation it began in;
/// then back to following the phone — Auto → Landscape → Portrait → Auto
/// from portrait, Auto → Portrait → Landscape → Auto from landscape.
@visibleForTesting
({int mode, Orientation? start}) nextRotationMode(
    int mode, Orientation now, Orientation? start) {
  if (mode == 0) {
    return (
      mode: now == Orientation.portrait ? 2 : 1,
      start: now,
    );
  }
  final pinned = mode == 1 ? Orientation.portrait : Orientation.landscape;
  // Pinned by the default-orientation setting, not by a tap: the round
  // began in the other orientation.
  final from = start ??
      (pinned == Orientation.portrait
          ? Orientation.landscape
          : Orientation.portrait);
  if (pinned == from) return (mode: 0, start: null);
  return (mode: from == Orientation.portrait ? 1 : 2, start: from);
}

/// How the bottom row fits [width]: the gap between the transport buttons,
/// the gap between aspect ratio and picture-in-picture, and whether Play can
/// stay at the centre of the screen.
///
/// Centred, the transport row must clear the widest side group (aspect +
/// PiP) on both sides. Below about 388 dp it did not, and Next shared its
/// touch area with the aspect button — on a 360 dp phone, the commonest
/// screen among this app's viewers, a tap on Next's right edge changed the
/// screen mode, and on 320 dp the two icons touched. Room is taken back
/// first from the side gap, then from the transport gaps; only when even
/// gap-less buttons cannot be centred do they go side by side.
@visibleForTesting
({double spacing, double sideGap, bool centred}) transportLayout({
  required double width,
  required int transportButtons,
  required double spacing,
  double sideGap = 9,
  double button = 48,
}) {
  final gaps = transportButtons - 1;
  double need(double sp, double side) =>
      transportButtons * button + gaps * sp + 2 * (2 * button + side);
  if (need(spacing, sideGap) <= width) {
    return (spacing: spacing, sideGap: sideGap, centred: true);
  }
  if (need(spacing, 0) <= width) {
    return (spacing: spacing, sideGap: 0, centred: true);
  }
  final room = width - need(0, 0);
  if (room >= 0) {
    return (
      spacing: gaps == 0 ? 0 : (room / gaps).clamp(0, spacing).toDouble(),
      sideGap: 0,
      centred: true,
    );
  }
  return (spacing: 0, sideGap: 0, centred: false);
}

class _BottomControlsState extends ConsumerState<_BottomControls> {
  /// Local drag position — overrides widget.position while user is scrubbing.
  /// PDF page 10: real-time scrub preview.
  double? _dragValue;

  /// Phase 15: Throttle real-time seeks during slider drag.
  /// Without throttling we flood media_kit and the spinner shows instead of
  /// smooth scrubbing. 60ms ≈ 16fps which feels MX-Player smooth.
  DateTime _lastSeekAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _seekThrottle = Duration(milliseconds: 60);

  /// Phase 45: scrub-preview state — the small video frame shown above
  /// the seek bar while the user drags. We throttle loads to 5-second
  /// granularity (matches ThumbnailCache.getAtTime's bucket size) so
  /// dragging back and forth doesn't spam the native side.
  Uint8List? _previewBytes;
  int _previewLoadedBucket = -1;
  int _previewRequestSeq = 0;
  DateTime _lastPreviewLoadAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _previewThrottle = Duration(milliseconds: 150);

  void _loadPreview(int seconds) {
    final uri = widget.videoUri;
    if (uri == null) return;
    // "Preview while seeking" is the master switch; "Seek bar preview" is the
    // per-surface one. Neither was read, so the bubble appeared for everyone
    // regardless of what Settings said.
    if (!widget.previewEnabled) return;
    // A FILM ON THE LADDER ENGINE has its own pictures: the smallest rung's
    // keyframe for that moment, about 75 KB the first time and nothing after
    // (MediaKitPlayerService.ladderPreview) — light enough to be on without
    // the network switch below, as YouTube's are. So has a film played as
    // one file with a pack made in advance (one rung, or its Original): a
    // picture is ~5 KB of the pack, the header ~16 KB once a film (21 Nov
    // 2026, the owner's choice) — on without the switch too; with the data
    // saver on, only the picture under the finger.
    final svc = ref.read(videoPlayerServiceProvider);
    if (svc is MediaKitPlayerService && svc.seekPictures) {
      _loadLadderPreview(svc, seconds);
      return;
    }
    // Network streams get their own switch, because pulling frames out of a
    // remote file costs bandwidth that the person watching over mobile data is
    // paying for. Off by default for that reason.
    if (uri.startsWith('http') ||
        uri.startsWith('rtmp') ||
        uri.startsWith('rtsp')) {
      if (!widget.previewOnNetwork) return;
    }
    final bucket = (seconds ~/ 5) * 5;
    if (bucket == _previewLoadedBucket) return;
    final now = DateTime.now();
    if (now.difference(_lastPreviewLoadAt) < _previewThrottle) return;
    _lastPreviewLoadAt = now;
    final seq = ++_previewRequestSeq;
    final path = uri.startsWith('file://')
        ? Uri.parse(uri).toFilePath()
        : uri;
    ThumbnailCache.instance.getAtTime(path, bucket).then((bytes) {
      // Ignore stale results — user may have moved on.
      if (!mounted || seq != _previewRequestSeq) return;
      setState(() {
        _previewBytes = bytes;
        _previewLoadedBucket = bucket;
      });
    }, onError: (e) {
      // Code-quality audit: was a silent .then() without onError.
      // Thumbnail extraction can fail (file deleted, codec error,
      // corrupt frame) — log so we can diagnose missing preview
      // bubbles in debug builds.
      if (kDebugMode) debugPrint('Preview thumbnail fetch failed for $path @ ${bucket}ms: $e');
    });
  }

  /// [_loadPreview] for the ladder engine ([LadderPreviewLoader]).
  LadderPreviewLoader? _ladderPreviews;

  @override
  void dispose() {
    // Taken out of the tree mid-drag (the controls hid, a menu or a route
    // came over them): the Slider's onChangeEnd never comes, so the scrub
    // session it opened is closed here — left open, ExoPlayer stays in
    // scrubbing mode and the film does not move (14 Nov 2026). No jump: the
    // finger never let go on a place.
    if (_dragValue != null) widget.onScrubEnd?.call();
    _ladderPreviews?.dispose();
    super.dispose();
  }

  void _loadLadderPreview(MediaKitPlayerService svc, int seconds) {
    final loader =
        _ladderPreviews ??= LadderPreviewLoader(svc.ladderPreview, nearest: svc.nearestPreview);
    loader.request(seconds, (bytes) {
      if (!mounted || _dragValue == null) return;
      setState(() => _previewBytes = bytes);
    });
  }

  void _onChanged(double v) {
    setState(() => _dragValue = v);
    // Audit fix (A1): keep the controls visible while the user is
    // actively scrubbing. Without this every drag past the 4-second
    // auto-hide threshold lost the seek handle mid-drag.
    widget.onUserActivity?.call();
    if (widget.duration.inMilliseconds <= 0) return;
    // Phase 45: kick off a scrub preview load at the drag position.
    final seconds = (widget.duration.inSeconds * v).round();
    _loadPreview(seconds);
    // A STREAM IS SCRUBBED BY ITS LABEL, AND SEEKED ONCE ON RELEASE, as
    // YouTube and Netflix do. Every live step here is a jump the player must
    // fetch over the network: sixteen a second on a drag, each opening a new
    // read through the proxy and abandoning the last, so on a slow line the
    // drag itself was what stalled the film. A local file keeps the live
    // picture (MX Player's feel): its bytes are on the phone.
    if (_isStream(widget.videoUri)) return;
    final now = DateTime.now();
    if (now.difference(_lastSeekAt) < _seekThrottle) return;
    _lastSeekAt = now;
    final to = Duration(
      milliseconds: (widget.duration.inMilliseconds * v).round(),
    );
    widget.onSeek(to);
  }

  void _onChangeEnd(double v) {
    final to = Duration(
      milliseconds: (widget.duration.inMilliseconds * v).round(),
    );
    // Close the scrub session BEFORE the final seek so that last landing is
    // the frame-exact one the user released on (and gets its fade-in, if the
    // setting is on) while every throttled step during the drag stayed on the
    // fast keyframe path.
    widget.onScrubEnd?.call();
    widget.onSeek(to);
    setState(() {
      _dragValue = null;
      // Phase 45: clear preview when scrub ends.
      _previewBytes = null;
      _previewLoadedBucket = -1;
    });
  }

  // Under Customise Items' card a D-pad must not reach these (the card
  // blocks touches, not focus; the 1.64.89 review).
  @override
  Widget build(BuildContext context) =>
      ExcludeFocus(excluding: widget.editing, child: _build(context));

  Widget _build(BuildContext context) {
    final hasDuration = widget.duration.inMilliseconds > 0;
    final isLandscape = MediaQuery.orientationOf(context) == Orientation.landscape;
    // Between Prev, Play and Next, as MX's on the owner's phone (the
    // reference lab, tool/ref/controls.py on run 45805693393): their
    // centres 96 dp apart sideways, 53.3 upright (48 dp buttons). They
    // were 104 and 56, measured off screenshots read at the wrong density.
    final transportSpacing = isLandscape ? 48.0 : 5.3;
    // Smooth scoped position: the controller only writes position into
    // its state once per second (to keep whole-screen rebuilds low), so
    // for a fluid seek bar we read the engine's position stream directly
    // here. Falls back to the passed-in position before the first emit.
    final livePosition =
        ref.watch(videoPositionProvider).value ?? widget.position;
    final actualProgress = hasDuration
        ? livePosition.inMilliseconds / widget.duration.inMilliseconds
        : 0.0;
    // Use drag value while scrubbing, actual position otherwise
    final progress = _dragValue ?? actualProgress;
    // HOW FAR THE STREAM HAS ARRIVED, as the lighter stretch past the thumb
    // (YouTube's grey bar): a jump inside it is instant, one past it waits
    // for the network, and a viewer can see which before they let go. Only
    // for a stream — a file on the phone is all there.
    double? bufferedProgress;
    if (hasDuration && _isStream(widget.videoUri)) {
      final ahead = ref.watch(videoBufferedProvider).value;
      if (ahead != null && ahead > Duration.zero) {
        bufferedProgress = (ahead.inMilliseconds / widget.duration.inMilliseconds)
            .clamp(actualProgress.clamp(0.0, 1.0), 1.0);
      }
    }
    final displayPosition = _dragValue != null && hasDuration
        ? Duration(
            milliseconds:
                (widget.duration.inMilliseconds * _dragValue!).round())
        : livePosition;

    final landscape =
        MediaQuery.of(context).orientation == Orientation.landscape;
    // THE TIME LABELS ARE AS WIDE AS THEIR LONGEST TEXT AT THE PHONE'S FONT
    // SIZE. A fixed 56 dp held "-1:16:48" at the default size only: with
    // Settings → Font size at its largest (1.3) the remaining time broke over
    // two lines ("-1:16:4" / "8") and pushed the row up
    // (test/player_layout_test.dart). Never narrower than MX's 56.
    const timeStyle = TextStyle(
      color: Colors.white,
      fontSize: 13,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    final widest = '-${widget.formatDuration(widget.duration)}'
        .replaceAll(RegExp(r'\d'), '0');
    final timePainter = TextPainter(
      text: TextSpan(
          text: widest,
          style: DefaultTextStyle.of(context).style.merge(timeStyle)),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    // MX's labels are 42.7 dp ("00:03"); longer times take their width.
    final timeWidth = math.max(42.7, timePainter.width.ceilToDouble() + 2);
    timePainter.dispose();
    // Its ground: BarShade from the bottom (the elapsed time read 1.5:1 over
    // a white film on the old gradient).
    return BarShade(
      fromTop: false,
      child: Container(
      // MX GEOMETRY, measured on the reference lab's emulator at the
      // owner's phone's size (1080x2316 at 2.8125; tool/ref/controls.py,
      // run 45805693393; the owner, 26 Nov 2026: "take MX's controls
      // geometry"): the buttons' centre 23 dp above the edge of the space
      // the controls may use, the seek bar's 71 (upright above the
      // navigation bar; sideways above the screen's edge, the navigation
      // bar at the side). Earlier figures, read off screenshots as 2.625,
      // were ~7 % large.
      padding: EdgeInsets.only(
        // MX: the buttons' centre 23 dp above the screen's edge (upright,
        // above the navigation buttons), the seek bar's 71.
        bottom: widget.insets.bottom + 3,
        left: widget.insets.left,
        right: widget.insets.right,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Phase 45: scrub-preview frame, MX Player parity. Shows a
          // small video thumbnail of the position the user is currently
          // dragging to, anchored above the seek bar. Hidden when not
          // scrubbing or when preview bytes haven't arrived yet
          // (network streams, first 150ms of drag, etc.).
          if (_dragValue != null && _previewBytes != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Align(
                alignment: Alignment(
                  // Map slider position (0..1) → alignment (-1..1).
                  (_dragValue!.clamp(0.0, 1.0) * 2) - 1,
                  0,
                ),
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.black,
                    border: Border.all(color: Colors.white24, width: 1),
                    borderRadius: BorderRadius.circular(4),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black54,
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: Image.memory(
                      _previewBytes!,
                      width: 144,
                      height: 81,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      // Phase 45: errors should NEVER throw out of the
                      // build. Bytes can be malformed if libmpv hasn't
                      // finished probing the file. Silently hide on err.
                      errorBuilder: (_, __, ___) => const SizedBox(
                        width: 144,
                        height: 81,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // Settings → Player → Navigation → "Show seek bar". Hiding it takes
          // the elapsed and remaining labels with it: they are the seek bar's
          // readout, and leaving two bare timestamps floating above the
          // transport row is not what "hide the seek bar" means.
          // MX (portrait, measured): each time label starts 18.7 dp in from
          // the screen edge and the bar's ends sit 79.6 dp in — the labels
          // used to hug the edges (4 dp) and the bar ran 20 dp longer.
          // 18 + 56 + the thumb's 5.5 dp inset = 79.5.
          // MX (the reference lab, run 45805693393): each time label 65 dp
          // in from the screen's edge sideways (from the navigation
          // buttons on the right), 17 upright; the bar between them.
          if (widget.showSeekBar)
          Padding(
            padding: landscape
                ? EdgeInsets.only(
                    left: math.max(8.0, 65.4 - widget.insets.left),
                    right: 65.1)
                : const EdgeInsets.symmetric(horizontal: 17),
            child: Row(
              children: [
                SizedBox(
                  width: timeWidth,
                  child: Semantics(
                    container: true,
                    child: Text(
                    widget.formatDuration(displayPosition),
                    maxLines: 1,
                    softWrap: false,
                    style: timeStyle,
                  ),
                  ),
                ),
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: AppColors.specPrimary,
                      inactiveTrackColor: AppColors.specSeekRail,
                      secondaryActiveTrackColor: Colors.white38,
                      thumbColor: AppColors.specCheckbox,
                      trackHeight: 2.5,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 5.5,
                      ),
                      // TOUCH BAND. With no overlay at all the slider was
                      // only as tall as its thumb (11 dp), so a finger had
                      // to land exactly on the line — the owner's complaint,
                      // set against MX, which takes a touch anywhere in a
                      // band roughly 44 dp tall over the bar. This overlay
                      // paints nothing; it is only tall. Its width stays
                      // the thumb's, so the track still runs right up to the
                      // time labels.
                      overlayShape: const SeekBandShape(),
                    ),
                    child: Slider(
                      value: progress.clamp(0.0, 1.0),
                      secondaryTrackValue: bufferedProgress,
                      onChangeStart: hasDuration
                          ? (v) {
                              widget.onScrubStart?.call();
                              setState(() => _dragValue = v);
                            }
                          : null,
                      onChanged: hasDuration ? _onChanged : null,
                      onChangeEnd: hasDuration ? _onChangeEnd : null,
                      // Audit fix (Phase B): TalkBack support.
                      // semanticFormatterCallback turns the 0.0..1.0
                      // value into a human position the screen-reader
                      // announces (e.g. "12 minutes 34 seconds of
                      // 1 hour 29 minutes"). Without this, TalkBack
                      // just reads "50 %".
                      semanticFormatterCallback: hasDuration
                          ? (v) {
                              final pos = Duration(
                                  milliseconds:
                                      (widget.duration.inMilliseconds * v)
                                          .round());
                              return AppStrings.of(context).plPositionOf(
                                  widget.formatDuration(pos),
                                  widget.formatDuration(widget.duration));
                            }
                          : null,
                    ),
                  ),
                ),
                SizedBox(
                  width: timeWidth,
                  child: Semantics(
                    container: true,
                    child: Text(
                    // MX Player parity: right side shows negative remaining time
                    // e.g. "-1:29:22" rather than total duration
                    hasDuration
                        ? '-${widget.formatDuration(widget.duration - displayPosition)}'
                        : widget.formatDuration(widget.duration),
                    maxLines: 1,
                    softWrap: false,
                    style: timeStyle,
                    textAlign: TextAlign.right,
                  ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          // MX (portrait, measured): lock centred 28 dp from the left edge,
          // fill-screen 37.7 dp from the right, aspect 56.8 dp left of that.
          // The row is laid out 40 dp tall (MX's geometry above), but its
          // buttons are 48 dp, and Play's 38 dp icon with default padding
          // 54: squeezed into 40 each one was pushed DOWN by half its excess
          // — Prev/Next 4 dp, Play 7 dp, so Play sat 3 dp below its
          // neighbours and the row 4 dp below MX's line (measured on the
          // emulator, run 37216341225). Drawn at full size about the row's
          // centre line instead.
          Container(
            height: 40,
            // MX: picture-in-picture's 53.3 dp ends 8.5 dp from the edge.
            padding: const EdgeInsets.only(left: 4, right: 11),
            child: OverflowBox(
              minHeight: 48,
              maxHeight: 48,
              child: LayoutBuilder(builder: (context, box) {
                final s = AppStrings.of(context);
                final stepping = _kShowFrameStepButtons && !widget.isPlaying;
                // MX centres Play on the screen less the navigation buttons
                // (sideways 387.6 of 775.5 dp), not on this row: Innocent's
                // sat 19 dp right sideways and 5 left upright. The shift is
                // taken from the room the fit has, so no two buttons share
                // a touch (player_controls_test).
                final screenW = MediaQuery.sizeOf(context).width;
                final rowLeft = widget.insets.left + 4;
                final centreShift = (screenW - widget.insets.right) / 2 -
                    (rowLeft + box.maxWidth / 2);
                final fit = transportLayout(
                  width: box.maxWidth - 2 * centreShift.abs(),
                  transportButtons:
                      (widget.showPrevNext ? 3 : 1) + (stepping ? 2 : 0),
                  spacing: transportSpacing,
                  // MX's screen mode and PiP: 53.3 dp apart.
                  sideGap: 5.3,
                );
                // MX's lock: its centre 92.1 dp in sideways (its edge at
                // the time label's), 26.7 upright.
                final lockX = math.max(
                    24.0, (landscape ? 92.1 : 26.7) - rowLeft);
                final transport = <Widget>[
                  if (widget.showPrevNext) ...[
                    IconButton(
                      icon: const Icon(Icons.skip_previous,
                          color: Colors.white),
                      iconSize: 32,
                      onPressed: widget.onPrevious,
                      tooltip: s.plPrevVideo,
                    ),
                    SizedBox(width: fit.spacing),
                  ],
                  // v1.63: frame-step, paused only. See [onFrameStep].
                  // v1.63.2: hidden — see [_kShowFrameStepButtons].
                  if (stepping) ...[
                    IconButton(
                      icon: const Icon(Icons.first_page, color: Colors.white),
                      iconSize: 26,
                      onPressed: () => widget.onFrameStep(false),
                      tooltip: s.plPrevFrame,
                    ),
                    SizedBox(width: fit.spacing),
                  ],
                  // Phase 16: Plain play/pause icons (NO white filled circle).
                  IconButton(
                    focusNode: widget.playFocus,
                    tooltip: widget.isPlaying ? s.plPause : s.play,
                    icon: Icon(
                      widget.isPlaying ? Icons.pause : Icons.play_arrow,
                      color: Colors.white,
                    ),
                    iconSize: 38,
                    // 38 + 2 × 5 = 48, the row's height: centred, not pushed.
                    padding: const EdgeInsets.all(5),
                    onPressed: widget.onPlayPause,
                  ),
                  if (stepping) ...[
                    SizedBox(width: fit.spacing),
                    IconButton(
                      icon: const Icon(Icons.last_page, color: Colors.white),
                      iconSize: 26,
                      onPressed: () => widget.onFrameStep(true),
                      tooltip: s.plNextFrame,
                    ),
                  ],
                  if (widget.showPrevNext) ...[
                    SizedBox(width: fit.spacing),
                    // Next; HELD, the repeat menu. No tooltip: a Tooltip
                    // takes the long press for itself, so holding Next
                    // showed "hold for loop options" and the menu never
                    // opened (test/player_controls_test.dart). The name and
                    // both actions are TalkBack's through this node.
                    Semantics(
                      container: true,
                      button: true,
                      label: s.plNextVideo,
                      onTap: widget.onNext,
                      onLongPress: widget.onShowLoopMenu,
                      excludeSemantics: true,
                      child: GestureDetector(
                        onLongPress: widget.onShowLoopMenu,
                        // Named by the Semantics above (a tooltip would
                        // take the long press).
                        // ignore: nameless_icon_button
                        child: IconButton(
                          icon: const Icon(Icons.skip_next,
                              color: Colors.white),
                          iconSize: 32,
                          onPressed: widget.onNext,
                        ),
                      ),
                    ),
                  ],
                ];
                final lock = IconButton(
                  icon: const Icon(Icons.lock_open, color: Colors.white),
                  onPressed: widget.onLock,
                  tooltip: s.lockControls,
                );
                final screenModes = <Widget>[
                  // Named for TalkBack (and the device lab): a tooltip
                  // alone reaches Android as tooltip text, not as the
                  // button's name, so the button was nameless. Its own
                  // node (container): without it the name and the id
                  // went up into the full-screen node above, and the
                  // lab's taps on "the button" landed mid-screen (run
                  // 37308309328). One node, read "Fit to screen, button".
                  if (widget.showScreenMode)
                    EditSlot(
                      editing: widget.editing,
                      child: Semantics(
                        container: true,
                        // A stable id for automation (Android resource-id).
                        identifier: 'player-screen-mode',
                        label: widget.aspectRatioMode.labelIn(s),
                        button: true,
                        onTap: widget.onCycleAspectRatio,
                        excludeSemantics: true,
                        child: IconButton(
                          icon: const Icon(Icons.crop_landscape_outlined,
                              color: Colors.white),
                          onPressed: widget.onCycleAspectRatio,
                          tooltip: widget.aspectRatioMode.labelIn(s),
                        ),
                      ),
                    ),
                  if (widget.showScreenMode && widget.showPip)
                    SizedBox(width: fit.sideGap),
                  // MX's row ends aspect ratio, picture-in-picture.
                  // The fit/zoom toggle that sat here duplicated the
                  // aspect button (its cycle includes Zoom); pinch zoom
                  // is unchanged.
                  if (widget.showPip)
                    EditSlot(
                      editing: widget.editing,
                      child: IconButton(
                        icon: const Icon(
                          Icons.picture_in_picture_alt_outlined,
                          color: Colors.white,
                        ),
                        tooltip: s.spBgPip,
                        onPressed: widget.onEnterPip,
                      ),
                    ),
                ];
                if (!fit.centred) {
                  // Too narrow for Play at the screen's centre: one row,
                  // side by side, so no two buttons share a touch.
                  return Row(children: [
                    lock,
                    const Spacer(),
                    ...transport,
                    const Spacer(),
                    ...screenModes,
                  ]);
                }
                return Stack(
                  alignment: Alignment.center,
                  children: [
                    // Primary transport — prev / play / next — at MX's centre.
                    Transform.translate(
                      offset: Offset(centreShift, 0),
                      child: Row(
                          mainAxisSize: MainAxisSize.min, children: transport),
                    ),
                    // Lock — at MX's place on the left.
                    Positioned(left: lockX - 24, child: lock),
                    // Aspect ratio + picture-in-picture — far right.
                    Align(
                      alignment: Alignment.centerRight,
                      child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: screenModes),
                    ),
                  ],
                );
              }),
            ),
          ),
        ],
      ),
      ),
    );
  }
}

/// Phase 44: Top-bar icon button with optional accent-blue dot overlay.
/// Used on the Audio and Subtitle icons to signal "this file has multiple
/// tracks you can switch between" — MX Player V3 parity.
class _IconWithDot extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final bool showDot;
  final VoidCallback onPressed;

  const _IconWithDot({
    required this.icon,
    required this.tooltip,
    required this.showDot,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Stack(
      alignment: Alignment.center,
      children: [
        IconButton(
          icon: Icon(icon, color: Colors.white, size: 20),
          onPressed: onPressed,
          tooltip: tooltip,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
        ),
        if (showDot)
          Positioned(
            top: 8,
            right: 8,
            child: Container(
              width: 6,
              height: 6,
              decoration: const BoxDecoration(
                color: AppColors.accentBlue,
                shape: BoxShape.circle,
              ),
            ),
          ),
      ],
    );
  }
}


/// The seek bar's touch band: an overlay that draws nothing and is 44 dp
/// tall, which is what makes the slider itself 44 dp tall — Flutter's slider
/// takes its height from the tallest of its parts. Its width is the thumb's
/// so the track's ends do not move. See the comment where it is used.
class SeekBandShape extends SliderComponentShape {
  const SeekBandShape({this.height = 44, this.width = 11});

  final double height;
  final double width;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) =>
      Size(width, height);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {}
}

/// The picture at [at] above the time while a swipe moves through a film on
/// the ladder engine; nothing until the first one arrives.
class _LadderSwipePreview extends StatefulWidget {
  const _LadderSwipePreview({required this.service, required this.at});

  final MediaKitPlayerService service;
  final Duration at;

  @override
  State<_LadderSwipePreview> createState() => _LadderSwipePreviewState();
}

class _LadderSwipePreviewState extends State<_LadderSwipePreview> {
  late final LadderPreviewLoader _loader =
      LadderPreviewLoader(widget.service.ladderPreview, nearest: widget.service.nearestPreview);
  Uint8List? _bytes;

  void _ask() => _loader.request(widget.at.inSeconds, (b) {
        if (mounted) setState(() => _bytes = b);
      });

  @override
  void initState() {
    super.initState();
    _ask();
  }

  @override
  void didUpdateWidget(_LadderSwipePreview old) {
    super.didUpdateWidget(old);
    if (old.at != widget.at) _ask();
  }

  @override
  void dispose() {
    _loader.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final b = _bytes;
    if (b == null) return const SizedBox.shrink();
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: Colors.white70, width: 1.5),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 8)],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(5),
        child: Image.memory(
          b,
          width: 192,
          height: 108,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => const SizedBox(width: 192, height: 108),
        ),
      ),
    );
  }
}

/// The top bar's clock, 24-hour HH:MM. It wakes once a minute, at the
/// minute, and only while it is on screen (the top bar exists only while
/// the controls are up). It had no timer: it counted on the player
/// rebuilding once a second for the playing position, which the screen no
/// longer does (PlayerState.look, 27 Nov 2026).
class _TopBarClock extends StatefulWidget {
  const _TopBarClock();

  @override
  State<_TopBarClock> createState() => _TopBarClockState();
}

class _TopBarClockState extends State<_TopBarClock> {
  Timer? _timer;

  void _arm() {
    final n = DateTime.now();
    _timer = Timer(
        Duration(seconds: 60 - n.second, milliseconds: -n.millisecond + 50),
        () {
      if (!mounted) return;
      setState(() {});
      _arm();
    });
  }

  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final n = DateTime.now();
    return Text(
      '${n.hour.toString().padLeft(2, '0')}:'
      '${n.minute.toString().padLeft(2, '0')}',
      style: const TextStyle(
        color: Colors.white,
        fontSize: 13,
        fontWeight: FontWeight.w600,
        fontFeatures: [FontFeature.tabularFigures()],
      ),
    );
  }
}
