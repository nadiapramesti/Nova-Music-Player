import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import '../models.dart';
import '../services/services.dart';
import '../theme.dart';
import '../widgets/art.dart';

enum IslandStage { handle, pill, card }

/// Jendela Nova di laptop: bilah judul sendiri (biar nyatu sama tema), dan
/// "pulau" — jendela kecil melayang di atas app lain, kayak pulau notch di HP.
class DesktopWindow extends ChangeNotifier with WindowListener {
  DesktopWindow._();
  static final instance = DesktopWindow._();

  /// Lagi jadi pulau (jendela utama ngumpet).
  bool island = false;
  IslandStage stage = IslandStage.pill;

  /// Tombol X = jadi pulau (musik tetap jalan). Mati = X nutup Nova.
  bool closeToIsland = true;

  Rect? _normalBounds;

  /// Titik tengah-atas pulau (bisa digeser pengguna).
  Offset? _anchor;
  Timer? _idle;

  /// Ukuran jendela pulau: TETAP, seukuran bentuk terbesar. Ganti mode cuma
  /// ngubah bentuk di dalamnya (dianimasiin Flutter), jendelanya gak diubah,
  /// jadi gak ada lagi frame lama yang sempat kegambar miring/geser.
  static const _window = Size(420, 232);

  /// Bentuk pulau yang keliatan, per mode.
  static const shapes = {
    IslandStage.handle: Size(150, 10),
    IslandStage.pill: Size(360, 60),
    IslandStage.card: Size(400, 214),
  };

  Rect? _winBounds;
  Timer? _poll;
  bool _polling = false;
  bool _ignoring = false;
  bool _inside = false;

  Future<void> setup() async {
    await windowManager.ensureInitialized();
    final p = await SharedPreferences.getInstance();
    closeToIsland = p.getBool('deskCloseToIsland') ?? true;
    final ax = p.getDouble('deskIslandX'), ay = p.getDouble('deskIslandY');
    if (ax != null && ay != null) _anchor = Offset(ax, ay);
    const opts = WindowOptions(
      size: Size(480, 880),
      minimumSize: Size(380, 620),
      center: true,
      title: 'Nova',
      titleBarStyle: TitleBarStyle.hidden,
      backgroundColor: Color(0xFF0A0B0F),
    );
    await windowManager.waitUntilReadyToShow(opts, () async {
      await windowManager.show();
      await windowManager.focus();
    });
    await windowManager.setPreventClose(true);
    windowManager.addListener(this);
    audio.current.addListener(_wake);
    audio.player.playingStream.listen((_) => _wake());
  }

  Future<void> setCloseToIsland(bool v) async {
    closeToIsland = v;
    notifyListeners();
    (await SharedPreferences.getInstance()).setBool('deskCloseToIsland', v);
  }

  @override
  void onWindowClose() async {
    if (island) return;
    if (closeToIsland && audio.current.value != null) {
      await enterIsland();
    } else {
      await quit();
    }
  }

  Future<void> quit() async {
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
    exit(0);
  }

  // ---- Pulau ----

  Future<void> enterIsland() async {
    if (island) return;
    _normalBounds = await windowManager.getBounds();
    // Jendela disembunyiin dulu selama berubah ukuran, biar gak keliatan
    // nyusut & geser; muncul lagi udah di posisinya, terus pil "turun" dari atas.
    await windowManager.setOpacity(0);
    island = true;
    stage = IslandStage.pill;
    notifyListeners();
    await windowManager.setResizable(false);
    await windowManager.setAsFrameless();
    await windowManager.setHasShadow(false);
    await windowManager.setBackgroundColor(Colors.transparent);
    await windowManager.setAlwaysOnTop(true);
    await windowManager.setSkipTaskbar(true);
    await _place();
    await windowManager.setOpacity(1);
    _startPoll();
    _restartIdle();
  }

  Future<void> exitIsland() async {
    if (!island) return;
    _idle?.cancel();
    _stopPoll();
    if (_ignoring) {
      _ignoring = false;
      await windowManager.setIgnoreMouseEvents(false);
    }
    await windowManager.setOpacity(0);
    island = false;
    notifyListeners();
    await windowManager.setAlwaysOnTop(false);
    await windowManager.setSkipTaskbar(false);
    await windowManager.setBackgroundColor(Nv.bg);
    await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    await windowManager.setHasShadow(true);
    await windowManager.setResizable(true);
    final b = _normalBounds;
    if (b != null) {
      await windowManager.setBounds(b);
    } else {
      await windowManager.setSize(const Size(480, 880));
      await windowManager.center();
    }
    await windowManager.setOpacity(1);
    await windowManager.focus();
  }

