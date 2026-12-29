import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_player/video_player.dart';
import 'package:get_thumbnail_video/video_thumbnail.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ============================================================
//  Vinyx - مشغّل موسيقى شخصي
//  الإصدار 1: مكتبة + بحث + فنانين + مفضلة + مشغّل كامل
//  + مؤقت نوم + سرعة تشغيل + ألوان قابلة للتغيير
// ============================================================

final GlobalKey<ScaffoldMessengerState> messengerKey =
    GlobalKey<ScaffoldMessengerState>();

const List<Color> kAccents = [
  Color(0xFF1DB954), // أخضر (الأساسي)
  Color(0xFF7C4DFF), // بنفسجي
  Color(0xFFFF4081), // وردي
  Color(0xFFFFAB00), // كهرماني
  Color(0xFF29B6F6), // أزرق سماوي
];

const List<String> kAccentNames = [
  'أخضر',
  'بنفسجي',
  'وردي',
  'كهرماني',
  'سماوي',
];

// ------------------------------------------------------------
//  الفيديو كليبات
// ------------------------------------------------------------

class VideoRef {
  final String path;
  final int durationSec;
  const VideoRef(this.path, this.durationSec);
}

/// songId -> الفيديو بتاعها (أغنية عادية ليها كليب بنفس الاسم، أو كليب بيشتغل كأغنية)
final Map<int, VideoRef> kVideos = {};
final Map<String, Future<Uint8List?>> _thumbCache = {};

/// لقطة من الكليب (من ربعه تقريبًا عشان نتجنب اللقطة السودا اللي في البداية).
/// big = نسخة عالية الجودة لصفحة التشغيل، والصغيرة للقوايم واللون.
Future<Uint8List?> videoThumb(VideoRef r, {bool big = false}) {
  return _thumbCache.putIfAbsent('${r.path}|$big', () async {
    try {
      final ms = (r.durationSec * 250).clamp(1000, 60000).toInt();
      return await VideoThumbnail.thumbnailData(
        video: r.path,
        maxWidth: big ? 1080 : 300,
        quality: big ? 95 : 70,
        timeMs: ms,
      );
    } catch (_) {
      return null;
    }
  });
}

/// بينضّف اسم الملف: بيشيل (Official Video) و(1080P_HD) ويفصل "فنان - أغنية"
List<String> _parseName(String base) {
  final b = base
      .replaceAll(
        RegExp(
          r'\s*[\(\[][^\)\]]*(official|video|lyric|audio|hd|1080|720|4k|mv)[^\)\]]*[\)\]]',
          caseSensitive: false,
        ),
        '',
      )
      .trim();
  var title = b;
  var artist = '<unknown>';
  final parts = b.split(RegExp(r'\s[-–—]\s'));
  if (parts.length == 2) {
    artist = parts[0].trim().replaceAll(RegExp(r'_\s*'), ', ');
    title = parts[1].trim();
  }
  return [title.isEmpty ? base : title, artist];
}

String _norm(String t) =>
    t.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '');

String _stripExt(String n) {
  final i = n.lastIndexOf('.');
  return (i > 0 && n.length - i <= 6) ? n.substring(0, i) : n;
}

