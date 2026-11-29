import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mkv;

import 'models/audio_track_info.dart';
import 'models/subtitle_track_info.dart';
import 'models/video_track_info.dart';
import '../diagnostics/playback_log.dart';
import '../../../features/player/domain/engine_check.dart';
import '../../../features/video_hub/domain/trickplay_pack.dart';
import 'disk_cache_dir.dart';
import 'error_flood.dart';
import 'exo_engine.dart';
import 'incomplete_file.dart';
import 'mpv_link.dart';
import 'mpv_option_range.dart';
import 'seek_math.dart';
import 'stall_diagnosis.dart';
import 'subtitle_look.dart';
import 'video_player_service.dart';
import 'video_surface_policy.dart';

/// Decouples the video player from the equalizer service. The EQ service
/// registers a callback here that returns the shared audio-session id; the
/// player calls it at startup to bind libmpv's AudioTrack output to that
/// same id, so the native effects actually process the sound. Kept as a
/// tiny static hook to avoid a hard dependency between the two services.
class EqualizerSessionBinder {
  EqualizerSessionBinder._();
  static Future<int> Function()? sessionIdProvider;
}

/// media_kit (libmpv) implementation of [VideoPlayerService].
///
/// Phase 45 — powerful-video-player rewrite. The previous implementation
/// only set a buffer size and a title; everything else used libmpv
/// defaults. That's fine for happy-path local files but falls over on
/// network streams, large MKV files, hardware-decode-capable devices,
/// and detailed subtitle styling. This version exposes the libmpv
/// properties MX Player and similar players rely on, with safe defaults
/// that work on any Android version from 7.0 up.
/// Options handed to libavformat's HTTP layer for every network stream.
///
/// Passed as one string because `stream-lavf-o` is one property: writing it
/// twice replaces rather than merges, which is how an earlier version quietly
/// lost its reconnect settings the moment anything else set the property.
///
///  * `reconnect` / `reconnect_streamed` / `reconnect_delay_max` — resume a
///    transfer the network dropped instead of surfacing it as a playback
///    error. This is what a lift, a tunnel or a cell handover looks like to
///    ffmpeg, and it is the commonest cause of "it failed once and worked on
///    retry".
///  * `reconnect_on_network_error` — the same for a connection that fails
///    while being established, not just one that dies mid-transfer.
///  * `reconnect_max_retries` — bounded, because a URL whose signature has
///    EXPIRED will fail forever and must be allowed to fail so the player's
///    own renewal path can fetch a fresh one. Retrying a 403 is not
///    resilience, it is a loop.
///  * `multiple_requests` — keep the HTTP connection alive between Range
///    requests. Every seek, and every moov-at-the-end open, otherwise pays a
///    fresh TCP handshake plus a fresh TLS negotiation before the first byte.
///    On a link to another continent that is the difference between a
///    quarter-second seek and a two-second one.
///  * `seekable` — state plainly that the source supports Range, so ffmpeg
///    does not have to discover it by trying and failing.
const String _networkStreamOptions = 'reconnect=1,'
    'reconnect_streamed=1,'
    'reconnect_on_network_error=1,'
    'reconnect_delay_max=5,'
    'reconnect_max_retries=3,'
    'multiple_requests=1,'
    'seekable=1';

class MediaKitPlayerService implements VideoPlayerService, SlowEngine {
  // NOT `late final`: dropping `final` makes a second assignment legal, which
  // matters because initialize() can now be re-entered after dispose(). The
  // real protection against double-init is [_initFuture] below.
  late mk.Player _player;
  late mkv.VideoController _videoController;
  bool _initialized = false;

  /// Every libmpv property read and write goes through here, off the UI
  /// thread, with a deadline. See [MpvLink] for why — in one line: a stuck
  /// libmpv core must not take the app's main thread down with it.
  final MpvLink _link = MpvLink();

  /// Which libmpv instance is current. Bumped by [rebuildEngine]; the stream
  /// relays and the video widget follow it.
  int _engineGen = 0;
  final StreamController<int> _engineGenCtl = StreamController<int>.broadcast();

  /// A cheap read every few seconds, so a core that stops answering is
  /// noticed even when nothing else happens to be talking to it.
  Timer? _heartbeat;

  /// The part of the current file that holds data, when it is a
  /// preallocated, unfinished download. See [IncompleteFile].
  IncompleteFile? _incomplete;
  String? _incompleteUri;
  Duration? _playableEnd;
  StreamSubscription<Duration>? _limitSub;
  final StreamController<PlaybackLimitEvent> _limitCtl =
      StreamController<PlaybackLimitEvent>.broadcast();

  /// One decision per flood of identical decoder errors (see ErrorFloodGate).
  final ErrorFloodGate _errGate = ErrorFloodGate();
  final StreamController<String> _floodCtl = StreamController<String>.broadcast();

  /// The decoder was failing on every packet and the file was stopped. The
  /// message is the line that was flooding.
  Stream<String> get decodeFloods => _floodCtl.stream;

  /// In-flight (or completed) initialisation.
  ///
  /// AUDIT FIX — this was a genuine first-play crash. Two callers race on the
  /// very first video: `videoPlayerServiceProvider` calls `initialize()`
  /// fire-and-forget the moment the service is constructed, and a few
  /// milliseconds later `_doOpenVideo` runs `if (!svc.isInitialized) await
  /// svc.initialize();`. `_initialized` only flips to true at the END of
  /// `_applyBaseline()` — roughly 25 async libmpv property writes plus one
  /// native round-trip for the audio-session id — so the second caller saw
  /// `false`, re-entered the body, and assigned the `late final _player` a
  /// SECOND time. Dart throws `LateInitializationError: Field '_player' has
  /// already been initialized` for that, which surfaces as a black player and
  /// "playback failed" on a perfectly good file, intermittently, depending on
  /// how fast the device is. Memoising the Future makes the second caller
  /// simply await the first.
  Future<void>? _initFuture;

  /// True whenever a video [MediaKitPlayerService] has been initialized
  /// (and not yet disposed). Lets other features — notably the music
  /// controller — decide whether the heavy video stack actually exists
  /// *without* reading the provider and thereby creating it. A music-only
  /// session leaves this false, so starting a song never spins up
  /// libmpv's video pipeline just to "pause nothing".
  static bool anyInitialized = false;

  // Cached current values
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _isPlaying = false;

  // ─── THE SECOND ENGINE: EXOPLAYER, FOR A CATALOGUE LADDER ───────────────
  //
  // A film with a streaming ladder is opened at its HLS master on the local
  // proxy (StreamCacheServer.hlsUrlFor), and that one kind of address goes
  // to Media3's ExoPlayer (ExoEngine), which changes rung with the picture
  // still moving. Everything else stays on libmpv. Both live behind this one
  // service — the streams below re-bind to whichever is playing ([_live]) —
  // so the player screen, its gestures, PiP, the account code and the resume
  // point see a single player whichever engine draws.
  ExoEngine? _exo;
  bool _exoActive = false;
  final List<StreamSubscription<Object?>> _exoSubs = <StreamSubscription<Object?>>[];
  VoidCallback? _kbpsListener;

  /// The line's speed as the stream proxy measures it (kbps), for the
  /// ladder engine's rung choice. Set once at start-up (main.dart), as
  /// [standingHeadersFor] is: the proxy lives in a feature, this in core.
  static ValueListenable<int?>? networkKbps;

  /// The ladder's smallest rung at a moment, as a little MP4 to take a
  /// picture from (StreamCacheServer.previewClip). Set in main.dart.
  static Future<({Uint8List? film, int startMs, String how})?> Function(Duration at,
      {bool Function(int startMs)? have})? ladderClipAt;

  /// Bytes [start, end) of the pack beside the ladder at a master
  /// playlist's local address (StreamCacheServer.packRange). Set in
  /// main.dart, as [ladderClipAt].
  static Future<Uint8List?> Function(String ladderUrl, int start, int end)? ladderPackRange;

  /// What the seek bar's pictures have taken from the line so far, in
  /// requests and bytes (StreamCacheServer.previewRequests/previewBytes):
  /// read before and after a drag. Set in main.dart.
  static ({int requests, int bytes}) Function()? previewLineCost;

  /// THE SEEK BAR'S PICTURES MADE IN ADVANCE (docs/trickplay_plan.md): with
  /// a pack beside the ladder (the grant's `trickplay`), a picture is a
  /// slice of it — one range request, no decode of video — and the
  /// fragments are the fallback. Off only for the device lab's `near`
  /// (the A/B against the fragments).
  static bool previewPack = true;

  /// Pictures already taken this film, by the fragment's start (ms).
  final Map<int, Uint8List> _previews = <int, Uint8List>{};
  String? _previewsFor;

  /// The pack of the ladder on screen, and the ladder it is for.
  TrickplayPack? _pack;
  String? _packFor;
  bool _packSaid = false;
  bool _packGoneSaid = false;

  /// Pictures handed to the seek bar so far, by where they came from: the
  /// pack or a fragment (for the trail's drag line and the lab).
  int packPictures = 0;
  int fragmentPictures = 0;

  /// Where the pack of the film on screen is read ([ladderPackRange]) and
  /// which pack it is: the ladder's, on the ladder; the one armed for the
  /// single file playing ([armFilePack]) — on libmpv, or a film's Original
  /// on ExoPlayer; none for anything else (a file on the phone).
  (String?, TrickplayInfo?) _packSource() {
    if (_exoActive) {
      final uri = _ladderUri;
      if (uri == null) return (null, null);
      if (ExoEngine.isLadder(uri)) return (uri, _armedLadders[uri]?.pack);
      final f = _armedFilePacks[uri];
      return (f?.packAt, f?.pack);
    }
    final f = _armedFilePacks[_fileUri];
    return (f?.packAt, f?.pack);
  }

  /// The single file on libmpv has a pack armed ([armFilePack]).
  bool get _onFilePack => !_exoActive && _armedFilePacks.has(_fileUri);

  /// What plays now, for a picture's answer to know its film is still on
  /// screen: the ladder or file on ExoPlayer, the file on libmpv.
  String? get _playingKey => _exoActive ? _ladderUri : _fileUri;

  /// THE SEEK BAR'S PICTURES COME FROM HERE ([ladderPreview],
  /// [nearestPreview]): on the ladder engine (its pack, else the smallest
  /// rung's fragments), and for a single file on libmpv while it has a pack
  /// that can still be read (21 Nov 2026). Otherwise the player screen's own
  /// way — frames of the file itself — as before.
  bool get seekPictures => _exoActive || (previewPack && _onFilePack && _packNow() != null);

  /// The pack for the ladder or file on screen, if it has one and it can be
  /// used.
  TrickplayPack? _packNow() {
    if (!previewPack) return null;
    final (at, info) = _packSource();
    if (at == null) return null;
    // A new film's pack, or the same film armed again with another pack (a
    // renewed grant after a new ladder): a new reader, never the old
    // header's offsets over a new object. The copies of one film share
    // their pack's name ([armFilePack]): a change of copy keeps the reader.
    if (_packFor != at || !identical(_pack?.info, info)) {
      _packFor = at;
      _pack?.clear();
      _pack = null;
      _packSaid = false;
      _packGoneSaid = false;
      final read = ladderPackRange;
      if (info != null && read != null) {
        _pack = TrickplayPack(info, (a, b) => read(at, a, b));
      }
    }
    final p = _pack;
    if (p == null) return null;
    if (!p.usable) {
      if (!_packGoneSaid) {
        _packGoneSaid = true;
        // Why, never where: no address, no bytes.
        PlaybackLog.add('preview pack: not used (${p.broken}), pictures from the fragments');
      }
      return null;
    }
    if (p.isOpen && !_packSaid) {
      _packSaid = true;
      PlaybackLog.add('preview pack: ${p.info.count} pictures, header ${p.headerMs} ms');
    }
    return p;
  }

  /// THE PACK'S HEADER READ WHILE THE FILM PLAYS (21 Nov 2026): a film's
  /// first drag waited for the header and its picture one after the other
  /// — 1.1 s on the owner's phone (1.64.86 report DZQXVZT2, header 818 ms)
  /// — when the finger came before any picture ahead. Now the header is
  /// read [packHeaderAfter] after the first picture ([readPackHeaderSoon]),
  /// one request of ~16 KB once a film, unless the data saver is on (then
  /// a drag's own reads only). Device lab U1 44881023891: the first drag's
  /// first picture 1540 -> 858 ms on the weak line, 1221 -> 596 plain, in
  /// every pair. Off only for the lab's `trick` (the A/B against `hdr`).
  static bool packHeaderEarly = true;
  static Duration packHeaderAfter = const Duration(seconds: 5);

  /// ON THE LADDER, NOT WHILE THE START IS STILL THIN: the read waits,
  /// checking every [packHeaderRecheck], until ExoPlayer holds
  /// [packHeaderAhead] of film — at most [packHeaderLatest] after the first
  /// picture. U1's one weak-line stop beside the read (pass 15: 171 ms in
  /// hand as it began, the line's) said to keep the start's bytes first.
  static Duration packHeaderAhead = const Duration(seconds: 8);
  static Duration packHeaderRecheck = const Duration(seconds: 2);
  static Duration packHeaderLatest = const Duration(seconds: 30);
  Timer? _headerSoon;

  /// The film's first picture is on screen: its pack's header in
  /// [packHeaderAfter], if this open is still the one playing then (see
  /// [packHeaderAhead]).
  void readPackHeaderSoon() {
    _headerSoon?.cancel();
    if (!packHeaderEarly) return;
    final gen = _openGen;
    final since = Stopwatch()..start();
    void at(Duration wait) {
      _headerSoon = Timer(wait, () {
        if (gen != _openGen) return;
        final ahead = ladderAheadMs;
        final thin = ahead != null && ahead < packHeaderAhead.inMilliseconds;
        if (thin && since.elapsed + packHeaderRecheck <= packHeaderLatest) {
          at(packHeaderRecheck);
          return;
        }
        unawaited(readPackHeaderAhead(
            note: 'at +${since.elapsed.inSeconds} s, ${ahead == null ? 'one file' : 'ahead $ahead ms'}'));
      });
    }

    at(packHeaderAfter);
  }

  /// The pack of the film on screen opened now (its header read), if it
  /// has one not open yet and the data saver is off.
  Future<void> readPackHeaderAhead({String note = ''}) async {
    if (!packHeaderEarly || _saving) return;
    final p = _packNow();
    if (p == null || p.isOpen) return;
    final playing = _playingKey;
    final ok = await p.open();
    if (playing == null || _playingKey != playing) return;
    // `preview pack: N pictures, header X ms`, once.
    _packNow();
    final why = note.isEmpty ? '' : ' ($note)';
    PlaybackLog.add(ok
        ? 'preview pack header ahead: ${p.headerMs} ms$why'
        : 'preview pack header ahead: not read${p.usable ? '' : ' (${p.broken})'}$why');
  }

  bool get _saving {
    final (at, _) = _packSource();
    final file = _armedFilePacks[_playingKey];
    if (file != null && file.packAt == at) return file.saving;
    return _armedLadders[_ladderUri]?.saving ?? false;
  }

  /// A drag's pictures, said in one line once the seek bar has been still
  /// for a moment ([_noteDragPicture]).
  Timer? _dragQuiet;
  int _dragPack = 0, _dragFragment = 0, _dragNone = 0;
  final List<int> _dragMs = <int>[];
  ({int requests, int bytes})? _dragCostFrom;

  void _noteDragPicture(String? source, int ms) {
    _dragCostFrom ??= previewLineCost?.call();
    if (source == 'pack') {
      _dragPack++;
      packPictures++;
    } else if (source == 'fragment') {
      _dragFragment++;
      fragmentPictures++;
    } else {
      _dragNone++;
    }
    if (source != null) _dragMs.add(ms);
    _dragQuiet?.cancel();
    _dragQuiet = Timer(const Duration(milliseconds: 1500), _sayDrag);
  }

  void _sayDrag() {
    final from = _dragCostFrom;
    final now = previewLineCost?.call();
    final ms = List<int>.of(_dragMs)..sort();
    final src = _dragPack > 0 && _dragFragment > 0
        ? 'mixed'
        : _dragPack > 0
            ? 'pack'
            : _dragFragment > 0
                ? 'fragment'
                : 'none';
    PlaybackLog.add('preview drag: $src, pictures pack $_dragPack, fragment $_dragFragment, '
        'none $_dragNone; ms first ${_dragMs.isEmpty ? '-' : _dragMs.first}, '
        'median ${ms.isEmpty ? '-' : ms[ms.length ~/ 2]}, slowest ${ms.isEmpty ? '-' : ms.last}; '
        'line ${from == null || now == null ? '-' : now.requests - from.requests} requests, '
        '${from == null || now == null ? '-' : ((now.bytes - from.bytes) / 1024).round()} KB');
    _dragPack = _dragFragment = _dragNone = 0;
    _dragMs.clear();
    _dragCostFrom = null;
  }

  /// THE SEEK BAR'S PICTURES AHEAD OF THE FINGER (19 Nov 2026): when the
  /// controls come up on the ladder, the pictures 10, 20 and 30 s either
  /// side of the film's moment are taken in the background
  /// ([prefetchPreviewsAround]), and the nearest one taken within 10 s is
  /// shown at once while the moment's own is fetched ([nearestPreview]).
  /// A picture not yet seen cost
  /// 478-1010 ms on the owner's phone and a median 1.2-1.4 s in the device
  /// lab — the Worker's answer (~0.5 s) and the picture's decode most of it,
  /// which only a fetch made earlier hides. Off only for the device lab's
  /// `base` (the A/B).
  static bool previewAhead = true;

  /// The picture already taken nearest [at], within [within], and the
  /// moment it is of (s): what the seek bar shows while [at]'s own is
  /// fetched ([LadderPreviewLoader.nearest]). Null off the ladder, or when
  /// none is that near.
  ({Uint8List bytes, int at})? nearestPreview(int at,
      {Duration within = const Duration(seconds: 10)}) {
    if (!previewAhead || !(_exoActive || _onFilePack)) return null;
    final ms = at * 1000;
    int? best;
    Uint8List? bytes;
    if (_exoActive && _previewsFor == _ladderUri) {
      for (final k in _previews.keys) {
        if ((k - ms).abs() > within.inMilliseconds) continue;
        if (best == null || (k - ms).abs() < (best - ms).abs()) {
          best = k;
          bytes = _previews[k];
        }
      }
    }
    // The pack's pictures held in memory, as near as a fragment's.
    final pack = _packNow();
    if (pack != null && pack.isOpen) {
      final n = pack.nearestHeld(pack.indexAt(Duration(milliseconds: ms)),
          (within.inMilliseconds ~/ pack.info.intervalMs) + 1);
      if (n != null) {
        final k = pack.msOf(n.$1);
        if ((k - ms).abs() <= within.inMilliseconds &&
            (best == null || (k - ms).abs() < (best - ms).abs())) {
          best = k;
          bytes = n.$2;
        }
      }
    }
    if (best == null || bytes == null) return null;
    return (bytes: bytes, at: best ~/ 1000);
  }

  /// The moments either side of the film's that [prefetchPreviewsAround]
  /// takes, nearest first.
  static const List<int> aheadOffsetsS = <int>[10, -10, 20, -20, 30, -30];

  int _aheadGen = 0;
  Duration? _aheadAround;

  /// The pictures beside [at] (see [previewAhead]), one at a time, in the
  /// background; those already taken cost nothing. Stopped by the seek
  /// bar's own first fetch (a drag has begun: its pictures come first) and
  /// by a newer call; not repeated within 15 s of the last centre.
  ///
  /// WITH A PACK: the pictures [packAheadMs] either side in ONE request
  /// (some 20 at 4 s, ~90 KB) instead of six fragments; with the data
  /// saver on, none ahead — only the picture under the finger. A pack that
  /// fails here leaves the fragments to do it, as without one.
  void prefetchPreviewsAround(Duration at) {
    if (!previewAhead || !(_exoActive || _onFilePack)) return;
    final last = _aheadAround;
    if (last != null && (last - at).abs() < const Duration(seconds: 15)) return;
    _aheadAround = at;
    final gen = ++_aheadGen;
    final pack = _packNow();
    // A single file on libmpv has no fragments to fall back on.
    final plan = SeekPreviewSource.ahead(pack: pack, saving: _saving, fragments: _exoActive);
    if (plan == PreviewAhead.none) return;
    if (plan == PreviewAhead.packRun && pack != null) {
      unawaited(() async {
        final clock = Stopwatch()..start();
        final req0 = pack.requests;
        final bytes0 = pack.bytesRead;
        final (a, b) = SeekPreviewSource.runAround(pack, at, reachMs: packAheadMs);
        final took = await pack.takeRun(a, b);
        _packNow();
        final asked = pack.requests - req0;
        if (asked > 0 && took == 0) {
          // The pack could not be read: the fragments, as without one.
          if (gen == _aheadGen && _exoActive) await _prefetchFragments(at, gen);
          return;
        }
        PlaybackLog.add('preview ahead (pack): around ${at.inSeconds}s, $took taken in '
            '${clock.elapsedMilliseconds} ms, $asked requests, '
            '${((pack.bytesRead - bytes0) / 1024).round()} KB');
      }());
      return;
    }
    unawaited(_prefetchFragments(at, gen));
  }

