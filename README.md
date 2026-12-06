# SABRO — Sample/Audio Browser

A small native macOS app (AppKit, one Swift file) for auditioning the audio files in one folder and dragging them into a DAW. Built for sorting Suno downloads, works for any samples.

## Features

- Lists audio files in the **top level** of a folder (default `~/Downloads`; subfolders are ignored) and refreshes when the folder changes.
- File-type toggles: MP3, WAV, AIFF, FLAC, M4A (any combination).
- Click a row to play; ↑/↓ to audition the next file; Space play/pause; ←/→ jump 5 s.
- Waveform display: click or drag to seek.
- Master volume in dB (⌘↑/⌘↓ ±1 dB, double-click the value for 0 dB).
- Drag one or more rows into REAPER, Logic, Ableton or Finder (file URLs, like a Finder drag).
- Finder tags: keys `1`–`7` toggle Red…Gray, `0` clears, `T` adds a text tag; tags show in Finder too. The filter field matches names and tags.
- Right-click: Play, Reveal in Finder, Copy Path, Move to Trash (⌘⌫), Move To / Copy To (recent folders or choose one; never overwrites).

## Build

Needs Xcode or the Command Line Tools (`xcode-select --install`). macOS 12+.

```bash
./build.sh
open SABRO.app
```

On first launch macOS asks for access to the Downloads folder.