/// بتطلع اللون الغالب (الأكثر حيوية) من صورة
Future<Color?> dominantColor(Uint8List bytes) async {
  try {
    final codec = await ui.instantiateImageCodec(bytes, targetWidth: 48);
    final frame = await codec.getNextFrame();
    final img = frame.image;
    final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    img.dispose();
    if (data == null) return null;

    const buckets = 18;
    final w = List<double>.filled(buckets, 0);
    final sr = List<double>.filled(buckets, 0);
    final sg = List<double>.filled(buckets, 0);
    final sb = List<double>.filled(buckets, 0);
    double ar = 0, ag = 0, ab = 0;
    var n = 0;

    for (int i = 0; i + 3 < data.lengthInBytes; i += 4) {
      final r = data.getUint8(i);
      final g = data.getUint8(i + 1);
      final b = data.getUint8(i + 2);
      if (data.getUint8(i + 3) < 128) continue;
      ar += r;
      ag += g;
      ab += b;
      n++;
      final hsl = HSLColor.fromColor(Color.fromARGB(255, r, g, b));
      if (hsl.lightness < 0.12 || hsl.lightness > 0.9) continue;
      final weight = hsl.saturation * (1 - (2 * hsl.lightness - 1).abs());
      if (weight < 0.05) continue;
      final k = (hsl.hue / 360 * buckets).floor() % buckets;
      w[k] += weight;
      sr[k] += r * weight;
      sg[k] += g * weight;
      sb[k] += b * weight;
    }
    if (n == 0) return null;

    var best = 0;
    for (int k = 1; k < buckets; k++) {
      if (w[k] > w[best]) best = k;
    }
    if (w[best] > n * 0.02) {
      return Color.fromARGB(255, (sr[best] / w[best]).round(),
          (sg[best] / w[best]).round(), (sb[best] / w[best]).round());
    }
    return Color.fromARGB(255, (ar / n).round(), (ag / n).round(), (ab / n).round());
  } catch (_) {
    return null;
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // إشعار التشغيل في شريط الإشعارات (بيخلّي الموسيقى شغالة وانت برا التطبيق)
  await JustAudioBackground.init(
    androidNotificationChannelId: 'com.vinyx.channel.audio',
    androidNotificationChannelName: 'Vinyx',
    androidNotificationOngoing: true,
  );
  runApp(const MyApp());
}

// ------------------------------------------------------------
//  التحكم في الصوت: 0..100 + تضخيم 125 و150
// ------------------------------------------------------------

class VolumeHub extends ChangeNotifier {
  VolumeHub(this._player, this._loudness);

  final AudioPlayer _player;
  final AndroidLoudnessEnhancer _loudness;
  SharedPreferences? _prefs;

  /// 0..100 بخطوة 5، وبعدها 125 و150
  static final List<int> levels = [for (var i = 0; i <= 100; i += 5) i, 125, 150];
  static const int maxLevel = 150;

  int idx = 20; // 100
  bool visible = false;
  Timer? _hide;
  bool _active = false;

  int get level => levels[idx];

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    final saved = _prefs!.getInt('vol');
    idx = (saved != null && levels.contains(saved))
        ? levels.indexOf(saved)
        : levels.indexOf(100);
    await _apply();
    // أزرار الصوت بتيجي من MainActivity (النظام مش بيشوفها فمفيش شريط جهاز)
    _keys.setMethodCallHandler((call) async {
      if (call.method == 'key' && _active) {
        change((call.arguments as int?) ?? 0);
      }
    });
    await resume();
  }

  static const MethodChannel _keys = MethodChannel('vinyx/volume_keys');
  double? _savedSys;

  /// جوه التطبيق: صوت الجهاز على الآخر، والتحكم كله من مستوانا
  Future<void> resume() async {
    _active = true;
    try {
      final vc = VolumeController.instance;
      vc.showSystemUI = false;
      _savedSys ??= await vc.getVolume();
      await vc.setVolume(1.0);
    } catch (_) {}
  }

  /// برا التطبيق: بنرجّع صوت الجهاز زي ما كان
  Future<void> pause() async {
    _active = false;
    try {
      final vc = VolumeController.instance;
      vc.showSystemUI = false;
      final old = _savedSys;
      _savedSys = null;
      if (old != null) await vc.setVolume(old);
      vc.showSystemUI = true;
    } catch (_) {}
  }

  void change(int d) {
    idx = (idx + d).clamp(0, levels.length - 1);
    _commit();
  }

  /// من السحب على الشريط
  void setFromFraction(double f) {
    final v = (f.clamp(0.0, 1.0) * maxLevel);
    var best = 0;
    for (var i = 1; i < levels.length; i++) {
      if ((levels[i] - v).abs() < (levels[best] - v).abs()) best = i;
    }
    idx = best;
    _commit();
  }

  void _commit() {
    _apply();
    _prefs?.setInt('vol', level);
    visible = true;
    _hide?.cancel();
    _hide = Timer(const Duration(milliseconds: 2500), () {
      visible = false;
      notifyListeners();
    });
    notifyListeners();
  }

  Future<void> _apply() async {
    final l = level;
    try {
      await _player.setVolume(min(l, 100) / 100.0);
      if (Platform.isAndroid) {
        // 125 ≈ +3dB ، 150 ≈ +6dB
        await _loudness.setTargetGain(l > 100 ? (l - 100) / 50.0 * 6.0 : 0.0);
        await _loudness.setEnabled(l > 100);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _hide?.cancel();
    super.dispose();
  }
}

/// الشريط اللي بيظهر فوق: خط أبيض بيتملي على حسب الصوت
class VolumeBar extends StatefulWidget {
  final VolumeHub hub;
  const VolumeBar({super.key, required this.hub});

  @override
  State<VolumeBar> createState() => _VolumeBarState();
}

class _VolumeBarState extends State<VolumeBar> with WidgetsBindingObserver {
  static const double barHeight = 44; // غيّرها لو عايزه أطول/أقصر

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.hub.resume();
    } else if (state == AppLifecycleState.paused) {
      widget.hub.pause();
    }
  }

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.of(context).padding.top;
    return Positioned(
      top: top + 6,
      left: 16,
      right: 16,
      child: ListenableBuilder(
        listenable: widget.hub,
        builder: (context, _) {
          final hub = widget.hub;
          final l = hub.level;
          final boosted = l > 100;
          return IgnorePointer(
            ignoring: !hub.visible,
            child: AnimatedSlide(
              duration: const Duration(milliseconds: 220),
              offset: hub.visible ? Offset.zero : const Offset(0, -1.6),
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 220),
                opacity: hub.visible ? 1 : 0,
                child: Directionality(
                  textDirection: TextDirection.ltr,
                  child: Material(
                    color: Colors.transparent,
                    child: Container(
                      height: barHeight,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.88),
                        borderRadius: BorderRadius.circular(barHeight / 2),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            l == 0
                                ? Icons.volume_off_rounded
                                : (l < 50
                                    ? Icons.volume_down_rounded
                                    : Icons.volume_up_rounded),
                            color: Colors.white,
                            size: 22,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: LayoutBuilder(
                              builder: (context, c) {
                                final w = c.maxWidth;
                                return GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTapDown: (d) => hub
                                      .setFromFraction(d.localPosition.dx / w),
                                  onHorizontalDragUpdate: (d) => hub
                                      .setFromFraction(d.localPosition.dx / w),
                                  child: SizedBox(
                                    height: barHeight,
                                    child: Stack(
                                      alignment: Alignment.centerLeft,
                                      children: [
                                        Container(
                                          height: 4,
                                          decoration: BoxDecoration(
                                            color: Colors.white24,
                                            borderRadius:
                                                BorderRadius.circular(2),
                                          ),
                                        ),
                                        AnimatedContainer(
                                          duration: const Duration(
                                              milliseconds: 90),
                                          height: 4,
                                          width: w * l / VolumeHub.maxLevel,
                                          decoration: BoxDecoration(
                                            color: Colors.white,
                                            borderRadius:
                                                BorderRadius.circular(2),
                                          ),
                                        ),
                                        // علامة مكان الـ 100
                                        Positioned(
                                          left: w * 100 / VolumeHub.maxLevel,
                                          child: Container(
                                            width: 2,
                                            height: 12,
                                            color: Colors.white54,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                          const SizedBox(width: 12),
                          SizedBox(
                            width: 38,
                            child: Text(
                              '$l',
                              textAlign: TextAlign.end,
                              style: TextStyle(
                                color: boosted
                                    ? const Color(0xFFFFAB00)
                                    : Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 14,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

// ------------------------------------------------------------
//  أدوات مساعدة
// ------------------------------------------------------------

String fmt(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

String artistOf(SongModel s) {
  final a = s.artist;
  if (a == null || a.trim().isEmpty || a == '<unknown>') return 'غير معروف';
  return a;
}

/// بيفصل "Abo El Anwar, Abyusif, Desso" لثلاث فنانين منفصلين
List<String> splitArtists(SongModel s) {
  final raw = s.artist;
  if (raw == null || raw.trim().isEmpty || raw == '<unknown>') {
    return ['غير معروف'];
  }
  final parts = raw
      .split(RegExp(
        r'\s*(?:,|،|;|&|/|\bfeat\b\.?|\bft\b\.?)\s*',
        caseSensitive: false,
      ))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  return parts.isEmpty ? [raw.trim()] : parts;
}

// ------------------------------------------------------------
//  المتحكم الرئيسي في التشغيل
// ------------------------------------------------------------

class Playlist {
  final String id;
  String name;
  List<int> songIds;
  String? cover; // مسار صورة القايمة

  Playlist({
    required this.id,
    required this.name,
    List<int>? songIds,
    this.cover,
  }) : songIds = songIds ?? [];

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'songs': songIds,
        if (cover != null) 'cover': cover,
      };

  factory Playlist.fromJson(Map<String, dynamic> j) => Playlist(
        id: j['id'] as String,
        name: j['name'] as String,
        songIds: (j['songs'] as List).map((e) => (e as num).toInt()).toList(),
        cover: j['cover'] as String?,
      );
}

enum RepeatMode { off, all, one }

enum SortMode { title, artist, recent }

class PlayerController extends ChangeNotifier {
  final AndroidLoudnessEnhancer _loudness = AndroidLoudnessEnhancer();
  late final AudioPlayer player = AudioPlayer(
    audioPipeline: AudioPipeline(androidAudioEffects: [_loudness]),
  );
  late final VolumeHub vol = VolumeHub(player, _loudness);
  final OnAudioQuery query = OnAudioQuery();
  final Random _rand = Random();

  SharedPreferences? _prefs;

  List<SongModel> allSongs = [];
  List<SongModel> queue = [];
  int? index;

  bool loading = true;
  bool permissionDenied = false;

  bool shuffle = false;
  RepeatMode repeat = RepeatMode.off;
  double speed = 1.0;
  int accentIndex = 0;
  SortMode sort = SortMode.title;

  final Set<int> favorites = {};
  final List<Playlist> playlists = [];
  final List<int> _history = [];
  final Map<int, String> lyrics = {};
  final Set<int> lyricsLoading = {};
  final Set<int> lyricsMissed = {};

  // ----- فيديو + لون الصفحة -----
  List<SongModel> _audioSongs = [];
  Set<String> videoFolders = {}; // مجلدات اتفعّلت بإيدك
  Set<String> videoFoldersOff = {}; // مجلدات اتقفلت بإيدك
  String videoStatus = '';
  bool _rescanQueued = false;
  bool showVideo = false;
  bool videoReady = false;
  VideoPlayerController? vc;
  int? _vcSongId;
  DateTime _lastVideoSeek = DateTime.fromMillisecondsSinceEpoch(0);
  Color? artColor;
  final Map<int, Color> _colorCache = {};
  bool _scanning = false;

  bool hasVideo(SongModel s) => kVideos.containsKey(s.id);

  Timer? _sleepTimer;

  // ----- أزرار التالي/السابق في الإشعار -----
  // بنشغّل [سابق، الحالية، تالي] كقايمة من 3، وأي نقلة لـ 0 أو 2 بنحوّلها لأغنية فعلية
  Duration _maxPos = Duration.zero;
  bool _swapping = false;
  DateTime? sleepEnd;

  SongModel? get current {
    final i = index;
    if (i == null || i < 0 || i >= queue.length) return null;
    return queue[i];
  }

  List<SongModel> get favSongs =>
      allSongs.where((s) => favorites.contains(s.id)).toList();

  Color get accent => kAccents[accentIndex];

  /// أخضر تقيل للشريط اللي فوق واللي تحت
  Color get bar => Color.alphaBlend(Colors.black.withValues(alpha: 0.62), accent);

  // ---------------- تهيئة ----------------

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    unawaited(Permission.notification.request());
    unawaited(vol.init());
    final favs = _prefs!.getStringList('favs') ?? [];
    for (final f in favs) {
      final v = int.tryParse(f);
      if (v != null) favorites.add(v);
    }
    final a = _prefs!.getInt('accent') ?? 0;
    accentIndex = (a >= 0 && a < kAccents.length) ? a : 0;
    final so = _prefs!.getInt('sort') ?? SortMode.recent.index;
    sort = (so >= 0 && so < SortMode.values.length)
        ? SortMode.values[so]
        : SortMode.title;

    videoFolders = (_prefs!.getStringList('videoFolders') ?? []).toSet();
    videoFoldersOff = (_prefs!.getStringList('videoFoldersOff') ?? []).toSet();
    showVideo = _prefs!.getBool('showVideo') ?? false;

    final pl = _prefs!.getString('playlists');
    if (pl != null) {
      try {
        final list = jsonDecode(pl) as List;
        for (final e in list) {
          playlists.add(Playlist.fromJson(Map<String, dynamic>.from(e as Map)));
        }
      } catch (_) {}
    }

    final ly = _prefs!.getString('lyrics');
    if (ly != null) {
      try {
        (jsonDecode(ly) as Map).forEach((k, v) {
          final id = int.tryParse(k.toString());
          if (id != null && v is String) lyrics[id] = v;
        });
      } catch (_) {}
    }

    player.processingStateStream.listen((state) {
      if (state == ProcessingState.completed) {
        _onCompleted();
      }
    });

    player.positionStream.listen((pos) {
      if (player.currentIndex == 1 && pos > _maxPos) _maxPos = pos;
    });
    player.currentIndexStream.listen((i) {
      if (_swapping || i == null || i == 1) return;
      _onSkipFromNotification(i);
    });

    // مزامنة الفيديو (من غير صوت) مع الصوت الأساسي
    player.playingStream.listen((p) {
      final c = vc;
      if (c == null || !c.value.isInitialized) return;
      if (p) {
        c.play();
      } else {
        c.pause();
      }
    });
    player.speedStream.listen((sp) {
      final c = vc;
      if (c == null || !c.value.isInitialized) return;
      c.setPlaybackSpeed(sp);
    });
    player.positionStream.listen((pos) {
      final c = vc;
      if (c == null || !c.value.isInitialized) return;
      final now = DateTime.now();
      if (now.difference(_lastVideoSeek).inMilliseconds < 600) return;
      if ((c.value.position - pos).abs() > const Duration(milliseconds: 400)) {
        _lastVideoSeek = now;
        c.seekTo(pos);
      }
    });

    await loadSongs();
  }

  Future<void> loadSongs() async {
    loading = true;
    notifyListeners();

    var status = await Permission.audio.request();
    if (!status.isGranted) {
      status = await Permission.storage.request();
    }

    if (status.isGranted) {
      final res = await query.querySongs(
        sortType: SongSortType.TITLE,
        uriType: UriType.EXTERNAL,
      );
      _audioSongs = res
          .where((s) => s.uri != null && (s.duration ?? 0) >= 20000)
          .toList();
      _audioSongs = _dedupe(_audioSongs);
      allSongs = List.of(_audioSongs);
      _applySort();
      notifyListeners();
      _applyVideoCache();
      notifyListeners();
      Future.delayed(const Duration(seconds: 3), _rebuildLibrary);
      permissionDenied = false;
    } else {
      permissionDenied = true;
    }

    loading = false;
    notifyListeners();
  }

  // ---------------- الفيديو كليبات ----------------

  /// المجلدات اللي بتتفعّل لوحدها (غير الكاميرا والسوشيال والسكرين شوت)
  static bool _autoVideoFolder(String name) {
    final n = name.toLowerCase();
    const skip = [
      'camera', 'dcim', 'screenshot', 'screen record', 'screenrecord',
      'whatsapp', 'status', 'snapchat', 'instagram', 'tiktok', 'facebook',
      'messenger', 'kwai', 'likee', 'capcut', 'inshot', 'kinemaster',
    ];
    return !skip.any(n.contains);
  }

  bool folderEnabled(AssetPathEntity f) {
    if (videoFolders.contains(f.id)) return true;
    if (videoFoldersOff.contains(f.id)) return false;
    return _autoVideoFolder(f.name);
  }

  Future<PermissionState> _videoPermission() {
    return PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        androidPermission: AndroidPermission(
          type: RequestType.video,
          mediaLocation: false,
        ),
      ),
    );
  }

  int _dupRemoved = 0;

  /// بيشيل المكرر: نفس الـ id، أو نفس الاسم والفنان بفرق مدة أقل من 5 ثواني
  List<SongModel> _dedupe(List<SongModel> list) {
    _dupRemoved = 0;
    final ids = <int>{};
    final byKey = <String, List<SongModel>>{};
    final out = <SongModel>[];
    for (final s in list) {
      if (!ids.add(s.id)) {
        _dupRemoved++;
        continue;
      }
      final key = '${_norm(s.title)}|${_norm(s.artist ?? '')}';
      final secs = (s.duration ?? 0) / 1000;
      final group = byKey.putIfAbsent(key, () => []);
      SongModel? prev;
      for (final p in group) {
        if (((p.duration ?? 0) / 1000 - secs).abs() <= 5) {
          prev = p;
          break;
        }
      }
      if (prev != null) {
        // لو النسخة المحذوفة كان ليها فيديو ننقله للنسخة اللي فاضلة
        final v = kVideos[s.id];
        if (v != null && !kVideos.containsKey(prev.id)) kVideos[prev.id] = v;
        _dupRemoved++;
        continue;
      }
      group.add(s);
      out.add(s);
    }
    return out;
  }

  SongModel _videoSong(Map<String, dynamic> e) {
    final id = e['id'] as int;
    final p = e['p'] as String;
    final dur = e['d'] as int;
    kVideos[id] = VideoRef(p, dur);
    final name = (e['n'] as String?) ?? p.split('/').last;
    return SongModel({
      '_id': id,
      '_data': p,
      '_uri': Uri.file(p).toString(),
      '_display_name': name,
      '_display_name_wo_ext': _stripExt(name),
      'title': e['t'] ?? _stripExt(name),
      'artist': e['a'] ?? '<unknown>',
      'album': '',
      'duration': dur * 1000,
      'date_added': e['ad'] ?? 0,
      'file_extension': name.contains('.') ? name.split('.').last : 'mp4',
    });
  }

  /// بيرجّع الكليبات المتخزنة من آخر فحص فورًا (من غير ما نفحص الفيديوهات كل مرة)
  void _applyVideoCache() {
    final raw = _prefs?.getString('videoCache');
    if (raw == null) return;
    try {
      final list = (jsonDecode(raw) as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      final ids = _audioSongs.map((s) => s.id).toSet();
      final vs = <SongModel>[];
      kVideos.clear();
      for (final e in list) {
        final p = e['p'] as String;
        if ((e['d'] as int) > 600) continue;
        if (!File(p).existsSync()) continue;
        final id = e['id'] as int;
        if (e['k'] == 'm') {
          if (ids.contains(id)) kVideos[id] = VideoRef(p, e['d'] as int);
        } else {
          vs.add(_videoSong(e));
        }
      }
      allSongs = _dedupe([..._audioSongs, ...vs]);
      _applySort();
    } catch (_) {}
  }

  Future<String?> _videoPath(AssetEntity a) async {
    try {
      final rel = a.relativePath;
      final t = a.title;
      if (Platform.isAndroid && rel != null && t != null) {
        final r = rel.endsWith('/') ? rel : '$rel/';
        final p = '/storage/emulated/0/$r$t';
        if (File(p).existsSync()) return p;
      }
      final f = await a.file;
      return f?.path;
    } catch (_) {
      return null;
    }
  }

  /// بيربط كل أغنية بالفيديو اللي بنفس اسمها، وبيضيف الكليبات كأغاني
  Future<void> _rebuildLibrary() async {
    if (_scanning) {
      _rescanQueued = true;
      return;
    }
    _scanning = true;
    videoStatus = 'بيدوّر على الفيديوهات...';
    final videoSongs = <SongModel>[];
    final entries = <Map<String, dynamic>>[];
    final fresh = <int>{};
    final seenAsset = <String>{};
    final seenKey = <String>{};
    var attached = 0;
    var total = 0;
    var ok = false;
    try {
      final ps = await _videoPermission();
      if (!ps.hasAccess) {
        videoStatus = 'إذن الفيديو مش متاح';
      } else {
        final byName = <String, SongModel>{};
        for (final s in _audioSongs) {
          byName[_norm(s.title)] = s;
          byName[_norm(s.displayNameWOExt)] = s;
        }
        final folders = await PhotoManager.getAssetPathList(
          type: RequestType.video,
          onlyAll: false,
        );
        var tick = 0;
        for (final folder in folders) {
          final enabled = folderEnabled(folder);
          final count = await folder.assetCountAsync;
          total += count;
          if (count == 0) continue;
          final assets = await folder.getAssetListRange(start: 0, end: count);
          for (final a in assets) {
            // نسيب الواجهة تتنفس
            if (++tick % 30 == 0) await Future.delayed(Duration.zero);
            if (!seenAsset.add(a.id)) continue;
            if (a.duration > 600) continue; // أطول من 10 دقايق: نتجاهله
            final name = a.title ?? await a.titleAsync;
            final base = _stripExt(name);
            final parsed = _parseName(base);
            SongModel? match = byName[_norm(base)];
            if (match == null) {
              final k = _norm(parsed[0]);
              if (k.length >= 3) match = byName[k];
            }
            if (match == null && !enabled) continue;
            if (match == null && a.duration < 40) continue;
            final path = await _videoPath(a);
            if (path == null) continue;
            if (match != null) {
              if (fresh.contains(match.id)) continue;
              kVideos[match.id] = VideoRef(path, a.duration);
              fresh.add(match.id);
              attached++;
              entries.add({'k': 'm', 'id': match.id, 'p': path, 'd': a.duration});
              continue;
            }
            // نفس الكليب متكرر (نفس الاسم والمدة)؟ نتجاهله
            if (!seenKey.add('${_norm(parsed[0])}_${a.duration}')) continue;
            final raw = int.tryParse(a.id) ?? a.id.hashCode.abs();
            final id = -(raw == 0 ? 1 : raw);
            final e = <String, dynamic>{
              'k': 's',
              'id': id,
              'p': path,
              'd': a.duration,
              'n': name,
              't': parsed[0],
              'a': parsed[1],
              'ad': a.createDateSecond ?? 0,
            };
            fresh.add(id);
            entries.add(e);
            videoSongs.add(_videoSong(e));
          }
        }
        kVideos.removeWhere((k, _) => !fresh.contains(k));
        ok = true;
        videoStatus =
            'لقيت $total فيديو: ${videoSongs.length} اتضافوا كأغاني و$attached اتربطوا بأغاني موجودة';
      }
    } catch (e) {
      videoStatus = 'حصل خطأ في فحص الفيديوهات: $e';
      messengerKey.currentState?.showSnackBar(
        SnackBar(content: Text(videoStatus)),
      );
    }
    _scanning = false;
    if (ok) {
      allSongs = _dedupe([..._audioSongs, ...videoSongs]);
      videoStatus = '$videoStatus (اتشال $_dupRemoved مكرر)';
      _applySort();
      await _prefs?.setString('videoCache', jsonEncode(entries));
    }
    notifyListeners();
    if (_rescanQueued) {
      _rescanQueued = false;
      await _rebuildLibrary();
    }
  }

  Future<void> rescanVideos() => _rebuildLibrary();

  Future<List<AssetPathEntity>> listVideoFolders() async {
    final ps = await _videoPermission();
    if (!ps.hasAccess) return [];
    return PhotoManager.getAssetPathList(
      type: RequestType.video,
      onlyAll: false,
    );
  }

  Future<void> toggleVideoFolder(String id, bool on) async {
    if (on) {
      videoFolders.add(id);
      videoFoldersOff.remove(id);
    } else {
      videoFolders.remove(id);
      videoFoldersOff.add(id);
    }
    await _prefs?.setStringList('videoFolders', videoFolders.toList());
    await _prefs?.setStringList('videoFoldersOff', videoFoldersOff.toList());
    notifyListeners();
    await _rebuildLibrary();
  }

  Future<void> toggleVideo() async {
    showVideo = !showVideo;
    await _prefs?.setBool('showVideo', showVideo);
    notifyListeners();
    await _prepareVideo();
  }

  Future<void> _disposeVideo() async {
    final old = vc;
    vc = null;
    _vcSongId = null;
    videoReady = false;
    if (old == null) return;
    notifyListeners();
    // نستنى شوية عشان الواجهة تفصل عن الـ controller الأول
    Future.delayed(const Duration(milliseconds: 400), () => old.dispose());
  }

  Future<void> _prepareVideo() async {
    final s = current;
    final ref = s == null ? null : kVideos[s.id];
    if (s == null || ref == null || !showVideo) {
      await _disposeVideo();
      return;
    }
    if (_vcSongId == s.id && vc != null) return;
    await _disposeVideo();

    final c = VideoPlayerController.file(
      File(ref.path),
      videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
    );
    vc = c;
    _vcSongId = s.id;
    try {
      await c.initialize();
      if (vc != c) {
        await c.dispose();
        return;
      }
      await c.setVolume(0);
      await c.setLooping(false);
      await c.setPlaybackSpeed(speed);
      await c.seekTo(player.position);
      if (player.playing) await c.play();
      videoReady = true;
    } catch (_) {
      if (vc == c) {
        vc = null;
        _vcSongId = null;
        videoReady = false;
      }
      messengerKey.currentState?.showSnackBar(
        const SnackBar(content: Text('تعذّر تشغيل الفيديو')),
      );
    }
    notifyListeners();
  }

  // ---------------- لون الصفحة من الصورة ----------------

  Future<void> _updateColor(SongModel s) async {
    final cached = _colorCache[s.id];
    if (cached != null) {
      artColor = cached;
      notifyListeners();
      return;
    }
    Uint8List? bytes;
    try {
      if (s.id >= 0) {
        bytes = await query.queryArtwork(
          s.id,
          ArtworkType.AUDIO,
          format: ArtworkFormat.JPEG,
          size: 200,
          quality: 80,
        );
      }
    } catch (_) {}
    if (bytes == null || bytes.isEmpty) {
      final ref = kVideos[s.id];
      if (ref != null) bytes = await videoThumb(ref);
    }
    final c = (bytes == null || bytes.isEmpty) ? null : await dominantColor(bytes);
    if (c != null) _colorCache[s.id] = c;
    if (current?.id == s.id) {
      artColor = c;
      notifyListeners();
    }
  }

  // ---------------- ترتيب ----------------

  void _applySort() {
    switch (sort) {
      case SortMode.title:
        allSongs.sort(
            (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
        break;
      case SortMode.artist:
        allSongs.sort((a, b) =>
            artistOf(a).toLowerCase().compareTo(artistOf(b).toLowerCase()));
        break;
      case SortMode.recent:
        allSongs
            .sort((a, b) => (b.dateAdded ?? 0).compareTo(a.dateAdded ?? 0));
        break;
    }
  }

  Future<void> setSort(SortMode m) async {
    sort = m;
    _applySort();
    await _prefs?.setInt('sort', m.index);
    notifyListeners();
  }

  // ---------------- تشغيل ----------------

  Future<void> playFrom(List<SongModel> list, int i) async {
    if (list.isEmpty || i < 0 || i >= list.length) return;
    queue = List.of(list);
    _history.clear();
    await _load(i);
  }

  Future<void> playShuffled(List<SongModel> list) async {
    if (list.isEmpty) return;
    shuffle = true;
    await playFrom(list, _rand.nextInt(list.length));
  }

  Future<void> jumpTo(int i) async {
    if (i < 0 || i >= queue.length) return;
    final cur = index;
    if (cur != null) _history.add(cur);
    await _load(i);
  }

  Future<void> _load(int i) async {
    index = i;
    _maxPos = Duration.zero;
    _swapping = true;
    notifyListeners();
    final song = queue[i];
    try {
      MediaItem item(String suffix) => MediaItem(
            id: '${song.id}$suffix',
            title: song.title,
            artist: artistOf(song),
            album: song.album,
            duration: song.duration == null
                ? null
                : Duration(milliseconds: song.duration!),
          );
      final uri = Uri.parse(song.uri!);
      await player.setAudioSource(
        ConcatenatingAudioSource(children: [
          AudioSource.uri(uri, tag: item('_prev')),
          AudioSource.uri(uri, tag: item('')),
          AudioSource.uri(uri, tag: item('_next')),
        ]),
        initialIndex: 1,
      );
      await player.setSpeed(speed);
      player.play();
      // الكلمات بتتجاب لوحدها أول ما الأغنية تشتغل
      unawaited(fetchLyrics(song));
      unawaited(_updateColor(song));
      unawaited(_prepareVideo());
    } catch (e) {
      messengerKey.currentState?.showSnackBar(
        const SnackBar(content: Text('تعذّر تشغيل هذه الأغنية')),
      );
    } finally {
      _swapping = false;
    }
  }

  /// الإشعار / الدينامك آيلند / سماعة البلوتوث ضغطوا تالي أو سابق
  Future<void> _onSkipFromNotification(int i) async {
    final cur = index;
    if (cur == null) return;
    if (i == 2) {
      final dur = player.duration;
      final auto = dur != null && _maxPos > dur - const Duration(seconds: 3);
      if (auto && repeat == RepeatMode.one) {
        await _load(cur);
        return;
      }
      await next(auto: auto);
      // لو القايمة خلصت ومفيش أغنية تانية، نرجع للأغنية الحالية واقفة
      if (!_swapping && player.currentIndex == 2) {
        await _load(cur);
        await player.pause();
      }
    } else if (i == 0) {
      if (_maxPos.inSeconds > 3) {
        await _load(cur); // نفس السلوك: أول ضغطة بترجّع لبداية الأغنية
      } else {
        await previous();
      }
    }
  }

  void _onCompleted() {
    if (repeat == RepeatMode.one) {
      player.seek(Duration.zero);
      player.play();
      return;
    }
    next(auto: true);
  }

  Future<void> next({bool auto = false}) async {
    final cur = index;
    if (queue.isEmpty || cur == null) return;

    int n = cur;
    if (shuffle && queue.length > 1) {
      while (n == cur) {
        n = _rand.nextInt(queue.length);
      }
    } else {
      n = cur + 1;
      if (n >= queue.length) {
        if (repeat == RepeatMode.all || !auto) {
          n = 0;
        } else {
          await player.pause();
          await player.seek(Duration.zero);
          return;
        }
      }
    }
    _history.add(cur);
    await _load(n);
  }

  Future<void> previous() async {
    final cur = index;
    if (queue.isEmpty || cur == null) return;

    if (player.position.inSeconds > 3) {
      await player.seek(Duration.zero);
      return;
    }
    if (_history.isNotEmpty) {
      await _load(_history.removeLast());
      return;
    }
    await _load(cur > 0 ? cur - 1 : queue.length - 1);
  }

  void togglePlay() {
    if (player.playing) {
      player.pause();
    } else {
      if (player.processingState == ProcessingState.completed) {
        player.seek(Duration.zero);
      }
      player.play();
    }
  }

  void toggleShuffle() {
    shuffle = !shuffle;
    notifyListeners();
  }

  void cycleRepeat() {
    switch (repeat) {
      case RepeatMode.off:
        repeat = RepeatMode.all;
        break;
      case RepeatMode.all:
        repeat = RepeatMode.one;
        break;
      case RepeatMode.one:
        repeat = RepeatMode.off;
        break;
    }
    notifyListeners();
  }

  Future<void> setSpeed(double s) async {
    speed = s;
    await player.setSpeed(s);
    notifyListeners();
  }

  // ---------------- المفضلة ----------------

  bool isFav(int id) => favorites.contains(id);

  Future<void> toggleFav(int id) async {
    if (!favorites.add(id)) favorites.remove(id);
    await _prefs?.setStringList(
        'favs', favorites.map((e) => e.toString()).toList());
    notifyListeners();
  }

  // ---------------- القوائم ----------------

  Future<void> _savePlaylists() async {
    await _prefs?.setString(
      'playlists',
      jsonEncode(playlists.map((p) => p.toJson()).toList()),
    );
  }

  List<SongModel> songsOf(Playlist p) {
    final byId = {for (final s in allSongs) s.id: s};
    return p.songIds.map((id) => byId[id]).whereType<SongModel>().toList();
  }

  Future<Playlist> createPlaylist(String name) async {
    final p = Playlist(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      name: name.trim(),
    );
    playlists.add(p);
    await _savePlaylists();
    notifyListeners();
    return p;
  }

  Future<void> renamePlaylist(Playlist p, String name) async {
    p.name = name.trim();
    await _savePlaylists();
    notifyListeners();
  }

  Future<void> deletePlaylist(Playlist p) async {
    playlists.remove(p);
    await _deleteFile(p.cover);
    await _savePlaylists();
    notifyListeners();
  }

  Future<void> _deleteFile(String? path) async {
    if (path == null) return;
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// بينسخ الصورة لمجلد التطبيق عشان تفضل موجودة حتى لو المعرض اتغيّر
  Future<void> setPlaylistCover(Playlist p, String? sourcePath) async {
    final old = p.cover;
    if (sourcePath == null) {
      p.cover = null;
    } else {
      final dir = await getApplicationDocumentsDirectory();
      final folder = Directory('${dir.path}/covers');
      if (!await folder.exists()) await folder.create(recursive: true);
      var ext = sourcePath.contains('.')
          ? sourcePath.substring(sourcePath.lastIndexOf('.'))
          : '.jpg';
      if (ext.length > 5 || ext.contains('/')) ext = '.jpg';
      final dest =
          '${folder.path}/${p.id}_${DateTime.now().millisecondsSinceEpoch}$ext';
      await File(sourcePath).copy(dest);
      p.cover = dest;
    }
    if (old != null && old != p.cover) await _deleteFile(old);
    await _savePlaylists();
    notifyListeners();
  }

  // ---------------- الكلمات ----------------

  /// بتجيب الكلمات أوتوماتيك من النت (lrclib.net) ولو اتلاقت تتحفظ
  Future<void> fetchLyrics(SongModel s, {bool force = false}) async {
    if (!force && lyrics.containsKey(s.id)) return;
    if (!force && lyricsMissed.contains(s.id)) return;
    if (!lyricsLoading.add(s.id)) return;
    lyricsMissed.remove(s.id);
    notifyListeners();

    String? found;
    var failed = false;
    try {
      found = await LyricsFetcher.find(s);
    } catch (_) {
      failed = true; // مفيش نت مثلًا: هنحاول تاني بعدين
    }
    lyricsLoading.remove(s.id);
    if (found != null && found.trim().isNotEmpty) {
      await setLyrics(s.id, found);
    } else {
      if (!failed) lyricsMissed.add(s.id);
      notifyListeners();
    }
  }

  Future<void> setLyrics(int songId, String text) async {
    final t = text.trim();
    if (t.isEmpty) {
      lyrics.remove(songId);
    } else {
      lyrics[songId] = t;
    }
    await _prefs?.setString(
      'lyrics',
      jsonEncode(lyrics.map((k, v) => MapEntry(k.toString(), v))),
    );
    notifyListeners();
  }

  Future<void> setPlaylistSongs(Playlist p, Set<int> selected) async {
    final kept = p.songIds.where((id) => selected.contains(id)).toList();
    final keptSet = kept.toSet();
    final added = allSongs
        .where((s) => selected.contains(s.id) && !keptSet.contains(s.id))
        .map((s) => s.id);
    p.songIds = [...kept, ...added];
    await _savePlaylists();
    notifyListeners();
  }

  Future<void> removeFromPlaylist(Playlist p, int songId) async {
    p.songIds.remove(songId);
    await _savePlaylists();
    notifyListeners();
  }

  Future<void> toggleInPlaylist(Playlist p, int songId) async {
    if (!p.songIds.remove(songId)) p.songIds.add(songId);
    await _savePlaylists();
    notifyListeners();
  }

  // ---------------- المظهر ----------------

  Future<void> setAccent(int i) async {
    accentIndex = i;
    await _prefs?.setInt('accent', i);
    notifyListeners();
  }

  // ---------------- مؤقت النوم ----------------

  void setSleep(int? minutes) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    sleepEnd = null;
    if (minutes != null) {
      sleepEnd = DateTime.now().add(Duration(minutes: minutes));
      _sleepTimer = Timer(Duration(minutes: minutes), () {
        player.pause();
        sleepEnd = null;
        notifyListeners();
      });
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _sleepTimer?.cancel();
    vc?.dispose();
    player.dispose();
    super.dispose();
  }
}

// ------------------------------------------------------------
//  التطبيق
// ------------------------------------------------------------

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  final PlayerController ctrl = PlayerController();

  @override
  void initState() {
    super.initState();
    ctrl.init();
  }

  @override
  void dispose() {
    ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        return MaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'Vinyx',
          scaffoldMessengerKey: messengerKey,
          theme: ThemeData(
            useMaterial3: true,
            brightness: Brightness.dark,
            colorScheme: ColorScheme.fromSeed(
              seedColor: ctrl.accent,
              brightness: Brightness.dark,
              surface: const Color(0xFF000000),
            ).copyWith(
              primary: ctrl.accent,
              onPrimary: Colors.black,
              primaryContainer: Color.alphaBlend(
                Colors.black.withValues(alpha: 0.55),
                ctrl.accent,
              ),
              onPrimaryContainer: Colors.white,
            ),
            scaffoldBackgroundColor: const Color(0xFF000000),
            appBarTheme: AppBarTheme(
              backgroundColor: ctrl.bar,
              surfaceTintColor: Colors.transparent,
              scrolledUnderElevation: 0,
            ),
            navigationBarTheme: NavigationBarThemeData(
              backgroundColor: ctrl.bar,
              surfaceTintColor: Colors.transparent,
              indicatorColor: ctrl.accent.withValues(alpha: 0.45),
            ),
          ),
          builder: (context, child) => Directionality(
            textDirection: TextDirection.rtl,
            child: Stack(
              children: [
                child ?? const SizedBox.shrink(),
                VolumeBar(hub: ctrl.vol),
              ],
            ),
          ),
          home: HomePage(ctrl: ctrl),
        );
      },
    );
  }
}

// ------------------------------------------------------------
//  الصفحة الرئيسية
// ------------------------------------------------------------

class HomePage extends StatefulWidget {
  final PlayerController ctrl;
  const HomePage({super.key, required this.ctrl});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int tab = 0;

  static const List<String> titles = [
    'Vinyx',
    'القوائم',
    'المفضلة',
    'البحث',
  ];

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.ctrl;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        return Scaffold(
          appBar: AppBar(
            title: Text(
              titles[tab],
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            actions: [
              if (tab == 1)
                IconButton(
                  icon: const Icon(Icons.add),
                  tooltip: 'قايمة جديدة',
                  onPressed: () => createPlaylistFlow(context, ctrl),
                ),
              if (tab == 0)
                PopupMenuButton<SortMode>(
                  icon: const Icon(Icons.sort),
                  tooltip: 'ترتيب',
                  onSelected: ctrl.setSort,
                  itemBuilder: (context) => [
                    CheckedPopupMenuItem(
                      value: SortMode.title,
                      checked: ctrl.sort == SortMode.title,
                      child: const Text('حسب الاسم'),
                    ),
                    CheckedPopupMenuItem(
                      value: SortMode.artist,
                      checked: ctrl.sort == SortMode.artist,
                      child: const Text('حسب الفنان'),
                    ),
                    CheckedPopupMenuItem(
                      value: SortMode.recent,
                      checked: ctrl.sort == SortMode.recent,
                      child: const Text('الأحدث أولًا'),
                    ),
                  ],
                ),
              IconButton(
                icon: const Icon(Icons.tune),
                tooltip: 'الإعدادات',
                onPressed: () => showSettingsSheet(context, ctrl),
              ),
            ],
          ),
          body: IndexedStack(
            index: tab,
            children: [
              SongsTab(ctrl: ctrl),
              PlaylistsTab(ctrl: ctrl),
              FavoritesTab(ctrl: ctrl),
              SearchTab(ctrl: ctrl),
            ],
          ),
          bottomNavigationBar: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              MiniPlayer(ctrl: ctrl),
              NavigationBar(
                selectedIndex: tab,
                onDestinationSelected: (i) => setState(() => tab = i),
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.music_note_outlined),
                    selectedIcon: Icon(Icons.music_note),
                    label: 'الأغاني',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.queue_music_outlined),
                    selectedIcon: Icon(Icons.queue_music),
                    label: 'القوائم',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.favorite_border),
                    selectedIcon: Icon(Icons.favorite),
                    label: 'المفضلة',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.search),
                    selectedIcon: Icon(Icons.search),
                    label: 'البحث',
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

// ------------------------------------------------------------
//  تبويب الأغاني
// ------------------------------------------------------------

class SongsTab extends StatelessWidget {
  final PlayerController ctrl;
  const SongsTab({super.key, required this.ctrl});

  @override
  Widget build(BuildContext context) {
    if (ctrl.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (ctrl.permissionDenied) {
      return EmptyState(
        icon: Icons.lock_outline,
        text: 'محتاج إذن الوصول للأغاني عشان أعرضها',
        actionLabel: 'السماح بالوصول',
        onAction: () async {
          final perm = await Permission.audio.isPermanentlyDenied;
          final stor = await Permission.storage.isPermanentlyDenied;
          if (perm || stor) {
            await openAppSettings();
          } else {
            await ctrl.loadSongs();
          }
        },
      );
    }
    if (ctrl.allSongs.isEmpty) {
      return EmptyState(
        icon: Icons.library_music_outlined,
        text: 'مفيش أغاني على الموبايل. حط ملفات صوت وجرّب تاني',
        actionLabel: 'تحديث',
        onAction: ctrl.loadSongs,
      );
    }
    return SongList(ctrl: ctrl, songs: ctrl.allSongs, showHeader: true);
  }
}

// ------------------------------------------------------------
//  تبويب القوائم (إنت اللي بتعملها وتسمّيها وتحط فيها أغانيك)
// ------------------------------------------------------------

Future<String?> askName(
  BuildContext context, {
  required String title,
  String initial = '',
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _NameDialog(title: title, initial: initial),
  );
}

class _NameDialog extends StatefulWidget {
  final String title;
  final String initial;
  const _NameDialog({required this.title, required this.initial});

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _c =
      TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _submit() {
    final t = _c.text.trim();
    if (t.isEmpty) return;
    Navigator.of(context).pop(t);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _c,
        autofocus: true,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _submit(),
        decoration: const InputDecoration(
          hintText: 'اسم القايمة (مثلًا: أبو الأنوار)',
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('إلغاء'),
        ),
        FilledButton(onPressed: _submit, child: const Text('حفظ')),
      ],
    );
  }
}

Future<void> createPlaylistFlow(
  BuildContext context,
  PlayerController ctrl,
) async {
  final name = await askName(context, title: 'قايمة جديدة');
  if (name == null) return;
  final p = await ctrl.createPlaylist(name);
  if (!context.mounted) return;
  await openPlaylist(context, ctrl, p);
}

Future<void> pickSongs(
  BuildContext context,
  PlayerController ctrl,
  Playlist p,
) async {
  final result = await Navigator.of(context).push<Set<int>>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => SongPickerPage(
        ctrl: ctrl,
        initial: p.songIds.toSet(),
        title: p.name,
      ),
    ),
  );
  if (result != null) {
    await ctrl.setPlaylistSongs(p, result);
  }
}

class PlaylistsTab extends StatelessWidget {
  final PlayerController ctrl;
  const PlaylistsTab({super.key, required this.ctrl});

  @override
  Widget build(BuildContext context) {
    if (ctrl.playlists.isEmpty) {
      return EmptyState(
        icon: Icons.queue_music,
        text: 'اعمل قايمة باسم الفنان أو أي اسم تحبه، وحط فيها الأغاني اللي إنت عايزها',
        actionLabel: 'قايمة جديدة',
        onAction: () => createPlaylistFlow(context, ctrl),
      );
    }

    return ListView(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilledButton.tonalIcon(
              onPressed: () => createPlaylistFlow(context, ctrl),
              icon: const Icon(Icons.add),
              label: const Text('قايمة جديدة'),
            ),
          ),
        ),
        for (final p in ctrl.playlists)
          ListTile(
            leading: PlaylistCover(
              playlist: p,
              size: 52,
              radius: kCoverTileRadius,
            ),
            title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text('${ctrl.songsOf(p).length} أغنية'),
            trailing: PopupMenuButton<String>(
              onSelected: (v) async {
                if (v == 'rename') {
                  final n = await askName(
                    context,
                    title: 'تعديل الاسم',
                    initial: p.name,
                  );
                  if (n != null) await ctrl.renamePlaylist(p, n);
                } else if (v == 'cover') {
                  await changePlaylistCover(context, ctrl, p);
                } else if (v == 'delete') {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (dialogContext) => AlertDialog(
                      title: Text('مسح "${p.name}"؟'),
                      content: const Text('الأغاني نفسها مش هتتمسح من موبايلك.'),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.of(dialogContext).pop(false),
                          child: const Text('إلغاء'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.of(dialogContext).pop(true),
                          child: const Text('مسح'),
                        ),
                      ],
                    ),
                  );
                  if (ok == true) await ctrl.deletePlaylist(p);
                }
              },
              itemBuilder: (context) => const [
                PopupMenuItem(value: 'rename', child: Text('تعديل الاسم')),
                PopupMenuItem(value: 'cover', child: Text('تغيير الصورة')),
                PopupMenuItem(value: 'delete', child: Text('مسح القايمة')),
              ],
            ),
            onTap: () => openPlaylist(context, ctrl, p),
          ),
      ],
    );
  }
}

// ------------------------------------------------------------
//  صورة القايمة + فتحها بحركة سلسة وبطيئة
// ------------------------------------------------------------

const double kCoverTileRadius = 12;

/// صورة القايمة. لو مفيش صورة بيظهر تدرّج لوني بأيقونة.
/// نفس الـ Hero بيربط الصورة الصغيرة في القوائم بالصورة الكبيرة فوق.
class PlaylistCover extends StatelessWidget {
  final Playlist playlist;
  final double? size;
  final double radius;
  final bool hero;
  const PlaylistCover({
    super.key,
    required this.playlist,
    this.size,
    this.radius = 0,
    this.hero = true,
  });

  Widget _content(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fallback = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [
            scheme.primary.withValues(alpha: 0.8),
            scheme.primaryContainer,
          ],
        ),
      ),
      child: LayoutBuilder(
        builder: (context, box) => Center(
          child: Icon(
            Icons.queue_music,
            size: box.biggest.shortestSide * 0.42,
            color: Colors.white.withValues(alpha: 0.9),
          ),
        ),
      ),
    );

    final path = playlist.cover;
    if (path == null) return fallback;
    return Image.file(
      File(path),
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      // نفس الحجم في الصغيرة والكبيرة عشان الصورة متتحمّلش مرتين وقت الحركة
      cacheWidth: 1200,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => fallback,
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget child = ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: _content(context),
    );
    if (size != null) {
      child = SizedBox(width: size, height: size, child: child);
    }
    if (!hero) return child;

    return Hero(
      tag: 'plcover-${playlist.id}',
      // حركة مستقيمة لفوق (مش قوس) عشان تبان كأنها بتكبر
      createRectTween: (begin, end) => RectTween(begin: begin, end: end),
      flightShuttleBuilder: (ctx, anim, dir, fromCtx, toCtx) {
        return AnimatedBuilder(
          animation: anim,
          builder: (context, _) {
            final v = anim.value.clamp(0.0, 1.0);
            final r = dir == HeroFlightDirection.push
                ? kCoverTileRadius * (1 - v)
                : kCoverTileRadius * v;
            return SizedBox.expand(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(r),
                child: _content(context),
              ),
            );
          },
        );
      },
      child: child,
    );
  }
}

/// فتح القايمة: الصورة بتكبر لفوق براحة والأغاني بتطلع من تحت واحدة ورا التانية
Future<void> openPlaylist(
  BuildContext context,
  PlayerController ctrl,
  Playlist p,
) {
  return Navigator.of(context).push(
    PageRouteBuilder<void>(
      transitionDuration: const Duration(milliseconds: 800),
      reverseTransitionDuration: const Duration(milliseconds: 550),
      pageBuilder: (_, _, _) => PlaylistPage(ctrl: ctrl, playlist: p),
      transitionsBuilder: (_, anim, _, child) {
        return FadeTransition(
          opacity: anim.drive(
            CurveTween(curve: const Interval(0.0, 0.45, curve: Curves.easeOut)),
          ),
          child: child,
        );
      },
    ),
  );
}

Future<void> changePlaylistCover(
  BuildContext context,
  PlayerController ctrl,
  Playlist p,
) async {
  final choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('اختار صورة من المعرض'),
            onTap: () => Navigator.of(sheetContext).pop('pick'),
          ),
          if (p.cover != null)
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('شيل الصورة'),
              onTap: () => Navigator.of(sheetContext).pop('remove'),
            ),
        ],
      ),
    ),
  );

  if (choice == 'pick') {
    try {
      final x = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 90,
      );
      if (x != null) await ctrl.setPlaylistCover(p, x.path);
    } catch (_) {
      messengerKey.currentState?.showSnackBar(
        const SnackBar(content: Text('تعذّر اختيار الصورة')),
      );
    }
  } else if (choice == 'remove') {
    await ctrl.setPlaylistCover(p, null);
  }
}