  Future<void> setStage(IslandStage s) async {
    if (!island || stage == s) return;
    stage = s;
    notifyListeners(); // bentuknya berubah di Flutter, jendela diem
  }

  /// Taruh jendela pulau (sekali, pas masuk mode pulau).
  Future<void> _place() async {
    final anchor = _anchor ?? await _defaultAnchor();
    final r = Rect.fromLTWH(anchor.dx - _window.width / 2, anchor.dy, _window.width, _window.height);
    await windowManager.setBounds(r);
    _winBounds = r;
  }

  // Area bening di sekitar pulau harus tembus klik (app di belakangnya tetap
  // bisa diklik). Jendelanya dibikin "abaikan mouse", dan posisi kursor dicek
  // berkala: begitu masuk ke bentuk pulau, mouse diaktifin lagi.
  void _startPoll() {
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 60), (_) => _tick());
  }

  void _stopPoll() {
    _poll?.cancel();
    _poll = null;
    _inside = false;
  }

  Rect? _hitRect() {
    final b = _winBounds;
    if (b == null) return null;
    // Garis kecil susah dikenai: area pancingnya dibikin lebih lebar.
    final s = stage == IslandStage.handle ? const Size(190, 30) : shapes[stage]!;
    return Rect.fromLTWH(b.left + (b.width - s.width) / 2, b.top, s.width, s.height).inflate(4);
  }

  Future<void> _tick() async {
    if (_polling || !island) return;
    final hit = _hitRect();
    if (hit == null) return;
    _polling = true;
    try {
      final c = await screenRetriever.getCursorScreenPoint();
      final inside = hit.contains(c);
      if (inside == _ignoring) {
        _ignoring = !inside;
        await windowManager.setIgnoreMouseEvents(_ignoring);
      }
      if (inside != _inside) {
        _inside = inside;
        hover(inside);
      }
    } catch (_) {
      // Gagal baca kursor: biarin jendela tetap bisa diklik (aman).
    } finally {
      _polling = false;
    }
  }

  @override
  void onWindowMoved() {
    if (island) rememberPosition();
  }

  Future<Offset> _defaultAnchor() async {
    // Tengah atas layar utama (ukuran logis).
    final view = PlatformDispatcher.instance.views.first;
    final w = view.display.size.width / view.display.devicePixelRatio;
    return Offset(w / 2, 8);
  }

  /// Habis digeser: simpan titik tengah-atasnya.
  Future<void> rememberPosition() async {
    final b = await windowManager.getBounds();
    _winBounds = b;
    _anchor = Offset(b.left + b.width / 2, b.top);
    final p = await SharedPreferences.getInstance();
    await p.setDouble('deskIslandX', _anchor!.dx);
    await p.setDouble('deskIslandY', _anchor!.dy);
  }

  void _wake() {
    if (!island) return;
    if (stage == IslandStage.handle) setStage(IslandStage.pill);
    _restartIdle();
  }

  /// Gak disentuh 4 detik → ngumpet jadi garis kecil.
  void _restartIdle() {
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 4), () {
      if (island && stage == IslandStage.pill) setStage(IslandStage.handle);
    });
  }

  void hover(bool inside) {
    if (!island) return;
    if (inside) {
      _idle?.cancel();
      if (stage == IslandStage.handle) setStage(IslandStage.pill);
    } else {
      _idle?.cancel();
      _idle = Timer(const Duration(milliseconds: 1200), () {
        if (!island) return;
        if (stage == IslandStage.card) {
          setStage(IslandStage.pill);
          _restartIdle();
        } else {
          _restartIdle();
        }
      });
    }
  }
}

