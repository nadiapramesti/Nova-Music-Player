import 'package:flutter/material.dart';

import '../models.dart';
import '../services/services.dart';
import '../theme.dart';
import 'art.dart';
import 'song_actions.dart';

/// Tinggi tetap satu baris lagu. Tetap = daftar ribuan lagu tetap ringan,
/// dan gagang gulir cepat bisa tau persis baris mana yang lagi keliatan.
const double kSongRowExtent = 62;

/// Satu baris lagu: nomor mono, cover, judul, artis, durasi.
class SongRow extends StatelessWidget {
  const SongRow({
    super.key,
    required this.song,
    required this.number,
    required this.onTap,
    this.playlistId,
  });

  final Song song;
  final int number;
  final VoidCallback onTap;

  /// Diisi kalau baris ini ada di dalam playlist (buat aksi "Hapus dari playlist ini").
  final String? playlistId;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Song?>(
      valueListenable: audio.current,
      builder: (context, cur, _) {
        final on = cur?.id == song.id;
        return MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.15,
          child: InkWell(
          onTap: onTap,
          onLongPress: () => showSongActions(context, song, playlistId: playlistId),
          child: Container(
            height: kSongRowExtent,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            decoration: BoxDecoration(border: Border(top: BorderSide(color: Nv.rule))),
            child: Row(
              children: [
                SizedBox(
                  width: 34,
                  child: on
                      ? Align(
                          alignment: Alignment.centerLeft,
                          child: Icon(Icons.play_arrow_rounded, size: 16, color: Nv.accent))
                      // Nomor 4 digit (lagu ke-1000+) dikecilin, gak nabrak cover.
                      : FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(twoDigits(number), style: mono(TS.mono)),
                        ),
                ),
                Art(songId: song.id, size: 40, radius: 9),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    // Baris tingginya tetap: judul + artis ditaruh pas di tengah.
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        song.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: disp(TS.title, w: 700, spacing: -0.2, color: on ? Nv.accent : Nv.text),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        song.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: disp(TS.caption, w: 500, color: Nv.muted),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Text(fmt(song.duration), style: mono(TS.mono, w: 500)),
              ],
            ),
          ),
          ),
        );
      },
    );
  }
}
