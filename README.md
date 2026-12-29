# ObPlayer (still WIP not finished)

High-performance PC hybrid music player combining audiophile local playback (Rust `cpal` + `symphonia` + WASAPI + 10-band Parametric EQ + ReplayGain + gapless) with a 60–120 FPS Flutter Desktop UI (Skia + `SpringSimulation` + custom GLSL shaders).

## Build & Run (Windows)
1. Copy `.env.example` to `.env` if configuring Spotify / Last.fm / ListenBrainz credentials.
2. Build the Rust FFI DLL:
   ```powershell
   cargo build --workspace
   ```
3. Build & run the Flutter Windows app:
   ```powershell
   cd app
   flutter pub get
   flutter build windows --debug
   ```
4. Copy `obplayer_ffi.dll` from your Cargo target directory (`target\debug\` or `$env:CARGO_TARGET_DIR\debug\`) next to `app\build\windows\x64\runner\Debug\obplayer.exe` and launch `obplayer.exe`.

## Milestones Delivered
- `v0.1-audio-core`: Isolated `obplayer-audio-host`, gapless, ReplayGain, 10-band EQ, SQLite scanner, session persistence, 60–120 Hz telemetry.
- `v0.2-hybrid-library`: `+ Add Library` (Local, Spotify PKCE/URL, YouTube Music InnerTube), Monochrome/HiFi FLAC failover & download, Smart Disk Cache, Fix Audio Match, Offline Mode, Smart Playlists.
- `v0.3-lyrics-artwork`: Lyrics Waterfall (BetterLyrics, rate-limited SimpMusic, LRCLIB), Apple Music animated covers & Spotify Canvas, Low-GPU / Game Mode, API Health & Debug Log panel.
- `v0.4-desktop-integrations`: Single-instance IPC, Windows SMTC, System Tray, HKCU File Associations & Explorer menu, Taskbar progress, Lock auto-pause, Global Hotkeys, Discord RPC, Last.fm/ListenBrainz, `Ctrl+K` Command Palette, Mini-Player.
- `v0.5-visual-polish`: Dynamic album accent color crossfade, Liquid Glass (`liquid_glass.frag`), Theater Mode with progressive bottom-up blur, and 60–120 FPS `milkdrop.frag` visualizer.
