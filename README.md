# UnboundDrive

A personal cloud drive that keeps your files in a private Telegram channel. Files are encrypted on your
device before they are uploaded, with a passphrase only you know.

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Flutter](https://img.shields.io/badge/Flutter-3.44%2B-02569B?logo=flutter)](https://flutter.dev)

> **Status:** early and under active development. The encryption has not been independently audited.
> Do not keep your only copy of important files here.

## Features

- Upload and download any file. Files over 50 MB are sent in 20 MB parts.
- Interrupted uploads can be resumed, even after restarting the app. Only missing parts are sent again.
- Folders, rename, move, search and filters for photos, videos and documents.
- Preview for images, videos, audio, PDF and text files. On Android, videos and audio play while they download.
- Files are stored exactly as they are. Nothing is compressed or converted.
- Camera backup on Android: new photos and videos are uploaded while the app is open.
- Public share links that open in any browser. The key is part of the link and is never sent to the server.
- Your files and folders appear on every device where you log in and enter your passphrase.
- Optional hardware: a [Raspberry Pi upload folder, an ESP32 camera and YubiKey unlock](embedded/README.md).

## How it works

```mermaid
flowchart LR
    Android["Android app"] -->|TDLib| Telegram["Your private Telegram channel"]
    Web["Web app"] --> Bridge["Bridge (Python, on your PC)"]
    Bridge -->|Telethon| Telegram
    Android -.->|"share links only"| Bridge
    Browser["Anyone with a share link"] --> Bridge
```

| Platform | State |
| --- | --- |
| Android | Talks to Telegram directly. The bridge is only needed for share links |
| Web | Needs the bridge |
| iOS | Not working yet: TDLib has to be built and added for iOS first |
| Windows, macOS, Linux | Project files exist, but these versions are untested. They use the bridge |

## Getting started

You need [Flutter](https://docs.flutter.dev/get-started/install) 3.44 or newer. The web version and share links
also need Python 3.9 or newer.

```bash
git clone https://github.com/omorfarukhr/UnboundDrive.git
cd UnboundDrive
flutter pub get
```

### Android

Connect a phone with USB debugging turned on and run:

```bash
flutter run
```

### Web

Run everything from the project folder.

1. Install the bridge's packages and build the web app:

   ```bash
   pip install aiohttp telethon
   flutter build web
   ```

2. Start the bridge and leave it running:

   ```bash
   python server/telegram_bridge.py
   ```

3. In a second terminal, start the web server and open <http://localhost:8085>:

   ```bash
   python server/web_server.py
   ```

Update the bridge and the web app together. Mixing versions breaks sync, download and delete.

### Your own Telegram API ID

Get an API ID and hash at <https://my.telegram.org> and use them instead of the built-in ones, which belong to
Telegram Desktop. Telegram may limit accounts that use the ID of another app.

- **Bridge:** set `TELEGRAM_API_ID` and `TELEGRAM_API_HASH` as environment variables before starting it.
  A `.env` file is not read.
- **Android app:** pass them when building:

  ```bash
  flutter run --dart-define=TELEGRAM_API_ID=12345 --dart-define=TELEGRAM_API_HASH=0123456789abcdef
  ```

### Share links from a phone or for other devices

By default only your own PC can reach the bridge. To let other devices in your network connect:

```bash
python server/telegram_bridge.py --lan
```

Then set the address of your PC, for example `http://192.168.1.20:8086`, in the app under
**Settings > Public Share Relay URL**. The first time you share from a phone, the app asks for a Telegram login code.

For links that work outside your home, the bridge has to be reachable from the internet. Use HTTPS then: put it behind
a reverse proxy, or start it with `--tls-cert` and `--tls-key`. If you host the web app somewhere else than on `localhost`, add its address to
`UNBOUND_ALLOWED_ORIGINS`.

## Security

**What is protected.** File contents are encrypted with AES-256-CBC and authenticated with HMAC-SHA256 before they
leave your device. The list of files and folders is stored in Telegram in the same way.

**If you forget the passphrase, your files are lost.** Nobody can reset it, and it cannot be changed later.

What you should know before trusting it with something:

- **Telegram can see the names** of your files, their approximate size and when they were uploaded. Renaming a file
  in the app does not change the name in Telegram.
- **Use a long passphrase.** The key is derived with a function made for this project. It is called Argon2id in the
  code, but it is not the standard algorithm and it uses only about 128 KB of memory, so short passphrases can be guessed.
- **Videos and audio play before they are checked.** Whether a file was changed in Telegram can only be seen once all of
  it has arrived. Playing stops then. Files you save are checked first.
- **The bridge can access your whole Telegram account,** not only the vault. The `server/*.session` files are logins.
  Never share or commit them.
- **The bridge speaks plain HTTP by default.** Use `--lan` without HTTPS only in a network you trust.

## Known limits

- In a browser, a file is loaded into memory completely, so very large files can fail there. The Android app reads and
  saves files piece by piece. Previews are limited to 150 MB, except
  for videos and audio on Android.
- Sizes are counted in thousands, as Android does. Telegram counts in 1024, so it shows 38.6 MB for a file of 40.5 MB.
- Files up to 50 MB are sent in one piece and start over after an interruption.
- Uploads go on while another app is open, with their progress in the notification bar. Removing UnboundDrive from the
  list of recent apps ends them. New camera pictures are looked for when the app is opened.
- There is no preview for Office files.

## Project structure

```
lib/                 Flutter app
  core/              encryption, transfers, Telegram backends
  features/          login, drive, transfers, backup settings
server/              bridge for the web app and share links
embedded/            Raspberry Pi gateway and ESP32 camera firmware
test/                app tests
```

## Contributing

Issues and pull requests are welcome. Please run the tests first. They use a fake Telegram and need no account.

```bash
pip install aiohttp telethon cryptography
flutter test
python -m unittest server/test_telegram_bridge.py embedded/test_gateway.py
```

With an Android phone or emulator connected, this checks the native parts:

```bash
flutter test integration_test/device_media_test.dart
flutter test integration_test/native_crypto_test.dart
flutter test integration_test/telegram_library_test.dart
```

If you change the key derivation or the file format, existing files can become unreadable. The Python and Dart
versions have to stay identical, which the tests check.

## License

[MIT](LICENSE). UnboundDrive is not affiliated with, endorsed or sponsored by Telegram.
