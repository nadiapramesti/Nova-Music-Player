import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../demo/demo.dart';
import '../../desktop/cast_discovery.dart';
import '../../platform.dart';
import '../../models.dart';
import '../../theme.dart';
import '../library_service.dart';
import '../lyrics.dart';
import '../player_service.dart';
import 'cast_client.dart';
import 'media_server.dart';

class CastDevice {
  const CastDevice({required this.id, required this.name, required this.model, required this.host, required this.port});
  final String id;
  final String name;
  final String model;
  final String host;
  final int port;
}

enum CastState { idle, connecting, casting }

/// Muter lagu di TV (Chromecast / Google TV).
///
/// Cara kerjanya: pemutar di HP tetap jalan tapi dibisuin, jadi antrean, posisi,
/// notifikasi, pulau, lirik, & timer tidur tetap kerja seperti biasa. TV ngikutin:
/// ganti lagu, putar/jeda, & loncat posisi dikirim ke TV; lagunya diambil TV
/// langsung dari HP lewat WiFi.
class CastService extends ChangeNotifier {
  CastService(this._audio, this._library, {this.lyricsOf});
  final PlayerService _audio;
  final LibraryService _library;

  /// Lirik lagu (buat ditampilin di pemutar Nova di TV).
  final Future<Lyrics?> Function(Song song)? lyricsOf;

  static const _ch = MethodChannel('nova/cast');

  final Map<String, CastDevice> devices = {};
  bool scanning = false;
  CastState state = CastState.idle;
  CastDevice? device;
  String? error;

  CastClient? _client;
  MediaServer? _server;
  final _subs = <StreamSubscription<dynamic>>[];
  final _undo = <void Function()>[];
  Timer? _drift;
  int? _loadedId;
  bool _loading = false;
  DateTime _lastCommand = DateTime(2000);
  CastMediaStatus? _tv;
  DateTime _tvAt = DateTime(2000);

  bool get casting => state == CastState.casting;

  /// Volume TV (0..1), null kalau belum tau.
  double? tvVolume;

  /// Atur volume TV dari slider / tombol volume HP.
  void setTvVolume(double v) {
    tvVolume = v.clamp(0.0, 1.0);
    _client?.setVolume(tvVolume!);
    notifyListeners();
  }

