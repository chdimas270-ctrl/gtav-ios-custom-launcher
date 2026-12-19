# GTA V iOS Custom Launcher (Menggunakan Engine GTA V iOS Eksisting)

Proyek ini membangun ulang **Launcher iOS** secara terpisah (`CustomLauncher.dylib`) yang berjalan di atas engine **GTA V ARM64 iOS** yang sudah ada (`GTA5_final_fix.ipa`: `GTA5` RAGE ARM64 + `libgtacompat.dylib` + `winemetal.dylib` + `d3d11.dylib` + `ScriptHookV.dylib`) dan langsung memuat file game GTAV yang sudah kamu download di iPhone/iPad.

## Arsitektur (Hasil Analisis REA pada `GTA5_final_fix.ipa`)
1. `Payload/GTAV.app/GTA5` (60.4 MB ARM64 Mach-O) me-link `@rpath/libgtacompat.dylib` dan menjalankan `MacwinSceneDelegate`.
2. Saat aplikasi dibuka, `libgtacompat.dylib` memanggil `launcher_present(host, onPlay)` yang menginstansiasi `-[MPLauncherViewController initWithPlay:host:]`.
3. `CustomLauncher.dylib` (yang diinjeksi via `LC_LOAD_DYLIB` ke binary `GTA5`) melakukan swizzle pada `-[MPLauncherViewController initWithPlay:host:]` dan menampilkan `GTACustomLauncherViewController` buatan kita sendiri.
4. Ketika tombol **PLAY GTA V** ditekan, launcher menyimpan konfigurasi ke `NSUserDefaults` (`fps`, `metalfx`, `fpscounter`, `metalhud`, `scripthook`) dan memanggil block `onPlay()` asli — langsung menjalankan engine RAGE + DXMT/WineMetal dengan file GTAV dari `Documents/GTAV/`.

## Fitur Custom Launcher (`src/CustomLauncher.mm` + `nui/index.html`)
- **3 Mode Bermain**:
  - **Story / Solo**: Bermain GTA V offline langsung dari `Documents/GTAV/`.
  - **Online (Host)**: Sesi P2P Host / Community Server UDP `7788` bawaan `GTA5_final_fix.ipa`.
  - **Roleplay (FiveM-Style NUI)**: Mengaktifkan `ScriptHookV + .NET 8`, terhubung ke Dedicated RP Relay (`host:7788`), dan menempelkan **overlay `WKWebView` NUI ala FiveM PC** (Loading Screen, HUD transparan, Karakter, Inventory, Radio & Voice, Menu Sesi) di atas viewport Metal GTA V dengan selective touch pass-through (`SetNuiFocus`). Mendukung NUI lokal (`Payload/GTAV.app/custom-nui/index.html`) maupun Custom NUI URL (misal portal `neocity-rp`).
- **Scanner & Validator File GTAV**: Memeriksa `common.rpf`, `x64a.rpf`–`x64w.rpf`, `update/update.rpf`, `update/update2.rpf`, `scripts/`, `mods/`, serta total ukuran GB secara otomatis.
- **Import Folder / File dari Aplikasi Files iOS**: Mendukung `UIDocumentPickerViewController` (termasuk SSD eksternal USB-C / iCloud / Downloads) dengan `startAccessingSecurityScopedResource` langsung ke `Documents/GTAV/`.
- **Proteksi GPU Apple Metal**: Deteksi & tombol 1-klik untuk menghapus flag `-multiSample` dari `commandline.txt` yang menyebabkan garis ungu / crash di GPU Apple.
- **Pengaturan Engine & ScriptHookV**: Target FPS (30/45/60/120), MetalFX Upscaling, FPS Counter, Metal HUD, ScriptHookV + .NET 8, serta input Community / RP Server (`host:7788` & password).
- **Fallback ke Stock Launcher**: Tombol opsional untuk membuka launcher bawaan jika ingin mengedit Touch Layout bawaan.

## Cara Build & Repack ke `.ipa`

### Langkah 1: Compile `CustomLauncher.dylib` (ARM64 iOS)
Karena kompilasi binary ARM64 iOS membutuhkan SDK `iphoneos` (Xcode), pilih salah satu cara:
- **Opsi A (Tanpa Mac — Gratis via GitHub Actions)**:
  1. Push folder `ios-custom-launcher/` ke repository GitHub kamu.
  2. Buka tab **Actions** -> jalankan workflow **Build iOS Custom Launcher Dylib**.
  3. Unduh artifact `CustomLauncher-ios-arm64` (`CustomLauncher.dylib`).
- **Opsi B (Jika punya Mac + Xcode)**:
  ```bash
  chmod +x scripts/build-and-repack-ipa.sh
  ./scripts/build-and-repack-ipa.sh /path/to/GTA5_final_fix.ipa ./build/CustomGTAV-Launcher-unsigned.ipa
  ```

### Langkah 2: Repack `.ipa` di PC Windows
Setelah punya `CustomLauncher.dylib`, jalankan di PowerShell:
```powershell
cd "J:\GTA 5 RP\ios-custom-launcher"
.\scripts\repack-ipa.ps1 `
  -DylibPath ".\build\CustomLauncher.dylib" `
  -BaseIpa "J:\GTA 5 RP\GTA5_final_fix.ipa" `
  -AppName "GTA V Custom" `
  -BundleId "com.custom.gtav.launcher"
```

### Langkah 3: Install & Load File GTAV di iPhone/iPad
1. Install `build\CustomGTAV-Launcher-unsigned.ipa` ke iPhone/iPad menggunakan **Sideloadly / AltStore / SideStore / TrollStore**.
2. Pindahkan folder game GTAV yang sudah kamu download (`common.rpf`, `x64a.rpf`–`x64w.rpf`, `update/`, dll.) ke:
   `Files > On My iPhone > GTA V Custom > GTAV`
   (atau gunakan tombol **Import GTAV Folder** langsung di dalam launcher).
3. Tekan **PLAY GTA V**.
