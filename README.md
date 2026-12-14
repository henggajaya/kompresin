# Kompresin

App Mac (SwiftUI) untuk kompres video, foto, PDF, audio, dan dokumen, edit PDF, dan perjelas foto. Semua diproses di Mac, tanpa unggah.

## Build
`./build.sh` membuat dan memasang `/Applications/Kompresin.app` serta `build/Kompresin-macOS.dmg`. Hanya butuh Command Line Tools.

Biner pendamping tidak ada di repo karena terlalu besar. Taruh di `vendor/` sebelum build:
- `vendor/bin/ffmpeg`, `vendor/bin/ffprobe`: build statis ffmpeg (lisensi di `FFMPEG-LICENSE.txt`)
- `vendor/bin/gs` dan `vendor/lib/`: Ghostscript 9.56.1 arm64 (AGPL, lihat `GHOSTSCRIPT-LICENSE.txt`)

Tanpa itu app memakai ffmpeg Homebrew bila ada, dan kompres PDF tidak tersedia.

## Uji
```
swiftc -parse-as-library Sources/Models.swift Tests/check.swift -o /tmp/kcheck && /tmp/kcheck
swiftc -D UJI -parse-as-library -swift-version 5 Sources/*.swift Tests/pdf.swift -o /tmp/kpdf && /tmp/kpdf
```
