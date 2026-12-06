# FileSync - Wireless File Manager for KOReader

[English](README.md) | [Español](README.es.md) | [Português](README.pt_BR.md) | [中文](README.zh_CN.md) | [العربية](README.ar.md) | [Français](README.fr.md) | [Deutsch](README.de.md) | [Русский](README.ru.md) | [日本語](README.ja.md) | [한국어](README.ko.md)

<p align="center">
  <a href="https://ko-fi.com/abrahamnm"><img src="https://ko-fi.com/img/githubbutton_sm.svg" alt="Ko-fi" height="36"></a>
</p>

A KOReader plugin that launches a local web server on your e-reader and displays a QR code on screen. Scan the code with your phone to open a polished web interface for managing books and files wirelessly — no cables, no apps, just your browser.

Works on devices running KOReader (designed for **Kindle** and **Kobo**), including non-touch, keypad-only e-readers — the on-device screens are fully operable with the D-pad and physical keys.

<p align="center">
  <img src="screenshots/qr-screen.png" alt="QR code screen on e-reader" width="500">
</p>
<p align="center">
  <img src="screenshots/web-home.png" alt="QR code screen on e-reader" width="250">
  &nbsp;&nbsp;&nbsp;
  <img src="screenshots/web-directory.png" alt="Web interface - home" width="250">
  &nbsp;&nbsp;&nbsp;
  <img src="screenshots/web-file-detail.png" alt="Web interface - file detail" width="250">
</p>

## Features

