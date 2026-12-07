# SABRO — Sample/Audio Browser

[Bahasa Indonesia](#bahasa-indonesia) · [English](#english)

---

## Bahasa Indonesia

App macOS native kecil (AppKit, satu file Swift) untuk audisi file audio di satu folder lalu drag ke DAW. Dibuat untuk memilah hasil download Suno, tapi bisa untuk sample apa saja.

### Fitur

- Menampilkan file audio di **level atas** sebuah folder (default `~/Downloads`; subfolder diabaikan) dan update otomatis kalau isi folder berubah.
- Toggle tipe file: MP3, WAV, AIFF, FLAC, M4A (kombinasi bebas). Kalau ada file tipe lain yang sedang tersembunyi, penghitung menulisnya, misalnya `0 files · 48 WAV hidden`.
- Centang **Subfolders** untuk ikut membaca isi subfolder (berguna untuk sample pack; maksimal 20.000 file). Nama file lalu ditampilkan dengan path subfoldernya.
- Kalau macOS memblok akses ke folder, muncul tulisan merah *No access to this folder* dan tombol **Open Privacy Settings…**. Izinkan SABRO di Privacy & Security → Files and Folders (atau Full Disk Access), lalu klik Refresh.
- Klik baris untuk play; ↑/↓ audisi file berikutnya; Space play/pause; ←/→ lompat 5 detik.
- Waveform: klik atau drag untuk pindah posisi dengar.
- Master volume dalam dB (⌘↑/⌘↓ ±1 dB, double-click angkanya untuk 0 dB).
- Drag satu atau banyak baris ke REAPER, Logic, Ableton atau Finder (sama seperti drag dari Finder).
- Finder Tags: tombol `1`–`7` nyala/matikan Red…Gray, `0` hapus semua tag, `T` tambah tag teks; tag juga muncul di Finder. Kotak filter mencocokkan nama dan tag.
- Klik kanan: Play, Reveal in Finder, Copy Path, Move to Trash (⌘⌫), Move To / Copy To (folder terakhir atau pilih folder; tidak pernah menimpa file).

### Build

Perlu Xcode atau Command Line Tools (`xcode-select --install`). macOS 12 ke atas.

```bash
./build.sh
open SABRO.app
```

Saat pertama dibuka, macOS akan minta izin akses ke folder Downloads.

### Lisensi

MIT, lihat [LICENSE](LICENSE). Bebas dipakai, diubah, dan dibagikan, asal pemberitahuan hak cipta tetap disertakan.

---

## English

A small native macOS app (AppKit, one Swift file) for auditioning the audio files in one folder and dragging them into a DAW. Built for sorting Suno downloads, works for any samples.

### Features

- Lists audio files in the **top level** of a folder (default `~/Downloads`; subfolders are ignored) and refreshes when the folder changes.
- File-type toggles: MP3, WAV, AIFF, FLAC, M4A (any combination). Files of a type that is switched off are counted, e.g. `0 files · 48 WAV hidden`.
- Tick **Subfolders** to also list files inside subfolders (handy for sample packs; up to 20,000 files). Names then show their subfolder path.
- If macOS blocks access to the folder, a red *No access to this folder* appears with an **Open Privacy Settings…** button. Allow SABRO under Privacy & Security → Files and Folders (or Full Disk Access), then press Refresh.
- Click a row to play; ↑/↓ to audition the next file; Space play/pause; ←/→ jump 5 s.
- Waveform display: click or drag to seek.
- Master volume in dB (⌘↑/⌘↓ ±1 dB, double-click the value for 0 dB).
- Drag one or more rows into REAPER, Logic, Ableton or Finder (file URLs, like a Finder drag).
- Finder tags: keys `1`–`7` toggle Red…Gray, `0` clears, `T` adds a text tag; tags show in Finder too. The filter field matches names and tags.
- Right-click: Play, Reveal in Finder, Copy Path, Move to Trash (⌘⌫), Move To / Copy To (recent folders or choose one; never overwrites).

### Build

Needs Xcode or the Command Line Tools (`xcode-select --install`). macOS 12+.

```bash
./build.sh
open SABRO.app
```

On first launch macOS asks for access to the Downloads folder.

### License

MIT, see [LICENSE](LICENSE). Free to use, modify and share, as long as the copyright notice is kept.
