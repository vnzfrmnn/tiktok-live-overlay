# TikTok Live Overlay + Soundboard

Aplikasi desktop (Electron) untuk streamer satu laptop: tampilkan **komentar TikTok Live besar di atas game** sambil tetap bisa main fullscreen / borderless, dibantu **soundboard** via keybind & HP.

## Fitur

- **Overlay komentar bubble** gaya widget chat: avatar, username, teks chat, 5 pesan terakhir. Bisa **digeser & di-resize** langsung di layar (mode geser), atau lewat **slider X/Y + ukuran**.
- **Posisi & ukuran fleksibel** — preset Tengah / Atas / Bawah + drag bebas + slider Perbesar/Kecilkan tulisan (50–250%).
- **Koneksi TikTok Live** pakai [`tiktok-live-connector`](https://github.com/zerodytrash/TikTok-Live-Connector).
- **Soundboard** dari folder `sounds/` (mp3/wav/ogg/m4a/flac/mp4) via **global keybind** (F1–F9) dan via **HP** (server lokal, buka `http://<IP-laptop>:8080/`).
- **Volume soundboard terpisah** (0–100%) — tidak mengubah volume sistem Windows, jadi OBS aman.
- **Control window normal** (bisa minimize) + tray + hotkey darurat `Ctrl+Shift+X` (stop sound), `Ctrl+Shift+O`, `Ctrl+Shift+M`, `Ctrl+Shift+D`, `Ctrl+Shift+Q`.
- Satu instance saja — port 8080 dan hotkey tidak rebutan.

## Cara menjalankan

```bash
npm install
npm run dev
```

Atau double-click **`JALANKAN.bat`**. Untuk jadi installer: `npm run build` → `dist/tiktok-live-overlay Setup 1.0.0.exe`.

> Game sebaiknya **borderless / windowed** biar overlay transparan always-on-top bisa tampil di atasnya. OBS tetap dipakai untuk capture/stream.

## Konfigurasi (`config.json`)

Salin `config.example.json` jadi `config.json` lalu isi username kamu:

```json
{
  "tiktok": { "username": "username-tiktok-kamu-yang-lagi-live" },
  "overlay": { "position": "center", "ttlMs": 6000, "custom": false, "scale": 1 },
  "soundboard": { "key": "F1", "dir": "./sounds", "port": 8080, "volume": 0.5, "map": {} }
}
```

- `tiktok.username` — harus akun yang **sedang live**, kalau tidak `UserOfflineError` itu normal.
- `overlay.position` — `center` / `top` / `bottom` (custom geser disimpan otomatis).
- `soundboard.key` — keybind utama, sisanya lewat `map` (contoh F1–F9 → nama file).
- `soundboard.volume` — 0–1, volume khusus soundboard saja.

## Soundboard

Taruh file di `sounds/` (mapping F1–F9 lewat `map` atau HP), test dari Control / HP (`http://<IP>:8080/`).

## Soundboard masuk ke mic game

App memutar soundboard lewat pemutar native Windows (`soundboard-player.ps1`), bukan `setSinkId` Chromium — di Electron versi ini `setSinkId` resolve tanpa benar-benar memindah device. Di Control → kartu **Soundboard via HP** → **Output soundboard**, pilih device virtual lalu klik **Muat ulang** kalau cable baru dipasang.

- **Gratis — VB-CABLE**: install [VB-Audio Cable](https://vb-audio.com/Cable/), restart. Pilih `CABLE In 16ch` di app ini (kalau tidak ada, `CABLE Input`).
- **VoiceMeeter Banana**: install, set `VoiceMeeter Input` di app ini. Di game set mic ke `VoiceMeeter Output` (B1); di OBS pilih device VoiceMeeter yang sama.

Supaya **suara mic kamu** juga ikut masuk cable:

1. `Win+R` → `mmsys.cpl` → tab **Recording** → mic yang dipakai → **Properties** → tab **Listen** → centang **Listen to this device** → playback = `CABLE In 16ch` (atau `CABLE Input`) → Apply.
2. Game (Roblox, Minecraft, Discord, dll) → **microphone = `CABLE Output`**. Speaker tetap headphone/speaker.
3. Centang **Dengar soundboard juga di speaker/headphone (monitor)** di Control kalau mau ikut dengar sendiri, lalu pilih device-nya di **Monitor ke device mana** (mis. `Headphones`). Monitor tidak mengubah suara game/OBS — hanya suara soundboard buat telingamu. Notif chat selalu di device default Windows.

Untuk OBS: tambah **Audio Input Capture = `CABLE Output`** — satu device itu sudah berisi mic + soundboard.

Catatan: `CABLE Input` bisa terkunci oleh app lain (error "device allocated"). Kalau soundboard tidak bunyi, pakai `CABLE In 16ch` — sama-sama masuk ke `CABLE Output`.

## Halaman HP

- `http://<IP-laptop>:8080/` — Soundboard.
- `http://<IP-laptop>:8080/chat` — Chat + statistik (penonton, like, gift, join).
- Ganti keybind di Control: klik tombol key lalu tekan tombol keyboard apa saja (boleh dikombinasi Ctrl/Alt/Shift; tombol polos tanpa modifier akan mengunci tombol itu untuk app lain selama overlay jalan).

## Hotkey

- `Ctrl+Shift+X` — stop soundboard
- `Ctrl+Shift+O` — tampil/sembunyikan overlay
- `Ctrl+Shift+M` — minimize/restore Control
- `Ctrl+Shift+D` — keluar Mode Geser tanpa mouse
- `Ctrl+Shift+Q` — quit total
- Kalau stuck: `Ctrl+Shift+Esc` → End Task `electron`.

Klik sound yang sama (atau sound lain) berkali-kali: yang lama langsung **dipotong** dan yang baru diputar, tidak mengantre. Tombol **Stop** ada di Control dan di halaman HP.

## Struktur

```
main.js / preload.js / config.json
public/ (overlay + control + soundboard web)
sounds/ (file audio kamu — tidak ikut di repo)
```