- **QR Code Access** — Scan to connect instantly, no typing URLs
- **File Browser** — Navigate your library with breadcrumb navigation
- **Upload Files & Folders** — Drag-and-drop or tap to upload books, or a whole folder at once
- **Download Files** — Save any file to your phone with one tap
- **Create Folders** — Organize your library into directories
- **Rename & Delete** — Rename files and folders, delete with confirmation dialogs (a book's reading metadata follows it on rename)
- **Move** — Move files and folders into another folder with a folder picker; reading progress (`.sdr`) moves with the book
- **Multi-Select** — Tick several items to move or delete them in one go, with a per-item report if something fails
- **Safe Uploads** — Name clashes are detected before uploading: choose Replace, Keep both or Skip; a replaced file is only swapped in once the new copy is complete
- **Upload Queue** — Per-file and overall progress, plus a list of failed uploads you can retry
- **Hidden Files Toggle** — Show or hide dotfiles when safe mode is off
- **Search & Sort** — Filter by name, sort by name/size/date/type
- **Dark & Light Themes** — Auto-detected or toggled manually
- **Multiple View Modes** — List, grid, and large grid views
- **Multi-Language Support** — Available in 10 languages (English, Spanish, Portuguese, Chinese, Arabic, French, German, Russian, Japanese, Korean)
- **RTL Layout Support** — Full right-to-left layout for Arabic
- **Sleep Prevention** — Keeps device awake and WiFi alive while the server runs
- **Safe Mode** — Show only books and images, hiding system files
- **Responsive UI** — Designed for smartphones, works on any screen
- **Touch and Key Navigation** — On-device screens work with taps or with the D-pad/physical keys on non-touch readers

## How It Works

1. Connect your e-reader to WiFi
2. Open the FileSync plugin from KOReader's Network Tools menu
3. A QR code appears on the e-reader screen
4. Scan it with your phone (connected to the same WiFi)
5. Manage your books from the web interface in your phone's browser

## Installation

### Prerequisites

- A device with [KOReader](https://github.com/koreader/koreader) installed
- Both your e-reader and phone on the same WiFi network

### Option 1: From Release Archive (Recommended)

1. Download the latest release `.zip` from the [Releases](../../releases) page
2. Extract the archive
3. Copy the `filesync.koplugin` folder to your device's KOReader plugins directory (see paths above)
4. Restart KOReader

### Option 2: Direct Copy

1. Connect your e-reader to your computer via USB

2. Locate the KOReader plugins directory:
   - **Kindle:** `/mnt/us/koreader/plugins/`
   - **Kobo:** `.adds/koreader/plugins/` (on the root of the SD card)

3. Copy the entire `filesync.koplugin` folder into the plugins directory:
   ```
   plugins/
   ├── filesync.koplugin/
   │   ├── _meta.lua
   │   ├── main.lua
   │   └── filesync/
   │       ├── filesyncmanager.lua
   │       ├── httpserver.lua
   │       ├── fileops.lua
   │       ├── filesync_i18n.lua
   │       ├── json.lua
   │       ├── mobi.lua
   │       ├── utils.lua
   │       ├── static/
   │       │   └── index.html
   │       └── i18n/
   │           ├── en.po
   │           ├── es.po
   │           ├── pt_BR.po
   │           ├── zh_CN.po
   │           ├── ar.po
   │           ├── fr.po
   │           └── ...
   ├── other.koplugin/
   └── ...
   ```

4. Safely eject and restart KOReader

### Verifying Installation

After restarting KOReader, open the top menu and navigate to:

**Network → FileSync**

If you see the menu entry, the plugin is installed correctly.

## Usage

### Starting the Server

0. Make sure your device is connected to WiFi
1. Open KOReader's top menu
2. Navigate to **Network → FileSync**
3. Tap **Start file server**
4. A QR code will appear on screen with the connection URL

<p align="center">
  <img src="screenshots/menu.png" alt="FileSync menu in KOReader" width="350">
  &nbsp;&nbsp;&nbsp;
  <img src="screenshots/qr-screen.png" alt="QR code screen" width="350">
</p>

### Connecting from Your Phone

1. Make sure your phone is on the **same WiFi network** as the e-reader
2. Open your phone's camera and scan the QR code
3. Tap the link to open the web interface in your browser
4. Alternatively, type the URL shown below the QR code manually

### Managing Files

Once connected, the web interface lets you:

- **Browse** — Tap folders to navigate your library. Use the breadcrumb bar at the top to jump back to any parent directory.
- **Upload** — Tap the **Upload** button in the header, then choose files or drag them into the drop zone. Multiple files can be uploaded at once. To upload a whole folder, use **Choose Folder** or drag the folder in — subfolders are recreated on the device.
- **File details** — Tap any file to open its detail view, where you can **download**, **rename**, **move**, or **delete** it.
- **Create folders** — Tap the **Folder** button in the header and enter a name. Names may not contain slashes, `..` or control characters, and are limited to 255 bytes.
- **Rename, move and delete folders** — Folder rows have **Move**, **Rename** and **Delete** buttons. Deleting a folder that still has files asks for confirmation and tells you how many files it holds.
- **Move** — Choose **Move** on a file or folder (or on a selection) and pick the destination in the folder tree; subfolders load as you expand them. FileSync never overwrites an item at the destination, refuses to move a folder into itself, and moves a book's `.sdr` reading-metadata folder along with the book. KOReader's reading history and collections are updated to the new location where your KOReader version supports it.
- **Multi-select** — Tick the checkbox on an item's icon to select it. A selection bar shows how many items are selected, with **Select all**, **Move**, **Delete** and **Clear**. Deleting a selection asks once and lists every item. If some items cannot be moved or deleted, a report lists each one with the reason; the rest are still processed.
- **Upload conflicts** — Before uploading, FileSync checks the destination for files with the same name and asks what to do: **Replace** the existing file, **Keep both** (the upload is saved as e.g. `book (1).epub`), or **Skip**. Tick **Do this for all conflicts** to apply the answer to the rest of the batch. A replacement is written next to the original first and only swapped in when the upload has finished, so a failed upload never destroys the old file. For folder uploads, Replace merges into the existing folder and Keep both uploads into `Folder (1)`.
- **Upload progress and retries** — Each file shows its own progress bar, and an overall bar shows progress across a multi-file upload. Failed uploads are collected in a banner where you can **Retry** one, **Retry all**, or **Dismiss** the list.
- **Hidden files** — With safe mode off, the eye button in the toolbar shows or hides hidden files and folders (names starting with `.`). Hidden items are shown dimmed. With safe mode on, hidden files are always hidden and cannot be changed from the web interface.

KOReader's own folders are protected: the web interface cannot delete, move or rename the KOReader data folder (where its settings and plugins live), this plugin's folder, the folders that contain them, or the root of the library.
- **Search** — Use the search bar to filter the current directory by filename.
- **Sort** — Use the dropdown to sort by name, date, size, or type in ascending or descending order.

<p align="center">
  <img src="screenshots/web-home.png" alt="File browser - home" width="250">
  &nbsp;&nbsp;
  <img src="screenshots/web-directory.png" alt="File browser - directory with upload" width="250">
  &nbsp;&nbsp;
  <img src="screenshots/web-file-detail.png" alt="File detail view" width="250">
</p>

### Sleep Prevention

While the file server is running, the plugin automatically prevents your device from going to sleep or suspending. This keeps the server accessible and WiFi connected without interruption. Specifically:

- **Standby** and **suspend** are blocked so the device stays awake
- **Auto-suspend** and **auto-standby** timers are temporarily disabled
- **WiFi keepalive** is enabled to maintain the network connection

All settings are restored to their previous values when the server is stopped. If the device somehow suspends (e.g., due to critically low battery), the server will automatically restart when the device wakes up.

### Stopping the Server

- Tap **Stop file server** from the plugin menu, or
- The server stops automatically when you exit KOReader

### Simple UI Quick Action

If you also use the [Simple UI](https://github.com/doctorhetfield-cmd/simpleui.koplugin) plugin, FileSync publishes the server toggle as a quick action so it can be added to Simple UI's bottom bar or homescreen. Pick **File server** from Simple UI's quick action list — its label follows the server state (**Start file server** / **Stop file server**).

The toggle is also available as a gesture action: **Settings → Taps and gestures → Gesture manager → General → Toggle FileSync server**.

### Changing the Port

1. Open the plugin menu
2. Tap **Server port**
3. Enter a port number between 1 and 65535 (default: 80)
4. Restart the server for the change to take effect

> **Note:** The default port 80 lets you reach the server by typing just the device IP (`http://192.168.1.5`), with no `:port` suffix. Ports below 1024 are privileged and only work when KOReader runs as root (e.g. on Kobo and Kindle). On Android and desktop the bind fails and the server automatically falls back to port 8080, so the URL becomes `http://192.168.1.5:8080`.

### Reaching the Server by Name

Besides its IP address, the server announces itself on the local network with multicast DNS (mDNS/Bonjour), so you can also open it as **`http://filesync.local`** (plus `:port` if the port is not 80). The QR screen shows the `.local` address first and the IP address beneath it as a fallback; the QR code itself still encodes the IP address, which every phone camera can open.

Platform support:

- **macOS, iOS and Windows 10+** resolve `.local` names out of the box.
- **Linux** needs `avahi-daemon` and `libnss-mdns` installed (most desktop distributions ship them).
- **Android**: most Android browsers cannot resolve `.local` names, so keep using the IP address or scan the QR code there.

The device also appears in Bonjour/DNS-SD service browsers as **"FileSync on filesync"** (`_http._tcp`).

To change the name, open the plugin menu and tap **Hostname**. Enter only the label (lowercase letters, digits and hyphens); `.local` is added automatically. If you run FileSync on more than one device at the same time, give each one a different hostname. If mDNS cannot start (for example another app already owns port 5353), the server keeps working by IP and the `.local` line is simply not shown.

### Safe Mode

Safe mode is **enabled by default** and limits the web interface to only show files relevant to your reading library. When enabled:

- Only **ebooks** (EPUB, PDF, MOBI, AZW3, FB2, DJVU, CBZ, etc.), **documents** (TXT, DOC, RTF, HTML, etc.), and **images** (JPG, PNG, GIF, WebP) are shown
- System files, configuration files, and other non-book files are hidden
- Hidden files and folders (names starting with `.`) are hidden
- KOReader metadata directories (`.sdr` folders) are hidden and automatically cleaned up when deleting a book
- Folders you upload are stored in full, but any file inside them that isn't a book, document, or image (a plugin's `.lua` files, for example) stays hidden until you turn safe mode off

Safe mode also limits what can be changed: hidden items and files of other types cannot be renamed, moved, deleted or replaced by an upload while it is on.

To toggle safe mode, open the plugin menu and tap **Safe mode**. Disabling it will show every file on the device, including hidden files and folders, which are dimmed in the listing to set them apart.

## HTTP API

The web interface talks to a small JSON API that you can also use from scripts or `curl`. Paths are always relative to the library root (e.g. `/Books/novel.epub`). Every path is checked on its own: `..`, NUL bytes, the root itself and protected folders are refused. Safe-mode restrictions apply to the API too.

| Endpoint | Request | Response |
|----------|---------|----------|
| `GET /api/files` | query: `path`, `sort` (`name`/`size`/`date`/`type`), `order` (`asc`/`desc`), `filter`, `hidden=0` (leave out dotfiles), `dirs_only=1` (folders only) | `{path, entries, breadcrumbs, count, safe_mode}` |
| `POST /api/upload` | `multipart/form-data`, query: `path` (folder), `overwrite=1` to replace an existing file | `{success, files}`; a name clash answers **409** `{error: "File already exists: <name>", code: "exists"}` (or `code: "is_dir"` when a folder has that name) |
| `POST /api/mkdir` | `{path, recursive}` | `{success}` |
| `POST /api/rename` | `{old_path, new_path}` | `{success}` |
| `POST /api/move` | `{path, dest}` — or `{paths: [...], dest}` for several items | `{success, path}` (new path) — batch: see below |
| `POST /api/delete` | `{path, delete_sdr}` — or `{paths: [...], delete_sdr}` for several items | `{success}` — batch: see below |

Batch requests (`paths`) process every item even if some fail and answer `{success, succeeded, failed, results: [{path, success, error}]}` — HTTP 200 when every item succeeded, otherwise HTTP 400 with an `error` summary and the same per-item `results`. Up to 500 paths can be sent per request. Folders are deleted together with their contents.

```bash
# Move two books into /Archive
curl -X POST http://filesync.local/api/move -H 'Content-Type: application/json' \
     -d '{"paths": ["/Books/a.epub", "/Books/b.epub"], "dest": "/Archive"}'

# Delete several items
curl -X POST http://filesync.local/api/delete -H 'Content-Type: application/json' \
     -d '{"paths": ["/Books/old.pdf", "/Books/Empty Folder"]}'

# Upload, replacing an existing file of the same name
curl -F 'file=@novel.epub' 'http://filesync.local/api/upload?path=/Books&overwrite=1'
```

## Troubleshooting

**Plugin doesn't appear in the menu**
- Ensure the folder is named exactly `filesync.koplugin` (case-sensitive)
- Check that `_meta.lua` and `main.lua` are directly inside the folder (not nested)
- Restart KOReader completely

**"WiFi is not enabled" error**
- Connect your e-reader to a WiFi network before starting the server
- Some devices require WiFi to be explicitly enabled in KOReader's network settings

**Phone can't connect**
- Verify both devices are on the same WiFi network
- Try typing the URL manually instead of scanning the QR code
- Check if your router has client isolation enabled (prevents devices from seeing each other)
- On Kindle: the plugin manages firewall rules automatically, but a restart may help if rules are stuck

**Upload fails**
- Check available storage space on the device
- Very large files may time out — try uploading smaller batches
- Ensure the target directory is writable
- The maximum upload size is 1 GB per file
- "File already exists" means a file with that name is already in the folder — the web interface asks whether to replace it; with `curl`, add `overwrite=1`

**Large file uploads slow the device**
- Uploading files over 100 MB may cause the e-reader UI to become temporarily unresponsive during the transfer. This is normal — the device has limited processing power. The UI will recover once the upload completes.

## Contributing

Contributions are welcome!

1. Fork the repository
2. Create a feature branch
3. Make your changes
4. Run the test suite (see below)
5. Test on a real device if possible
6. Submit a pull request

### Running Tests

The project uses [busted](https://lunarmodules.github.io/busted/) for unit testing. Tests cover the pure-logic functions (JSON encode/decode, path validation, version parsing, etc.) and do not require a KOReader environment.

**Install busted** (if not already installed):

```bash
luarocks install busted
```

**Run all tests:**

```bash
busted
```

This runs 208+ tests across 6 spec files. You should see output like:

```
208 successes / 0 failures / 0 errors / 0 pending : 0.04 seconds
```

**Run a specific spec file:**

```bash
busted spec/json_spec.lua
```

**Test files:**

| File | Covers |
|------|--------|
| `spec/json_spec.lua` | JSON encode/decode round-trips, edge cases, error handling |
| `spec/fileops_spec.lua` | Path traversal prevention, filename validation, size formatting, MIME types |
| `spec/fileops_manage_spec.lua` | Move, rename with `.sdr`, batch delete/move, protected paths, safe mode, upload overwrite semantics (on a real temporary folder) |
| `spec/httpserver_manage_spec.lua` | `/api/move`, batch `/api/delete`, `/api/files` options and streaming upload conflicts, including traversal attempts |
| `spec/updater_spec.lua` | Version parsing, version comparison, changelog extraction |
| `spec/utils_spec.lua` | Plugin directory resolution, shell escaping |
| `spec/httpserver_spec.lua` | URL decoding, query string parsing |

When adding new features, please add corresponding tests for any pure-logic functions.

## Credits

The move, multi-select, batch delete, upload-conflict and retry features are modelled after the web file manager of [CrossPoint Reader](https://github.com/crosspoint-reader/crosspoint-reader).

## Contributors

<a href="https://github.com/abrahamnm/filesync.koplugin/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=abrahamnm/filesync.koplugin" />
</a>

## Support

If FileSync saves you time, you can buy me a coffee. Always appreciated, never expected.

<a href="https://ko-fi.com/abrahamnm">
  <img src="https://ko-fi.com/img/githubbutton_sm.svg" alt="Ko-fi" />
</a>

## License

This project is licensed under the [AGPLv3](https://www.gnu.org/licenses/agpl-3.0.html), consistent with the KOReader project.