String fmtTotal(List<SongModel> songs) {
  final ms = songs.fold<int>(0, (a, s) => a + (s.duration ?? 0));
  final m = ms ~/ 60000;
  if (m < 60) return '$m دقيقة';
  return '${m ~/ 60} ساعة ${m % 60} دقيقة';
}

/// ظهور تدريجي: بيطلع من تحت مع تلاشي، وكل عنصر متأخر عن اللي قبله شوية
class _Reveal extends StatelessWidget {
  final Animation<double> anim;
  final int order;
  final Widget child;
  const _Reveal({
    required this.anim,
    required this.order,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (order > 11) return child;
    final begin = (0.28 + order * 0.045).clamp(0.0, 0.8);
    final end = (begin + 0.35).clamp(0.0, 1.0);
    final t = anim.drive(
      CurveTween(curve: Interval(begin, end, curve: Curves.easeOutCubic)),
    );
    return FadeTransition(
      opacity: t,
      child: SlideTransition(
        position: t.drive(
          Tween<Offset>(begin: const Offset(0, 0.35), end: Offset.zero),
        ),
        child: child,
      ),
    );
  }
}

class _RoundIcon extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _RoundIcon({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(4),
      child: Material(
        color: Colors.black.withValues(alpha: 0.38),
        shape: const CircleBorder(),
        child: IconButton(
          icon: Icon(icon, size: 20),
          tooltip: tooltip,
          color: Colors.white,
          onPressed: onTap,
        ),
      ),
    );
  }
}

