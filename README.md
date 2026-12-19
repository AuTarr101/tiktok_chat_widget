# TikTok Live Chat Overlay (Self-Hosted Pastel Desktop App)

A self-hosted, portable TikTok Live chat & gift overlay with a cozy pastel desktop UI, live visual customizations, bundled English + Thai fonts, a transparent always-on-top click-through Desktop Overlay, and one-click HTTPS tunneling for TikTok Live Studio.

---

## Quick Start (Windows — Zero Terminal Required)

1. Double-click **`start.bat`** (or run **`Create-Shortcut.bat`** once to put the custom icon on your Desktop and optionally auto-start with Windows).
2. On first boot on any Windows PC, the app automatically:
   - Detects or installs Python 3.12 (via `winget`), creates `.venv/`, and installs dependencies.
   - Downloads portable `bin\cloudflared.exe`.
   - Starts the local FastAPI + TikTokLive server and creates a verified HTTPS tunnel (automatically falling back to `localhost.run` over built-in Windows `ssh.exe` if Cloudflare Quick Tunnels rate-limit).
3. Wait for the spinning boot loader to hit **100% Ready** — your verified HTTPS link is automatically copied to your clipboard.
4. In **TikTok Live Studio**: **Add Source → Link → Paste (`Ctrl+V`)**.

---

## Features

- **TikTok Live Connection:** Enter any `@username` (or paste a full `https://www.tiktok.com/@user/live` link) and click **Connect / Stop / Switch**. Supports live chats, follow alerts, and **TikTok Gifts** (displaying both the gift name and streak total).
- **Click-to-Copy Transparent Link:** Verified via Cloudflare DoH + HTTPS `/health` check before showing **Running** so TikTok Live Studio never caches an invalid URL. Click the highlighted link anytime to copy.
- **Customizations (Live Synced, No Refresh Needed):**
  - **Free HSV Color Wheel Picker** for Name Pill, Name Text, Message, Alert Pill, Gift Accent, and Deco Line.
  - **Bundled Offline English + Thai Fonts** (`Quicksand`, `Mali`, `Itim`, `Kanit`, `Baloo 2 + Mali`, `Nunito`, `Fredoka`, `Poppins + Kanit`, `Segoe UI`) stored in `static/fonts/` — works identically in both TikTok Live Studio and the local Desktop Overlay.
  - **Enter / Exit Animations & Speed**, **Chat Order** (*Bottom → Top* or *Top → Bottom*), **Font Size**, **Max Messages**, **Auto-Hide**, and alert/command toggles.
- **Preview:** One-click *Test Chat*, *Test Follow*, *Test Gift*, *Open in Browser*, and *Copy Local URL*.
- **Desktop Transparent Overlay:** Always-on-top frameless floral chat overlay synced in real time over games or your display, with drag/resize and **Lock (Click-Through)**.
- **Background Tray Mode:** Clicking **✕** hides the app to the Windows System Tray (keeping the overlay & tunnel running). Reopen by double-clicking the Desktop shortcut or clicking the tray icon (under `^`). Click **Quit** (or tray → **Stop & Quit**) to shut everything down cleanly.
- **Resizable Window:** Drag any edge/corner or use the maximize button (`□`) to size the control window comfortably.
- **One-Click In-App Updates:** Automatically checks GitHub for newer versions on boot and shows an optional **Update Now** banner. Updating preserves your `config.json`, merges your saved `static/fields.json` customizations, keeps `.venv/` and `bin/` intact, and relaunches automatically (no Git required).

---

## Folder Structure

```text
tiktok_chat_widget/
├── start.bat              # One-click launcher (no terminal window)
├── Create-Shortcut.bat    # Creates Desktop (+ optional Startup) shortcut
├── launch_hidden.vbs      # Silent Windows launcher wrapper
├── launcher.ps1           # Resizable pastel WPF desktop app + transparent overlay
├── updater.ps1            # One-click GitHub in-place updater (preserves user settings)
├── version.json           # App version metadata for automatic update checks
├── create_shortcuts.ps1   # Shortcut installer with custom icon
├── server.py              # FastAPI + WebSocket + TikTokLive backend
├── config.json            # Saved TikTok @username & port
├── requirements.txt       # Python dependencies
├── start.sh               # macOS/Linux CLI launcher
├── assets/
│   ├── app_icon.ico       # Multi-size Windows Desktop & Taskbar icon
│   └── app_icon.png       # Rounded app header icon
├── static/
│   ├── index.html         # StreamElements-compatible chat overlay markup
│   ├── style.css          # Pastel floral timeline CSS + offline @font-face rules
│   ├── widget.js          # Overlay rendering, animations, fonts & gift alerts
│   ├── bridge.js          # WebSocket shim + live config_update bridge
│   ├── fields.json        # Saved overlay customizations
│   └── fonts/             # Bundled offline English + Thai .ttf font files
├── bin/                   # Auto-downloaded portable cloudflared.exe
├── logs/                  # Runtime logs (auto-generated)
└── .venv/                 # Auto-created Python virtual environment
```

---

## Moving to Another PC

Copy the folder (you can omit `.venv/`, `bin/`, and `logs/` to keep the zip small — they rebuild automatically on first launch; keep `static/`, `assets/`, and the root scripts). Double-click `Create-Shortcut.bat` or `start.bat` on the new PC and you're ready!

## Publishing an Update (For Maintainers)

1. Make your changes and bump `"version"` (and optional `"notes"`) in `version.json` (e.g., `"1.0.1"` or `"1.1.0"`).
2. Commit and push to `main` on GitHub — every existing user will automatically see an **Update vX.Y.Z available → Update Now** banner on their next launch.