/// Bungkus seluruh app di laptop: bilah judul + isi; atau pulau kalau lagi mode pulau.
/// Isi app tetap hidup (Offstage) selama jadi pulau, jadi gak kehilangan posisi/state.
class DesktopFrame extends StatelessWidget {
  const DesktopFrame({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final w = DesktopWindow.instance;
    return ListenableBuilder(
      listenable: w,
      builder: (context, _) => Stack(
        children: [
          Offstage(
            offstage: w.island,
            child: ColoredBox(
              color: Nv.bg,
              child: Column(children: [const _TitleBar(), Expanded(child: child)]),
            ),
          ),
          if (w.island) const Positioned.fill(child: _IslandView()),
        ],
      ),
    );
  }
}

class _TitleBar extends StatelessWidget {
  const _TitleBar();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 40,
      child: Row(
        children: [
          Expanded(
            child: DragToMoveArea(
              child: Padding(
                padding: const EdgeInsets.only(left: 16),
                child: Row(
                  children: [
                    Icon(Icons.headphones_rounded, size: 16, color: Nv.accent),
                    const SizedBox(width: 8),
                    Text('nova', style: disp(TS.title, w: 700)),
                  ],
                ),
              ),
            ),
          ),
          _WinButton(
            icon: Icons.picture_in_picture_alt_rounded,
            tip: 'Jadi pulau',
            onTap: () => DesktopWindow.instance.enterIsland(),
          ),
          _WinButton(icon: Icons.remove_rounded, tip: 'Kecilkan', onTap: () => windowManager.minimize()),
          _WinButton(
            icon: Icons.crop_square_rounded,
            tip: 'Besarkan',
            onTap: () async => await windowManager.isMaximized() ? windowManager.unmaximize() : windowManager.maximize(),
          ),
          _WinButton(icon: Icons.close_rounded, tip: 'Tutup', danger: true, onTap: () => windowManager.close()),
        ],
      ),
    );
  }
}

class _WinButton extends StatelessWidget {
  const _WinButton({required this.icon, required this.tip, required this.onTap, this.danger = false});
  final IconData icon;
  final String tip;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tip,
      child: InkWell(
        onTap: onTap,
        hoverColor: danger ? const Color(0xFFC42B1C) : Nv.chip,
        child: SizedBox(width: 46, height: 40, child: Icon(icon, size: 17, color: Nv.text)),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Pulau melayang
// ---------------------------------------------------------------------------

class _IslandView extends StatelessWidget {
  const _IslandView();

  @override
  Widget build(BuildContext context) {
    final w = DesktopWindow.instance;
    // Pas pertama jadi pulau: pil turun dari atas layar.
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Motion.slow,
      curve: Motion.enter,
      builder: (context, t, child) => Opacity(
        opacity: t.clamp(0.0, 1.0),
        child: Transform.translate(offset: Offset(0, (1 - t) * -24), child: child),
      ),
      child: _island(w),
    );
  }

  Widget _island(DesktopWindow w) {
    return Material(
      type: MaterialType.transparency,
      child: Align(
        alignment: Alignment.topCenter,
        child: GestureDetector(
          // Geser ke mana aja (tahan & seret), posisinya diingat.
          onPanStart: (_) => windowManager.startDragging(),
          child: ValueListenableBuilder<Song?>(
            valueListenable: audio.current,
            builder: (context, song, _) => _Morph(
              stage: w.stage,
              child: switch (w.stage) {
                IslandStage.handle => _Handle(key: const ValueKey('h'), onTap: () => w.setStage(IslandStage.pill)),
                IslandStage.pill => _Pill(key: const ValueKey('p'), song: song, onTap: () => w.setStage(IslandStage.card)),
                IslandStage.card => _Card(key: const ValueKey('c'), song: song),
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// Satu bentuk pulau yang melar/menciut dari tengah-atas (kayak Dynamic Island),
/// isinya ganti pakai pudar. Isi tiap mode diukur di ukuran akhirnya, jadi
/// teks gak ikut ketarik-tarik selama bentuknya berubah.
class _Morph extends StatelessWidget {
  const _Morph({required this.stage, required this.child});
  final IslandStage stage;
  final Widget child;

  /// Sedikit memantul di akhir, biar kerasa "hidup".
  static const _spring = Cubic(0.25, 1.15, 0.45, 1.0);

  @override
  Widget build(BuildContext context) {
    final size = DesktopWindow.shapes[stage]!;
    final handle = stage == IslandStage.handle;
    return AnimatedContainer(
      duration: Motion.slow,
      curve: _spring,
      width: size.width,
      height: size.height,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Nv.bg.withAlpha(handle ? 235 : 242),
        borderRadius: BorderRadius.circular(switch (stage) {
          IslandStage.handle => 6,
          IslandStage.pill => 30,
          IslandStage.card => 28,
        }),
        border: Border.all(color: handle ? Nv.accent.withAlpha(150) : Nv.line),
      ),
      child: AnimatedSwitcher(
        duration: Motion.fast,
        switchInCurve: Motion.enter,
        switchOutCurve: Motion.exit,
        layoutBuilder: (current, previous) => Stack(
          alignment: Alignment.topCenter,
          clipBehavior: Clip.hardEdge,
          children: [...previous, if (current != null) current],
        ),
        child: OverflowBox(
          key: ValueKey(stage),
          alignment: Alignment.topCenter,
          minWidth: size.width,
          maxWidth: size.width,
          minHeight: size.height,
          maxHeight: size.height,
          child: child,
        ),
      ),
    );
  }
}

class _Handle extends StatelessWidget {
  const _Handle({super.key, required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: const SizedBox.expand());
  }
}

class _Pill extends StatelessWidget {
  const _Pill({super.key, required this.song, required this.onTap});
  final Song? song;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final s = song;
    return GestureDetector(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
        child: Row(
          children: [
            if (s != null) Art(songId: s.id, size: 42, radius: 21) else const SizedBox(width: 42),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(s?.title ?? 'Nova', maxLines: 1, overflow: TextOverflow.ellipsis, style: disp(TS.body, w: 700)),
                  Text(s?.artist ?? 'Belum ada lagu',
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: disp(TS.caption, w: 500, color: Nv.muted)),
                ],
              ),
            ),
            _PlayButton(size: 40),
          ],
        ),
      ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({super.key, required this.song});
  final Song? song;

  @override
  Widget build(BuildContext context) {
    final s = song;
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (s != null) Art(songId: s.id, size: 72, radius: 16),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(s?.title ?? 'Nova', maxLines: 1, overflow: TextOverflow.ellipsis, style: disp(TS.title, w: 700)),
                    const SizedBox(height: 2),
                    Text(s?.artist ?? '',
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: disp(TS.caption, w: 500, color: Nv.muted)),
                    const SizedBox(height: 8),
                    const _Progress(),
                  ],
                ),
              ),
            ],
          ),
          const Spacer(),
          Row(
            children: [
              _IconBtn(icon: Icons.skip_previous_rounded, tip: 'Sebelumnya', onTap: () => audio.player.seekToPrevious()),
              const SizedBox(width: 6),
              _PlayButton(size: 44),
              const SizedBox(width: 6),
              _IconBtn(icon: Icons.skip_next_rounded, tip: 'Berikutnya', onTap: () => audio.player.seekToNext()),
              const Spacer(),
              _TextBtn(label: 'Buka Nova', onTap: () => DesktopWindow.instance.exitIsland()),
              const SizedBox(width: 6),
              _IconBtn(icon: Icons.power_settings_new_rounded, tip: 'Keluar Nova', onTap: () => DesktopWindow.instance.quit()),
            ],
          ),
        ],
      ),
    );
  }
}