/// الجزء اللي بيتمدد: الصورة الكبيرة + الاسم، وبيتحوّل لشريط عادي لما تسحب لتحت
class _PlaylistHeader extends StatelessWidget {
  final PlayerController ctrl;
  final Playlist playlist;
  final String subtitle;
  const _PlaylistHeader({
    required this.ctrl,
    required this.playlist,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    final s = context.dependOnInheritedWidgetOfExactType<FlexibleSpaceBarSettings>();
    if (s == null) return const SizedBox.shrink();

    final range = s.maxExtent - s.minExtent;
    final t = range <= 0
        ? 1.0
        : ((s.currentExtent - s.minExtent) / range).clamp(0.0, 1.0);
    final top = MediaQuery.of(context).padding.top;

    final bigOpacity = ((t - 0.35) / 0.65).clamp(0.0, 1.0);
    final smallOpacity = ((0.35 - t) / 0.35).clamp(0.0, 1.0);
    final barAlpha = ((0.6 - t) / 0.6).clamp(0.0, 1.0);

    return Stack(
      fit: StackFit.expand,
      children: [
        FlexibleSpaceBar(
          stretchModes: const [StretchMode.zoomBackground],
          background: Stack(
            fit: StackFit.expand,
            children: [
              PlaylistCover(playlist: playlist, radius: 0),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.45),
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.88),
                    ],
                    stops: const [0.0, 0.45, 1.0],
                  ),
                ),
              ),
            ],
          ),
        ),
        // لون الشريط بيظهر تدريجيًا وإنت بتطلّع القايمة
        Positioned.fill(
          child: IgnorePointer(
            child: ColoredBox(color: ctrl.bar.withValues(alpha: barAlpha)),
          ),
        ),
        if (playlist.cover == null)
          Positioned.fill(
            child: Align(
              alignment: const Alignment(0, 0.35),
              child: Opacity(
                opacity: bigOpacity,
                child: FilledButton.tonalIcon(
                  onPressed: () => changePlaylistCover(context, ctrl, playlist),
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                  label: const Text('ضيف صورة للقايمة'),
                ),
              ),
            ),
          ),
        // الاسم الكبير
        PositionedDirectional(
          start: 20,
          end: 20,
          bottom: 18,
          child: IgnorePointer(
            child: Opacity(
              opacity: bigOpacity,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playlist.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 34,
                      fontWeight: FontWeight.w800,
                      height: 1.15,
                      color: Colors.white,
                      shadows: [Shadow(blurRadius: 12, color: Colors.black54)],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 14,
                      color: Colors.white.withValues(alpha: 0.85),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        // الاسم الصغير في الشريط بعد ما يتطوي
        PositionedDirectional(
          top: top,
          height: kToolbarHeight,
          start: 64,
          end: 172,
          child: IgnorePointer(
            child: Opacity(
              opacity: smallOpacity,
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  playlist.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class PlaylistPage extends StatelessWidget {
  final PlayerController ctrl;
  final Playlist playlist;
  const PlaylistPage({super.key, required this.ctrl, required this.playlist});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        final songs = ctrl.songsOf(playlist);
        final size = MediaQuery.of(context).size;
        final expanded = min(size.height * 0.52, size.width * 1.15);
        final anim =
            ModalRoute.of(context)?.animation ?? kAlwaysCompleteAnimation;
        final subtitle = songs.isEmpty
            ? 'قايمة فاضية'
            : '${songs.length} أغنية  •  ${fmtTotal(songs)}';

        return Scaffold(
          body: CustomScrollView(
            physics: const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
            slivers: [
              SliverAppBar(
                pinned: true,
                stretch: true,
                expandedHeight: expanded,
                backgroundColor: ctrl.bar,
                surfaceTintColor: Colors.transparent,
                scrolledUnderElevation: 0,
                automaticallyImplyLeading: false,
                leading: _RoundIcon(
                  icon: Icons.arrow_back,
                  tooltip: 'رجوع',
                  onTap: () => Navigator.of(context).maybePop(),
                ),
                actions: [
                  _RoundIcon(
                    icon: Icons.photo_camera_outlined,
                    tooltip: 'صورة القايمة',
                    onTap: () => changePlaylistCover(context, ctrl, playlist),
                  ),
                  _RoundIcon(
                    icon: Icons.edit_outlined,
                    tooltip: 'تعديل الاسم',
                    onTap: () async {
                      final n = await askName(
                        context,
                        title: 'تعديل الاسم',
                        initial: playlist.name,
                      );
                      if (n != null) await ctrl.renamePlaylist(playlist, n);
                    },
                  ),
                  _RoundIcon(
                    icon: Icons.playlist_add,
                    tooltip: 'إضافة أغاني',
                    onTap: () => pickSongs(context, ctrl, playlist),
                  ),
                  const SizedBox(width: 4),
                ],
                flexibleSpace: _PlaylistHeader(
                  ctrl: ctrl,
                  playlist: playlist,
                  subtitle: subtitle,
                ),
              ),
              if (songs.isNotEmpty)
                SliverToBoxAdapter(
                  child: _Reveal(
                    anim: anim,
                    order: 0,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: () => ctrl.playFrom(songs, 0),
                              icon: const Icon(Icons.play_arrow_rounded),
                              label: const Text('تشغيل'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: FilledButton.tonalIcon(
                              onPressed: () => ctrl.playShuffled(songs),
                              icon: const Icon(Icons.shuffle),
                              label: const Text('عشوائي'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (songs.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: EmptyState(
                    icon: Icons.library_add_outlined,
                    text: 'القايمة فاضية. ضيف أغانيك',
                    actionLabel: 'إضافة أغاني',
                    onAction: () => pickSongs(context, ctrl, playlist),
                  ),
                )
              else
                SliverList.builder(
                  itemCount: songs.length,
                  itemBuilder: (context, idx) {
                    final s = songs[idx];
                    return _Reveal(
                      anim: anim,
                      order: idx + 1,
                      child: Dismissible(
                        key: ValueKey('${playlist.id}-${s.id}'),
                        direction: DismissDirection.horizontal,
                        background: Container(
                          color: Colors.red.shade900,
                          alignment: Alignment.center,
                          child: const Icon(Icons.delete_outline),
                        ),
                        onDismissed: (_) {
                          ctrl.removeFromPlaylist(playlist, s.id);
                          messengerKey.currentState?.showSnackBar(
                            SnackBar(
                              content: const Text('اتشالت من القايمة'),
                              action: SnackBarAction(
                                label: 'تراجع',
                                onPressed: () =>
                                    ctrl.toggleInPlaylist(playlist, s.id),
                              ),
                            ),
                          );
                        },
                        child: SongTile(
                          ctrl: ctrl,
                          song: s,
                          onTap: () => ctrl.playFrom(songs, idx),
                        ),
                      ),
                    );
                  },
                ),
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
            ],
          ),
          bottomNavigationBar: MiniPlayer(ctrl: ctrl),
        );
      },
    );
  }
}

class SongPickerPage extends StatefulWidget {
  final PlayerController ctrl;
  final Set<int> initial;
  final String title;
  const SongPickerPage({
    super.key,
    required this.ctrl,
    required this.initial,
    required this.title,
  });

  @override
  State<SongPickerPage> createState() => _SongPickerPageState();
}

class _SongPickerPageState extends State<SongPickerPage> {
  late final Set<int> selected = {...widget.initial};
  String q = '';

  @override
  Widget build(BuildContext context) {
    final query = q.trim().toLowerCase();
    final songs = query.isEmpty
        ? widget.ctrl.allSongs
        : widget.ctrl.allSongs.where((s) {
            return s.title.toLowerCase().contains(query) ||
                artistOf(s).toLowerCase().contains(query);
          }).toList();

    return Scaffold(
      appBar: AppBar(
        title: Text(
          'أضف إلى ${widget.title}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(selected),
            child: Text('تم (${selected.length})'),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              onChanged: (v) => setState(() => q = v),
              decoration: InputDecoration(
                hintText: 'دوّر على أغنية أو فنان',
                prefixIcon: const Icon(Icons.search),
                filled: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(28),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: songs.length,
              itemBuilder: (context, i) {
                final s = songs[i];
                return CheckboxListTile(
                  value: selected.contains(s.id),
                  controlAffinity: ListTileControlAffinity.leading,
                  onChanged: (v) {
                    setState(() {
                      if (v == true) {
                        selected.add(s.id);
                      } else {
                        selected.remove(s.id);
                      }
                    });
                  },
                  secondary: Artwork(id: s.id, size: 44, radius: 8),
                  title: Text(
                    s.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    artistOf(s),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// بتظهر لما تضغط ضغطة طويلة على أي أغنية
void showAddToPlaylistSheet(
  BuildContext context,
  PlayerController ctrl,
  SongModel song,
) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      return ListenableBuilder(
        listenable: ctrl,
        builder: (context, _) {
          return SafeArea(
            child: ListView(
              shrinkWrap: true,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                  child: Text(
                    'أضف "${song.title}" إلى قايمة',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.add),
                  title: const Text('قايمة جديدة'),
                  onTap: () async {
                    final name = await askName(
                      sheetContext,
                      title: 'قايمة جديدة',
                    );
                    if (name == null) return;
                    final p = await ctrl.createPlaylist(name);
                    await ctrl.toggleInPlaylist(p, song.id);
                  },
                ),
                for (final p in ctrl.playlists)
                  CheckboxListTile(
                    value: p.songIds.contains(song.id),
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(p.name),
                    onChanged: (_) => ctrl.toggleInPlaylist(p, song.id),
                  ),
              ],
            ),
          );
        },
      );
    },
  );
}

// ------------------------------------------------------------
//  تبويب المفضلة
// ------------------------------------------------------------

class FavoritesTab extends StatelessWidget {
  final PlayerController ctrl;
  const FavoritesTab({super.key, required this.ctrl});

  @override
  Widget build(BuildContext context) {
    final favs = ctrl.favSongs;
    if (favs.isEmpty) {
      return const EmptyState(
        icon: Icons.favorite_border,
        text: 'دوس على القلب جنب أي أغنية وهتلاقيها هنا',
      );
    }
    return SongList(ctrl: ctrl, songs: favs, showHeader: true);
  }
}

// ------------------------------------------------------------
//  تبويب البحث
// ------------------------------------------------------------

class SearchTab extends StatefulWidget {
  final PlayerController ctrl;
  const SearchTab({super.key, required this.ctrl});

  @override
  State<SearchTab> createState() => _SearchTabState();
}

class _SearchTabState extends State<SearchTab> {
  final TextEditingController _text = TextEditingController();
  String _q = '';

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.ctrl;
    final q = _q.trim().toLowerCase();
    final results = q.isEmpty
        ? <SongModel>[]
        : ctrl.allSongs.where((s) {
            return s.title.toLowerCase().contains(q) ||
                artistOf(s).toLowerCase().contains(q) ||
                (s.album ?? '').toLowerCase().contains(q);
          }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: TextField(
            controller: _text,
            onChanged: (v) => setState(() => _q = v),
            decoration: InputDecoration(
              hintText: 'ابحث باسم الأغنية أو الفنان أو الألبوم',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _q.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        _text.clear();
                        setState(() => _q = '');
                      },
                    ),
              filled: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(28),
                borderSide: BorderSide.none,
              ),
            ),
          ),
        ),
        Expanded(
          child: q.isEmpty
              ? const EmptyState(
                  icon: Icons.search,
                  text: 'اكتب أي حاجة وأنا أدوّرلك',
                )
              : results.isEmpty
                  ? const EmptyState(
                      icon: Icons.search_off,
                      text: 'مفيش نتايج. جرّب كلمة تانية',
                    )
                  : SongList(
                      ctrl: ctrl,
                      songs: results,
                      showHeader: false,
                    ),
        ),
      ],
    );
  }
}

// ------------------------------------------------------------
//  قايمة الأغاني + العنصر
// ------------------------------------------------------------

class SongList extends StatelessWidget {
  final PlayerController ctrl;
  final List<SongModel> songs;
  final bool showHeader;
  const SongList({
    super.key,
    required this.ctrl,
    required this.songs,
    required this.showHeader,
  });

  @override
  Widget build(BuildContext context) {
    final extra = showHeader ? 1 : 0;
    return ListView.builder(
      itemCount: songs.length + extra,
      itemBuilder: (context, i) {
        if (showHeader && i == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${songs.length} أغنية',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: () => ctrl.playShuffled(songs),
                  icon: const Icon(Icons.shuffle),
                  label: const Text('تشغيل عشوائي'),
                ),
              ],
            ),
          );
        }
        final idx = i - extra;
        return SongTile(
          ctrl: ctrl,
          song: songs[idx],
          onTap: () => ctrl.playFrom(songs, idx),
        );
      },
    );
  }
}

class SongTile extends StatelessWidget {
  final PlayerController ctrl;
  final SongModel song;
  final VoidCallback onTap;
  const SongTile({
    super.key,
    required this.ctrl,
    required this.song,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final playing = ctrl.current?.id == song.id;
    final fav = ctrl.isFav(song.id);
    final dur = Duration(milliseconds: song.duration ?? 0);

    return ListTile(
      leading: Artwork(id: song.id, size: 52, radius: 12),
      title: Text(
        song.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: playing ? scheme.primary : null,
          fontWeight: playing ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      subtitle: Text(
        '${kVideos.containsKey(song.id) ? 'MV  •  ' : ''}${artistOf(song)}  •  ${fmt(dur)}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: IconButton(
        icon: Icon(
          fav ? Icons.favorite : Icons.favorite_border,
          color: fav ? scheme.primary : null,
        ),
        onPressed: () => ctrl.toggleFav(song.id),
      ),
      onTap: onTap,
      onLongPress: () => showAddToPlaylistSheet(context, ctrl, song),
    );
  }
}

// ------------------------------------------------------------
//  صورة الألبوم
// ------------------------------------------------------------

class Artwork extends StatelessWidget {
  final int id;
  final double size;
  final double radius;
  const Artwork({
    super.key,
    required this.id,
    required this.size,
    required this.radius,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final basePlaceholder = Container(
      width: size,
      height: size,
      color: scheme.primaryContainer,
      child: Icon(
        Icons.music_note,
        size: size * 0.45,
        color: scheme.onPrimaryContainer,
      ),
    );
    // لو مفيش غلاف بنستخدم لقطة من الكليب
    final ref = kVideos[id];
    final Widget placeholder = ref == null
        ? basePlaceholder
        : FutureBuilder<Uint8List?>(
            future: videoThumb(ref, big: size > 200),
            builder: (context, snap) {
              final b = snap.data;
              if (b == null) return basePlaceholder;
              return Image.memory(
                b,
                width: size,
                height: size,
                fit: BoxFit.cover,
                gaplessPlayback: true,
              );
            },
          );

    if (id < 0) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: SizedBox(width: size, height: size, child: placeholder),
      );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox(
        width: size,
        height: size,
        child: QueryArtworkWidget(
          id: id,
          type: ArtworkType.AUDIO,
          size: size > 100 ? 800 : 200,
          quality: 100,
          artworkWidth: size,
          artworkHeight: size,
          artworkFit: BoxFit.cover,
          artworkBorder: BorderRadius.zero,
          keepOldArtwork: true,
          nullArtworkWidget: placeholder,
        ),
      ),
    );
  }
}

// ------------------------------------------------------------
//  حالات فاضية
// ------------------------------------------------------------

class EmptyState extends StatelessWidget {
  final IconData icon;
  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;
  const EmptyState({
    super.key,
    required this.icon,
    required this.text,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 64, color: Colors.white38),
            const SizedBox(height: 16),
            Text(
              text,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge,
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 20),
              FilledButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------
//  المشغّل المصغّر (أسفل الشاشة)
// ------------------------------------------------------------

class MiniPlayer extends StatelessWidget {
  final PlayerController ctrl;
  const MiniPlayer({super.key, required this.ctrl});

  @override
  Widget build(BuildContext context) {
    final song = ctrl.current;
    // أول ما تدوس على أغنية الشريط بيطلع من تحت بنعومة
    return AnimatedSize(
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOutCubic,
      alignment: Alignment.bottomCenter,
      child: song == null
          ? const SizedBox(width: double.infinity)
          : _buildBar(context, song),
    );
  }

  Widget _buildBar(BuildContext context, SongModel song) {
    return Material(
      color: Color.alphaBlend(Colors.black.withValues(alpha: 0.4), ctrl.accent),
      child: InkWell(
        onTap: () => openNowPlaying(context, ctrl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            StreamBuilder<Duration>(
              stream: ctrl.player.positionStream,
              builder: (context, snap) {
                final pos = snap.data?.inMilliseconds ?? 0;
                final total = ctrl.player.duration?.inMilliseconds ?? 0;
                final value = total > 0 ? (pos / total).clamp(0.0, 1.0) : 0.0;
                return LinearProgressIndicator(
                  value: value.toDouble(),
                  minHeight: 2,
                  backgroundColor: Colors.transparent,
                );
              },
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  // الأسطوانة بره في الشريط، وبتكبر وتطلع لفوق لما تفتح الشاشة
                  Hero(
                    tag: 'now-disc',
                    createRectTween: (begin, end) =>
                        RectTween(begin: begin, end: end),
                    child: SpinningDisc(
                      player: ctrl.player,
                      songId: song.id,
                      size: 58,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          song.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        Text(
                          artistOf(song),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  Directionality(
                    textDirection: TextDirection.ltr,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.skip_previous_rounded),
                          onPressed: ctrl.previous,
                        ),
                        StreamBuilder<PlayerState>(
                          stream: ctrl.player.playerStateStream,
                          builder: (context, snap) {
                            final playing = snap.data?.playing ?? false;
                            return IconButton(
                              iconSize: 36,
                              icon: Icon(
                                playing
                                    ? Icons.pause_circle_filled
                                    : Icons.play_circle_fill,
                              ),
                              onPressed: ctrl.togglePlay,
                            );
                          },
                        ),
                        IconButton(
                          icon: const Icon(Icons.skip_next_rounded),
                          onPressed: () => ctrl.next(),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------
//  شاشة التشغيل الكاملة: بتطلع من تحت لفوق
// ------------------------------------------------------------

Future<void> openNowPlaying(BuildContext context, PlayerController ctrl) {
  return Navigator.of(context).push(
    PageRouteBuilder<void>(
      transitionDuration: const Duration(milliseconds: 620),
      reverseTransitionDuration: const Duration(milliseconds: 480),
      pageBuilder: (_, _, _) => NowPlayingPage(ctrl: ctrl),
      transitionsBuilder: (_, anim, _, child) {
        final slide = anim.drive(
          Tween<Offset>(begin: const Offset(0, 1), end: Offset.zero)
              .chain(CurveTween(curve: Curves.easeOutCubic)),
        );
        return SlideTransition(position: slide, child: child);
      },
    ),
  );
}

class NowPlayingPage extends StatelessWidget {
  final PlayerController ctrl;
  const NowPlayingPage({super.key, required this.ctrl});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        // لون الصفحة بيتغير مع صورة الأغنية (ولو مفيش صورة بيرجع للون التطبيق)
        final Color bgT;
        final Color fgT;
        final art = ctrl.artColor;
        if (art == null) {
          final hsl = HSLColor.fromColor(ctrl.accent);
          bgT = hsl.withSaturation(0.22).withLightness(0.18).toColor();
          fgT = hsl.withSaturation(0.30).withLightness(0.78).toColor();
        } else {
          final hsl = HSLColor.fromColor(art);
          final sat = hsl.saturation.clamp(0.2, 0.55).toDouble();
          bgT = hsl.withSaturation(sat).withLightness(0.22).toColor();
          fgT = hsl
              .withSaturation(min(sat, 0.45).toDouble())
              .withLightness(0.85)
              .toColor();
        }
        return TweenAnimationBuilder<Color?>(
          tween: ColorTween(end: bgT),
          duration: const Duration(milliseconds: 700),
          builder: (context, bgA, _) => TweenAnimationBuilder<Color?>(
            tween: ColorTween(end: fgT),
            duration: const Duration(milliseconds: 700),
            builder: (context, fgA, _) =>
                _page(context, bgA ?? bgT, fgA ?? fgT),
          ),
        );
      },
    );
  }

  Widget _page(BuildContext context, Color bg, Color fg) {
    final song = ctrl.current;
    final dim = fg.withValues(alpha: 0.6);

    if (song == null) {
      return Scaffold(
        backgroundColor: bg,
        appBar: AppBar(backgroundColor: Colors.transparent),
        body: const EmptyState(
          icon: Icons.music_off,
          text: 'مفيش أغنية شغّالة',
        ),
      );
    }

    final fav = ctrl.isFav(song.id);
    final hasLyrics = ctrl.lyrics.containsKey(song.id);
    final hasVideo = ctrl.hasVideo(song);
    final videoOn = hasVideo && ctrl.showVideo;
    final media = MediaQuery.of(context);
    final topPad = media.padding.top;
    final bottomPad = media.padding.bottom;

    return Scaffold(
      backgroundColor: bg,
      body: LayoutBuilder(
        builder: (context, outer) {
          final innerH = outer.maxHeight - topPad - bottomPad;
          final side = min(
            outer.maxWidth - 48,
            max(120.0, innerH - 440),
          );
          final videoH = topPad + 20 + side;
          return Stack(
            children: [
              // ---------- الفيديو: ملء العرض وبيدوب في لون الصفحة ----------
              if (videoOn)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: videoH,
                  child: VideoLayer(ctrl: ctrl, bg: bg),
                ),
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  // اسحب لتحت عشان تقفل
                  onVerticalDragEnd: (d) {
                    if ((d.primaryVelocity ?? 0) > 500) {
                      Navigator.of(context).maybePop();
                    }
                  },
                  child: SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      child: Column(
                        children: [
                          const SizedBox(height: 20),
                          // ---------- الصورة (أو مكان الفيديو) ----------
                          SizedBox(
                            height: side,
                            width: double.infinity,
                            child: Center(
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 400),
                                child: videoOn
                                    ? const SizedBox.shrink(key: ValueKey('video'))
                                    : SizedBox(
                                        key: ValueKey(song.id),
                                        width: side,
                                        height: side,
                                        child: Artwork(
                                          id: song.id,
                                          size: side,
                                          radius: 28,
                                        ),
                                      ),
                              ),
                            ),
                          ),
                          const Spacer(flex: 3),
                        // ---------- الاسم + الفنان + الأيقونات ----------
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Text(
                            song.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 30,
                              fontWeight: FontWeight.w800,
                              height: 1.2,
                              color: fg,
                            ),
                          ),
                        ),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                artistOf(song),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 16, color: dim),
                              ),
                            ),
                            if (hasVideo) ...[
                              GestureDetector(
                                onTap: ctrl.toggleVideo,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: videoOn ? fg : Colors.transparent,
                                    border: Border.all(
                                      color: videoOn ? fg : dim,
                                      width: 2,
                                    ),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    'MV',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w900,
                                      color: videoOn ? bg : fg,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            GestureDetector(
                              onTap: () => openLyrics(context, ctrl),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  border: Border.all(
                                    color: hasLyrics ? fg : dim,
                                    width: 2,
                                  ),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  'كلمات',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                    color: hasLyrics ? fg : dim,
                                  ),
                                ),
                              ),
                            ),
                            IconButton(
                              icon: Icon(
                                fav ? Icons.favorite : Icons.favorite_border,
                                color: fg,
                                size: 28,
                              ),
                              onPressed: () => ctrl.toggleFav(song.id),
                            ),
                            PopupMenuButton<String>(
                              icon: Icon(Icons.more_vert, color: dim),
                              onSelected: (v) {
                                if (v == 'shuffle') {
                                  ctrl.toggleShuffle();
                                } else if (v == 'playlist') {
                                  showAddToPlaylistSheet(context, ctrl, song);
                                } else if (v == 'sleep') {
                                  showSettingsSheet(context, ctrl);
                                } else if (v.startsWith('sp')) {
                                  ctrl.setSpeed(double.parse(v.substring(2)));
                                }
                              },
                              itemBuilder: (context) => [
                                CheckedPopupMenuItem(
                                  value: 'shuffle',
                                  checked: ctrl.shuffle,
                                  child: const Text('تشغيل عشوائي'),
                                ),
                                const PopupMenuItem(
                                  value: 'playlist',
                                  child: Text('إضافة لقايمة'),
                                ),
                                const PopupMenuItem(
                                  value: 'sleep',
                                  child: Text('مؤقت النوم'),
                                ),
                                const PopupMenuDivider(),
                                for (final s in const [0.75, 1.0, 1.25, 1.5, 2.0])
                                  CheckedPopupMenuItem(
                                    value: 'sp$s',
                                    checked: ctrl.speed == s,
                                    child: Text('السرعة ${s}x'),
                                  ),
                              ],
                            ),
                          ],
                        ),
                        const Spacer(flex: 2),
                        // ---------- الكلمات: مكان المربع الأحمر ----------
                        LyricsTicker(
                          ctrl: ctrl,
                          rowHeight: 44,
                          fontCenter: 19,
                          fontSide: 15,
                          color: fg,
                        ),
                        const Spacer(flex: 2),
                        // ---------- الشريط ----------
                        SeekBar(player: ctrl.player, color: fg),
                        const Spacer(flex: 3),
                        // ---------- التحكم ----------
                        Directionality(
                          textDirection: TextDirection.ltr,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                IconButton(
                                  iconSize: 54,
                                  color: fg,
                                  icon: const Icon(Icons.fast_rewind_rounded),
                                  onPressed: ctrl.previous,
                                ),
                                _PausePlay(ctrl: ctrl, color: fg),
                                IconButton(
                                  iconSize: 54,
                                  color: fg,
                                  icon: const Icon(Icons.fast_forward_rounded),
                                  onPressed: () => ctrl.next(),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const Spacer(flex: 3),
                        // ---------- الصف اللي تحت ----------
                        Directionality(
                          textDirection: TextDirection.ltr,
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              IconButton(
                                tooltip: 'نمط التشغيل',
                                icon: Icon(
                                  ctrl.repeat == RepeatMode.one
                                      ? Icons.repeat_one
                                      : (ctrl.shuffle &&
                                              ctrl.repeat == RepeatMode.off
                                          ? Icons.shuffle
                                          : Icons.repeat),
                                  color: (ctrl.repeat != RepeatMode.off ||
                                          ctrl.shuffle)
                                      ? fg
                                      : dim,
                                ),
                                onPressed: ctrl.cycleRepeat,
                              ),
                              TextButton(
                                onPressed: () => showQueueSheet(context, ctrl),
                                child: Text(
                                  'القايمة (${ctrl.queue.length})',
                                  style: TextStyle(color: dim, fontSize: 15),
                                ),
                              ),
                              IconButton(
                                tooltip: 'الإعدادات',
                                icon: Icon(Icons.tune, color: dim),
                                onPressed: () => showSettingsSheet(context, ctrl),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 4),
                      ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// طبقة الفيديو: بتملا العرض وتتلاشى تدريجيًا في لون الخلفية
class VideoLayer extends StatelessWidget {
  final PlayerController ctrl;
  final Color bg;
  const VideoLayer({super.key, required this.ctrl, required this.bg});

  @override
  Widget build(BuildContext context) {
    final c = ctrl.vc;
    final ready = ctrl.videoReady && c != null && c.value.isInitialized;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (ready)
          ClipRect(
            child: FittedBox(
              fit: BoxFit.cover,
              child: SizedBox(
                width: c.value.size.width,
                height: c.value.size.height,
                child: VideoPlayer(c),
              ),
            ),
          )
        else
          const Center(
            child: SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        // ضل خفيف فوق عشان شريط الحالة
        Align(
          alignment: Alignment.topCenter,
          child: Container(
            height: 90,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.black.withValues(alpha: 0.35), Colors.transparent],
              ),
            ),
          ),
        ),
        // تلاشي تحت في لون الصفحة
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Colors.transparent, bg],
              stops: const [0.0, 0.6, 1.0],
            ),
          ),
        ),
      ],
    );
  }
}

class _PausePlay extends StatelessWidget {
  final PlayerController ctrl;
  final Color color;
  const _PausePlay({required this.ctrl, required this.color});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<PlayerState>(
      stream: ctrl.player.playerStateStream,
      builder: (context, snap) {
        final state = snap.data;
        final playing = state?.playing ?? false;
        final p = state?.processingState;
        final busy =
            p == ProcessingState.loading || p == ProcessingState.buffering;
        if (busy) {
          return SizedBox(
            width: 80,
            height: 80,
            child: Center(
              child: SizedBox(
                width: 34,
                height: 34,
                child: CircularProgressIndicator(strokeWidth: 3, color: color),
              ),
            ),
          );
        }
        return IconButton(
          iconSize: 80,
          color: color,
          icon: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
          onPressed: ctrl.togglePlay,
        );
      },
    );
  }
}

// ------------------------------------------------------------
//  3 سطور كلمات: النص واضح، اللي فوقه وتحته خفيف
//  والسطور بتطلع لفوق بنعومة كأنها طايرة مع الأغنية
// ------------------------------------------------------------

class LyricsTicker extends StatefulWidget {
  final PlayerController ctrl;
  final double rowHeight;
  final double fontCenter;
  final double fontSide;
  final Color color;
  const LyricsTicker({
    super.key,
    required this.ctrl,
    this.rowHeight = 56,
    this.fontCenter = 21,
    this.fontSide = 16,
    this.color = Colors.white,
  });

  @override
  State<LyricsTicker> createState() => _LyricsTickerState();
}

class _LyricsTickerState extends State<LyricsTicker> {
  static const Duration flight = Duration(milliseconds: 750);

  StreamSubscription<Duration>? _sub;
  int? _songId;
  String? _raw;
  List<String> _texts = [];
  List<Duration>? _times; // null = كلمات من غير توقيت
  int _active = -1;

  @override
  void initState() {
    super.initState();
    _sub = widget.ctrl.player.positionStream.listen(_onPos);
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _load() {
    final id = widget.ctrl.current?.id;
    final raw = id == null ? null : widget.ctrl.lyrics[id];
    if (id == _songId && raw == _raw) return;
    _songId = id;
    _raw = raw;
    _active = -1;
    _texts = [];
    _times = null;
    if (raw == null || raw.trim().isEmpty) return;

    final lrc = parseLrc(raw);
    if (lrc != null) {
      _texts = lrc.map((l) => l.text.isEmpty ? '♪' : l.text).toList();
      _times = lrc.map((l) => l.time).toList();
    } else {
      _texts = plainLyrics(raw)
          .split(RegExp(r'\r?\n'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }
  }

  void _onPos(Duration p) {
    if (_texts.isEmpty || !mounted) return;
    var idx = -1;
    final times = _times;
    if (times != null) {
      final pos = p + const Duration(milliseconds: 250);
      for (var i = 0; i < times.length; i++) {
        if (times[i] <= pos) {
          idx = i;
        } else {
          break;
        }
      }
    } else {
      // من غير توقيت: تقدير بنسبة التقدّم في الأغنية
      final total = widget.ctrl.player.duration?.inMilliseconds ?? 0;
      if (total <= 0) return;
      idx = ((p.inMilliseconds / total) * _texts.length)
          .floor()
          .clamp(0, _texts.length - 1);
    }
    if (idx != _active) setState(() => _active = idx);
  }

  Widget _line(int i) {
    final d = i - _active; // من -2 لـ 2
    final center = d == 0;
    final near = d.abs() == 1;
    return AnimatedPositioned(
      key: ValueKey('ln$i'),
      duration: flight,
      curve: Curves.easeInOutCubic,
      left: 0,
      right: 0,
      top: (d + 1) * widget.rowHeight,
      height: widget.rowHeight,
      child: AnimatedOpacity(
        duration: flight,
        curve: Curves.easeInOut,
        opacity: center ? 1.0 : (near ? 0.35 : 0.0),
        child: Center(
          child: AnimatedDefaultTextStyle(
            duration: flight,
            curve: Curves.easeInOut,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: center ? widget.fontCenter : widget.fontSide,
              fontWeight: center ? FontWeight.bold : FontWeight.w500,
              height: 1.25,
              color: widget.color,
            ),
            child: Text(_texts[i]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.ctrl;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        _load();
        final song = ctrl.current;

        Widget content;
        if (_texts.isEmpty) {
          final loading = song != null && ctrl.lyricsLoading.contains(song.id);
          final missed = song != null && ctrl.lyricsMissed.contains(song.id);
          content = Center(
            key: const ValueKey('empty'),
            child: Text(
              loading
                  ? 'بدوّر على الكلمات...'
                  : (missed ? 'مفيش كلمات للأغنية دي' : ''),
              style: TextStyle(
                fontSize: 14,
                color: Colors.white.withValues(alpha: 0.45),
              ),
            ),
          );
        } else {
          final from = max(0, _active - 2);
          final to = min(_texts.length - 1, _active + 2);
          content = Stack(
            key: ValueKey('lyr$_songId'),
            children: [for (var i = from; i <= to; i++) _line(i)],
          );
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => openLyrics(context, ctrl),
          child: SizedBox(
            height: widget.rowHeight * 3,
            width: double.infinity,
            child: ClipRect(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 500),
                child: content,
              ),
            ),
          ),
        );
      },
    );
  }
}

// ------------------------------------------------------------
//  الأسطوانة الدوّارة + حلقة التقدّم البيضا
// ------------------------------------------------------------

class SpinningDisc extends StatefulWidget {
  final AudioPlayer player;
  final int songId;
  final double size;
  const SpinningDisc({
    super.key,
    required this.player,
    required this.songId,
    required this.size,
  });

  @override
  State<SpinningDisc> createState() => _SpinningDiscState();
}

class _SpinningDiscState extends State<SpinningDisc>
    with SingleTickerProviderStateMixin {
  // آخر زاوية، عشان الأسطوانة تكمّل دوران من غير ما "ترجع" لما تتنقل بين الصغيرة والكبيرة
  static double _lastTurns = 0;

  late final AnimationController _rot = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 12),
    value: _lastTurns,
  );
  StreamSubscription<bool>? _sub;

  @override
  void initState() {
    super.initState();
    _rot.addListener(() => _lastTurns = _rot.value);
    if (widget.player.playing) _rot.repeat();
    _sub = widget.player.playingStream.listen((playing) {
      if (!mounted) return;
      if (playing) {
        if (!_rot.isAnimating) _rot.repeat();
      } else {
        _rot.stop();
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _rot.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      // بيتحسب من المساحة الفعلية، فبيكبر ويصغر سلس وقت الحركة بين الشريط والشاشة الكاملة
      child: LayoutBuilder(
        builder: (context, box) {
          final size = box.biggest.shortestSide;
          final ring = max(2.5, size * 0.021);
          final gap = max(2.0, size * 0.03);
          final discSize = size - (ring + gap) * 2;
          final hole = max(5.0, discSize * 0.06);

          return Stack(
            alignment: Alignment.center,
            children: [
              // الشريط الأبيض: بيملى كل ما الأغنية تتقدّم
              Positioned.fill(
                child: Padding(
                  padding: EdgeInsets.all(ring / 2),
                  child: StreamBuilder<Duration>(
                    stream: widget.player.positionStream,
                    builder: (context, snap) {
                      final pos = snap.data?.inMilliseconds ?? 0;
                      final total = widget.player.duration?.inMilliseconds ?? 0;
                      final value =
                          total > 0 ? (pos / total).clamp(0.0, 1.0) : 0.0;
                      return CircularProgressIndicator(
                        value: value.toDouble(),
                        strokeWidth: ring,
                        strokeCap: StrokeCap.round,
                        color: Colors.white,
                        backgroundColor: Colors.white24,
                      );
                    },
                  ),
                ),
              ),
              // الأسطوانة نفسها
              RotationTransition(
                turns: _rot,
                child: SizedBox(
                  width: discSize,
                  height: discSize,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Container(
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: Color(0xFF0A0A0A),
                        ),
                      ),
                      CustomPaint(
                        size: Size(discSize, discSize),
                        painter: _GroovesPainter(),
                      ),
                      Artwork(
                        id: widget.songId,
                        size: discSize * 0.62,
                        radius: discSize * 0.31,
                      ),
                      Container(
                        width: hole,
                        height: hole,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.black,
                          border: Border.all(
                            color: Colors.white24,
                            width: hole > 12 ? 2 : 1,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _GroovesPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2;

    final groove = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = Colors.white.withValues(alpha: 0.07);
    for (double x = r * 0.66; x < r - 2; x += 5) {
      canvas.drawCircle(c, x, groove);
    }

    final edge = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = Colors.white.withValues(alpha: 0.12);
    canvas.drawCircle(c, r - 1, edge);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class BigPlayButton extends StatelessWidget {
  final PlayerController ctrl;
  const BigPlayButton({super.key, required this.ctrl});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return StreamBuilder<PlayerState>(
      stream: ctrl.player.playerStateStream,
      builder: (context, snap) {
        final state = snap.data;
        final playing = state?.playing ?? false;
        final processing = state?.processingState;
        final busy = processing == ProcessingState.loading ||
            processing == ProcessingState.buffering;

        return Container(
          width: 76,
          height: 76,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: scheme.primary,
            boxShadow: [
              BoxShadow(
                color: scheme.primary.withValues(alpha: 0.5),
                blurRadius: 24,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: busy
              ? Padding(
                  padding: const EdgeInsets.all(22),
                  child: CircularProgressIndicator(
                    strokeWidth: 3,
                    color: scheme.onPrimary,
                  ),
                )
              : IconButton(
                  iconSize: 42,
                  color: scheme.onPrimary,
                  icon: Icon(
                    playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  ),
                  onPressed: ctrl.togglePlay,
                ),
        );
      },
    );
  }
}

// ------------------------------------------------------------
//  شريط التقدّم
// ------------------------------------------------------------

class SeekBar extends StatefulWidget {
  final AudioPlayer player;
  final Color? color;
  const SeekBar({super.key, required this.player, this.color});

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  double? _drag;

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: StreamBuilder<Duration?>(
        stream: player.durationStream,
        builder: (context, durSnap) {
          final total = durSnap.data ?? Duration.zero;
          final hi = total.inMilliseconds > 0
              ? total.inMilliseconds.toDouble()
              : 1.0;
          return StreamBuilder<Duration>(
            stream: player.positionStream,
            builder: (context, posSnap) {
              final pos = posSnap.data ?? Duration.zero;
              final raw = _drag ?? pos.inMilliseconds.toDouble();
              final val = raw.clamp(0.0, hi).toDouble();
              return Column(
                children: [
                  SliderTheme(
                    data: widget.color == null
                        ? SliderTheme.of(context)
                        : SliderTheme.of(context).copyWith(
                            trackHeight: 4,
                            activeTrackColor: widget.color,
                            inactiveTrackColor:
                                widget.color!.withValues(alpha: 0.18),
                            thumbColor: widget.color,
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 5,
                            ),
                            overlayShape: SliderComponentShape.noOverlay,
                            trackShape: const RoundedRectSliderTrackShape(),
                          ),
                    child: Slider(
                      value: val,
                      max: hi,
                      onChanged: (v) => setState(() => _drag = v),
                      onChangeEnd: (v) {
                        player.seek(Duration(milliseconds: v.round()));
                        setState(() => _drag = null);
                      },
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: widget.color == null ? 16 : 4,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          fmt(Duration(milliseconds: val.round())),
                          style: TextStyle(color: widget.color?.withValues(alpha: 0.7)),
                        ),
                        Text(
                          fmt(total),
                          style: TextStyle(color: widget.color?.withValues(alpha: 0.7)),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

// ------------------------------------------------------------
//  قايمة التشغيل الحالية
// ------------------------------------------------------------

void showQueueSheet(BuildContext context, PlayerController ctrl) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      return ListenableBuilder(
        listenable: ctrl,
        builder: (context, _) {
          final scheme = Theme.of(context).colorScheme;
          return SizedBox(
            height: MediaQuery.of(context).size.height * 0.65,
            child: ListView.builder(
              itemCount: ctrl.queue.length,
              itemBuilder: (context, i) {
                final s = ctrl.queue[i];
                final isCurrent = i == ctrl.index;
                return ListTile(
                  leading: Artwork(id: s.id, size: 44, radius: 8),
                  title: Text(
                    s.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isCurrent ? scheme.primary : null,
                      fontWeight:
                          isCurrent ? FontWeight.bold : FontWeight.normal,
                    ),
                  ),
                  subtitle: Text(
                    artistOf(s),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: isCurrent
                      ? Icon(Icons.graphic_eq, color: scheme.primary)
                      : null,
                  onTap: () => ctrl.jumpTo(i),
                );
              },
            ),
          );
        },
      );
    },
  );
}

// ------------------------------------------------------------
//  الإعدادات: الألوان + مؤقت النوم
// ------------------------------------------------------------

void showSettingsSheet(BuildContext context, PlayerController ctrl) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) {
      return ListenableBuilder(
        listenable: ctrl,
        builder: (context, _) {
          final remaining = ctrl.sleepEnd == null
              ? null
              : ctrl.sleepEnd!.difference(DateTime.now()).inMinutes + 1;

          return SafeArea(
            child: SingleChildScrollView(
             child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'لون التطبيق',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      for (int i = 0; i < kAccents.length; i++)
                        GestureDetector(
                          onTap: () => ctrl.setAccent(i),
                          child: Tooltip(
                            message: kAccentNames[i],
                            child: Container(
                              width: 48,
                              height: 48,
                              decoration: BoxDecoration(
                                color: kAccents[i],
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: ctrl.accentIndex == i
                                      ? Colors.white
                                      : Colors.transparent,
                                  width: 3,
                                ),
                              ),
                              child: ctrl.accentIndex == i
                                  ? const Icon(Icons.check, color: Colors.white)
                                  : null,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 28),
                  Text(
                    'مؤقت النوم',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    remaining == null
                        ? 'الموسيقى هتفضل شغّالة'
                        : 'هيوقف بعد $remaining دقيقة تقريبًا',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('إيقاف'),
                        selected: ctrl.sleepEnd == null,
                        onSelected: (_) => ctrl.setSleep(null),
                      ),
                      for (final m in const [15, 30, 45, 60])
                        ChoiceChip(
                          label: Text('$m دقيقة'),
                          selected: false,
                          onSelected: (_) => ctrl.setSleep(m),
                        ),
                    ],
                  ),
                  const SizedBox(height: 28),
                  Text(
                    'فيديو كليبات',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'الكليبات بتظهر كأغاني من كل المجلدات (ماعدا الكاميرا والسوشيال). قفّل أو فعّل أي مجلد من هنا.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  _VideoFoldersSection(ctrl: ctrl),
                ],
              ),
            ),
            ),
          );
        },
      );
    },
  );
}

class _VideoFoldersSection extends StatefulWidget {
  final PlayerController ctrl;
  const _VideoFoldersSection({required this.ctrl});

  @override
  State<_VideoFoldersSection> createState() => _VideoFoldersSectionState();
}

class _VideoFoldersSectionState extends State<_VideoFoldersSection> {
  late final Future<List<AssetPathEntity>> _future =
      widget.ctrl.listVideoFolders();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<AssetPathEntity>>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        final list = snap.data ?? [];
        if (list.isEmpty) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text('مفيش فيديوهات متاحة (اتأكد من إذن الفيديو)'),
          );
        }
        return Column(
          children: [
            ListenableBuilder(
              listenable: widget.ctrl,
              builder: (context, _) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.ctrl.videoStatus,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      onPressed: widget.ctrl.rescanVideos,
                      child: const Text('إعادة فحص'),
                    ),
                  ],
                ),
              ),
            ),
            for (final f in list)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(f.name),
                value: widget.ctrl.folderEnabled(f),
                onChanged: (v) async {
                  await widget.ctrl.toggleVideoFolder(f.id, v);
                  if (mounted) setState(() {});
                },
              ),
          ],
        );
      },
    );
  }
}

// ------------------------------------------------------------
//  كلمات الأغاني
//  - تلصق الكلمات عادي (نص) فتظهر وتتسحب
//  - لو الكلمات بصيغة LRC (فيها [00:12.50]) بتتحرك مع الأغنية
//    والسطر الحالي بيتنوّر، وتضغط على أي سطر تروح له
// ------------------------------------------------------------

class LyricLine {
  final Duration time;
  final String text;
  const LyricLine(this.time, this.text);
}

final RegExp _lrcStamp = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
final RegExp _lrcTag = RegExp(r'^\[[a-zA-Z]+:.*\]$');

/// بيرجّع null لو النص مش LRC (يعني أقل من سطرين متوقّتين)
List<LyricLine>? parseLrc(String raw) {
  final out = <LyricLine>[];
  for (final line in raw.split(RegExp(r'\r?\n'))) {
    final matches = _lrcStamp.allMatches(line).toList();
    if (matches.isEmpty) continue;
    final text = line.replaceAll(_lrcStamp, '').trim();
    for (final m in matches) {
      final min = int.parse(m.group(1)!);
      final sec = int.parse(m.group(2)!);
      final frac = m.group(3);
      var ms = 0;
      if (frac != null) {
        ms = int.parse(frac.padRight(3, '0').substring(0, 3));
      }
      out.add(LyricLine(
        Duration(minutes: min, seconds: sec, milliseconds: ms),
        text,
      ));
    }
  }
  if (out.length < 2) return null;
  out.sort((a, b) => a.time.compareTo(b.time));
  return out;
}

String plainLyrics(String raw) {
  return raw
      .split(RegExp(r'\r?\n'))
      .map((l) => l.replaceAll(_lrcStamp, '').trimRight())
      .where((l) => !_lrcTag.hasMatch(l.trim()))
      .join('\n')
      .trim();
}

void openLyrics(BuildContext context, PlayerController ctrl) {
  Navigator.of(context).push(
    MaterialPageRoute(builder: (_) => LyricsPage(ctrl: ctrl)),
  );
}

Future<void> openLyricsEditor(
  BuildContext context,
  PlayerController ctrl,
  SongModel song,
) {
  return Navigator.of(context).push(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => LyricsEditorPage(ctrl: ctrl, song: song),
    ),
  );
}

class LyricsPage extends StatefulWidget {
  final PlayerController ctrl;
  const LyricsPage({super.key, required this.ctrl});

  @override
  State<LyricsPage> createState() => _LyricsPageState();
}

class _LyricsPageState extends State<LyricsPage> {
  final ScrollController _scroll = ScrollController();
  StreamSubscription<Duration>? _sub;

  int? _songId;
  String? _raw;
  List<LyricLine>? _lines;
  List<GlobalKey> _keys = [];
  int _active = -1;
  DateTime _freeUntil = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastSec = -1;

  @override
  void initState() {
    super.initState();
    _sub = widget.ctrl.player.positionStream.listen(_onPosition);
    // لو الكلمات لسه متجابتش (مثلًا مكنش فيه نت) نحاول تاني
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final s = widget.ctrl.current;
      if (s != null) widget.ctrl.fetchLyrics(s);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// لو الأغنية أو الكلمات اتغيّروا نعيد التحليل
  void _sync() {
    final id = widget.ctrl.current?.id;
    final raw = id == null ? null : widget.ctrl.lyrics[id];
    if (id != _songId || raw != _raw) {
      _songId = id;
      _raw = raw;
      _lines = raw == null ? null : parseLrc(raw);
      _keys = List.generate(_lines?.length ?? 0, (_) => GlobalKey());
      _active = -1;
      _lastSec = -1;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(0);
      });
    }
  }

  bool _dragStart(ScrollStartNotification n) {
    // لو إنت بتسحب بإيدك نوقّف التتبّع التلقائي شوية
    if (n.dragDetails != null) {
      _freeUntil = DateTime.now().add(const Duration(seconds: 4));
    }
    return false;
  }

  void _onPosition(Duration p) {
    final lines = _lines;
    if (lines == null) {
      // كلمات من غير توقيت: بننزّلها تدريجيًا بنسبة تقدّم الأغنية
      if (_raw == null || !_scroll.hasClients) return;
      if (DateTime.now().isBefore(_freeUntil)) return;
      final total = widget.ctrl.player.duration?.inMilliseconds ?? 0;
      if (total <= 0 || p.inSeconds == _lastSec) return;
      _lastSec = p.inSeconds;
      final frac = (p.inMilliseconds / total).clamp(0.0, 1.0);
      _scroll.animateTo(
        _scroll.position.maxScrollExtent * frac,
        duration: const Duration(milliseconds: 1000),
        curve: Curves.linear,
      );
      return;
    }
    if (lines.isEmpty) return;
    final pos = p + const Duration(milliseconds: 250);
    var idx = -1;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].time <= pos) {
        idx = i;
      } else {
        break;
      }
    }
    if (idx == _active || !mounted) return;
    setState(() => _active = idx);

    if (idx < 0 || DateTime.now().isBefore(_freeUntil)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || idx >= _keys.length) return;
      final ctx = _keys[idx].currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.38,
        duration: const Duration(milliseconds: 550),
        curve: Curves.easeInOutCubic,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.ctrl;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        _sync();
        final song = ctrl.current;
        final scheme = Theme.of(context).colorScheme;
        final raw = _raw;
        final has = raw != null && raw.trim().isNotEmpty;

        Widget body;
        if (song == null) {
          body = const EmptyState(
            icon: Icons.music_off,
            text: 'مفيش أغنية شغّالة',
          );
        } else if (!has) {
          final loading = ctrl.lyricsLoading.contains(song.id);
          body = Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (loading) ...[
                    const CircularProgressIndicator(),
                    const SizedBox(height: 16),
                    const Text('بدوّر على الكلمات...'),
                  ] else ...[
                    const Icon(Icons.lyrics_outlined, size: 56),
                    const SizedBox(height: 12),
                    Text(
                      ctrl.lyricsMissed.contains(song.id)
                          ? 'ملقيتش كلمات للأغنية دي'
                          : 'مفيش كلمات لسه',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      onPressed: () => ctrl.fetchLyrics(song, force: true),
                      icon: const Icon(Icons.refresh),
                      label: const Text('دوّر تاني'),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: () => openLyricsEditor(context, ctrl, song),
                      child: const Text('اكتبها بنفسك'),
                    ),
                  ],
                ],
              ),
            ),
          );
        } else if (_lines != null) {
          final lines = _lines!;
          final h = MediaQuery.of(context).size.height;
          body = NotificationListener<ScrollStartNotification>(
            onNotification: (n) {
              // لو إنت بتسحب بإيدك نوقّف التتبّع التلقائي شوية
              if (n.dragDetails != null) {
                _freeUntil = DateTime.now().add(const Duration(seconds: 4));
              }
              return false;
            },
            child: SingleChildScrollView(
              controller: _scroll,
              padding: EdgeInsets.fromLTRB(28, h * 0.25, 28, h * 0.4),
              child: Column(
                children: [
                  for (var i = 0; i < lines.length; i++)
                    GestureDetector(
                      key: _keys[i],
                      behavior: HitTestBehavior.opaque,
                      onTap: () => ctrl.player.seek(lines[i].time),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: SizedBox(
                          width: double.infinity,
                          child: AnimatedDefaultTextStyle(
                            duration: const Duration(milliseconds: 350),
                            curve: Curves.easeOut,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: i == _active ? 27 : 20,
                              fontWeight: FontWeight.bold,
                              height: 1.4,
                              color: i == _active
                                  ? Colors.white
                                  : Colors.white.withValues(
                                      alpha: i < _active ? 0.32 : 0.5,
                                    ),
                            ),
                            child: Text(
                              lines[i].text.isEmpty ? '♪' : lines[i].text,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        } else {
          body = NotificationListener<ScrollStartNotification>(
            onNotification: _dragStart,
            child: SingleChildScrollView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(28, 24, 28, 120),
              child: SizedBox(
                width: double.infinity,
                child: SelectableText(
                  plainLyrics(raw),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 20,
                    height: 1.9,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          );
        }

        return Scaffold(
          extendBodyBehindAppBar: true,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            title: song == null
                ? const Text('الكلمات')
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        song.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        artistOf(song),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
            actions: [
              if (song != null)
                IconButton(
                  icon: const Icon(Icons.edit_note),
                  tooltip: 'تعديل الكلمات',
                  onPressed: () => openLyricsEditor(context, ctrl, song),
                ),
            ],
          ),
          body: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  scheme.primary.withValues(alpha: 0.35),
                  Colors.black,
                ],
              ),
            ),
            child: SafeArea(child: body),
          ),
        );
      },
    );
  }
}

