import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../demo/demo.dart';
import '../platform.dart';

/// Buat nampilin pesan dari luar widget (dipasang di MaterialApp).
final rootMessenger = GlobalKey<ScaffoldMessengerState>();

/// Notifikasi pemutar Nova = pintu ke panel notifikasi, kotak pemutar di
/// panel cepat, layar kunci, tombol earbuds, dan app lain yang baca lagu
/// (MediaSessionManager / NotificationListener). Kalau notifikasinya dimatiin
/// (Android 13+ belum diizinkan, atau ROM kayak ColorOS matiin dari awal),
/// semua itu ikut gak kebaca.
class NotifAccess {
  static bool _checked = false;

  /// Dicek sekali per buka app, pas pertama kali lagu diputar.
  static Future<void> ensure() async {
    if (!isAndroid || kDemo || _checked) return;
    _checked = true;
    try {
      var st = await Permission.notification.status;
      if (st.isGranted) return;
      // Android 13+: dialog izin bawaan. Di bawah 13 gak ada dialog,
      // statusnya cuma nunjukin notifikasi lagi dimatiin di pengaturan.
      if (!st.isPermanentlyDenied) st = await Permission.notification.request();
      if (st.isGranted) return;
      debugPrint('[Nova] notifikasi pemutar mati (status: $st)');
      rootMessenger.currentState?.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 170),
          duration: const Duration(seconds: 10),
          content: const Text(
            'Notifikasi Nova mati, jadi pemutar gak muncul di panel notifikasi, layar kunci, & app lain.',
          ),
          action: SnackBarAction(label: 'Nyalain', onPressed: openAppSettings),
        ),
      );
    } catch (e) {
      debugPrint('[Nova] cek izin notifikasi gagal: $e');
    }
  }
}
