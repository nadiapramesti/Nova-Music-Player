import 'package:flutter/material.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';

import 'demo/demo.dart';
import 'desktop/desktop_window.dart';
import 'desktop/media_controls.dart';
import 'platform.dart';
import 'screens/shell.dart';
import 'screens/splash_screen.dart';
import 'services/notif_access.dart';
import 'services/services.dart';
import 'theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Notifikasi + kontrol di lockscreen; lagu tetap jalan pas layar mati.
  // Sesi audio "musik": kayak app musik lain, Nova minggir kalau app lain bunyi
  // (video TikTok/SW WA → jeda; telepon → jeda lalu lanjut sendiri; notifikasi →
  // suara dikecilin sebentar; headset dicabut → jeda).
  if (isDesktop) {
    // Laptop: pemutar pakai media_kit, jendela & pulau sendiri.
    JustAudioMediaKit.ensureInitialized();
    await DesktopWindow.instance.setup();
  } else {
    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.music());

    // Notifikasi pemutar + media session Android. WAJIB sebelum AudioPlayer
    // pertama dibuat (pemutar dibikin belakangan, di audio.initPlayback()).
    // Dari sini lagu Nova kebaca panel notifikasi, kotak pemutar panel cepat,
    // layar kunci, earbuds, & app lain (MediaSessionManager / NotificationListener).
    try {
      await JustAudioBackground.init(
        androidNotificationChannelId: 'com.nadia.nova.audio',
        androidNotificationChannelName: 'Pemutar Nova',
        androidNotificationChannelDescription: 'Lagu yang lagi diputar + tombol kontrol',
        // Ongoing (gak bisa digeser) cuma boleh bareng stop-foreground-pas-jeda;
        // kalau gak, init bisa gagal diam-diam.
        androidNotificationOngoing: true,
        androidStopForegroundOnPause: true,
        // Ikon status bar khusus (putih polos). Ikon launcher adaptive ditolak
        // sebagian ROM buat notifikasi.
        androidNotificationIcon: 'drawable/ic_stat_nova',
        androidShowNotificationBadge: false,
      );
      debugPrint('[Nova] audio_service siap (notifikasi pemutar aktif)');
    } catch (e, st) {
      debugPrint('[Nova] audio_service GAGAL init → notifikasi pemutar gak bakal muncul: $e\n$st');
    }
  }
  await equalizer.init();
  await stats.init();
  await playlists.init();
  await island.init(audio, stats);
  await audio.initPlayback();
  await coverTint.init();
  cast.init();
  if (isDesktop) await DesktopMediaControls.init();

  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Produksi selalu gelap. Mode demo bisa mulai terang: --dart-define=DEMO_THEME=light
  if (kDemo && kDemoTheme == 'light') Nv.p = Nv.base = Palette.light;
  applySystemBars();

  runApp(const NovaApp());
}

class NovaApp extends StatelessWidget {
  const NovaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: paletteVersion,
      builder: (context, _, __) => MaterialApp(
        title: 'Nova',
        debugShowCheckedModeBanner: false,
        scaffoldMessengerKey: rootMessenger,
        theme: buildTheme(),
        home: const SplashGate(child: Shell()),
        // Laptop: bilah judul sendiri + pulau melayang.
        builder: isDesktop ? (context, child) => DesktopFrame(child: child!) : null,
      ),
    );
  }
}