  /// How far either side of the moment the pack's pictures are taken ahead.
  static const int packAheadMs = 40000;

  Future<void> _prefetchFragments(Duration at, int gen) async {
    final clock = Stopwatch()..start();
    var took = 0;
    for (final off in aheadOffsetsS) {
      if (gen != _aheadGen || !_exoActive) return;
      final t = at + Duration(seconds: off);
      if (t < Duration.zero || (duration > Duration.zero && t >= duration)) continue;
      final before = _previews.length;
      await ladderPreview(t, ahead: true);
      if (_previews.length > before) took++;
    }
    PlaybackLog.add('preview ahead: around ${at.inSeconds}s, $took taken in '
        '${clock.elapsedMilliseconds} ms');
  }

  /// THE SEEK BAR'S PICTURE while a ladder plays: the frame nearest [at],
  /// from the smallest rung (about 75 KB the first time, nothing after).
  /// Null off the ladder or when it cannot be had.
  ///
  /// [ahead]: a picture taken before it is asked for
  /// ([prefetchPreviewsAround]); any other call stops those still to come.
  ///
  /// WITH A PACK ([previewPack], docs/trickplay_plan.md): picture
  /// ⌊at / interval⌋ from it — memory, or one range request — and no
  /// decode. A film without one, or a pack that fails, takes the fragment
  /// as before, silently.
  Future<Uint8List?> ladderPreview(Duration at, {bool ahead = false}) async {
    // A single file on libmpv: its pack's pictures only, no fragments.
    final onFile = !_exoActive;
    if (onFile && !_onFilePack) return null;
    if (!ahead) _aheadGen++;
    if (ahead) return onFile ? null : _fragmentPreview(at, ahead: true);
    final clock = Stopwatch()..start();
    // The drag's line cost counted from its first ask, not its first
    // answer (the owner's 1.64.86 report DZQXVZT2, 20 Nov: a drag's own
    // read fell outside its line and a later run ahead inside it).
    _dragCostFrom ??= previewLineCost?.call();
    final playing = _playingKey;
    final (pic, from) = await SeekPreviewSource.picture(
        _packNow(), at, onFile ? () async => null : () => _fragmentPreview(at));
    // Said once the pack has opened (or been found wrong).
    _packNow();
    // A picture that came after its film closed was never shown: not a
    // drag's picture (the same report: 3.3 s and 7.1 s "pictures", each
    // after `player teardown done`).
    if (playing != null && _playingKey == playing) {
      _noteDragPicture(from, clock.elapsedMilliseconds);
    } else if (!(_dragQuiet?.isActive ?? false) && _dragPack + _dragFragment + _dragNone == 0) {
      _dragCostFrom = null;
    }
    return pic;
  }

  Future<Uint8List?> _fragmentPreview(Duration at, {bool ahead = false}) async {
    final clipAt = ladderClipAt;
    if (clipAt == null) return null;
    if (_previewsFor != _ladderUri) {
      _previews.clear();
      _previewsFor = _ladderUri;
    }
    final clock = Stopwatch()..start();
    final clip = await clipAt(at, have: _previews.containsKey);
    if (clip == null) return null;
    final known = _previews[clip.startMs];
    if (known != null) return known;
    final film = clip.film;
    if (film == null) return null;
    final fetched = clock.elapsedMilliseconds;
    final jpeg = await ExoEngine.frame(film, Duration(milliseconds: clip.startMs));
    if (jpeg == null) {
      PlaybackLog.add('preview at ${at.inSeconds}s: no picture');
      return null;
    }
    // A drag across a long film is a few dozen pictures; keep the latest.
    if (_previews.length >= 48) _previews.remove(_previews.keys.first);
    _previews[clip.startMs] = jpeg;
    // Where its time went: the bytes (from the phone, or the line and what
    // its answer was made of), then the picture taken from them.
    PlaybackLog.add('preview${ahead ? ' (ahead)' : ''} at ${at.inSeconds}s: ${film.length ~/ 1024} KB, '
        '${clock.elapsedMilliseconds} ms (bytes $fetched ms, ${clip.how}; '
        'picture ${clock.elapsedMilliseconds - fetched} ms)');
    return jpeg;
  }

  /// How the last jump's landing picture went (ExoEngine.lastLanding), for
  /// the lab.
  String? get ladderLanding => _exoActive ? _exo?.lastLanding : null;

  /// The picture already taken nearest [to], within a fragment: what a far
  /// jump shows while it lands ([ExoEngine.landing]). A drag or a swipe has
  /// just fetched it for where the finger let go; nothing is fetched here.
  ///
  /// With a pack, its picture of that moment counts too (one every
  /// interval, so within an interval): the bar showed it for the moment.
  Uint8List? _landingFor(Duration to) {
    final ms = to.inMilliseconds;
    int? best;
    Uint8List? bytes;
    if (_previewsFor == _ladderUri) {
      for (final k in _previews.keys) {
        final d = (k - ms).abs();
        if (d <= 2000 && (best == null || d < (best - ms).abs())) {
          best = k;
          bytes = _previews[k];
        }
      }
    }
    final pack = _packNow();
    if (pack != null && pack.isOpen) {
      final n = pack.nearestHeld(pack.indexAt(to), 1);
      if (n != null) {
        final k = pack.msOf(n.$1);
        final d = (k - ms).abs();
        if (d <= math.max(2000, pack.info.intervalMs) && (best == null || d < (best - ms).abs())) {
          bytes = n.$2;
        }
      }
    }
    return bytes;
  }

  static final Map<String, _LadderArm> _armedLadders = <String, _LadderArm>{};

  /// Single files to play on ExoPlayer rather than libmpv: a film's Original
  /// while its ladder plays there. Moving between engines for a change of
  /// quality cost 5-6 s of still picture on both real phones (Test Lab run
  /// 40188289751); within ExoPlayer it is one more media item.
  static final Map<String, bool> _armedFiles = <String, bool>{};

  /// Files ExoPlayer could not play, now on libmpv for the rest of the film.
  static final Set<String> _filesOnMpv = <String>{};

  /// Plays [uri] — one MP4 through the proxy — on ExoPlayer. Kept until the
  /// next film's ladder is armed.
  static void armExoFile(String uri) {
    _armedFiles[uri] = true;
  }

  /// THE PACK OF A FILM PLAYED AS ONE FILE (21 Nov 2026): by the file's
  /// local address, the pack its seek bar reads ([armFilePack]).
  static final FilePacks _armedFilePacks = FilePacks();

  /// The file open on libmpv now (null on the ladder engine, or stopped).
  String? _fileUri;

  /// The seek bar's pictures for [uri] — one copy of a film through the
  /// proxy, on libmpv or (its Original) on ExoPlayer — come from the pack
  /// registered at [packAt] (StreamCacheServer.registerFilmPack): a film
  /// with one rung, or on its Original, has no ladder to hold one. The
  /// copies of one film name the same pack, so a change of copy keeps the
  /// reader (its header and pictures, read once); another film's pack
  /// clears the last one's, as does the next film's ladder ([armLadder]).
  /// [saving]: the data saver — no pictures taken ahead, only the one
  /// under the finger.
  static void armFilePack(String uri,
      {required TrickplayInfo pack, required String packAt, bool saving = false}) {
    _armedFilePacks.arm(uri, FilePackArm(pack: pack, packAt: packAt, saving: saving));
  }

  /// No pack for the film about to play as one file: the last film's go.
  static void clearFilePacks() => _armedFilePacks.clear();

  /// The ladder itself on screen (HLS on ExoPlayer), not a single file there
  /// and not libmpv: only then can a rung be steered to.
  bool get playingRungs => _exoActive && _ladderUri != null && ExoEngine.isLadder(_ladderUri!);

  /// How the ladder at [uri] should start: a rung the viewer pinned
  /// ([target], null for Auto), the data saver's ceiling, what the line was
  /// last measured at, and Auto's first rung ([start], the one warmed).
  /// [fallback] is the start rung's own address, for libmpv, should
  /// ExoPlayer fail before its first picture. Kept for every [open] of
  /// exactly that address — a reconnect, a renewal — until the next film.
  /// A film opened from where it was left starts on the warmed rung, as
  /// one from its start does ([_openLadder]). Off only for the device lab's
  /// `base` (the A/B of 19 Nov 2026).
  static bool startOnResume = true;

  static void armLadder(String uri,
      {int? target,
      int? maxHeight,
      int? kbps,
      int? start,
      Map<int, int> rungs = const <int, int>{},
      Future<String?> Function()? fallback,
      TrickplayInfo? pack,
      bool saving = false}) {
    // A new film's ladder: the last film's files go with its ladder.
    if (!_armedLadders.containsKey(uri)) {
      _armedFiles.clear();
      _filesOnMpv.clear();
      _armedFilePacks.clear();
    }
    _armedLadders
      ..clear()
      ..[uri] = _LadderArm(
          target: target,
          maxHeight: maxHeight,
          kbps: kbps,
          start: start,
          rungs: rungs,
          fallback: fallback,
          pack: pack,
          saving: saving);
  }

  /// Ladders ExoPlayer could not start on this phone: opened on libmpv from
  /// then on, for the rest of the film.
  static final Map<String, String> _ladderOnMpv = <String, String>{};

  /// The viewer's Aspect ratio choice (Display → Aspect ratio), null for the
  /// film's own: libmpv takes it as video-aspect-override, ExoVideo here.
  final ValueNotifier<double?> _aspectOverride = ValueNotifier<double?>(null);

  /// Which engine draws, for [buildVideoWidget]: the switch happens inside
  /// [open], and the screen may not rebuild for it on its own.
  final ValueNotifier<bool> _ladderView = ValueNotifier<bool>(false);

  /// The ladder open now, and whether its first picture has been shown.
  String? _ladderUri;
  bool _ladderShown = false;
  bool _ladderFallingBack = false;

  /// A ladder is playing on ExoPlayer: it changes rung by itself, and a
  /// change of quality is [setLadderQuality], never a reopen.
  bool get playingLadder => _exoActive;

  /// The ExoPlayer drawing now, whose film can lie on its own SurfaceView
  /// under the player (P1); null while libmpv draws.
  ExoEngine? get filmEngine => _exoActive ? _exo : null;

  /// [filmEngine] as it changes (the engine moves in and out of a film).
  ValueListenable<bool> get onLadder => _ladderView;

  /// The rung on screen while a ladder plays, by height.
  int? get ladderRung => _exoActive ? _exo?.rung : null;

  /// Film in hand ahead of the picture while a ladder plays (ms), as of the
  /// player's last state change; null off the ladder.
  int? get ladderAheadMs {
    final e = _exo;
    if (!_exoActive || e == null) return null;
    final ms = (e.buffered - e.position).inMilliseconds;
    return ms < 0 ? 0 : ms;
  }

  /// The declared bitrate of [ladderRung]'s copy (kbps), for the lab.
  int? get ladderRungKbps => _exoActive ? _exo?.rungKbps : null;

  /// [ladderRung] as it changes, for the top bar; null off the ladder.
  static final ValueNotifier<int?> rungOnScreen = ValueNotifier<int?>(null);
  VoidCallback? _rungListener;

  /// The ladder engine's frame counts (device lab), or empty.
  Future<Map<String, Object?>> ladderStats() async =>
      _exoActive ? await (_exo?.stats() ?? Future.value(const <String, Object?>{})) : const {};

  /// A rung by height, or Auto (null) — the picture keeps moving.
  Future<void> setLadderQuality(int? height) async {
    if (_exoActive) await _exo?.quality(height);
  }

  /// The data saver's ceiling for Auto, or none.
  Future<void> setLadderCap(int? height) async {
    if (_exoActive) await _exo?.maxHeight(height);
  }

  /// A finger is on the seek bar: frames as fast as the decoder shows them.
  Future<void> setScrubbing(bool on) async {
    _scrubSession(on);
    if (_exoActive) await _exo?.scrubbing(on);
  }

  /// A drag on the seek bar or a swipe is open ([setScrubbing],
  /// [setPreciseSeek]).
  bool _scrubbing = false;

  /// What a ladder film leaves behind it, for tests: ExoPlayer's position and
  /// length as its streams wrote them (see [open]'s first lines).
  @visibleForTesting
  void debugLadderPlayed({required Duration position, required Duration duration}) {
    _position = position;
    _duration = duration;
  }

  /// A SCRUB'S END IS THE VIEWER'S JUMP (14 Nov 2026). Leaving ExoPlayer's
  /// scrubbing mode refills for 25-106 ms with a minute in hand; a drag held
  /// still for seconds left its last seek outside the player's jump window,
  /// and the refill was counted a blip of a film playing on. Now the end
  /// starts the jump clock ([sinceLastSeek]) as a seek does.
  void _scrubSession(bool on) {
    if (_scrubbing && !on) _lastUserSeekAt = DateTime.now();
    _scrubbing = on;
  }

  /// Bumped by every [open]; a start check that finds it changed belongs to a
  /// file nobody is watching any more.
  int _openGen = 0;

  /// When the viewer last asked for a jump ([seek], [seekRelative]). Not the
  /// engine's own seeks (a reopen's start, a limit's step back): those are
  /// not the viewer's.
  DateTime? _lastUserSeekAt;

  /// How long ago the viewer last jumped; null when they have not since the
  /// file opened. A wait for the buffer straight after one is the jump's
  /// cost, not the line failing — see the player's stall watchdog.
  Duration? get sinceLastSeek {
    final at = _lastUserSeekAt;
    return at == null ? null : DateTime.now().difference(at);
  }

  // Audit fix: track the cached-value subscriptions so dispose() can
  // cancel them. Without this every call to initialize() + dispose()
  // leaks three listener closures (a real concern when the user opens
  // many files in one session — each open() through the wrapper kept
  // building up listeners against the same _player). media_kit's
  // own dispose probably closes its streams cleanly, but defensive
  // cancellation is cheap and removes any ambiguity.
  StreamSubscription? _positionSub;
  StreamSubscription? _durationSub;
  StreamSubscription? _playingSub;
  StreamSubscription? _paramsSub;
  // LAB ONLY: libmpv's log into the trail (see [_initializeOnce]).
  static const bool _labBuild = bool.fromEnvironment('INNOCENT_LAB');
  StreamSubscription? _logSub;
  int _labLogLines = 0;

  /// [firstPictureStream]'s source, and the open it last spoke for.
  final StreamController<void> _pictureCtl = StreamController<void>.broadcast();
  int _picturedGen = -1;

  void _picture() {
    if (_picturedGen == _openGen) return;
    _picturedGen = _openGen;
    if (!_pictureCtl.isClosed) _pictureCtl.add(null);
  }

  // Track which decoder strategy is currently active so we can avoid
  // re-applying the same chain on every open() call.
  String _currentHwdec = 'auto-safe';

  /// The user's Settings → Player → "Fast seeking" preference.
  ///
  /// MX Player's switch of the same name trades exactness for speed: seeks
  /// land on the nearest keyframe instead of decoding forward to the requested
  /// frame. It is the right choice on a slow device or a long file, and the
  /// wrong one when you are trying to land on a specific frame — which is why
  /// it is a preference rather than a fixed behaviour.
  ///
  /// It is held here rather than pushed once because the scrub session
  /// temporarily forces keyframe seeking of its own; without a preference to
  /// return to, releasing the seek bar would have quietly re-enabled precise
  /// seeking for a user who had asked for the opposite.
  bool _fastSeek = false;

  /// The `hr-seek` value that reflects the user's preference right now.
  String get _restingSeekMode => _fastSeek ? 'no' : 'absolute';

  Future<void> setFastSeeking(bool enabled) async {
    _fastSeek = enabled;
    await _setMpvProperty('hr-seek', _restingSeekMode);
  }

  @override
  Future<void> initialize() => _initFuture ??= _initializeOnce();

  Future<void> _initializeOnce() async {
    if (_initialized) return;
    _player = mk.Player(
      configuration: const mk.PlayerConfiguration(
        // BATTERY/HEAT FIX — was 64 MB. This is the demuxer's byte ceiling
        // before [_applyBaseline] refines it per-file, and a phone does not
        // need a desktop-sized one: RAM held here is RAM the system takes back
        // from somewhere else, and the churn costs CPU. The real per-file
        // sizing now happens in [setStreamBufferProfile], which gives network
        // streams the generous buffer they genuinely need and local files the
        // small one they genuinely need.
        bufferSize: 24 * 1024 * 1024, // 24 MB
        title: 'Innocent',
        // LAB ONLY: libmpv's own words at info level (which track, which
        // decoder, which output), in the trail — P1-E3's local file played
        // sound and no picture with nothing said (28 Nov 2026).
        logLevel: _labBuild ? mk.MPVLogLevel.info : mk.MPVLogLevel.error,
      ),
    );
    // Phase 45: enable hardware acceleration on the texture path. The
    // VideoControllerConfiguration ctor's other knobs (width, height,
    // hwdec) have varying signatures across media_kit_video versions,
    // so we use only the most stable one.
    // Which surface libmpv draws into — see VideoSurfacePolicy. Read here,
    // once per engine, because media_kit creates the output with the
    // controller and keeps it for the engine's life.
    if (!kIsWeb && Platform.isAndroid) {
      mkv.AndroidVideoController.useSurfaceProducer =
          await VideoSurfacePolicy.useEfficientSurface();
    }
    _videoController = mkv.VideoController(
      _player,
      configuration: const mkv.VideoControllerConfiguration(
        enableHardwareAcceleration: true,
      ),
    );

    // Wire cached values — assign to tracked fields so dispose can cancel.
    // While a ladder plays on ExoPlayer these are its numbers, not those of
    // the idle libmpv (whose stop would otherwise write a zero over them).
    _positionSub = _player.stream.position.listen((p) {
      if (!_exoActive) _position = p;
    });
    _durationSub = _player.stream.duration.listen((d) {
      if (!_exoActive) _duration = d;
    });
    _playingSub = _player.stream.playing.listen((p) {
      if (!_exoActive) {
        _isPlaying = p;
        // ignore: discarded_futures
        _voteFilm(p);
      }
    });
    // libmpv's first picture of a file: video-params, set when the decoder
    // has a frame. media_kit's open() writes an empty one as it resets.
    _paramsSub = _player.stream.videoParams.listen((v) {
      final w = v.w ?? v.dw ?? 0;
      if (!_exoActive && w > 0) _picture();
    });
    if (_labBuild) {
      _logSub = _player.stream.log.listen((l) {
        // At most 600 lines a life: a film's open says ~30.
        if (_labLogLines++ < 600) {
          PlaybackLog.add('mpv ${l.level} [${l.prefix}] ${l.text.trim()}');
        }
      });
    }

    // Phase 45: apply a sensible decoder + subtitle baseline so even
    // before [PlayerProvider] pushes user preferences the file plays
    // correctly. These are cheap "set the once, libmpv remembers" calls.
    await _applyBaseline();

    _initialized = true;
    anyInitialized = true;
    _startHeartbeat();
  }

  // ─── A STUCK ENGINE ──────────────────────────────────────────────────────

  /// True while libmpv has not answered a call for [MpvLink.timeout].
  @override
  bool get engineWedged => _link.wedged;

  /// Which call was hanging, for the playback log.
  @override
  String? get engineWedgedReason => _link.wedgedOn;

  /// The hwdec mode last applied (`no` is software decoding).
  String? get currentHwdec => _currentHwdec;

  /// Every change of [engineWedged], for the player to react to.
  @override
  Stream<bool> get engineWedgedChanges => _link.wedgedChanges;

  /// The film kept playing while a call hung (engine_check.dart): libmpv is
  /// alive, and the helper isolate is waiting on an answer it may never
  /// get. Start a fresh one, so the heartbeat and the player's settings are
  /// heard again. The engine itself is untouched.
  @override
  void relink() {
    if (!_link.wedged) return;
    PlaybackLog.add('link renewed: the film moved while '
        '${_link.wedgedOn ?? "a call"} hung');
    _link.reset();
  }