class LyricsEditorPage extends StatefulWidget {
  final PlayerController ctrl;
  final SongModel song;
  const LyricsEditorPage({super.key, required this.ctrl, required this.song});

  @override
  State<LyricsEditorPage> createState() => _LyricsEditorPageState();
}

class _LyricsEditorPageState extends State<LyricsEditorPage> {
  late final TextEditingController _c = TextEditingController(
    text: widget.ctrl.lyrics[widget.song.id] ?? '',
  );

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final t = d?.text;
    if (t == null || t.isEmpty) return;
    setState(() => _c.text = t);
  }

  Future<void> _save() async {
    await widget.ctrl.setLyrics(widget.song.id, _c.text);
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  Future<void> _delete() async {
    await widget.ctrl.setLyrics(widget.song.id, '');
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final hasOld = widget.ctrl.lyrics.containsKey(widget.song.id);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          'كلمات: ${widget.song.title}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.content_paste),
            tooltip: 'لصق',
            onPressed: _paste,
          ),
          if (hasOld)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: 'مسح الكلمات',
              onPressed: _delete,
            ),
          IconButton(
            icon: const Icon(Icons.check),
            tooltip: 'حفظ',
            onPressed: _save,
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Expanded(
              child: TextField(
                controller: _c,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                keyboardType: TextInputType.multiline,
                decoration: const InputDecoration(
                  hintText: 'الصق كلمات الأغنية هنا...',
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              'لو الكلمات بصيغة LRC (كل سطر قدامه وقت زي [01:23.45]) '
              'هتتحرك مع الأغنية والسطر الحالي بيتنوّر.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------
//  جلب الكلمات أوتوماتيك من lrclib.net (مجاني وبدون مفتاح)
//  محتاج إذن INTERNET في AndroidManifest للنسخة النهائية
// ------------------------------------------------------------

class LyricsFetcher {
  /// بترجّع كلمات بتوقيت (LRC) لو موجودة، وإلا كلمات عادية، وإلا null
  static Future<String?> find(SongModel s) async {
    final title = _cleanTitle(s.title);
    var artist = splitArtists(s).first;
    if (artist == 'غير معروف') artist = '';
    final secs = (s.duration ?? 0) / 1000.0;

    final queries = <Map<String, String>>[
      if (artist.isNotEmpty) {'track_name': title, 'artist_name': artist},
      {'track_name': title},
      {'q': artist.isEmpty ? title : '$title $artist'},
    ];
    // لو العنوان على شكل "فنان - أغنية"
    final dash = s.title.split(RegExp(r'\s[-–—]\s'));
    if (dash.length == 2) {
      queries.add({'q': '${_cleanTitle(dash[1])} ${_cleanTitle(dash[0])}'});
    }

    for (final q in queries) {
      final res = await _search(q);
      final pick = _pick(res, secs);
      if (pick != null) return pick;
    }
    return null;
  }

  static String _cleanTitle(String t) {
    var s = t.replaceAll(RegExp(r'\(.*?\)|\[.*?\]|\{.*?\}'), ' ');
    s = s.replaceAll(
      RegExp(r'\b(official|lyrics?|video|audio|hd|hq)\b', caseSensitive: false),
      ' ',
    );
    s = s.replaceAll(RegExp(r'^\d{1,3}[\s.\-_]+'), '');
    s = s.replaceAll('_', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    return s.isEmpty ? t.trim() : s;
  }

  static Future<List<dynamic>> _search(Map<String, String> params) async {
    final uri = Uri.https('lrclib.net', '/api/search', params);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(uri);
      req.headers.set('User-Agent', 'Vinyx/1.0 (Flutter music player)');
      final res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return [];
      }
      final body = await res.transform(utf8.decoder).join();
      final j = jsonDecode(body);
      return j is List ? j : [];
    } finally {
      client.close(force: true);
    }
  }

  /// بنختار النتيجة اللي مدتها أقرب لمدة الأغنية (عشان نتجنّب كلمات أغنية تانية)
  static String? _pick(List<dynamic> res, double secs) {
    String? bestSynced;
    String? bestPlain;
    var syncedDiff = 1e9;
    var plainDiff = 1e9;
    for (final r in res) {
      if (r is! Map) continue;
      if (r['instrumental'] == true) continue;
      final d = r['duration'] is num ? (r['duration'] as num).toDouble() : -1.0;
      final known = secs > 0 && d > 0;
      final diff = known ? (d - secs).abs() : 0.0;
      if (known && diff > 8) continue;
      final syn = r['syncedLyrics'];
      final pl = r['plainLyrics'];
      if (syn is String && syn.trim().isNotEmpty && diff < syncedDiff) {
        bestSynced = syn;
        syncedDiff = diff;
      }
      if (pl is String && pl.trim().isNotEmpty && diff < plainDiff) {
        bestPlain = pl;
        plainDiff = diff;
      }
    }
    return bestSynced ?? bestPlain;
  }
}