  void init() {
    _ch.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'found':
          final m = Map<String, dynamic>.from(call.arguments as Map);
          final d = CastDevice(
            id: m['id'] as String,
            name: m['name'] as String,
            model: (m['model'] as String?) ?? '',
            host: m['host'] as String,
            port: (m['port'] as num).toInt(),
          );
          devices[d.id] = d;
          notifyListeners();
        case 'lost':
          // NSD kadang "hilang-muncul"; daftar dibiarin, dibersihin pas scan ulang.
          break;
        case 'volumeKey':
          // Tombol volume HP selama nge-cast (pas Nova kebuka) → volume TV.
          final up = call.arguments == 1;
          setTvVolume((tvVolume ?? 0.5) + (up ? 0.05 : -0.05));
        case 'error':
          error = 'Gak bisa nyari TV. Pastiin WiFi nyala.';
          scanning = false;
          notifyListeners();
      }
    });
  }

  Future<void> startScan() async {
    if (kDemo) return;
    error = null;
    devices.clear();
    scanning = true;
    notifyListeners();
    try {
      if (isDesktop) {
        // Laptop: cari lewat mDNS langsung dari Dart.
        _desktopScan?.stop();
        _desktopScan = DesktopCastScan(onFound: (d) {
          devices[d.id] = d;
          notifyListeners();
        })..start();
        return;
      }
      await _ch.invokeMethod('start');
    } catch (_) {
      scanning = false;
      error = 'Gak bisa nyari TV.';
      notifyListeners();
    }
  }

  DesktopCastScan? _desktopScan;

  Future<void> stopScan() async {
    scanning = false;
    _desktopScan?.stop();
    _desktopScan = null;
    if (isDesktop) return;
    try {
      await _ch.invokeMethod('stop');
    } catch (_) {}
  }

  Future<void> connect(CastDevice d) async {
    if (state != CastState.idle) await disconnect();
    device = d;
    error = null;
    state = CastState.connecting;
    notifyListeners();
    try {
      final server = MediaServer(
        pathOf: (id) => _library.byId(id)?.path,
        coverOf: (id) => Artwork.of(id, 600),
      );
      await server.start();
      _server = server;
      final client = CastClient(d.host, d.port);
      await client.connect();
      if (isAndroid) unawaited(_ch.invokeMethod('wifiLock', true));
      if (isAndroid) unawaited(_ch.invokeMethod('volumeKeys', true));
      _remember(d);
      _audio.setCastMute(true);
      await _attach(client);
    } catch (e) {
      error = e is CastException
          ? e.message
          : 'Gak bisa nyambung ke ${d.name}. Pastiin HP & TV di WiFi yang sama.';
      await _teardown();
    }
  }

  Future<void> _attach(CastClient client) async {
    _client = client;
    client.onVolume = (v) {
      tvVolume = v;
      notifyListeners();
    };
    _hook(client);
    state = CastState.casting;
    notifyListeners();
    await _loadCurrent(); // lanjut dari detik yang lagi jalan di HP
  }

  /// Sambungan putus sendiri (HP sempat "dibekukan" sistem, WiFi kedip):
  /// coba nyambung lagi beberapa kali. Selama itu HP tetap senyap & lagunya
  /// tetap jalan, jadi begitu nyambung TV lanjut dari detik yang sama.
  Future<void> _recover(CastDevice d) async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    for (final u in _undo) {
      u();
    }
    _undo.clear();
    _drift?.cancel();
    _drift = null;
    _client = null;
    _loadedId = null;
    _tv = null;
    state = CastState.connecting;
    notifyListeners();
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration(seconds: i == 0 ? 1 : 3));
      // Udah diputus manual / pindah TV lain selama nunggu → berhenti.
      if (device?.id != d.id || state != CastState.connecting || _server == null) return;
      try {
        final c = CastClient(d.host, d.port);
        await c.connect();
        if (device?.id != d.id || state != CastState.connecting) {
          await c.stop();
          return;
        }
        await _attach(c);
        return;
      } catch (_) {}
    }
    error = 'Sambungan ke ${d.name} putus dan gak bisa nyambung lagi. Lanjut muter di HP.';
    _forget();
    await _teardown();
  }

  /// Balik muter di HP, dari posisi yang sama.
  Future<void> disconnect() async {
    _forget();
    final c = _client;
    _client = null;
    await c?.stop();
    await _teardown();
  }

  Future<void> _teardown() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    for (final u in _undo) {
      u();
    }
    _undo.clear();
    _drift?.cancel();
    _drift = null;
    _client = null;
    await _server?.stop();
    _server = null;
    _loadedId = null;
    _tv = null;
    _audio.setCastMute(false);
    tvVolume = null;
    try {
      await _ch.invokeMethod('wifiLock', false);
      await _ch.invokeMethod('volumeKeys', false);
    } catch (_) {}
    state = CastState.idle;
    notifyListeners();
  }

  void _hook(CastClient client) {
    // Ganti lagu → lagu baru di TV selalu mulai dari 0:00. Posisi pemutar HP
    // di detik ini masih posisi lagu LAMA (belum sempat ke-reset), jadi jangan
    // dipakai. Kalau ternyata HP mulai dari detik lain, penyelaras di bawah
    // yang benerin beberapa detik kemudian.
    void onSong() => _loadCurrent(fromStart: true);
    _audio.current.addListener(onSong);
    _undo.add(() => _audio.current.removeListener(onSong));

    _subs.add(_audio.player.playingStream.skip(1).listen((playing) {
      if (_loading || _loadedId == null) return;
      _lastCommand = DateTime.now();
      playing ? client.play() : client.pause();
    }));

    // Loncat posisi di HP (geser seek bar, tap lirik) → TV ikut.
    // Lagu yang sama keulang (mode ulang 1 lagu) → TV muter ulang dari awal.
    _subs.add(_audio.player.positionDiscontinuityStream.listen((d) {
      if (_loading || _loadedId != _audio.current.value?.id) return;
      if (d.reason == PositionDiscontinuityReason.seek) {
        _lastCommand = DateTime.now();
        client.seek(_audio.player.position);
      } else if (d.reason == PositionDiscontinuityReason.autoAdvance) {
        _loadedId = null;
        _loadCurrent(fromStart: true);
      }
    }));

    _subs.add(client.status.listen((s) {
      _tv = s;
      _tvAt = DateTime.now();
      final recent = DateTime.now().difference(_lastCommand) < const Duration(seconds: 3);
      if (_loading || recent) return;
      // Dijeda / diputar pakai remote TV → HP ikut.
      if (s.state == 'PAUSED' && _audio.player.playing) _audio.player.pause();
      if (s.state == 'PLAYING' && !_audio.player.playing) _audio.player.play();
      // TV duluan selesai (HP biasanya beda sedetik-dua): HP yang nentuin lanjut ke mana.
      if (s.state == 'IDLE' && s.idleReason == 'FINISHED' && _loadedId == _audio.current.value?.id) {
        _onTvFinished();
        return;
      }
      if (s.state == 'IDLE' && s.idleReason == 'ERROR') {
        error = 'TV gagal muter lagu ini (format gak didukung?). Lanjut ke lagu berikutnya.';
        notifyListeners();
        if (_audio.player.hasNext) _audio.player.seekToNext();
      }
    }));

    // Jaga-jaga kalau TV & HP kelamaan beda posisi (mis. TV sempat buffering).
    _drift = Timer.periodic(const Duration(seconds: 4), (_) {
      final tv = _tv;
      if (tv == null || _loading || !_audio.player.playing || tv.state != 'PLAYING') return;
      final tvPos = tv.position + DateTime.now().difference(_tvAt);
      final diff = (tvPos - _audio.player.position).inMilliseconds.abs();
      if (diff > 3000 && DateTime.now().difference(_lastCommand) > const Duration(seconds: 6)) {
        _lastCommand = DateTime.now();
        client.seek(_audio.player.position);
      }
    });

    client.closed.then((_) {
      if (_client != client) return;
      final d = device;
      if (d == null) {
        _teardown();
      } else {
        _recover(d);
      }
    });
  }

  // ---- Nyambung lagi otomatis ----
  // Kalau Nova ketutup pas lagi nge-cast, pas dibuka lagi Nova nyari TV yang sama
  // & nyambung sendiri. Putus manual / koneksi hilang = gak nyambung otomatis.

  Future<void> _remember(CastDevice d) async {
    final p = await SharedPreferences.getInstance();
    await p.setString('castLast', '${d.id}\n${d.name}');
  }

  Future<void> _forget() async {
    final p = await SharedPreferences.getInstance();
    await p.remove('castLast');
  }

  /// Dipanggil sekali setelah antrean terakhir dipulihin.
  Future<void> resumeIfNeeded() async {
    if (kDemo || state != CastState.idle) return;
    final last = (await SharedPreferences.getInstance()).getString('castLast');
    if (last == null) return;
    final id = last.split('\n').first;
    await startScan();
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline) && state == CastState.idle) {
      final d = devices[id];
      if (d != null) {
        await stopScan();
        await connect(d);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    await stopScan();
    if (state == CastState.idle) await _forget(); // TV udah mati / gak ketemu
  }

  Future<void> _onTvFinished() async {
    final p = _audio.player;
    _lastCommand = DateTime.now();
    if (p.loopMode == LoopMode.one) {
      _loadedId = null;
      await p.seek(Duration.zero);
      await _loadCurrent(fromStart: true);
    } else if (p.hasNext) {
      await p.seekToNext(); // lagu ganti → otomatis dikirim ke TV
    } else {
      await p.pause();
      await p.seek(Duration.zero);
    }
  }

  /// Lirik sinkron, warna aksen, & lagu berikutnya buat pemutar Nova di TV.
  Future<Map<String, dynamic>> _extra(Song song) async {
    final out = <String, dynamic>{
      'accent': '#${(Nv.accent.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}',
    };
    final next = _audio.upNext;
    if (next != null) out['next'] = {'title': next.title, 'artist': next.artist};
    try {
      final l = await lyricsOf?.call(song).timeout(const Duration(seconds: 2));
      if (l != null && l.synced) {
        out['lyrics'] = [
          for (final line in l.lines.take(400))
            if (line.time != null) [line.time!.inMilliseconds, line.text],
        ];
      }
    } catch (_) {}
    return out;
  }

  /// [fromStart] = lagu baru (mulai 0:00). Tanpa itu (baru nyambung ke TV)
  /// TV lanjut dari detik yang lagi diputar di HP.
  Future<void> _loadCurrent({bool fromStart = false}) async {
    final client = _client, server = _server;
    final song = _audio.current.value;
    if (client == null || server == null || song == null || song.id == _loadedId) return;
    _loading = true;
    _loadedId = song.id;
    try {
      _lastCommand = DateTime.now();
      await client.load(
        url: server.songUrl(song.id),
        contentType: audioMime(song.path),
        title: song.title,
        artist: song.artist,
        album: song.album,
        coverUrl: server.coverUrl(song.id),
        start: fromStart ? Duration.zero : _audio.player.position,
        autoplay: _audio.player.playing,
        customData: await _extra(song),
      );
    } on CastException catch (e) {
      error = e.message;
      notifyListeners();
    } finally {
      _loading = false;
    }
  }
}