  void _startHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = Timer.periodic(const Duration(seconds: 3), (_) async {
      if (!_initialized || _link.wedged) return;
      final ctx = await _ctxAddress();
      if (ctx == null) return;
      try {
        await _link.get(ctx, 'pause');
      } catch (_) {}
    });
  }

  /// The libmpv handle of the current player, as an address, once it exists.
  Future<int?> _ctxAddress() async {
    try {
      final p = _player.platform as dynamic;
      if (p == null) return null;
      await p.waitForPlayerInitialization;
      await p.waitForVideoControllerInitializationIfAttached;
      final int a = p.ctx.address as int;
      return a == 0 ? null : a;
    } catch (_) {
      return null;
    }
  }

  /// Replace a libmpv instance that has stopped answering with a new one.
  ///
  /// THE OLD ONE IS NOT DISPOSED, on purpose. media_kit's dispose waits for
  /// the core (`stop`) and then calls `mpv_terminate_destroy` on the UI
  /// thread, which joins the very thread that is stuck — so disposing it is
  /// how a frozen video becomes a frozen app. It is dropped instead: its
  /// threads stay parked until the process ends, which costs memory and
  /// nothing else, and every video after this one plays on a clean engine.
  ///
  /// The streams the player listens to are relays (see [_live]) and follow
  /// the new instance by themselves; the video widget is keyed on
  /// [_engineGen] so it attaches to the new texture.
  Future<void> rebuildEngine() async {
    if (!_initialized) return;
    PlaybackLog.add('engine rebuilt: libmpv stopped answering '
        '(${_link.wedgedOn ?? "?"})');
    await _positionSub?.cancel();
    await _durationSub?.cancel();
    await _playingSub?.cancel();
    await _paramsSub?.cancel();
    _paramsSub = null;
    await _logSub?.cancel();
    _logSub = null;
    await _limitSub?.cancel();
    _limitSub = null;
    _bgReassertTimer?.cancel();
    _bgReassertTimer = null;
    _surfaceGen++;
    _fadeGen++;
    _videoDetached = false;
    // The new instance starts from [_applyBaseline]'s values, not from what
    // was last written to the old one — a cached `no` here would make the
    // next switch to software look already done.
    _currentHwdec = 'auto-safe';
    _voForRestore = null;
    _link.reset();
    _initialized = false;
    _initFuture = null;
    _engineGen++;
    await initialize();
    if (!_engineGenCtl.isClosed) _engineGenCtl.add(_engineGen);
  }

  /// A stream of the CURRENT player, whichever instance that is.
  ///
  /// The player screen subscribes once per file; if the engine is rebuilt
  /// under it, a plain `_player.stream.x` would leave it listening to an
  /// instance nobody uses any more.
  Stream<T> _live<T>(Stream<T> Function(mk.Player p) pick,
      {Stream<T> Function(ExoEngine e)? exo}) {
    // Closed with its last listener: onCancel drops both subscriptions, and
    // a broadcast controller with no listeners holds nothing.
    // ignore: close_sinks
    late final StreamController<T> ctl;
    StreamSubscription<T>? sub;
    StreamSubscription<int>? genSub;
    void attach() {
      sub?.cancel();
      final e = _exo;
      // A stream the ladder engine has no answer for (tracks, volume) stays
      // on libmpv's, which is idle and says nothing.
      final source = _exoActive && e != null && exo != null ? exo(e) : pick(_player);
      sub = source.listen(ctl.add, onError: ctl.addError);
    }

    ctl = StreamController<T>.broadcast(
      onListen: () {
        attach();
        genSub = _engineGenCtl.stream.listen((_) => attach());
      },
      onCancel: () {
        sub?.cancel();
        genSub?.cancel();
        sub = null;
        genSub = null;
      },
    );
    return ctl.stream;
  }

  // ─── A HALF-DOWNLOADED FILE ──────────────────────────────────────────────

  /// Play only the part of [uri] that holds data. Call before [open]; null
  /// for an ordinary file. Keyed on the URI so a limit can never be applied
  /// to a different file opened by some other path. See [IncompleteFile].
  void limitNextFile(String uri, IncompleteFile? f) {
    _incomplete = f;
    _incompleteUri = f == null ? null : uri;
  }

  /// The furthest point of the current file that can be played, when it is
  /// a half-downloaded one. Null for a complete file, or until the duration
  /// is known.
  Duration? get playableEnd => _playableEnd;

  /// The file stopped at its downloaded end, or a seek was held short of it.
  Stream<PlaybackLimitEvent> get playbackLimitEvents => _limitCtl.stream;

  /// Applied when the new file reports its length: by then libmpv has run
  /// its own unload/load hooks (which reset `end`), so the value sticks.
  void _armPlaybackLimit(String uri) {
    _limitSub?.cancel();
    _limitSub = null;
    _playableEnd = null;
    final f = _incompleteUri == uri ? _incomplete : null;
    _incomplete = null;
    _incompleteUri = null;
    if (f == null) return;
    _limitSub = _player.stream.duration.listen((d) async {
      if (d <= Duration.zero) return;
      unawaited(_limitSub?.cancel());
      _limitSub = null;
      final end = f.playableOf(d);
      _playableEnd = end;
      PlaybackLog.add('incomplete file: ${f.toString()} -> plays to '
          '${end.inSeconds}s of ${d.inSeconds}s');
      // libmpv stops there itself: the decoder never reaches the zeros.
      await _setMpvProperty('end', '${f.playablePercent.toStringAsFixed(2)}%');
      if (!_limitCtl.isClosed) {
        _limitCtl.add(PlaybackLimitEvent(PlaybackLimitKind.armed, end, d));
      }
      // Already past it (a resume point from before the file was known to be
      // short): back to just inside.
      if (_position > end) {
        final back = end - const Duration(seconds: 30);
        await seek(back > Duration.zero ? back : Duration.zero);
      }
    });
  }

  /// [to], held inside the downloaded part of a half-downloaded file.
  Duration _clampToPlayable(Duration to) {
    final end = _playableEnd;
    if (end == null || to <= end) return to;
    final held = end - const Duration(seconds: 3);
    if (!_limitCtl.isClosed) {
      _limitCtl.add(PlaybackLimitEvent(PlaybackLimitKind.seekHeld, end, _duration));
    }
    return held < Duration.zero ? Duration.zero : held;
  }

  /// One-time libmpv property baseline. Idempotent; safe to call again.
  Future<void> _applyBaseline() async {
    // Hardware acceleration with software fallback. `auto-safe` tries the
    // platform decoder (MediaCodec on Android) and silently falls back to
    // software when the codec isn't supported — exactly what MX Player
    // does. The user can override this through Settings → Decoder.
    await _setMpvProperty('hwdec', 'auto-safe');
    // BATTERY/HEAT FIX — this used to be `yes`, which forces the stream cache
    // on for LOCAL files as well. mpv's default is `auto` (cache network
    // streams, leave local files uncached) and it is the default for a good
    // reason: reading a local file is already an order of magnitude faster
    // than decoding it, so a read-ahead thread on top of that buys nothing and
    // costs continuous storage wake-ups plus tens of megabytes of resident
    // RAM. Network streams still get the cache, because there it is the whole
    // point.
    await _setMpvProperty('cache', 'auto');
    // Conservative starting point; [setStreamBufferProfile] sizes these
    // properly per file once we know whether it is local or streamed.
    await _setMpvProperty('demuxer-max-bytes', '${32 * 1024 * 1024}');
    await _setMpvProperty('demuxer-max-back-bytes', '${16 * 1024 * 1024}');
    await _setMpvProperty('cache-secs', '10');
    await _setMpvProperty('demuxer-readahead-secs', '5');
    // Keep the back buffer seekable so a short scrub backwards is served from
    // RAM instead of re-reading and re-parsing. 16 MB covers several seconds
    // even at high bitrates, which is the range people actually scrub back
    // into.
    await _setMpvProperty('demuxer-seekable-cache', 'yes');
    // Network reads — see [_networkStreamOptions] for why the list is what
    // it is. The baseline is the same string; the per-file call re-applies it
    // so a local file that reset these gets them back.
    await _setMpvProperty('network-timeout', '10');
    await _setMpvProperty('stream-lavf-o', _networkStreamOptions);
    // Subtitle baseline — MX Player uses white + thin black border.
    await _setMpvProperty('sub-font', 'sans-serif');
    await _setMpvProperty('sub-color', '#FFFFFFFF');
    await _setMpvProperty('sub-border-color', '#FF000000');
    await _setMpvProperty('sub-border-size', '1.5');
    await _setMpvProperty('sub-shadow-color', '#80000000');
    await _setMpvProperty('sub-shadow-offset', '1');
    // Seeking strategy tuned so the user never waits on a spinner:
    //  • absolute seeks (scrub-bar release, chapter jumps) stay
    //    frame-precise so the final landing is exact;
    //  • relative seeks (±10 s skip, double-tap) use keyframe seeking,
    //    landing instantly instead of decoding to the exact frame.
    // During an active scrub *drag*, PlayerProvider temporarily drops
    // this to 'no' (keyframe everything) for an instant live preview,
    // then restores 'absolute' for the precise final seek on release.
    await _setMpvProperty('hr-seek', 'absolute');
    await _setMpvProperty('hr-seek-framedrop', 'yes');
    // Software-decode speedups, and the two are NOT the same trade.
    //
    // `vd-lavc-fast` permits decoding shortcuts that are not strictly
    // spec-compliant. In practice the difference is arithmetic noise, so it
    // is on wherever the user's setting allows it.
    //
    // `vd-lavc-skiploopfilter=nonkey` is a different proposition entirely: it
    // switches OFF H.264's deblocking filter for every frame that is not a
    // keyframe. Deblocking is not an enhancement, it is part of the decode —
    // the encoder assumed it would run, and without it the picture shows the
    // block edges the filter exists to remove, worst on exactly the content
    // that is hardest to encode. It used to be on for the whole of every
    // software-decoded film, on every device, whether or not anything was
    // struggling: a permanent, visible quality cut paid in advance against a
    // problem most phones never have.
    //
    // So it starts OFF and is turned on only when the decoder is measurably
    // losing — see [relieveDecoder], which the player calls when it counts
    // real dropped frames. Full quality by default; the shortcut on proof.
    await _setMpvProperty('vd-lavc-fast', 'yes');
    await _setMpvProperty('vd-lavc-skiploopfilter', 'none');
    // BATTERY/HEAT FIX — was '0', which means "one decode thread per CPU
    // core". On an eight-core phone that lights up every core the moment
    // libmpv falls back to software decoding, and a phone under full
    // multi-core load throttles, gets hot, and empties its battery fast. Four
    // threads decode 1080p comfortably while leaving headroom, which keeps the
    // SoC in its efficient range. Users who want the old behaviour can still
    // raise it in Settings → Decoder (videoDecoderThreads), which is applied
    // after this baseline.
    //
    // AND NEVER EVERY CORE. On a four-core phone, four decode threads plus
    // libmpv's render and audio threads leave the UI thread nothing: the
    // picture keeps moving while taps stop registering, and Android calls the
    // app "not responding" with a film visibly playing — which is what was
    // seen on 2026-10-02 once a damaged file had cost the session its
    // hardware decoder and every video fell back to software. Two cores are
    // left for the UI; six or more cores still get the full four.
    await _setMpvProperty('vd-lavc-threads', '${softwareDecodeThreads(Platform.numberOfProcessors)}');
    // Keep last frame on EOF instead of going black — matches MX Player.
    await _setMpvProperty('keep-open', 'yes');
    // Bind libmpv's Android audio output to a known audio-session id so the
    // Equalizer / BassBoost / Virtualizer effects (attached to that same id
    // natively) actually process this playback. Without this, libmpv opens
    // its AudioTrack on an arbitrary session and the effects — which modern
    // Android no longer applies to the global mix (session 0) — do nothing.
    // Best-effort: if the id can't be obtained, or a libmpv build ignores
    // the option, playback still works (just without guaranteed EQ).
    await _bindAudioSession();
  }

  /// Fetch the shared audio-session id and hand it to libmpv's AudioTrack
  /// output. Uses the `audiotrack-session-id` option (honoured by the
  /// AudioTrack AO); we also force the audiotrack AO on Android so the session
  /// id is actually used (opensles ignores it).
  ///
  /// These must be set BEFORE libmpv opens its audio output for the first
  /// media — which is why this runs from [_applyBaseline] during init, ahead of
  /// any [open]. If binding fails, playback still works (just without a
  /// guaranteed session for the EQ to attach to).
  Future<void> _bindAudioSession() async {
    try {
      final sid = await EqualizerSessionBinder.sessionIdProvider?.call();
      if (sid == null || sid == 0) return;
      // Force the AudioTrack output FIRST (it's the only Android AO that
      // honours a caller-supplied session id), then bind the id. Order
      // matters: the id option is read when the AO is created.
      await _setMpvProperty('ao', 'audiotrack');
      await _setMpvProperty('audiotrack-session-id', '$sid');
      _audioSession = sid;
    } catch (e) {
      if (kDebugMode) debugPrint('media_kit_player_service.audio-session: $e');
    }
  }

  /// Set a libmpv property without throwing. media_kit's platform handle
  /// is `dynamic` because the type differs between native and web
  /// implementations, so we have to use `dynamic` here.
  /// Returns true when libmpv accepted the write.
  ///
  /// The result matters for properties we cache locally: libmpv verifies
  /// option changes at runtime and rejects ones it cannot apply, keeping its
  /// previous value. Caching a value it rejected would make us skip the next
  /// attempt to set the same thing, believing it was already applied.
  Future<bool> _setMpvProperty(String key, String value) async {
    // CHECKED BEFORE IT IS SENT, because after it is sent there is nothing
    // to check. libmpv refuses an out-of-range value by writing to its LOG
    // at error level — the call itself succeeds, so `try/catch` sees nothing
    // and this method would return true. media_kit then forwards that log
    // line to its error stream and the player draws "Playback failed" over a
    // film that is playing correctly. That is exactly what v1.64.21 did to
    // every local file, with `demuxer-lavf-probesize: 0`.
    //
    // Refused here instead, loudly in the log and never on the viewer's
    // screen: a bad constant in this file is a bug for us to fix, not an
    // event for them to read.
    final problem = mpvValueProblem(key, value);
    if (problem != null) {
      PlaybackLog.add('mpv option refused locally: $problem');
      assert(false, problem);
      return false;
    }
    // The subtitle is drawn by the player, not libmpv (see SubtitleLook):
    // every look-and-place property is mirrored here as it is sent.
    if (key.startsWith('sub-')) {
      final look = subtitleLook.value.apply(key, value);
      if (look != subtitleLook.value) subtitleLook.value = look;
    }
    // Off the UI thread when it can be (see [MpvLink]). A stuck engine
    // answers false at once instead of freezing the app; only a platform
    // with no helper isolate at all uses media_kit's synchronous call.
    if (_link.available) {
      final ctx = await _ctxAddress();
      if (ctx != null) {
        try {
          return await _link.set(ctx, key, value);
        } on MpvLinkUnavailable {
          // Fall through to the direct path.
        }
      }
    }
    if (_link.wedged) return false;
    try {
      await (_player.platform as dynamic)?.setProperty(key, value);
      return true;
    } catch (_) {
      // libmpv refuses unknown properties on some platforms. Ignore.
      return false;
    }
  }

  /// Read one libmpv property back. Always-non-throwing: returns null when
  /// the platform object has no `getProperty` (it does on NativePlayer, but
  /// the signature has moved between media_kit versions) or libmpv refuses.
  Future<String?> _getMpvProperty(String key) async {
    if (_link.available) {
      final ctx = await _ctxAddress();
      if (ctx != null) {
        try {
          final v = await _link.get(ctx, key);
          return (v == null || v.isEmpty) ? null : v;
        } on MpvLinkUnavailable {
          // Fall through to the direct path.
        }
      }
    }
    if (_link.wedged) return null;
    try {
      final value = await (_player.platform as dynamic)?.getProperty(key);
      if (value is String && value.isNotEmpty) return value;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Audit fix (standard high-quality): public version of
  /// [_setMpvProperty]. The player_provider live-apply paths need
  /// to set subtitle layout properties without going through a
  /// dedicated method per knob. Always-non-throwing.
  Future<void> setMpvProperty(String key, String value) async {
    await _setMpvProperty(key, value);
  }

  /// Audit fix (Phase 4 #15): loudness levelling on or off (Settings →
  /// Audio). It was libavfilter's `dynaudnorm` through mpv's `af`, best
  /// effort — and this build has no such filter.
  Future<void> setLoudnessNormalization(bool enabled) async {
    // FOUND 27 Nov 2026: this libmpv's libavfilter has no `dynaudnorm`
    // (nor any compressor) — read from libmpv.so — so the filter set
    // here never acted. The levelling is DynamicsProcessing's now, on libmpv's
    // audio session (gentler than Night mode, which wins when both are on).
    _level = enabled;
    await _applyDynamics();
  }

  @override
  bool get isInitialized => _initialized;

  // === Streams ===
  @override
  Stream<Duration> get positionStream =>
      _live((p) => p.stream.position, exo: (e) => e.positionStream);

  @override
  Stream<Duration> get durationStream =>
      _live((p) => p.stream.duration, exo: (e) => e.durationStream);

  @override
  Stream<bool> get playingStream =>
      _live((p) => p.stream.playing, exo: (e) => e.playingStream);

  @override
  Stream<bool> get bufferingStream =>
      _live((p) => p.stream.buffering, exo: (e) => e.bufferingStream);

  @override
  Stream<Duration> get bufferedStream =>
      _live((p) => p.stream.buffer, exo: (e) => e.bufferedStream);

  @override
  Stream<List<AudioTrackInfo>> get audioTracksStream => _live(
        (p) => p.stream.tracks.map(
          (tracks) => tracks.audio.map(_mapAudio).toList(),
        ),
        // A catalogue film: the ladder's own (♪ said "no audio tracks"
        // there until 27 Nov 2026), the list it has now first.
        exo: _exoAudioTracks,
      );

  static Stream<List<AudioTrackInfo>> _exoAudioTracks(ExoEngine e) async* {
    if (e.audioTracks.isNotEmpty) yield e.audioTracks;
    yield* e.audioTracksStream;
  }

  @override
  Stream<List<SubtitleTrackInfo>> get subtitleTracksStream =>
      _live((p) => p.stream.tracks).map(
        (tracks) => tracks.subtitle.map(_mapSubtitle).toList(),
      );

  @override
  Stream<List<VideoTrackInfo>> get videoTracksStream =>
      _live((p) => p.stream.tracks).map(
        (tracks) => tracks.video.map(_mapVideo).toList(),
      );

  @override
  Stream<double> get volumeStream =>
      _live((p) => p.stream.volume).map((v) => v / 100.0);

  @override
  Stream<double> get rateStream => _live((p) => p.stream.rate);

  /// Called with whatever libmpv says went wrong, if anyone is listening.
  ///
  /// TikTok playback has now been "fixed" four times without anybody once
  /// reading the player's own account of the failure — it went to a snackbar
  /// that vanishes and nowhere else. Unmasking the extractor's warnings found
  /// the JavaScript runtime in a single round; this is the same instrument
  /// one layer further down.
  static void Function(String message)? onPlaybackError;

  @override
  Stream<String?> get errorStream =>
      _live<String>((p) => p.stream.error,
              // An error before the first picture, with libmpv to fall
              // back to, is handled here ([_ladderFailed]), not reported.
              exo: (x) => x.errorStream
                  .where((_) => _ladderShown || _armedLadders[_ladderUri]?.fallback == null)
                  .map((m) => m ?? ''))
          .map<String?>((e) {
        if (e.isEmpty) return null;
        // A FLOOD IS ONE EVENT, NOT A THOUSAND. This runs on the UI thread
        // for every error line libmpv logs; a decoder chewing through bad
        // data logs one per packet, as fast as it can read them, and running
        // the full handler each time is what froze the app (2026-10-03).
        final verdict = _errGate.admit(e);
        if (verdict == ErrorVerdict.repeat) return null;
        final summary = _errGate.takeSummary();
        if (summary != null) PlaybackLog.add(summary);
        if (verdict == ErrorVerdict.storm) {
          // Stopped AT THE SOURCE. Pausing is not enough — the decoder keeps
          // pulling packets to fill its queue while paused, and every one of
          // them fails and logs again. `stop` is an async command: it is
          // queued, not waited for, so this costs the UI thread nothing.
          PlaybackLog.add('decoder flood: "${e.length > 80 ? e.substring(0, 80) : e}" '
              '${_errGate.stormAt}+ times in ${_errGate.window.inSeconds}s -> file stopped');
          unawaited(_player.stop().catchError((_) {}));
          if (!_floodCtl.isClosed) _floodCtl.add(e);
          return null;
        }
        // v1.63: into the persistent trail as well. Every libmpv error was
        // going only to whatever UI happened to be listening, so an error
        // that arrived just before a crash left no record at all — and the
        // moment right before a crash is the only moment that matters.
        PlaybackLog.add('mpv error: ${e.length > 160 ? e.substring(0, 160) : e}');
        // A complaint about an OPTION is not a playback failure, and showing
        // it as one is worse than showing nothing: it appears over a picture
        // that is playing correctly, so the next time the box appears for a
        // real reason it has already been taught to be ignored. Logged
        // above, dropped here — the trail keeps it, the viewer never sees it.
        if (isMpvConfigComplaint(e)) return null;
        try {
          onPlaybackError?.call(e);
        } catch (_) {
          // Reporting a failure must never become one.
        }
        return e;
      });

  @override
  Stream<void> get firstPictureStream => _pictureCtl.stream;

  @override
  Stream<bool> get completedStream =>
      _live((p) => p.stream.completed, exo: (e) => e.completedStream);

  // === Sync getters ===
  @override
  Duration get position => _position;

  @override
  Duration get duration => _duration;

  @override
  bool get isPlaying => _isPlaying;

  // === Lifecycle ===
  /// Headers to attach to the next open of one specific URL.
  ///
  /// A deliberate handoff rather than another parameter threaded through the
  /// player UI: opening a video passes through the route, the screen, the
  /// provider and two controllers, and widening all of them for a case that
  /// only the downloader produces would put a rarely-used argument into the
  /// most-used path in the app. Claimed by the first playback that matches
  /// and released when playback moves on, so it cannot leak onto an
  /// unrelated file — which the previous single-stage version described
  /// but did not actually do.
  /// PENDING arming: set by [attachHeaders], cleared the moment a playback
  /// claims it. Host-matched inside a short window, purely to survive a
  /// redirect between the URL the downloader resolved and the one libmpv
  /// actually opens.
  static String? _headerHost;
  static Map<String, String>? _headerValues;
  static DateTime? _headerAt;

  /// Headers a URL always needs, whoever opens it — set once at start-up.
  ///
  /// For the stream Worker's granted URLs (`StreamDoor.headersFor`): they are
  /// played through the app's own proxy, which sends the install id itself,
  /// but when that proxy cannot start the player is handed the URL directly,
  /// and a bound token then needs the id from mpv instead. A hook rather than
  /// an import so this service does not depend on the Video Hub.
  static Map<String, String> Function(String uri)? standingHeadersFor;

  /// LIVE headers: the arming above, once a playback has claimed it, bound to
  /// the exact URI that claimed it.
  ///
  /// The two-stage design fixes two faults the single-stage one had, both of
  /// which the doc above already claimed were handled:
  ///
  ///   * **Leakage.** A host match with no consumption meant any OTHER video
  ///     opened from the same host within the window inherited the
  ///     downloader's headers — cookies included. Claiming the arming ends it,
  ///     so a second playback gets nothing.
  ///   * **Silent loss on retry.** The window expired on wall-clock time, so a
  ///     reconnect more than a minute into a film reopened the URL with no
  ///     headers and failed for a reason nothing reported. Live headers are
  ///     keyed on the URI, not the clock, so a retry of the SAME stream keeps
  ///     them for as long as it is the thing playing.
  static String? _liveHeaderUri;
  static Map<String, String>? _liveHeaderValues;

  /// How long a PENDING arming survives before a playback claims it.
  static const Duration _headerWindow = Duration(seconds: 60);

  /// Called just before handing a streamed URL to the player.
  ///
  /// Matched on HOST inside a short window rather than on the exact URL
  /// string. Exact matching looked tidier and was too brittle: the string that
  /// reaches [open] has travelled through a route, a screen and two
  /// controllers, and any one of them normalising a character means the
  /// headers are silently dropped — which is indistinguishable from never
  /// having attached them. Host plus a one-minute window cannot leak onto an
  /// unrelated file and cannot miss the one it was meant for.
  static void attachHeaders(String uri, Map<String, String> headers) {
    if (headers.isEmpty) {
      _headerHost = null;
      _headerValues = null;
      _headerAt = null;
      return;
    }
    _headerHost = Uri.tryParse(uri)?.host;
    _headerValues = Map<String, String>.of(headers);
    _headerAt = DateTime.now();
  }

  /// Headers for [uri], claiming a pending arming if one applies.
  ///
  /// Order matters: the live binding is checked FIRST, so a reconnect of the
  /// stream that is already playing keeps its headers however long the film
  /// has been running. Only then is a pending arming considered — and taking
  /// it clears it, so it can never be applied to a second video.
  static Map<String, String>? _claimHeadersFor(String uri) {
    if (_liveHeaderUri == uri) return _liveHeaderValues;

    final Map<String, String>? values = _headerValues;
    final String? host = _headerHost;
    final DateTime? at = _headerAt;
    if (values == null || host == null || at == null) return null;
    if (DateTime.now().difference(at) > _headerWindow) {
      _headerHost = null;
      _headerValues = null;
      _headerAt = null;
      return null;
    }
    if (Uri.tryParse(uri)?.host != host) return null;

    // Claim it: the arming becomes this stream's live headers and stops being
    // available to anything else.
    _liveHeaderUri = uri;
    _liveHeaderValues = values;
    _headerHost = null;
    _headerValues = null;
    _headerAt = null;
    return values;
  }

  /// Drops the live binding when playback moves to a different stream.
  ///
  /// Called from [open] rather than from a caller, because [open] is the only
  /// place that knows a different video has started.
  static void _releaseLiveHeadersUnless(String uri) {
    if (_liveHeaderUri != null && _liveHeaderUri != uri) {
      _liveHeaderUri = null;
      _liveHeaderValues = null;
    }
  }

  /// Addresses never to be opened as they are: set at start-up to "a sealed
  /// object's own address" (main.dart, docs/MEDIA_ENCRYPTION.md), so this
  /// file needs nothing from the catalogue.
  static bool Function(String uri)? refusesUri;

  @override
  Future<void> open(String uri, {Duration? startAt, bool autoplay = true}) async {
    // THE LAST GUARD: a sealed object's own address is never played — its
    // bytes are noise without the proxy's unseal gateway. Every caller
    // routes it through the proxy first; this says so if one ever does not.
    if (refusesUri?.call(uri) ?? false) {
      PlaybackLog.add('refused: a sealed object handed to the player directly');
      throw StateError('a sealed object is opened through the local proxy only');
    }
    if (ExoEngine.isLadder(uri)) {
      await _openLadder(uri, startAt: startAt, autoplay: autoplay);
      return;
    }
    if (_armedFiles.containsKey(uri) && !_filesOnMpv.contains(uri)) {
      await _openLadder(uri, startAt: startAt, autoplay: autoplay, progressive: true);
      return;
    }
    if (_exoActive) await _leaveLadder();
    // NOTHING OF THE FILE BEFORE (14 Nov 2026). The position and length are
    // the engine's that played last — after a ladder film, ExoPlayer's, which
    // libmpv's idle player never writes over until the new file reports its
    // own. The start check below then read the old film's 650 s as where
    // this one began ("open began at 650s, not 491s - jumping there": a
    // needless seek inside the open), and the five-second resume save could
    // have written that 650 s against the new film.
    _position = Duration.zero;
    _duration = Duration.zero;
    // The file whose pack, if any, the seek bar reads ([armFilePack]).
    _fileUri = uri;
    // v1.61 — the single most valuable breadcrumb there is. The process has
    // been dying during playback, and the scheme of what is being opened
    // (file / adb / content / http) is the first thing that separates the
    // candidates. The full path is NOT recorded: it can name a private file
    // and the trail is copied out to be shared.
    PlaybackLog.add(
      'open scheme=${_schemeOf(uri)} len=${uri.length} '
      'hwdec=$_currentHwdec start=${startAt?.inSeconds ?? 0}s '
      'autoplay=$autoplay',
    );
    // Release a binding held for a DIFFERENT stream before claiming, so
    // headers never outlive the playback they were armed for.
    _releaseLiveHeadersUnless(uri);
    final Map<String, String>? claimed = _claimHeadersFor(uri);
    final standing = standingHeadersFor?.call(uri) ?? const <String, String>{};
    final Map<String, String>? headers = standing.isEmpty
        ? claimed
        : <String, String>{...?claimed, ...standing};
    // Always reattach video before loading anything.
    //
    // Without this, a file opened while the player happened to be in
    // background-audio mode would load with `vid=no` still in force and play
    // with no picture at all — and nothing in the foreground path would ever
    // put it back, because the reattach is driven by a lifecycle transition
    // that already happened.
    // v1.52: this used to restore only `vid`, which left `vo=null` in force —
    // a file opened out of background-audio mode would then play with sound
    // and no picture, permanently. [_reattachVideo] restores both.
    await _reattachVideo(seekToResync: false);
    // mpv's own "begin this file at time T" mechanism.
    //
    // Seeking after open() is a race: Player.open() issues `loadfile` and
    // returns before the demuxer has the file open, so a seek sent right
    // afterwards can arrive too early and be dropped. `start` is read by mpv
    // as part of LOADING the file, so the demuxer begins there — no race, and
    // no window where frame 0 is decoded and shown before the jump.
    //
    // HANDED TO MEDIA_KIT AS [mk.Media.start], NOT ONLY WRITTEN HERE. Its
    // open() stops the file that is playing first, and its `on_unload` hook
    // then resets `start` to `none`; it writes [mk.Media.start] back in its
    // `on_load` hook, for the new file. So a property written here survived
    // only an open with nothing playing — the first one — and every REOPEN
    // began at 00:00: a quality change, a step down, a climb, a reconnect,
    // the full-probe retry. Reported from the field on 1.64.68 as "change
    // the quality and five seconds later it starts again from the
    // beginning" (the five seconds were the warm switch's fetch).
    //
    // Still written here on every open, so a value set for one file can
    // never leak into the next one on a path media_kit leaves alone.
    _openGen++;
    _lastUserSeekAt = null;
    _scrubbing = false;
    final begin = (startAt != null && startAt > Duration.zero) ? startAt : null;
    await _setMpvProperty(
      'start',
      begin != null ? (begin.inMilliseconds / 1000).toStringAsFixed(3) : '0',
    );
    // v1.63 — the open is bracketed so a crash can be placed on one side of
    // it or the other. `open` returned but no `open ok` line means the
    // process died INSIDE libmpv's load, which is a completely different
    // suspect from dying afterwards during decode or render. Without the
    // bracket both look identical in the trail.
    try {
      _armPlaybackLimit(uri);
      _errGate.reset();
      await _player.open(mediaFor(uri, headers: headers, begin: begin),
          play: autoplay);
      PlaybackLog.add('open ok');
    } catch (e) {
      PlaybackLog.add('open FAILED: $e');
      rethrow;
    }
    // CHECKED, NOT ASSUMED. `start` should have landed the file at [begin];
    // once it is playing, look, and only if it began somewhere else jump
    // there. The old belt-and-braces was a blind keyframe seek sent straight
    // after open(): it raced the load (and was dropped exactly when it was
    // needed), and when it did land it moved a correct start back to the
    // keyframe before it — up to two seconds the viewer saw twice.
    if (begin != null) unawaited(_confirmStart(begin, _openGen));
  }

  /// The open generation ([_openGen]) whose ladder open last took ExoPlayer:
  /// a ladder let go meanwhile leaves the engine to it ([_leaveLadder]).
  int _exoGen = -1;

  /// A ladder's master playlist, on ExoPlayer (see [playingLadder]).
  Future<void> _openLadder(String uri,
      {Duration? startAt, bool autoplay = true, bool progressive = false}) async {
    // libmpv's start check for the file before this one has nothing to check.
    _openGen++;
    _exoGen = _openGen;
    final onMpv = _ladderOnMpv[uri];
    if (onMpv != null) {
      if (_exoActive) await _leaveLadder();
      await open(onMpv, startAt: startAt, autoplay: autoplay);
      return;
    }
    final armed = _armedLadders[uri];
    // This arm's first open: a film from where it was left is one too.
    final firstOpen = startOnResume && armed != null && !armed.opened;
    armed?.opened = true;
    PlaybackLog.add(progressive
        ? 'open file (exo) start=${startAt?.inSeconds ?? 0}s autoplay=$autoplay'
        : 'open ladder (exo) start=${startAt?.inSeconds ?? 0}s '
            'autoplay=$autoplay rung=${armed?.target ?? 'auto'} first=${armed?.start ?? '-'}');
    final e = _exo ??= await ExoEngine.create();
    if (e == null) {
      PlaybackLog.add('open ladder: no ExoPlayer on this build');
      await _ladderFailed(uri, startAt: startAt, autoplay: autoplay);
      return;
    }
    _ladderUri = uri;
    _ladderShown = false;
    if (!_exoActive) {
      _exoActive = true;
      _bindLadderEngine(e);
    }
    // libmpv lets go of the decoder and the sound — AFTER the streams have
    // moved to ExoPlayer. Its stop says "not buffering", and heard by the
    // player screen that was the first frame of a film that had not loaded:
    // every ladder start in the device lab read ~0.9 s to a picture, then a
    // "stall" of 2-5 s with nothing in hand (runs 42365863693, 42367973983),
    // and the wait was called a slow connection at 3 s instead of an open.
    try {
      await _player.stop();
    } catch (_) {}
    _position = startAt ?? Duration.zero;
    // The viewer's volume (a boost above 100 % too) and speed carry over.
    await e.volume((_volumePct / 100).clamp(0.0, 4.0));
    // ♪'s choices too: the delay, Stereo mode, Night mode (the engine
    // keeps them across its players); Disable is the player's own, set
    // again once it has its tracks.
    await e.audioDelay(_audioDelayMs);
    await e.stereo(_stereoMode);
    await e.night(_night);
    try {
      final rate = _player.state.rate;
      if (rate > 0 && rate != 1.0) await e.rate(rate);
    } catch (_) {}
    final ok = await e.open(uri,
        startAt: startAt,
        autoplay: autoplay,
        // (♪'s Disable, below, once the player exists.)
        target: armed?.target,
        maxHeight: armed?.maxHeight,
        kbps: networkKbps?.value ?? armed?.kbps,
        // Only the film's first open starts on the warmed rung; a reopen
        // (a reconnect) is Auto's from the start. A RESUME IS A FIRST OPEN
        // TOO (19 Nov 2026): told apart by its start time, a film opened
        // from Continue watching never started on the rung the app chose
        // and warmed — Auto picked one from the meter (360p with nothing
        // measured, 720p on the owner's 2592 kbps), whose index had not
        // been read, and the first segment waited for it behind the start
        // rung's (device lab S1 44534768953: playlist 1.4 s, picture
        // 4.2 s; the owner's 579 s resume 2078 ms).
        start: firstOpen || startAt == null || startAt == Duration.zero ? armed?.start : null,
        rungs: armed?.rungs ?? const <int, int>{},
        progressive: progressive);
    if (!ok) {
      await _ladderFailed(uri, startAt: startAt, autoplay: autoplay);
      return;
    }
    if (_audioOff) await e.setAudioOff(true);
    PlaybackLog.add('open ok');
  }

  /// ExoPlayer could not start this ladder: the start rung on libmpv, the
  /// way every film played before it, and the same for the rest of the
  /// film. With no rung to fall back to, the failure is the player's to
  /// report.
  Future<void> _ladderFailed(String uri, {Duration? startAt, bool autoplay = true}) async {
    if (_ladderFallingBack) return;
    // One file that ExoPlayer would not play: the same file on libmpv, as
    // every Original played before.
    if (_armedFiles.containsKey(uri)) {
      _filesOnMpv.add(uri);
      PlaybackLog.add('file on ExoPlayer failed: the same file on libmpv');
      _ladderFallingBack = true;
      try {
        if (_exoActive) await _leaveLadder();
        await open(uri, startAt: startAt, autoplay: autoplay);
      } finally {
        _ladderFallingBack = false;
      }
      return;
    }
    final fallback = _armedLadders[uri]?.fallback;
    if (fallback == null) throw StateError('ExoPlayer could not open the ladder');
    _ladderFallingBack = true;
    try {
      final single = await fallback();
      if (single == null) throw StateError('ExoPlayer could not open the ladder');
      PlaybackLog.add('ladder on ExoPlayer failed: the start rung on libmpv');
      _ladderOnMpv[uri] = single;
      if (_exoActive) await _leaveLadder();
      await open(single, startAt: startAt, autoplay: autoplay);
    } finally {
      _ladderFallingBack = false;
    }
  }

  void _bindLadderEngine(ExoEngine e) {
    for (final s in _exoSubs) {
      unawaited(s.cancel());
    }
    _unbindRung();
    void rung() => rungOnScreen.value = e.rungOnScreen.value;
    e.rungOnScreen.addListener(rung);
    _rungListener = () => e.rungOnScreen.removeListener(rung);
    rungOnScreen.value = e.rungOnScreen.value;
    _exoSubs
      ..clear()
      ..add(e.positionStream.listen((p) => _position = p))
      ..add(e.durationStream.listen((d) => _duration = d))
      ..add(e.playingStream.listen((p) => _isPlaying = p))
      ..add(e.firstFrameStream.listen((_) {
        _ladderShown = true;
        _picture();
      }))
      ..add(e.errorStream.listen((_) {
        final uri = _ladderUri;
        if (_ladderShown || uri == null) return;
        // Before the first picture: libmpv takes over, at the same moment.
        unawaited(_ladderFailed(uri, startAt: _position, autoplay: true)
            .catchError((Object _) {}));
      }));
    final kbps = networkKbps;
    if (kbps != null) {
      void push() {
        final v = kbps.value;
        if (v != null && v > 0 && _exoActive) unawaited(e.bandwidth(v));
      }

      _kbpsListener = push;
      kbps.addListener(push);
    }
    // Every live stream re-binds to the engine now playing.
    if (!_engineGenCtl.isClosed) _engineGenCtl.add(_engineGen);
    _ladderView.value = true;
  }

  void _unbindRung() {
    _rungListener?.call();
    _rungListener = null;
    rungOnScreen.value = null;
  }

  Future<void> _leaveLadder() async {
    // A LADDER OPENED WHILE THIS ONE LETS GO IS NOT THIS ONE'S (14 Nov 2026).
    // The cancels below are awaited; a screen's stop that met the next
    // screen's open there iterated the listener list the new film was being
    // bound to (a concurrent modification), cleared the new film's listeners
    // after it, and stopped the new film. Now the list is taken whole before
    // the first await, and a newer open ([_openGen]) keeps its engine going.
    final gen = _openGen;
    _exoActive = false;
    _unbindRung();
    _ladderView.value = false;
    _ladderUri = null;
    final l = _kbpsListener;
    if (l != null) networkKbps?.removeListener(l);
    _kbpsListener = null;
    final subs = List<StreamSubscription<Object?>>.of(_exoSubs);
    _exoSubs.clear();
    for (final s in subs) {
      await s.cancel();
    }
    if (gen != _openGen) {
      // Only a newer LADDER open has the engine; a newer libmpv open (a
      // file, an Original) does not, and ExoPlayer would keep the old
      // film's source and connections meanwhile (release review, 20 Nov).
      if (_exoGen == _openGen) {
        PlaybackLog.add('ladder let go: a newer open has the engine - not stopped');
        return;
      }
      PlaybackLog.add('ladder let go: a newer open is on libmpv - ExoPlayer stopped');
      await _exo?.stop();
      return;
    }
    await _exo?.stop();
    if (!_engineGenCtl.isClosed) _engineGenCtl.add(_engineGen);
  }

  /// What [open] hands media_kit: the address, its headers, and where to
  /// begin — as [mk.Media.start], the one place a start survives a reopen
  /// (test/media_kit_reopen_start_test.dart holds media_kit to that).
  @visibleForTesting
  static mk.Media mediaFor(String uri,
          {Map<String, String>? headers, Duration? begin}) =>
      mk.Media(uri, httpHeaders: headers, start: begin);

  /// Once the file opened with [begin] is playing, make sure it is there.
  ///
  /// Gives up on a newer open, on a viewer's own jump (theirs wins), and on
  /// a file that never reports a length. Three seconds of slack: a start
  /// lands on the keyframe before [begin], two seconds at most on the
  /// streaming ladder.
  Future<void> _confirmStart(Duration begin, int gen) async {
    final until = DateTime.now().add(const Duration(seconds: 20));
    DateTime? knownAt;
    while (DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (gen != _openGen || _lastUserSeekAt != null) return;
      if (_duration <= Duration.zero) continue;
      knownAt ??= DateTime.now();
      // A position, or a moment for one to arrive after the length did.
      if (_position > Duration.zero ||
          DateTime.now().difference(knownAt) > const Duration(seconds: 2)) {
        break;
      }
    }
    if (gen != _openGen || _lastUserSeekAt != null) return;
    if (_duration <= Duration.zero || begin >= _duration) return;
    final off = _position - begin;
    if (off.abs() <= const Duration(seconds: 3)) return;
    PlaybackLog.add('open began at ${_position.inSeconds}s, not '
        '${begin.inSeconds}s - jumping there');
    try {
      await _player.seek(begin);
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    // Audit fix: cancel cached-value subscriptions BEFORE disposing
    // _player, so onDone callbacks (if any) don't fire on an
    // already-disposed instance.
    _dragQuiet?.cancel();
    _dragQuiet = null;
    // The pack's header read in [packHeaderAfter]: not for a disposed player.
    _headerSoon?.cancel();
    _headerSoon = null;
    await _positionSub?.cancel();
    await _durationSub?.cancel();
    await _playingSub?.cancel();
    await _paramsSub?.cancel();
    await _logSub?.cancel();
    _positionSub = null;
    _durationSub = null;
    _playingSub = null;
    _paramsSub = null;
    _logSub = null;
    // AUDIT FIX (v1.55) — the detach watchdog added in v1.54 was never
    // cancelled here, so a service torn down while backgrounded left a
    // periodic timer writing properties to a disposed player.
    _bgReassertTimer?.cancel();
    _bgReassertTimer = null;
    _heartbeat?.cancel();
    _heartbeat = null;
    await _limitSub?.cancel();
    _limitSub = null;
    // Invalidate any surface transition still part-way through its awaits, so
    // it abandons itself instead of writing into a player that is about to be
    // destroyed. Same reasoning as the fade generation below.
    _surfaceGen++;
    _videoDetached = false;
    // Kill any in-flight volume ramp so it can't write to a dead player.
    _fadeGen++;
    if (_exoActive) await _leaveLadder();
    await _exo?.release();
    _exo = null;
    await _labMpvPosSub?.cancel();
    _labMpvPosSub = null;
    await _labMpvParamsSub?.cancel();
    _labMpvParamsSub = null;
    await _player.dispose();
    _initialized = false;
    anyInitialized = false;
    // Allow a later initialize() to rebuild the engine instead of handing
    // back the resolved Future of the instance we just tore down.
    _initFuture = null;
  }

  // === Playback control ===
  @override
  Future<void> play() async {
    if (_exoActive) {
      await _exo?.play();
      return;
    }
    await _player.play();
  }

  @override
  Future<void> pause() async {
    if (_exoActive) {
      await _exo?.pause();
      return;
    }
    await _player.pause();
  }

  @override
  Future<void> playOrPause() async {
    if (_exoActive) {
      await (_isPlaying ? _exo?.pause() : _exo?.play());
      return;
    }
    await _player.playOrPause();
  }

  @override
  Future<void> stop() async {
    _headerSoon?.cancel();
    if (_exoActive) {
      await _leaveLadder();
      return;
    }
    _fileUri = null;
    await _player.stop();
  }

  @override
  Future<void> seek(Duration to) async {
    _lastUserSeekAt = DateTime.now();
    if (_exoActive) {
      final far = (to - _position).abs() > _farSeek;
      _position = to;
      await _exo?.seek(to, fast: far, picture: far ? _landingFor(to) : null);
      return;
    }
    await _player.seek(_clampToPlayable(to));
  }

  /// A jump longer than this lands on the nearest keyframe on the ladder
  /// engine ([ExoEngine.seek]); a double tap's ten seconds stays exact.
  static const Duration _farSeek = Duration(seconds: 10);

  /// See [VideoPlayerService.frameStep].
  ///
  /// Playback is paused first because a frame-step on a playing file is
  /// meaningless — mpv pauses anyway, and doing it here keeps our own
  /// `isPlaying` state honest instead of letting it drift out of sync with
  /// the engine.
  @override
  Future<void> frameStep({bool forward = true}) async {
    try {
      await _player.pause();
    } catch (_) {}
    final ok = await _sendMpvCommand(
      forward ? ['frame-step'] : ['frame-back-step'],
    );
    if (!ok) {
      PlaybackLog.add('frameStep unsupported by this media_kit build');
    }
  }

  /// Send a raw libmpv command.
  ///
  /// media_kit exposes `NativePlayer` behind a `dynamic` platform object and
  /// the exact signature has moved between versions, so this is written the
  /// same defensive way as [_setMpvProperty]: try, and report false rather
  /// than throw into the caller. Nothing in the app depends on the command
  /// succeeding.
  Future<bool> _sendMpvCommand(List<String> args) async {
    try {
      await (_player.platform as dynamic)?.command(args);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> seekRelative(Duration delta) async {
    // Clamped by [clampSeekTarget], which knows the difference between a
    // duration of zero and a duration that is not known yet. The arithmetic
    // used to live here and did not: every +10 s tapped in the first moment
    // of a file — before the demuxer had reported a length — landed on 00:00,
    // and on a stream with no length at all it landed there every time.
    _lastUserSeekAt = DateTime.now();
    final target = clampSeekTarget(
      current: _position,
      delta: delta,
      duration: _duration,
    );
    if (_exoActive) {
      final far = (target - _position).abs() > _farSeek;
      _position = target;
      await _exo?.seek(target, fast: far, picture: far ? _landingFor(target) : null);
      return;
    }
    await _player.seek(_clampToPlayable(target));
  }

  // === Audio ===
  /// The volume libmpv is *supposed* to be at, on libmpv's own 0..400 scale.
  ///
  /// AUDIT FIX — this used to be implicit, and three callers disagreed about
  /// it. `setAudioGain(2.0)` writes volume=200 for the audio booster, but
  /// `fadeInVolume()` hard-coded a ramp to 100, so the first seek after
  /// enabling the booster silently halved the sound and never restored it.
  /// Tracking the intended level in one place means every ramp ends exactly
  /// where the user's settings say it should.
  double _volumePct = 100.0;

  /// Generation counter for [fadeInVolume]. Each new ramp invalidates the
  /// previous one. Without this, scrubbing the seek bar with "fade in on
  /// seek" enabled spawned one 12-step ramp per throttled seek — up to ~16 a
  /// second — all writing `volume` in interleaved order, which is audible as
  /// a wobble rather than a fade.
  int _fadeGen = 0;

  @override
  Future<void> setVolume(double volume) {
    _volumePct = volume.clamp(0.0, 1.0) * 100;
    _fadeGen++; // an explicit volume set wins over any running ramp
    if (_exoActive) _exo?.volume(volume.clamp(0.0, 1.0));
    return _player.setVolume(_volumePct);
  }

  /// Mute without disturbing the volume level.
  ///
  /// AUDIT FIX — muting used to be implemented by writing 0 to BOTH the
  /// device's system media volume and libmpv's volume. That changed the
  /// phone's global media volume (it stayed changed after leaving the app)
  /// and, because unmute restored a 0..1 value, it also wiped any audio
  /// boost. libmpv's own `mute` property is the correct primitive: it is
  /// instant, scoped to this player, and leaves `volume` untouched.
  Future<void> setMuted(bool muted) =>
      _setMpvProperty('mute', muted ? 'yes' : 'no');

  /// Phase 45 (audit refined, build 63): MX Player V3's
  /// `audio_fade_in_on_start` + `audio_fade_in_on_seek`. Actual
  /// implementation: ramp the libmpv volume from 0 → [targetPct] over
  /// ~600 ms using small periodic steps. Called from the player
  /// provider AFTER play() / seek() so the audio softly comes in
  /// instead of slamming on at full volume.
  ///
  /// [targetPct] is 0..100 (libmpv's native scale). 100 = current
  /// system master volume (libmpv volume is independent of system).
  Future<void> fadeInVolume({
    double? targetPct,
    Duration duration = const Duration(milliseconds: 600),
  }) async {
    // Default to the level the user's settings actually call for (which is
    // >100 when the audio booster is on), never a hard-coded 100.
    final target = (targetPct ?? _volumePct).clamp(0.0, 400.0);
    final gen = ++_fadeGen;
    const steps = 12;
    final stepMs = (duration.inMilliseconds / steps).round();
    for (var i = 1; i <= steps; i++) {
      // A newer ramp (or an explicit setVolume / setAudioGain) started —
      // abandon this one instead of fighting it.
      if (gen != _fadeGen) return;
      final pct = (target * i / steps).clamp(0.0, 400.0);
      try {
        await _player.setVolume(pct);
      } catch (_) {
        // If libmpv isn't ready, abort the ramp and let the user hear
        // audio at full volume — better than silent failure.
        return;
      }
      await Future.delayed(Duration(milliseconds: stepMs));
    }
    // Land exactly on the intended level; the stepped arithmetic above can
    // leave a rounding gap on the final step.
    if (gen == _fadeGen) {
      try {
        await _player.setVolume(target);
      } catch (_) {}
    }
  }

  /// The sleep timer's fade: the level falls evenly in decibels, from the
  /// current level to −40 dB, over [duration], then the caller pauses. An
  /// even fall in amplitude is heard as nothing much and then a sudden drop;
  /// an even fall in decibels is heard as an even fade (Pocket Casts' sleep
  /// timer, docs/player_playback_modes.md). The volume setting itself is not
  /// touched — [restoreVolume] puts the level back.
  Future<void> fadeOutVolume(Duration duration) async {
    final from = _volumePct;
    final gen = ++_fadeGen;
    const steps = 25;
    final stepMs = math.max(20, duration.inMilliseconds ~/ steps);
    for (var i = 1; i <= steps; i++) {
      if (gen != _fadeGen) return;
      final pct = from * math.pow(10, (-40.0 * i / steps) / 20);
      try {
        await _player.setVolume(pct.toDouble());
      } catch (_) {
        return;
      }
      await Future.delayed(Duration(milliseconds: stepMs));
    }
  }

  /// Back to the level the volume setting calls for, ending any fade.
  Future<void> restoreVolume() async {
    ++_fadeGen;
    try {
      await _player.setVolume(_volumePct);
    } catch (_) {}
  }

  @override
  Future<void> setAudioTrack(AudioTrackInfo track) async {
    if (_exoActive) {
      if (_audioOff) await setAudioDisabled(false);
      await _exo?.audioTrack(track.id);
      return;
    }
    // A track chosen is sound again (Disable off).
    _audioOff = false;
    final tracks = _player.state.tracks.audio;
    final mkTrack = tracks.firstWhere(
      (t) => t.id == track.id,
      orElse: () => mk.AudioTrack.auto(),
    );
    await _player.setAudioTrack(mkTrack);
  }

  // === Speed ===
  @override
  Future<void> setRate(double rate) async {
    if (_exoActive) await _exo?.rate(rate);
    await _player.setRate(rate);
  }

  // === Subtitle ===
  @override
  Future<void> setSubtitleTrack(SubtitleTrackInfo? track) async {
    if (track == null) {
      await _player.setSubtitleTrack(mk.SubtitleTrack.no());
      return;
    }
    final tracks = _player.state.tracks.subtitle;
    final mkTrack = tracks.firstWhere(
      (t) => t.id == track.id,
      orElse: () => mk.SubtitleTrack.auto(),
    );
    await _player.setSubtitleTrack(mkTrack);
  }

  @override
  Future<void> loadExternalSubtitle(String path) async {
    await _player.setSubtitleTrack(mk.SubtitleTrack.uri(path));
  }

  @override
  Future<void> setSubtitleDelay(Duration delay) async {
    final seconds = delay.inMilliseconds / 1000.0;
    await _setMpvProperty('sub-delay', seconds.toString());
  }

  @override
  Future<void> setSubtitleSize(double size) async {
    // libmpv sub-font-size is in points (default 55).
    await _setMpvProperty('sub-font-size', size.toStringAsFixed(0));
  }

  // === Phase 45: powerful-player extensions ===

  /// Switch the libmpv hardware-decoder strategy.
  ///
  /// Valid values:
  /// * `'auto-safe'` (default) — HW with safe SW fallback. Recommended.
  /// * `'auto'` — HW with eager fallback. Faster on flagship devices.
  /// * `'no'` — pure software. Highest compatibility, more CPU.
  /// * `'mediacodec'` — Android MediaCodec only.
  /// * `'mediacodec-copy'` — MediaCodec + frame copy (rare codecs).
  /// Scheme only, never the path — see the note in [open].
  static String _schemeOf(String uri) {
    final i = uri.indexOf(':');
    if (i <= 0 || i > 12) return 'path';
    return uri.substring(0, i);
  }

  Future<void> setHardwareDecoder(String mode) async {
    if (_currentHwdec == mode) return;
    PlaybackLog.add('hwdec -> $mode');
    // Cache only on success. A device whose driver refuses `auto` leaves
    // libmpv on its previous decoder; recording the requested value anyway
    // would make every later attempt at the same mode a no-op, so the user
    // could never get back to it — the switch would appear permanently stuck.
    if (await _setMpvProperty('hwdec', mode)) {
      _currentHwdec = mode;
    }
  }

  /// Snappy-scrub support. While the user is dragging the seek bar,
  /// PlayerProvider calls this with [precise]=false to switch libmpv to
  /// keyframe-only seeking, so each throttled preview jump lands
  /// instantly (no decode-to-exact-frame work that would otherwise show
  /// a buffering spinner). On release it calls [precise]=true to restore
  /// the 'absolute' baseline and then performs one exact seek to the
  /// final position. Cheap single-property writes; always non-throwing.
  Future<void> setPreciseSeek(bool precise) async {
    _scrubSession(!precise);
    // On the ladder engine a drag is ExoPlayer's scrubbing mode: frames as
    // fast as the decoder shows them, no buffering spinner per step.
    if (_exoActive) await _exo?.scrubbing(!precise);
    await _setMpvProperty('hr-seek', precise ? _restingSeekMode : 'no');
  }

  /// Update the subtitle border + shadow + color baseline. Each parameter
  /// is optional so the caller can change just one without disturbing
  /// the others.
  Future<void> setSubtitleStyle({
    String? color, // #AARRGGBB
    String? borderColor,
    double? borderSize,
    String? shadowColor,
    double? shadowOffset,
    String? font,
  }) async {
    if (color != null) await _setMpvProperty('sub-color', color);
    if (borderColor != null) {
      await _setMpvProperty('sub-border-color', borderColor);
    }
    if (borderSize != null) {
      await _setMpvProperty('sub-border-size', borderSize.toStringAsFixed(1));
    }
    if (shadowColor != null) {
      await _setMpvProperty('sub-shadow-color', shadowColor);
    }
    if (shadowOffset != null) {
      await _setMpvProperty(
          'sub-shadow-offset', shadowOffset.toStringAsFixed(1));
    }
    if (font != null) await _setMpvProperty('sub-font', font);
  }

  /// Phase 45 (audit refined, build 63): subtitle scale (size multiplier).
  /// MX Player V3 `tune_subtitle_scale` slider value. libmpv's
  /// `sub-scale` property accepts a float (1.0 = base size).
  Future<void> setSubtitleScale(double scale) async {
    final clamped = scale.clamp(0.1, 2.0);
    await _setMpvProperty('sub-scale', clamped.toStringAsFixed(2));
  }

  /// v1.63: subtitle vertical position, 0 (top) … 100 (bottom).
  ///
  /// Exposed at RUNTIME, not only as a startup setting. Moving a subtitle out
  /// from under a hardcoded caption burned into the video is something you
  /// discover you need in the middle of a scene, and until now it meant
  /// leaving the player for Settings and coming back.
  ///
  /// libmpv's `sub-pos` is a percentage measured from the TOP, which is the
  /// same convention as `IntSetting.subtitleVerticalPos`, so no inversion is
  /// needed here.
  Future<void> setSubtitleVerticalPos(int percent) async {
    final clamped = percent.clamp(0, 150);
    await _setMpvProperty('sub-pos', clamped.toString());
  }

  /// How the subtitle should look — every `sub-*` property this service
  /// has set, kept for the player's own subtitle layer.
  final ValueNotifier<SubtitleLook> subtitleLook =
      ValueNotifier<SubtitleLook>(const SubtitleLook());

  /// The subtitle lines as they change: [0] the main track's, [1] the
  /// secondary track's (empty when none).
  Stream<List<String>> get subtitleStream => _initialized
      ? _player.stream.subtitle
      : const Stream<List<String>>.empty();

  /// The subtitle lines on screen now, both tracks, as [subtitleStream].
  List<String> get subtitleLines {
    try {
      return _initialized ? _player.state.subtitle : const <String>[];
    } catch (_) {
      return const <String>[];
    }
  }

  /// The subtitle text on screen now (empty when none), from libmpv's
  /// `sub-text`. The player's subtitle gestures only act while there is one.
  List<String> get subtitleText {
    try {
      return _player.state.subtitle.where((l) => l.trim().isNotEmpty).toList();
    } catch (_) {
      return const <String>[];
    }
  }

  /// The video's own size in pixels, or null before it is known.
  Size? get videoSize {
    if (_exoActive) return _exo?.size;
    try {
      final w = _player.state.width, h = _player.state.height;
      if (w == null || h == null || w <= 0 || h <= 0) return null;
      return Size(w.toDouble(), h.toDouble());
    } catch (_) {
      return null;
    }
  }

  /// Jump to the next (+1) or previous (−1) subtitle line — MX's "subtitle
  /// scroll" gesture. libmpv's `sub-seek` seeks the video to that line.
  Future<bool> subSeek(int direction) =>
      _sendMpvCommand(<String>['sub-seek', direction >= 0 ? '1' : '-1']);

  /// libmpv's output volume in percent: 100 is the file's own level, above
  /// 100 is the audio booster's gain.
  @override
  double get outputVolumePct => _volumePct;

  /// Phase 45 (audit refined, build 63): subtitle shadow intensity.
  /// [level]: 0=None, 1=Subtle, 2=Default, 3=Strong. Maps to libmpv's
  /// `sub-shadow-color` (alpha) and `sub-shadow-offset`.
  Future<void> setSubtitleShadow(int level) async {
    switch (level.clamp(0, 3)) {
      case 0:
        await _setMpvProperty('sub-shadow-offset', '0');
        await _setMpvProperty('sub-shadow-color', '#00000000');
        break;
      case 1:
        await _setMpvProperty('sub-shadow-offset', '1');
        await _setMpvProperty('sub-shadow-color', '#40000000');
        break;
      case 2:
        await _setMpvProperty('sub-shadow-offset', '2');
        await _setMpvProperty('sub-shadow-color', '#80000000');
        break;
      case 3:
        await _setMpvProperty('sub-shadow-offset', '3');
        await _setMpvProperty('sub-shadow-color', '#C0000000');
        break;
    }
  }

  /// Phase 45 (audit refined, build 63): subtitle background opacity.
  /// [level]: 0=Transparent, 1=Translucent, 2=Opaque. Maps to libmpv's
  /// `sub-back-color` alpha channel.
  Future<void> setSubtitleBackgroundOpacity(int level) async {
    switch (level.clamp(0, 2)) {
      case 0:
        await _setMpvProperty('sub-back-color', '#00000000');
        break;
      case 1:
        await _setMpvProperty('sub-back-color', '#80000000');
        break;
      case 2:
        await _setMpvProperty('sub-back-color', '#FF000000');
        break;
    }
  }

  /// Phase 45 (audit refined, build 63): subtitle bottom margin as
  /// percent of screen height (0..20). libmpv's `sub-margin-y` is in
  /// pixels relative to a 720p reference, so we scale roughly:
  /// percent * 7.2 ≈ y-pixels at 720p.
  Future<void> setSubtitleBottomMargin(int percent) async {
    final clamped = percent.clamp(0, 20);
    final pixels = (clamped * 7.2).round();
    await _setMpvProperty('sub-margin-y', pixels.toString());
  }

  /// Phase 45 (audit refined, build 63): subtitle text colour preset
  /// (0..5). Maps to libmpv's `sub-color` property (ARGB hex). MX
  /// Player V3 ships a 6-colour fixed palette; we mirror it.
  static const _subColorPalette = <String>[
    '#FFFFFFFF', // White (default)
    '#FFFFFF00', // Yellow
    '#FF00FFFF', // Cyan
    '#FF00FF00', // Green
    '#FFFF0000', // Red
    '#FF000000', // Black
  ];

  Future<void> setSubtitleTextColor(int preset) async {
    final hex = _subColorPalette[preset.clamp(0, 5)];
    await _setMpvProperty('sub-color', hex);
  }

  Future<void> setSubtitleBorderColor(int preset) async {
    final hex = _subColorPalette[preset.clamp(0, 5)];
    await _setMpvProperty('sub-border-color', hex);
  }

  /// Subtitle background colour preset. Combined with the user's
  /// chosen opacity ([setSubtitleBackgroundOpacity]) to produce a
  /// proper ARGB. We OR the colour's RGB onto the existing alpha so
  /// both controls compose cleanly.
  Future<void> setSubtitleBackgroundColor(int preset, int opacityLevel) async {
    if (opacityLevel == 0) {
      // Transparent — clear alpha regardless of chosen colour.
      await _setMpvProperty('sub-back-color', '#00000000');
      return;
    }
    final rgb = _subColorPalette[preset.clamp(0, 5)].substring(3); // strip alpha+#
    final alpha = opacityLevel == 1 ? '80' : 'FF';
    await _setMpvProperty('sub-back-color', '#$alpha$rgb');
  }

  /// Subtitle horizontal alignment (0=Left, 1=Center, 2=Right). libmpv
  /// `sub-align-x` accepts the literal strings.
  Future<void> setSubtitleAlignment(int level) async {
    final value = switch (level.clamp(0, 2)) {
      0 => 'left',
      1 => 'center',
      _ => 'right',
    };
    await _setMpvProperty('sub-align-x', value);
  }

  /// Phase 45 (audit refined, build 64): subtitle border style.
  /// [style]: 0=None, 1=Outline, 2=Drop shadow, 3=Raised, 4=Depressed.
  /// Maps to combinations of libmpv `sub-border-size` +
  /// `sub-shadow-offset` + `sub-shadow-color`. Raised/Depressed are
  /// approximated since libmpv lacks true 3D outline modes.
  Future<void> setSubtitleBorderStyle(int style) async {
    switch (style.clamp(0, 4)) {
      case 0: // None
        await _setMpvProperty('sub-border-size', '0');
        await _setMpvProperty('sub-shadow-offset', '0');
        break;
      case 1: // Outline (default)
        await _setMpvProperty('sub-border-size', '2');
        await _setMpvProperty('sub-shadow-offset', '0');
        break;
      case 2: // Drop shadow
        await _setMpvProperty('sub-border-size', '0');
        await _setMpvProperty('sub-shadow-offset', '3');
        break;
      case 3: // Raised — light shadow above-left to simulate "lifted"
        await _setMpvProperty('sub-border-size', '1');
        await _setMpvProperty('sub-shadow-offset', '2');
        await _setMpvProperty('sub-shadow-color', '#80FFFFFF');
        break;
      case 4: // Depressed — dark shadow below-right to simulate "sunken"
        await _setMpvProperty('sub-border-size', '1');
        await _setMpvProperty('sub-shadow-offset', '2');
        await _setMpvProperty('sub-shadow-color', '#A0000000');
        break;
    }
  }

  /// Phase 45 (audit refined, build 64): subtitle font size preset.
  /// [preset]: 0=Tiny (50%), 1=Small (75%), 2=Medium (100%),
  /// 3=Large (125%), 4=Huge (150%). Combined with the user's [scale]
  /// multiplier — base preset × user scale = final size.
  Future<void> setSubtitleFontSize(int preset, double userScale) async {
    const presets = [0.5, 0.75, 1.0, 1.25, 1.5];
    final base = presets[preset.clamp(0, 4)];
    final final_ = base * userScale;
    await _setMpvProperty('sub-scale', final_.toStringAsFixed(2));
  }

  /// Phase 45 (audit refined, build 64): subtitle stroke quality.
  /// When ON, force libmpv to use its high-quality ASS renderer with
  /// `sub-ass-override=force` so border + shadow look crisper. When
  /// OFF, leave the file's own ASS/SSA styling alone (`no`).
  Future<void> setSubtitleImproveStroke(bool enabled) async {
    // AUDIT FIX — the OFF branch used to be 'strip', which does not mean
    // "render more cheaply": it tells libmpv to throw away all ASS/SSA
    // formatting. Signs, karaoke, positioned captions and styled dialogue in
    // anime and Blu-ray rips all collapse to plain centred text. 'no' is the
    // correct neutral value — honour the file's own styling, apply none of
    // ours.
    await _setMpvProperty('sub-ass-override', enabled ? 'force' : 'no');
  }

  /// Settings → Decoder → "Deinterlace".
  ///
  /// Interlaced sources — DVD rips, TV captures, older camcorder footage —
  /// show comb-shaped tearing on horizontal motion without this. libmpv's
  /// `deinterlace` property applies its filter when the stream is flagged
  /// interlaced and costs nothing when it is not, which is why leaving the
  /// switch on is safe even for a library that is mostly progressive.
  Future<void> setDeinterlace(bool enabled) =>
      _setMpvProperty('deinterlace', enabled ? 'yes' : 'no');

  /// Settings → Decoder → "Use speedup tricks".
  ///
  /// Two software-decode shortcuts, both no-ops while hardware decoding is
  /// doing the work, and they are no longer applied the same way.
  ///
  /// `vd-lavc-fast` permits decoding that is not strictly spec-compliant but
  /// is visually equivalent, so the switch applies it directly.
  ///
  /// Skipping the loop filter on non-keyframes is the bigger saving and the
  /// only one with a price: deblocking is part of the decode the encoder
  /// assumed would happen, and without it the block edges it removes stay in
  /// the picture. That used to be applied here too, which meant every
  /// software-decoded film on every device was watched slightly degraded
  /// against a problem most devices never have. So the switch now grants
  /// PERMISSION for it and [relieveDecoder] spends it — once, on a decoder
  /// that has been measured losing frames.
  ///
  /// Turning the switch off restores strict decoding immediately, including
  /// undoing a relief already in force.
  Future<void> setSpeedupTricks(bool enabled) async {
    _speedupAllowed = enabled;
    await _setMpvProperty('vd-lavc-fast', enabled ? 'yes' : 'no');
    // The loop-filter skip is no longer applied here. The switch grants
    // PERMISSION to use it; [relieveDecoder] decides whether it is needed.
    // Turning the switch off has to withdraw it immediately, though — a user
    // who has just asked for strict decoding should not keep watching a
    // degraded picture until the next file.
    if (!enabled && _decodeRelieved) {
      _decodeRelieved = false;
      await _setMpvProperty('vd-lavc-skiploopfilter', 'none');
    }
  }

  /// Whether Settings → Decoder → "Use speedup tricks" allows the loop-filter
  /// skip at all. Default matches the setting's own default.
  bool _speedupAllowed = true;

  /// True once the loop-filter skip has been applied to the current file.
  bool _decodeRelieved = false;

  /// True when the shortcut is currently in force, for the caller's log line.
  bool get isDecodeRelieved => _decodeRelieved;

  /// Give a losing software decoder the one shortcut that actually buys back
  /// real time, and only then.
  ///
  /// Called by the player when it has COUNTED dropped frames — not when it
  /// suspects a weak device, not at open, not on a hunch. Skipping the
  /// deblocking filter costs picture quality, so it is spent to keep a film
  /// playing at all, which is a trade a viewer would make, and never spent
  /// on a device that was managing fine, which is a trade they would not.
  ///
  /// ONE WAY, FOR THE REST OF THE FILE. Turning it back off the moment the
  /// drops stop, then on again at the next difficult scene, would pump the
  /// picture quality visibly up and down — worse to watch than either state.
  /// [resetDecodeRelief] clears it when a new file starts, which is the only
  /// point where the question is worth asking again.
  ///
  /// Returns true when this call changed anything, so the caller can log the
  /// moment rather than the polling.
  Future<bool> relieveDecoder() async {
    if (_decodeRelieved || !_speedupAllowed) return false;
    _decodeRelieved = true;
    await _setMpvProperty('vd-lavc-skiploopfilter', 'nonkey');
    PlaybackLog.add('decode relief on (loop filter skipped on non-keyframes)');
    return true;
  }

  /// Back to full quality for a new file. Called from the open path.
  Future<void> resetDecodeRelief() async {
    if (!_decodeRelieved) return;
    _decodeRelieved = false;
    await _setMpvProperty('vd-lavc-skiploopfilter', 'none');
  }

  /// True when libmpv is decoding this file in software.
  ///
  /// `hwdec-current` reads `no` when nothing is accelerating, and the name of
  /// the backend (`mediacodec`, `mediacodec-copy`, …) when something is. A
  /// null reading — a build without the property — is reported as NOT
  /// software, because the shortcut this gates is a quality cut and an
  /// unreadable device should not pay it on a guess.
  Future<bool> isSoftwareDecoding() async {
    final v = (await _getMpvProperty('hwdec-current'))?.trim().toLowerCase();
    if (v == null || v.isEmpty) return false;
    return v == 'no' || v == 'null';
  }

  /// Settings → Subtitle → "Italic effect". libmpv's own `sub-italic`.
  Future<void> setSubtitleItalic(bool enabled) =>
      _setMpvProperty('sub-italic', enabled ? 'yes' : 'no');

  /// Subtitle bold, using libmpv's own `sub-bold` flag.
  ///
  /// AUDIT FIX — "bold" used to be faked by thickening `sub-border-size`,
  /// which is the exact property `setSubtitleBorderStyle` writes. Whichever
  /// ran last won, so turning bold on silently cancelled the user's chosen
  /// border style (and vice-versa). They are now independent properties and
  /// compose the way the settings screen implies they do.
  Future<void> setSubtitleBold(bool bold) =>
      _setMpvProperty('sub-bold', bold ? 'yes' : 'no');

  /// Tune the network read timeout (seconds). Useful for spotty Wi-Fi.
  Future<void> setNetworkTimeout(int seconds) =>
      _setMpvProperty('network-timeout', seconds.toString());

  /// Set the demuxed-packet cache ceiling in MB. Larger = smoother
  /// playback on long-form files at the cost of memory.
  Future<void> setDemuxerCacheMb(int mb) =>
      _setMpvProperty('demuxer-max-bytes', '${mb * 1024 * 1024}');

  /// Size the whole buffering group coherently for the kind of source we are
  /// about to play.
  ///
  /// BATTERY/HEAT FIX — the old code changed only `demuxer-max-bytes` per file
  /// (150 MB local / 250 MB network) and left the seconds-based limits at
  /// desktop values, so a local film sat behind a read-ahead thread holding
  /// well over a hundred megabytes for no benefit. The two cases genuinely
  /// want opposite things:
  ///
  ///  * LOCAL — storage is far faster than the decoder, so a few seconds of
  ///    read-ahead is all that is ever consumed. Small buffers mean fewer
  ///    storage wake-ups, a much smaller resident heap, and no cache thread
  ///    competing with the decoder for cores.
  ///  * NETWORK — read-ahead IS the feature; it is what absorbs a lift-shaft
  ///    or a congested cell. Keep it generous in SECONDS, but cap the bytes at
  ///    something a phone can hold without the system trimming other apps.
  /// [viaLocalCache] is set when the address is this app's own caching
  /// proxy on loopback. It is still a network profile — the proxy fetches
  /// over the same connection and a stall there is still a stall — but the
  /// disk cache below must not be used, because the bytes it would spill are
  /// the bytes the proxy has already written. Two copies of the same film on
  /// the same phone is not a cache, it is a bug with a comment.
  ///
  /// [patientProbe] undoes the start-up probe cap below for this one open.
  /// Set when a previous attempt at the same file came back with a video
  /// track and no audio at all — see the note on the cap for why that is the
  /// one thing the cap can take away, and [PlayerController]'s recovery for
  /// what it does about it.
  /// The libmpv properties [setStreamBufferProfile] writes for a film over
  /// the network, each explained where it is written. In one place so that
  /// test_bench/mpv_seek_bench.dart hands the real mpv exactly what ships.
  /// The disk cache is not here: whether there is one depends on the phone.
  @visibleForTesting
  static Map<String, String> streamProfile({
    bool viaLocalCache = true,
    bool patientProbe = false,
  }) =>
      <String, String>{
        'cache': 'yes',
        'demuxer-max-bytes': '${96 * 1024 * 1024}',
        'demuxer-max-back-bytes': '${32 * 1024 * 1024}',
        'cache-secs': '30',
        'demuxer-readahead-secs': '20',
        'cache-pause-wait': '6',
        'cache-pause-initial': 'no',
        if (viaLocalCache) 'cache-on-disk': 'no',
        'demuxer-lavf-probesize': patientProbe ? '5000000' : '${2 * 1024 * 1024}',
        'demuxer-lavf-analyzeduration': patientProbe ? '5' : '2',
        'stream-lavf-o': _networkStreamOptions,
        'stream-buffer-size': '${1024 * 1024}',
        // Written once by initialize(), for every file; stated here so the
        // bench's mpv seeks the way the app's does.
        'demuxer-seekable-cache': 'yes',
        'network-timeout': '10',
        'hr-seek': 'absolute',
        'hr-seek-framedrop': 'yes',
      };

  Future<void> setStreamBufferProfile({
    required bool network,
    bool viaLocalCache = false,
    bool patientProbe = false,
  }) async {
    if (network) {
      final p = streamProfile(patientProbe: patientProbe);
      for (final k in const ['cache', 'demuxer-max-bytes', 'demuxer-max-back-bytes',
          'cache-secs', 'demuxer-readahead-secs']) {
        await _setMpvProperty(k, p[k]!);
      }
      // ── THE STUTTER, WHICH IS A DIFFERENT PROBLEM AGAIN ─────────────────
      //
      // A viewer reported video that plays two seconds, stops, plays two
      // seconds, stops — on a connection measured at 6 MB/s. That rhythm is
      // not a slow link on its own; it is the shape libmpv's own recovery
      // makes when the link is MARGINAL.
      //
      // When the demuxer runs dry, libmpv pauses and waits until it holds
      // `cache-pause-wait` seconds before resuming. The default is ONE. On a
      // file whose bitrate is close to what the connection can deliver, one
      // second of buffer is spent in about one second of playback, so the
      // player resumes into the same starvation it just recovered from, over
      // and over: a spinner every couple of seconds for the whole film.
      //
      // Six seconds turns that into one honest wait followed by real
      // playback. It does NOT make the connection faster and nothing here
      // can — but twelve half-second interruptions and one six-second one
      // are not the same experience, and the second is the one a person can
      // actually watch.
      //
      // It costs nothing at start-up: `cache-pause-initial` stays off, so
      // the FIRST frame is still drawn as soon as there is one. This only
      // governs recovery after a stall.
      await _setMpvProperty('cache-pause-wait', p['cache-pause-wait']!);
      await _setMpvProperty('cache-pause-initial', p['cache-pause-initial']!);
      // ── SCRUBBING BACKWARDS SHOULD NOT COST A DOWNLOAD ─────────────────
      //
      // The back buffer above is thirty-two megabytes — perhaps two minutes
      // of a 1080p film. Drag the bar back further than that and libmpv
      // re-requests bytes it already had, over the same connection that was
      // the problem in the first place. On disk, everything watched so far
      // is still there and a scrub backwards costs nothing.
      //
      // ONLY WHEN THERE IS ROOM, and the check is not a formality. mpv's own
      // manual says `demuxer-max-bytes` applies to packet METADATA when the
      // cache is on disk — the FILE is append-only, never reuses pruned
      // space, and has no ceiling at all. It grows to the size of everything
      // watched. `DiskCacheDir` refuses below two gigabytes free, because
      // filling a viewer's phone is a worse fault than a slow scrub.
      //
      // IT IS NOT A CACHE BETWEEN PLAYBACKS. The manual is explicit: the
      // file is deleted when playback closes. Watching the same film
      // tomorrow downloads it again. Keeping it is a different feature with
      // a storage budget and a plaintext copy of premium content to answer
      // for, and it is not this.
      final cacheDir =
          viaLocalCache ? null : await DiskCacheDir.pathIfSpaceAllows();
      if (cacheDir != null) {
        await _setMpvProperty('demuxer-cache-dir', cacheDir);
        // Unlinked the moment it is created: no name any other app could
        // open, and the space comes back even if this process is killed.
        // It is mpv's default; stated here because it is the security
        // property, not an implementation detail to inherit quietly.
        await _setMpvProperty('demuxer-cache-unlink-files', 'immediate');
        await _setMpvProperty('cache-on-disk', 'yes');
      } else {
        await _setMpvProperty('cache-on-disk', 'no');
      }
      // ── START-UP, which is a different problem from smoothness ──────────
      //
      // Everything above decides how well a film PLAYS. None of it touches
      // how long the screen stays black before it starts, and that was the
      // part users actually complained about: several seconds of nothing on
      // a link measured at 13 MB/s. Read-ahead cannot help there, because
      // there is nothing to read ahead of yet.
      //
      // Three things are paid before the first frame, and two of them are
      // ours to cut:
      //
      //  1. libavformat PROBES the stream before it will admit what is in
      //     it. Left alone it will read up to 5 MB and up to five seconds of
      //     presentation time deciding. For an MP4 the moov atom already
      //     says precisely what the streams are, so nearly all of that is a
      //     download performed to learn something already known. Capping it
      //     is the single largest start-up saving available, and it is
      //     applied only to network sources — a local file's probe is free,
      //     and a stubborn local file is exactly where a full probe earns
      //     its keep.
      //     THE CAP HAS A COST AND IT IS WORTH NAMING. What
      //     `avformat_find_stream_info()` produces is the TRACK LIST, and a
      //     probe that is cut short can end before it has seen a stream that
      //     is really there. For an MP4 or an MKV that cannot happen — the
      //     header declares every track, so the probe finishes long before
      //     any limit — but for a transport stream (a camera's .m2ts, a
      //     capture, anything muxed for broadcast) the tracks are discovered
      //     from the packets themselves, and at 60 Mbps the old 768 KB was
      //     about a tenth of a second of them. Miss the audio PID in that
      //     window and the film plays, perfectly, in silence, and every
      //     viewer blames the app.
      //
      //     Two megabytes and two seconds, then: still well under
      //     libavformat's own 5 MB / 5 s, so the start-up saving on the
      //     format this app actually serves is kept almost whole, and far
      //     enough past the awkward case to stop guessing at it. The backstop
      //     is [patientProbe]: if a file DOES open with a picture and no
      //     sound, the player reopens it once with the limits off rather than
      //     letting anyone watch a silent film.
      await _setMpvProperty('demuxer-lavf-probesize', p['demuxer-lavf-probesize']!);
      await _setMpvProperty(
          'demuxer-lavf-analyzeduration', p['demuxer-lavf-analyzeduration']!);
      //  2. An MP4 whose moov atom sits at the END (anything not written
      //     "faststart") forces a read of the tail before playback can begin
      //     — the demuxer opens at byte zero, finds no moov, and jumps to
      //     the end of a file that may be gigabytes away. Without HTTP
      //     connection reuse each of those jumps is a fresh TCP handshake
      //     and a fresh TLS negotiation, three round trips apiece, and the
      //     same again to come back to the start. `multiple_requests=1`
      //     makes libavformat keep the socket and issue the next Range
      //     request on it, which turns six round trips into zero.
      //
      //     The upload side now writes moov to the front so this stops
      //     happening at all (see the console's faststart rewrite), but old
      //     objects are already in the bucket and cannot be retro-fixed, so
      //     the client has to stay fast for them too.
      await _setMpvProperty('stream-lavf-o', p['stream-lavf-o']!);
      // ── A FRAGMENTED FILM READS A LITTLE BACKWARDS, EVERY FRAGMENT ─────
      //
      // libavformat's MP4 demuxer reads a fragment's video run, then reaches
      // forward for the audio of the same seconds, then steps back about a
      // hundred kilobytes for the next video. mpv's stream buffer is 128 KB,
      // so each of those steps fell outside it and became a NEW HTTP
      // REQUEST: sixteen in sixteen seconds of a fragmented film, every one
      // of them tearing down the proxy's lanes and opening fresh ones — 77
      // upstream connections where faststart took 23 (measured 2026-10-09,
      // mpv over the real proxy). A megabyte holds a whole fragment's step:
      // six requests and 26 connections. Faststart is unaffected; it reads
      // forward.
      await _setMpvProperty('stream-buffer-size', p['stream-buffer-size']!);
    } else {
      await _setMpvProperty('cache', 'auto');
      await _setMpvProperty('demuxer-max-bytes', '${32 * 1024 * 1024}');
      await _setMpvProperty('demuxer-max-back-bytes', '${16 * 1024 * 1024}');
      await _setMpvProperty('cache-secs', '10');
      await _setMpvProperty('demuxer-readahead-secs', '5');
      // Back to libmpv's default. The long recovery wait above is right for
      // a marginal connection and wrong for a file on the phone's own
      // storage, where a stall is a momentary hiccup and making the viewer
      // wait six seconds for it would be the player inventing a delay that
      // the hardware never asked for.
      await _setMpvProperty('cache-pause-wait', '1');
      // A file on the phone's own storage is already the disk cache. Spilling
      // a copy of it beside itself would double the space a film occupies to
      // save a read that was never slow.
      await _setMpvProperty('cache-on-disk', 'no');
      // Hand the probe limits back. A local file gets the full, patient
      // probe: it costs a disk read, and it is what makes an awkward
      // container play at all.
      //
      // WRITTEN AS LIBAVFORMAT'S OWN DEFAULTS, NOT AS ZERO. Zero is the
      // value mpv carries internally to mean "let libavformat decide", and
      // it is the obvious thing to write when undoing the cap above — but
      // `demuxer-lavf-probesize` is declared with a minimum of 32 and mpv
      // validates what you write, not what it ships with. v1.64.21 wrote 0
      // here and every local file opened with a red "Playback failed" box
      // quoting the option name. These two numbers are libavformat's
      // documented defaults, so the behaviour is identical and the value is
      // one libmpv will accept.
      await _setMpvProperty('demuxer-lavf-probesize', '5000000');
      await _setMpvProperty('demuxer-lavf-analyzeduration', '5');
      // libmpv's default: a file on the phone reads backwards for free.
      await _setMpvProperty('stream-buffer-size', '${128 * 1024}');
    }
  }

  /// Read, at the moment playback stopped, the four numbers that say WHY.
  ///
  /// THE POINT IS TO STOP GUESSING. "It stutters" has had three plausible
  /// explanations in this codebase alone — the moov atom, the probe size, the
  /// connection — and each one was argued from the symptom rather than from a
  /// measurement, which is why two of them were wrong. libmpv already knows
  /// the answer at the instant it stops: how many seconds of data it is
  /// holding, how fast bytes are arriving, what the file demands, and whether
  /// the decoder is throwing frames away. Reading those four turns an opinion
  /// into a row in a table.
  ///
  /// `cache-speed` IS IN BYTES AND `video-bitrate` IS IN BITS. Converting
  /// here, once, is the difference between a comparison and a factor-of-eight
  /// mistake that would look like a working diagnosis.
  ///
  /// [previousDropped] is the drop count from the last reading: the property
  /// is cumulative for the whole playback, and a total would file every stall
  /// after the first as a decode problem for the rest of the film.
  ///
  /// Never throws and never blocks playback. Every read is individually
  /// tolerant of a property this libmpv build does not carry, and a reading
  /// full of nulls diagnoses as [StallCause.unknown], which is the honest
  /// answer when nothing could be measured.
  Future<StallReading> readStallNumbers({int previousDropped = 0}) async {
    Future<double?> num_(String key) async {
      final raw = await _getMpvProperty(key);
      if (raw == null) return null;
      return double.tryParse(raw.trim());
    }

    final cache = await num_('demuxer-cache-duration');
    final bytesPerSec = await num_('cache-speed');
    final video = await num_('video-bitrate');
    final audio = await num_('audio-bitrate');
    final dropped = await num_('decoder-frame-drop-count');
    final hw = await _getMpvProperty('hwdec-current');
    final w = await num_('video-params/w');
    final h = await num_('video-params/h');

    // Null when neither track reported one, rather than zero: a zero "need"
    // would make every link look sufficient.
    final need = (video ?? 0) + (audio ?? 0);

    return StallReading(
      cacheSeconds: cache,
      haveBitsPerSecond: bytesPerSec == null ? null : (bytesPerSec * 8).round(),
      needBitsPerSecond: need > 0 ? need.round() : null,
      // Written out rather than with `clamp`, which is declared on `num` and
      // makes the expression's static type a `num` in the general case — and
      // this field is an `int?`.
      droppedFrames: dropped == null
          ? null
          : (dropped.round() - previousDropped < 0
              ? 0
              : dropped.round() - previousDropped),
      hwdec: hw,
      width: w?.round(),
      height: h?.round(),
    );
  }

  /// One line saying HOW this film is being decoded and drawn, for the
  /// playback log: the decoder actually in use (`hwdec-current` — `no` means
  /// the CPU is decoding every frame), the video output, the codec and size,
  /// the frame rate mpv is achieving, and frames dropped so far. The phone's
  /// own CPU meter cannot tell a hardware decode from a software one; this
  /// can, and they differ several-fold in battery.
  Future<String> describePipeline() async {
    Future<String> p(String k) async =>
        (await _getMpvProperty(k))?.trim() ?? '?';
    final hw = await p('hwdec-current');
    final vo = await p('current-vo');
    final codec = await p('video-codec');
    final w = await p('video-params/w');
    final h = await p('video-params/h');
    final pix = await p('video-params/hw-pixelformat');
    final fps = await p('estimated-vf-fps');
    final dec = await p('decoder-frame-drop-count');
    final vod = await p('frame-drop-count');
    final threads = await p('vd-lavc-threads');
    final surf = (!kIsWeb && Platform.isAndroid)
        ? (mkv.AndroidVideoController.usingSurfaceProducer ? ' surf=producer' : ' surf=texture')
        : '';
    return 'video ${codec.split(' ').first} ${w}x$h hwdec=$hw($pix) vo=$vo$surf '
        'fps=${double.tryParse(fps)?.toStringAsFixed(1) ?? fps} '
        'drop=$dec/$vod thr=$threads';
  }

  /// The cumulative decoder drop count, for the caller to carry between
  /// readings. Separate from [readStallNumbers] so the delta arithmetic lives
  /// in one place and this stays a plain accessor.
  /// The id of the track libmpv is playing for [kind] — `audio` or `sub` —
  /// or null for none, on the ladder engine, or when it cannot be read.
  ///
  /// What the audio and subtitle menus mark as chosen before the viewer has
  /// chosen: libmpv picks a file's default tracks itself and media_kit does
  /// not report its pick, so the subtitle menu said "None" over a film
  /// whose Burmese subtitles were on screen.
  Future<String?> currentTrackId(String kind) async {
    if (_exoActive) return kind == 'audio' ? _exo?.audioTrackOn : null;
    return _getMpvProperty('current-tracks/$kind/id');
  }

  Future<int> readDroppedFrames() async {
    final raw = await _getMpvProperty('decoder-frame-drop-count');
    return int.tryParse(raw?.trim() ?? '') ?? 0;
  }

  /// Phase 45 (audit): apply a global audio delay in milliseconds.
  /// Positive values delay audio (helpful when video is ahead);
  /// negative values advance it. libmpv's `audio-delay` property takes
  /// SECONDS so we convert. Range matches MX Player V3 (-2000..+2000 ms).
  Future<void> setAudioDelayMs(int ms) async {
    final clamped = ms.clamp(-2000, 2000);
    _audioDelayMs = clamped;
    // A catalogue film (ExoPlayer): its audio clock moved (ExoAudio.kt).
    if (_exoActive) await _exo?.audioDelay(clamped);
    await _setMpvProperty(
        'audio-delay', (clamped / 1000.0).toStringAsFixed(3));
  }

  // ── The display at the film's rate (P2, 27 Nov 2026) ──────────────────
  // While libmpv plays, its film's rate is asked of the display (seamless
  // switches only, DisplayVote.kt); ExoPlayer asks for its own natively.
  static const MethodChannel _display = MethodChannel('innocent/display');

  Future<void> _voteFilm(bool playing) async {
    try {
      var fps = 0.0;
      if (playing) {
        fps = double.tryParse((await _getMpvProperty('container-fps'))?.trim() ?? '') ?? 0;
        if (!(fps > 0)) {
          fps = double.tryParse((await _getMpvProperty('estimated-vf-fps'))?.trim() ?? '') ?? 0;
        }
      }
      if (_exoActive) return;
      final asked = await _display.invokeMethod<String>('film', <String, Object?>{'fps': fps});
      PlaybackLog.add('display: ${asked ?? '?'}');
    } catch (_) {
      // No such channel (a test, an old build): nothing to ask.
    }
  }

  // ── ♪: Stereo mode, Night mode, Disable (P4, 27 Nov 2026) ─────────────
  // The owner chose MX's ♪ items (docs/handoff_2026_11_27_beyond_mx.md §5):
  // each acts on whichever engine plays and is carried to the next film.
  // ExoPlayer shapes its own PCM (audio/AudioShape.kt); libmpv: Mono by its
  // own downmix (`audio-channels`), Swap by a `pan` filter, Night and the
  // levelling by Android's DynamicsProcessing on its audio session — its
  // libavfilter has no compressor (SessionDynamics.kt).
  int _audioDelayMs = 0;
  int _stereoMode = 0;
  bool _night = false;
  bool _level = false;
  bool _audioOff = false;
  int _audioSession = 0;
  static const MethodChannel _dynamics = MethodChannel('innocent/dynamics');

  /// 0 stereo, 1 mono (both sides the average), 2 left and right swapped.
  @override
  int get stereoMode => _stereoMode;
  @override
  bool get nightMode => _night;
  @override
  bool get audioDisabled => _audioOff;

  @override
  Future<void> setStereoMode(int mode) async {
    _stereoMode = mode.clamp(0, 2);
    if (_exoActive) await _exo?.stereo(_stereoMode);
    await _setMpvProperty('audio-channels', _stereoMode == 1 ? 'mono' : 'auto-safe');
    await _setMpvProperty('af', _stereoMode == 2 ? 'lavfi=[pan=stereo|c0=c1|c1=c0]' : '');
  }

  /// Night mode: loud moments brought down, quiet speech lifted. False
  /// when this phone cannot (libmpv below Android 9).
  @override
  Future<bool> setNightMode(bool on) async {
    _night = on;
    if (_exoActive) {
      await _exo?.night(on);
      return true;
    }
    return _applyDynamics();
  }

  /// ♪'s Disable: the film silent, its tracks kept; off plays the one
  /// that played.
  @override
  Future<void> setAudioDisabled(bool off) async {
    _audioOff = off;
    if (_exoActive) {
      await _exo?.setAudioOff(off);
      return;
    }
    await _setMpvProperty('aid', off ? 'no' : 'auto');
  }

  Future<bool> _applyDynamics() async {
    try {
      final mode = _night ? 1 : (_level ? 2 : 0);
      return await _dynamics.invokeMethod<bool>(
              'set', <String, Object?>{'session': _audioSession, 'mode': mode}) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Phase 45 (audit): apply a global subtitle delay in milliseconds.
  /// libmpv's `sub-delay` property is also in seconds. Range
  /// (-10000..+10000 ms) matches MX Player V3's
  /// `subtitle_default_sync` setting.
  Future<void> setSubtitleDelayMs(int ms) async {
    final clamped = ms.clamp(-10000, 10000);
    await _setMpvProperty(
        'sub-delay', (clamped / 1000.0).toStringAsFixed(3));
  }

  /// Phase 45 (audit): subtitle encoding override. When empty,
  /// libmpv auto-detects. When set (e.g. 'UTF-8', 'EUC-KR'), libmpv
  /// uses that for all subsequent subtitle loads.
  Future<void> setSubtitleCharset(String charset) async {
    if (charset.isEmpty) {
      await _setMpvProperty('sub-codepage', 'auto');
    } else {
      await _setMpvProperty('sub-codepage', charset);
    }
  }

  /// Phase 45 (audit): preferred audio language ISO code. libmpv's
  /// `alang` property picks the matching audio track on file open.
  /// Empty string clears the preference.
  Future<void> setPreferredAudioLanguage(String code) =>
      _setMpvProperty('alang', code);

  /// Phase 45 (audit): preferred subtitle language. libmpv's `slang`
  /// property auto-selects the matching subtitle.
  Future<void> setPreferredSubtitleLanguage(String code) =>
      _setMpvProperty('slang', code);

  /// Phase 45 (audit): custom HTTP User-Agent for network streams.
  /// libmpv's `user-agent` property is consulted on every HTTP open.
  Future<void> setHttpUserAgent(String userAgent) async {
    if (userAgent.isNotEmpty) {
      await _setMpvProperty('user-agent', userAgent);
    }
  }

  /// Phase 45 (audit refined): override the video aspect ratio. MX
  /// Player V3 exposes 12 explicit ratios (1:1 / 4:3 / 16:9 / etc.)
  /// in addition to the 4 behavior modes (fit/crop/stretch/original).
  /// Passing [aspect] = null restores libmpv's default behavior (use
  /// the file's intrinsic SAR/DAR). Mapped to libmpv's
  /// `video-aspect-override` property which is consulted continuously
  /// during playback so the change takes effect immediately.
  Future<void> setAspectRatioOverride(double? aspect) async {
    // ExoPlayer's picture takes it too (ExoVideo): before 28 Nov 2026 a
    // catalogue film on the texture kept its own shape while the subtitles
    // moved to the chosen one's (PlayerController.displayVideoSize).
    _aspectOverride.value = aspect == null || aspect <= 0 ? null : aspect;
    if (aspect == null || aspect <= 0) {
      // -1 in libmpv means "use the file's intrinsic aspect ratio"
      await _setMpvProperty('video-aspect-override', '-1');
    } else {
      await _setMpvProperty(
          'video-aspect-override', aspect.toStringAsFixed(4));
    }
  }

  @override
  Future<void> setPanscan(double value) async {
    // libmpv `panscan` (0.0–1.0) zooms the video to progressively fill the
    // window while KEEPING its aspect ratio — 0.0 letterboxes (fit), 1.0
    // fills the screen (zoom, minimal symmetric crop). This is exactly how
    // MX Player's "Fit to Screen"/zoom behaves: a smooth scale, not a hard
    // rectangular crop of the texture. It composes with the pinch-zoom
    // (Flutter Transform.scale) applied on top.
    final v = value.clamp(0.0, 1.0);
    await _setMpvProperty('panscan', v.toStringAsFixed(3));
  }

  /// Boost (or quiet) the audio output gain. Values > 1.0 amplify the
  /// signal beyond 100 %, like MX Player's "audio booster". Hard-capped
  /// at 4× to avoid clipping damage.
  Future<void> setAudioGain(double multiplier) async {
    _volumePct = multiplier.clamp(0.0, 4.0) * 100;
    _fadeGen++; // a gain change wins over any running fade
    if (_exoActive) await _exo?.volume(multiplier.clamp(0.0, 4.0));
    final pct = _volumePct.toStringAsFixed(0);
    await _setMpvProperty('volume-max', '400');
    await _setMpvProperty('volume', pct);
  }

  /// Phase 45 (audit refined, build 63): MX Player V3 `audio_device`.
  /// libmpv's `audio-device` property selects the AAudio / OpenSL
  /// output route. Pass an empty / 'auto' string to let libmpv pick.
  /// Android does not let an app choose its output route from here.
  ///
  /// The previous version had an if/else whose two branches did exactly the
  /// same thing — set `audio-device` to 'auto' — which made the setting look
  /// wired up while doing nothing at all. On Android, libmpv's device list is
  /// effectively just the AudioTrack sink; which physical output it reaches
  /// (speaker, wired, Bluetooth) is decided by the system's routing policy and
  /// changes when the user connects or disconnects a device, not when an app
  /// asks. Anything else here would be a lie with extra steps.
  ///
  /// A non-'auto' value is still passed through, so if a future libmpv build
  /// on Android does expose real devices the setting starts working rather
  /// than needing to be rediscovered.
  Future<void> setAudioDevice(String device) async {
    final d = device.trim();
    await _setMpvProperty('audio-device', d.isEmpty ? 'auto' : d);
  }

  /// Phase 45 (audit refined, build 63): MX Player V3
  /// `prefer_audio_passthrough_mode`. When ON, libmpv passes the
  /// Dolby/DTS bitstream untouched to the AV receiver (no PCM
  /// re-encode). Mapped to libmpv's `ad-lavc-ac3drc` / `audio-spdif`
  /// properties. Disable on devices without HDMI/SPDIF or with
  /// internal speakers.
  Future<void> setAudioPassthrough(bool enabled) async {
    if (enabled) {
      // Pass Dolby AC3 + DTS + EAC3 + TrueHD bitstreams.
      await _setMpvProperty('audio-spdif', 'ac3,dts,eac3,truehd');
    } else {
      await _setMpvProperty('audio-spdif', '');
    }
  }

  /// True while the video output is released for background audio.
  ///
  /// (The `@override` that used to sit on this line was a leftover: a private
  /// field cannot override anything, and the annotation belonged to
  /// [setBackgroundAudioMode] below, which really does implement the
  /// [VideoPlayerService] member.)
  bool _videoDetached = false;

  /// Bumped by EVERY detach and EVERY reattach.
  ///
  /// ─── THE RACE THIS EXISTS TO CLOSE (v1.55.16) ─────────────────────────
  ///
  /// Detaching and reattaching the video output are each several awaited
  /// property writes, and nothing used to stop one from running inside the
  /// other. Two reachable orderings, both leaving the app broken until the
  /// next `open()`:
  ///
  ///   1. `Timer.cancel()` does NOT abort a callback that is already running.
  ///      The watchdog checked `_videoDetached` once, at the top, then awaited
  ///      twice. A reattach landing between those awaits was immediately
  ///      undone by the tail of the tick writing `vo=null` — audio in the
  ///      foreground over a black picture.
  ///
  ///   2. Screen off then straight back on. The detach had written `vo=null`
  ///      and was still awaiting; the reattach ran to completion; the detach's
  ///      remaining writes (`force-window=no`, `vid=no`) then landed on top of
  ///      it, and armed a watchdog whose flag had already been cleared.
  ///
  /// A generation counter is the smallest thing that fixes both: every write
  /// that is part of a transition checks that its generation is still the
  /// current one, so a superseded transition abandons itself instead of
  /// finishing on top of the one that replaced it. The `_surfaceOp` chain
  /// then serialises whole transitions so they cannot interleave in the first
  /// place — the counter is what makes the ones already in flight harmless.
  int _surfaceGen = 0;

  /// Serialises whole detach/reattach transitions. Each waits for the previous
  /// to finish rather than racing it.
  Future<void> _surfaceOp = Future<void>.value();

  /// Runs [action] after any surface transition already in flight, and returns
  /// the generation it was given so the body can tell whether it still owns
  /// the surface after each await.
  Future<void> _runSurfaceOp(Future<void> Function(int gen) action) {
    final next = _surfaceOp.then((_) {
      final gen = ++_surfaceGen;
      return action(gen);
    }).catchError((Object e) {
      if (kDebugMode) debugPrint('media_kit_player_service.surface-op: $e');
    });
    // The chain must never end in an error state, or every later transition
    // would be skipped.
    _surfaceOp = next;
    return next;
  }

  /// Re-assert timer for the detach; see [_armDetachWatchdog].
  Timer? _bgReassertTimer;
  int _bgReassertTicks = 0;

  /// Playback position at the moment of the last detach, so the reattach can
  /// report whether anything actually played while the screen was off.
  Duration _detachPosition = Duration.zero;

  /// The `vo` that was in force before the last detach, so the reattach can
  /// put back exactly what was there rather than a guess.
  ///
  /// ─── ROOT CAUSE, FOUND AT THE FOURTH ATTEMPT (v1.52) ───────────────────
  ///
  /// Background play died the moment the screen went off. Three fixes aimed
  /// at `vid` (v0.97, v1.45, v1.51) and none of them worked, because `vid`
  /// was never the property that could fix it.
  ///
  /// On Android, media_kit does NOT use libmpv's render API. It hands libmpv
  /// a raw `android.view.Surface` through `--wid`, taken from a Flutter
  /// texture entry, and renders with `--vo=gpu --gpu-context=android`. The
  /// consumer of that surface is Flutter's raster thread. Screen-off stops
  /// that thread, nothing drains the buffer queue any more, it fills in a
  /// frame or three, and mpv blocks in `eglSwapBuffers` — which stalls the
  /// core, which stops refilling the audio ring, which is the second or two
  /// of sound you hear before silence.
  ///
  /// The part that defeated every previous attempt: **AndroidVideoController
  /// sets `force-window: 'yes'` when it creates the controller.** With
  /// force-window on, mpv keeps the video output alive even with no video
  /// track selected — so `vid=no` deselected the track and left the VO
  /// exactly where it was, still holding the surface, still swapping buffers,
  /// still blocking. The medicine was real; it was aimed at the wrong organ.
  ///
  /// `vo` is what owns the surface, and writing it is media_kit's own way of
  /// letting go: `AndroidVideoController.widListener` sets `vo=null` first on
  /// every single surface change, and its own comment says `vo=null` is
  /// REQUIRED when the surface pointer is gone. So this is the sanctioned
  /// path on this stack, not a workaround — and the v1.45 note that avoided
  /// `vo=null` on the strength of mpv-android #1076 was reading advice for a
  /// different architecture (mpv-android drives the surface itself with
  /// attachSurface/detachSurface and `vo=mediacodec_embed`).
  ///
  /// Restoring re-seeks, because media_kit re-seeks after every VO re-init
  /// too — without it the picture can sit black until the next keyframe.
  ///
  /// FOLLOW-UP WORTH DOING: media_kit_video 1.3.0 migrated Android from
  /// SurfaceTextureEntry to Flutter's SurfaceProducer, whose `onSurfaceCleanup`
  /// fires when the app is backgrounded — so on 1.3.0+ the library releases
  /// the output by itself and none of this would be needed. This app is
  /// pinned to ^1.2.4, which predates that migration and therefore never
  /// learns that the surface stopped being drained. Upgrading is the real
  /// cure; this is the fix that does not require one.
  String? _voForRestore;

  /// Keep the detach detached through the engine's own start-up writes.
  ///
  /// COLD-START RACE (v1.55) — reported symptom: open the app, go straight
  /// into a folder, start a video while the folder is still scanning, turn the
  /// screen off, and background audio dies. Wait a moment first and it is
  /// fine, and every later video is fine.
  ///
  /// That shape is an initialisation race, and here is the mechanism.
  /// `AndroidVideoController.create()` writes its own batch —
  /// `force-window: 'yes'`, `vid: 'auto'`, `vo`, and the rest — and the
  /// library re-writes `vo` again from `widListener` on the first surface and
  /// size it is given. None of that is awaited by anything on our side. Worse,
  /// media_kit's own writes pass `waitForInitialization: false` while ours
  /// take the default `true`, so during start-up the library's writes
  /// overtake ours by design. A detach that lands in that window is simply
  /// overwritten a moment later, and the output is rebuilt against a surface
  /// nobody is draining — the original stall, from a different direction.
  ///
  /// Once the engine has settled there is nothing left to overwrite it, which
  /// is exactly why a few seconds of patience "fixed" it and why the second
  /// video was never affected.
  ///
  /// So the detach re-states itself for a few seconds instead of assuming it
  /// won. Both writes are idempotent — setting a property to the value it
  /// already holds does not reinitialise anything in mpv — so the cost is a
  /// couple of dozen cheap FFI calls, only ever while backgrounded, and the
  /// whole thing stops the instant the picture is wanted again.
  /// [gen] is the generation of the detach that armed this watchdog. Every
  /// write re-checks it, because `timer.cancel()` cannot abort a tick that is
  /// already part-way through its awaits — and such a tick writing `vo=null`
  /// after a reattach has restored the output is exactly the foreground black
  /// screen this whole subsystem exists to avoid.
  void _armDetachWatchdog(int gen) {
    _bgReassertTimer?.cancel();
    _bgReassertTicks = 0;
    _bgReassertTimer = Timer.periodic(
      const Duration(milliseconds: 250),
      (timer) async {
        if (!_videoDetached || gen != _surfaceGen) {
          timer.cancel();
          if (_bgReassertTimer == timer) _bgReassertTimer = null;
          return;
        }
        _bgReassertTicks++;
        await _setMpvProperty('force-window', 'no');
        // RE-CHECK BETWEEN THE WRITES. The await above is a real suspension
        // point: a reattach can run to completion inside it, and without this
        // line the next statement would undo it.
        if (!_videoDetached || gen != _surfaceGen) {
          timer.cancel();
          if (_bgReassertTimer == timer) _bgReassertTimer = null;
          return;
        }
        await _setMpvProperty('vo', 'null');
        // ~5 s of cover. Long enough for a cold start on a phone that is also
        // scanning a folder; short enough to be free for the rest of the film.
        if (_bgReassertTicks >= 20) {
          timer.cancel();
          if (_bgReassertTimer == timer) _bgReassertTimer = null;
          PlaybackLog.add('watchdog done x$_bgReassertTicks '
              'pos=${_position.inSeconds}s');
        }
      },
    );
  }

  /// Put the video output back. Split out because [open] needs the reattach
  /// WITHOUT the resync seek (it is about to load a file and seek anyway),
  /// while a return to the foreground needs the seek to get a frame on screen.
  Future<void> _reattachVideo({required bool seekToResync}) {
    return _runSurfaceOp((gen) => _reattachVideoLocked(gen, seekToResync));
  }

  Future<void> _reattachVideoLocked(int gen, bool seekToResync) async {
    if (!_videoDetached) return;
    _videoDetached = false;
    _bgReassertTimer?.cancel();
    _bgReassertTimer = null;
    // The one number that settles what actually happened while we were away:
    // if the position did not move, playback was stalled or frozen; if it
    // moved with the clock, the audio path was alive and something else took
    // the sound. Guessing between those three has cost four releases.
    final advanced = (_position - _detachPosition).inSeconds;
    PlaybackLog.add('reattach pos=${_position.inSeconds}s advanced=${advanced}s');
    // Reverse order of the detach: standing orders, then track, then output.
    await _setMpvProperty('force-window', 'yes');
    if (gen != _surfaceGen) return;
    await _setMpvProperty('vid', 'auto');
    if (gen != _surfaceGen) return;
    // SAFETY GATE — do not hand a video output to a surface that is not there.
    //
    // media_kit's own comment is blunt about this: "When --wid is 0, vo=null
    // is required to avoid SIGSEGV." On media_kit_video 1.3.0+ the library
    // pushes `wid=0` itself the moment Flutter reports the surface cleaned up
    // (the SurfaceProducer migration), so a blind `vo=gpu` here could land
    // while the pointer is still zero and take the whole app down. Asking
    // first costs one round trip on a path that is not time-critical, and it
    // makes this method correct on BOTH library versions: on 1.2.x `wid`
    // never goes to zero while backgrounded and the restore proceeds, and on
    // 1.3.0+ we simply stand aside and let widListener restore `vo` when the
    // surface really does come back.
    final wid = await _getMpvProperty('wid');
    if (gen != _surfaceGen) return;
    if (wid == null || wid != '0') {
      await _setMpvProperty('vo', _voForRestore ?? 'gpu');
    }
    if (!seekToResync || gen != _surfaceGen) return;
    try {
      await _player.seek(_position);
    } catch (_) {
      // A resync seek is a nicety; never let it take the reattach down.
    }
  }

  /// Harmless preparation, safe to call while the user is still watching.
  ///
  /// Kept separate from [setBackgroundAudioMode] on purpose: enabling the
  /// background-play toggle must NOT detach the video, or the picture would
  /// vanish the moment someone flips the switch mid-film. Only an actual
  /// transition to the background detaches.
  Future<void> prepareBackgroundAudio() async {
    await _setMpvProperty('stop-playback-on-init-failure', 'no');
    await _setMpvProperty('idle', 'yes');
    // Remember which video output is in force so [setBackgroundAudioMode] can
    // put back exactly what was there. Read HERE — this method is pre-armed
    // when the user flips the background-play toggle, so the round trip is
    // paid at a calm moment instead of during the screen-off race. `??=`
    // keeps it to one read for the life of the player.
    _voForRestore ??= await _getMpvProperty('vo');
    // NOTE: deliberately not touching `audio-wait-open`. libmpv treats it as a
    // floating-point ratio, so a boolean-like 'no' is rejected and surfaces as
    // "Playback failed" to the user.
  }

  /// Detach or reattach the video track for background audio playback.
  ///
  /// BUG FIX — background play stopped when the screen turned off, while the
  /// same setup kept playing inside the pop-up window. That difference is the
  /// whole explanation: the pop-up keeps a live surface, and screen-off
  /// destroys it. A player still bound to a video surface stalls when the
  /// surface goes, and the couple of seconds of audio heard afterwards is just
  /// the hardware audio buffer draining. A partial WakeLock cannot help,
  /// because nothing is waiting on the CPU.
  ///
  /// The previous code chose not to deselect the video track so that returning
  /// to the foreground would show a frame instantly. That trade is upside
  /// down: it bought a fraction of a second on return by giving up background
  /// audio entirely.
  ///
  /// `vid=no` and not `vo=null`: mpv-android #1076 documents `vo=null` putting
  /// MediaCodec into a deadloop on Android 14/15 that hangs the app on return.
  /// Deselecting the track shuts the decoder down cleanly instead of leaving
  /// it waiting on a surface that is never coming back. mpv reinitialises the
  /// video chain and re-syncs to the audio clock when the track is selected
  /// again, so the picture returns at the right place by itself.
  @override
  Future<void> setBackgroundAudioMode(bool enabled) async {
    // ExoPlayer lets go of its surface by itself when the window goes and
    // takes the new one when it comes back (ExoStreamEngine); libmpv, idle
    // meanwhile, is left alone.
    if (_exoActive) return;
    if (!enabled) {
      await _reattachVideo(seekToResync: true);
      return;
    }
    await _runSurfaceOp(_detachVideoLocked);
  }

  Future<void> _detachVideoLocked(int gen) async {
    try {
      if (_videoDetached) return;
      _videoDetached = true;
      _detachPosition = _position;
      // THE load-bearing write. `vo` — not `vid`. See the long note above
      // [_voForRestore] for why the first three attempts at this bug failed.
      final okVo = await _setMpvProperty('vo', 'null');
      // EVERY step re-checks the generation. A reattach that arrives while
      // this one is mid-flight (screen off, then straight back on) takes
      // ownership of the surface, and the rest of this detach must abandon
      // itself rather than write `force-window=no` / `vid=no` on top of the
      // restore — which left the app playing sound with no picture until the
      // next `open()`.
      if (gen != _surfaceGen) return;
      // AND THE HALF v1.52 LEFT ON THE TABLE.
      //
      // Finding that media_kit sets `force-window: 'yes'` was the right
      // finding, and then only half of it got used: `vo` was released while
      // force-window stayed on. That leaves mpv under standing orders to
      // have a window — so the instant ANYTHING re-asserts `vo`, the output
      // is rebuilt against a surface nobody is draining and the stall comes
      // straight back. And something does re-assert it:
      // `AndroidVideoController.widListener` writes `vo` on every surface or
      // size change, which is exactly the kind of event a backgrounding
      // relayout produces.
      //
      // With force-window off AND no video track selected, mpv has no
      // grounds to build a window at all, so a stray `vo=gpu` from the
      // library becomes harmless instead of fatal. This is the property that
      // makes the detach STAY detached.
      final okFw = await _setMpvProperty('force-window', 'no');
      if (gen != _surfaceGen) return;
      final okVid = await _setMpvProperty('vid', 'no');
      if (gen != _surfaceGen) return;
      await prepareBackgroundAudio();
      if (gen != _surfaceGen) return;
      PlaybackLog.add('detach vo=$okVo fw=$okFw vid=$okVid '
          'pos=${_detachPosition.inSeconds}s');
      _armDetachWatchdog(gen);
    } catch (e) {
      if (kDebugMode) {
        debugPrint('media_kit_player_service.bg-audio: $e');
      }
    }
  }

  /// LAB ONLY (SmoothLab's look `mpvsv`, P1 of docs/handoff_2026_11_27_
  /// beyond_mx.md): libmpv's picture moved from Flutter's texture to a
  /// SurfaceView behind the see-through window (PlayerLab.kt), sized to the
  /// film so the display scales it. One way: the app closes after.
  ///
  /// [embed] (P1, 28 Nov 2026): `vo=mediacodec_embed` instead of `gpu` —
  /// MediaCodec renders its frames straight into the SurfaceView, no GL
  /// and no render thread (libmpv.so 1.1.11 carries vo_mediacodec_embed;
  /// it needs `hwdec=mediacodec`, not `-copy`). Innocent draws its own
  /// subtitles, so mpv's on-picture subtitles are not missed.
  Future<bool> labMpvSurface({bool embed = false}) async {
    if (!const bool.fromEnvironment('INNOCENT_LAB')) return false;
    final vp = _player.state.videoParams;
    final w = vp.dw ?? vp.w ?? 0;
    final h = vp.dh ?? vp.h ?? 0;
    if (w <= 0 || h <= 0) return false;
    // A second switch (`mpvsv` then `mpvembed`): libmpv lets go of the
    // lab's last SurfaceView before PlayerLab removes it.
    if (_labMpvVo != null) await _setMpvProperty('vo', 'null');
    final wid = await const MethodChannel('innocent/lab')
        .invokeMethod<int>('mpvSurface', <String, Object?>{'w': w, 'h': h});
    if (wid == null || wid == 0) return false;
    ExoEngine.labNative.value = true;
    // Six re-sets for each switch, and the new output known BEFORE the
    // decoder changes: the sixtieth (46244300146) spent all six on `mpvsv`
    // and had none left for `mpvembed`, which media_kit then turned back to
    // vo=gpu for good (Flutter drew 24.7 fps, its ImageReader 290 frames in
    // 12 s: libmpv on the texture, measured under the name
    // mediacodec_embed). Reset after the hwdec change, the video-params it
    // brings would still find the old count and the old output.
    _labMpvWid = wid;
    _labMpvVo = embed ? 'mediacodec_embed' : 'gpu';
    _labMpvSize = '${w}x$h';
    _labMpvReapplied = 0;
    if (embed) {
      // MediaCodec must hand mpv its own frames for mediacodec_embed: the
      // decoder changes first (a new video-params, which media_kit answers
      // by putting its texture and vo=gpu back), then the output.
      await _setMpvProperty('hwdec', 'mediacodec');
      await Future<void>.delayed(const Duration(milliseconds: 2000));
    }
    await _labMpvApply();
    // media_kit puts its own surface and vo=gpu back on every new
    // video-params (android_video_controller/real.dart): the lab's output
    // is set again after each, up to six times (P1-E7 46138677180: the
    // emulator's GL failing there each time).
    _labMpvParamsSub ??= _player.stream.videoParams.listen((_) {
      if (_labMpvVo == null) return;
      if (_labMpvReapplied >= 6) {
        // Said, so a run shows it (the sixtieth did not).
        if (_labMpvReapplied++ == 6) {
          PlaybackLog.add('LAB native: libmpv\'s output taken back by '
              'media_kit again, NOT set again (six already)');
        }
        return;
      }
      _labMpvReapplied++;
      PlaybackLog.add('LAB native: libmpv\'s output taken back by media_kit '
          '($_labMpvReapplied), set again');
      Future<void>.delayed(const Duration(milliseconds: 700), _labMpvApply);
    });
    _labMpvPos = 0;
    _labMpvPosSub ??= _player.stream.position.listen((_) => _labMpvPos++);
    PlaybackLog.add('LAB native: libmpv to wid $wid, ${w}x$h, '
        'vo ${embed ? 'mediacodec_embed' : 'gpu'}');
    return true;
  }

  int? _labMpvWid;
  String? _labMpvVo;
  String? _labMpvSize;
  int _labMpvReapplied = 0;
  StreamSubscription<Object?>? _labMpvParamsSub;

  /// The lab's SurfaceView as libmpv's output: no output, the surface, its
  /// size, the output — the order media_kit uses.
  Future<void> _labMpvApply() async {
    final wid = _labMpvWid;
    final vo = _labMpvVo;
    if (wid == null || vo == null) return;
    await _setMpvProperty('vo', 'null');
    await _setMpvProperty('wid', '$wid');
    await _setMpvProperty('android-surface-size', _labMpvSize ?? '0x0');
    await _setMpvProperty('vo', vo);
  }

  /// LAB: libmpv's position events since [labMpvSurface] — the controls
  /// over `mpvsv` drew 25 fps (Test Lab 46129966885): is it the position
  /// changing every frame (mpv's time-pos, observed per frame)?
  int _labMpvPos = 0;
  StreamSubscription<Duration>? _labMpvPosSub;

  /// [_labMpvPos], read and set back to 0.
  int labMpvPositionEvents() {
    final n = _labMpvPos;
    _labMpvPos = 0;
    return n;
  }

  // === UI ===
  @override
  Widget buildVideoWidget({BoxFit fit = BoxFit.contain, bool filmHost = false}) {
    // LAB: libmpv on a SurfaceView behind the window shows through.
    if (const bool.fromEnvironment('INNOCENT_LAB')) {
      return ValueListenableBuilder<bool>(
        valueListenable: ExoEngine.labNative,
        builder: (context, native, _) =>
            native ? const SizedBox.expand() : _videoWidget(fit, filmHost),
      );
    }
    return _videoWidget(fit, filmHost);
  }

  Widget _videoWidget(BoxFit fit, bool filmHost) {
    // Guard the late-final controller: if a surface (e.g. the floating PiP
    // overlay, which lives on every tab) rebuilds before initialize() has
    // assigned `_videoController`, touching it would throw a
    // LateInitializationError mid-build — which trips the global
    // ErrorWidget and blanks the whole screen until an app restart. Show a
    // neutral black placeholder until the controller is ready instead.
    if (!_initialized) {
      return const ColoredBox(color: Color(0xFF000000));
    }
    return ValueListenableBuilder<bool>(
      valueListenable: _ladderView,
      builder: (context, onLadder, _) {
        final ladder = _exo;
        if (onLadder && ladder != null) {
          return ValueListenableBuilder<double?>(
            valueListenable: _aspectOverride,
            builder: (context, aspect, _) => ExoVideo(
                key: ValueKey<String>('exo-${ladder.id}'),
                engine: ladder,
                fit: fit,
                aspect: aspect,
                filmHost: filmHost),
          );
        }
        return mkv.Video(
          // A rebuilt engine is a new texture; a new key makes a new State.
          key: ValueKey<int>(_engineGen),
          controller: _videoController,
          fit: fit,
          controls: mkv.NoVideoControls,
          // The player draws the subtitle itself, outside the zoom, in the
          // user's style (SubtitleLook); media_kit's own would be a second
          // copy.
          subtitleViewConfiguration:
              const mkv.SubtitleViewConfiguration(visible: false),
        );
      },
    );
  }

  // === Defensive type converters ===
  // media_kit Track properties may be int OR String depending on version.
  // These helpers safely handle either case.
  static int? _toInt(dynamic v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is String) return int.tryParse(v);
    if (v is double) return v.toInt();
    return null;
  }

  static double? _toDouble(dynamic v) {
    if (v == null) return null;
    if (v is double) return v;
    if (v is int) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null;
  }

  // === Mappers ===
  AudioTrackInfo _mapAudio(mk.AudioTrack t) => AudioTrackInfo(
        id: t.id,
        title: t.title,
        language: t.language,
        codec: t.codec,
        channels: _toInt(t.channels),
      );

  SubtitleTrackInfo _mapSubtitle(mk.SubtitleTrack t) => SubtitleTrackInfo(
        id: t.id,
        title: t.title,
        language: t.language,
        isExternal: t.id.startsWith('external'),
      );

  VideoTrackInfo _mapVideo(mk.VideoTrack t) => VideoTrackInfo(
        id: t.id,
        width: _toInt(t.w),
        height: _toInt(t.h),
        frameRate: _toDouble(t.fps),
        bitrate: _toInt(t.bitrate),
        codec: t.codec,
      );
}

/// What [MediaKitPlayerService.playbackLimitEvents] reports.
enum PlaybackLimitKind {
  /// The current file was found to be half-downloaded; it plays to [end].
  armed,

  /// A seek past the downloaded part was held at [end].
  seekHeld,
}

class PlaybackLimitEvent {
  const PlaybackLimitEvent(this.kind, this.end, this.duration);
  final PlaybackLimitKind kind;
  final Duration end;
  final Duration duration;
}

/// Software decode threads for a phone with [cores] CPU cores: at most four,
/// and never more than leaves two cores for the UI and the renderer.
int softwareDecodeThreads(int cores) {
  final spare = cores - 2;
  if (spare < 1) return 1;
  return spare > 4 ? 4 : spare;
}

/// How a ladder should start ([MediaKitPlayerService.armLadder]).
class _LadderArm {
  _LadderArm(
      {this.target,
      this.maxHeight,
      this.kbps,
      this.start,
      this.rungs = const <int, int>{},
      this.fallback,
      this.pack,
      this.saving = false});
  final int? target;
  final int? maxHeight;
  final int? kbps;
  final int? start;

  /// Each rung's average rate (kbps) by height, as the grant lists them.
  final Map<int, int> rungs;
  final Future<String?> Function()? fallback;

  /// The grant's pack of seek-bar pictures, if any.
  final TrickplayInfo? pack;

  /// The data saver is on: no seek-bar pictures taken ahead from the pack.
  final bool saving;

  /// Opened once already: every later open is a reconnect or a renewal.
  bool opened = false;
}