class _Progress extends StatelessWidget {
  const _Progress();

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration>(
      stream: audio.player.positionStream,
      builder: (context, snap) {
        final total = audio.player.duration ?? Duration.zero;
        final pos = snap.data ?? Duration.zero;
        final f = total.inMilliseconds <= 0 ? 0.0 : (pos.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(value: f, minHeight: 4, color: Nv.accent, backgroundColor: Nv.track),
            ),
            const SizedBox(height: 4),
            Text('${fmt(pos)} / ${fmt(total)}', style: mono(TS.monoTiny)),
          ],
        );
      },
    );
  }
}

class _PlayButton extends StatelessWidget {
  const _PlayButton({required this.size});
  final double size;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<bool>(
      stream: audio.player.playingStream,
      initialData: audio.player.playing,
      builder: (context, snap) {
        final playing = snap.data ?? false;
        return Tooltip(
          message: playing ? 'Jeda' : 'Putar',
          child: Material(
            color: Nv.accent,
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: audio.togglePlay,
              child: SizedBox.square(
                dimension: size,
                child: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded, color: Nv.onAccent, size: size * 0.55),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _IconBtn extends StatelessWidget {
  const _IconBtn({required this.icon, required this.tip, required this.onTap});
  final IconData icon;
  final String tip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tip,
      child: Material(
        color: Nv.chip,
        shape: CircleBorder(side: BorderSide(color: Nv.line)),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox.square(dimension: 38, child: Icon(icon, size: 20, color: Nv.text)),
        ),
      ),
    );
  }
}

class _TextBtn extends StatelessWidget {
  const _TextBtn({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final r = BorderRadius.circular(19);
    return Material(
      color: Nv.chip,
      shape: RoundedRectangleBorder(borderRadius: r, side: BorderSide(color: Nv.line)),
      child: InkWell(
        borderRadius: r,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Text(label, style: disp(TS.body, w: 700)),
        ),
      ),
    );
  }
}
