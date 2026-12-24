# Architecture

How UnboundDrive works, for people who want to change it. What is and is not protected is described in
[SECURITY.md](SECURITY.md), the hardware in [embedded/README.md](embedded/README.md).

## Overview

```mermaid
flowchart TD
    UI["Screens and controllers (Riverpod)"] --> Service["VaultStorageService"]
    Service --> Engine["ResumableTransferManager"]
    Engine --> Crypto["IsolateCryptoWorker"]
    Service --> Backend{"TelegramVaultBackend"}
    Backend -->|Android| TDLib["TdlibNativeBackend"]
    Backend -->|"web, desktop"| Http["HttpBridgeBackend"]
    Http --> Bridge["server/telegram_bridge.py"]
    TDLib --> Channel["Private channel"]
    Bridge --> Channel
    Box["embedded/unbound_box_gateway.py"] --> Channel
```

There is no central server. The private channel "UnboundDrive Personal Vault" holds all files and the encrypted list
of files and folders. With the passphrase, a new device can rebuild everything from it except thumbnails.

| Part | Where |
| --- | --- |
| Screens, dialogs, `DriveController` | `lib/features/` |
| Encryption and key derivation | `lib/core/security/` |
| Telegram backends, rules for messages | `lib/core/telegram/` |
| Upload and download engine, upload journal | `lib/core/transfers/` |
| Playing while downloading | `lib/core/streaming/` |
| Bridge for the web app and share links | `server/telegram_bridge.py` |

## What is stored in the channel

Every message has a file and a caption:

| Caption | Content |
| --- | --- |
| `#unbound_vault <name>` | A file of up to 50 MB |
| `#unbound_chunk <name> [part 2/5] #uid_<id>` | One 20 MB part of a larger file |
| `#unbound_manifest_v1` | The list of files and folders. The newest one counts |
| `#unbound_share <id> <name> [part 1/1]` | A copy for a share link, encrypted with the key of the link |

Files are sealed in this format:

```
bytes 0-3     "UBD1"
bytes 4-19    random IV
bytes 20-51   HMAC-SHA256 over IV and ciphertext
bytes 52-     AES-256-CBC ciphertext with PKCS7 padding
```

The key comes from the passphrase and the digits of the phone number, so every device arrives at the same one.
`lib/core/security/argon2id_kdf.dart` and `embedded/unbound_crypto.py` have to produce identical keys. The tests on
both sides check the same values.

## Uploading

1. The file is read piece by piece. It is split if it is larger than 50 MB.
2. Workers encrypt and send the parts in parallel: two on a phone, four through the bridge. On Android, the system's
   own AES encrypts from file to file (`CryptoChannel.kt`). Everywhere else it is done in Dart, which is much slower.
   Progress comes from what Telegram has received, and 100% means that Telegram confirmed the message. Until the first
   confirmation, which takes minutes over a slow connection, the speed is what Android counts as sent.
3. After each part, `UploadJournal` saves the progress in an encrypted file on the device.
4. The new file is added to the list, and the list is uploaded again. Before that, the list in Telegram is read and
   merged, so changes of other devices are kept. The last five lists stay in the channel, as files named
   "UnboundDrive file list - do not delete.ubd".

A failed part is tried three times. After that the upload stops and is shown in the Transfer Center with **Resume**
and **Discard**. Resuming compares the checksum of the file, asks Telegram which parts still exist and sends the
missing ones. `CircuitBreaker` blocks new requests for a moment after repeated errors, or for as long as Telegram
demands when it limits the account.

`TransferManager` is the only place that knows the progress. The Transfers tab and the notification
(`UploadNotification`, `UploadService.kt`) both show what it says. The notification belongs to a foreground service,
which keeps Android from stopping the app during an upload.

`TransferWatch` tells a slow transfer from a stuck one. If nothing moves for half a minute, it makes TDLib open new
connections, and after three minutes it gives up. `NetworkChannel.kt` does the same as soon as the phone changes the
network, for example when a VPN connects. TDLib cannot see that: left alone, it waited 135 seconds for a dead
connection, and 2 seconds when told.

Encryption runs in background isolates. Browsers do not support them, so on the web it runs on the main thread.

## Playing while downloading

Media players only accept addresses, so `MediaServer` offers the file on `127.0.0.1`. Its address contains a random part,
because other apps on the phone can reach it too. `StreamedFile` decrypts the bytes the player asks for: with AES-CBC, any
block can be decrypted with the encrypted block before it. It gets them from a `PartReader`, which lets TDLib download
from any place in the file. When the player jumps, for example to the index at the end of a video, the download jumps too.

The signature is checked as soon as a part has arrived completely. Use this only for playing. Everything else has to be
checked before it is used. The bridge only sends whole parts (`canStream` is false), so the web app loads files first.

## Syncing

`lib/core/telegram/vault_messages.dart` holds the rules that both backends share:

- `groupVaultMessages` turns messages into files. An upload with missing parts is left out.
- `mergeSyncedItems` adds them to the known files. Files are matched by their messages, never by name, so files with
  the same name can exist side by side.
- Renaming and moving only changes the encrypted list. `DriveItem.storedName` is the name used in Telegram.
- If two devices changed the same item, the one with the newer `modifiedAt` wins.
- Deleted items are remembered in the list for 180 days, or a device that still knows them would bring them back.
- Files whose messages are gone from Telegram are removed from the list, but only after asking for each of them again.

## Rules that prevent data loss

These were real bugs once. Please keep them in mind:

- **A message ID alone identifies nothing.** IDs repeat in every chat. Always use the chat as well, or check that the
  message really holds the expected file. Outside of channels, Telegram deletes by ID alone and would hit unrelated
  private messages.
- **TDLib and Telethon count differently.** TDLib's IDs are the server's IDs times 2^20. The app stores server IDs and
  converts them in `TdlibNativeBackend`.
- **Never report success without a message ID from Telegram.**
- **The Telegram library and its Dart code have to be the same version.** Leave `checkVersion` on. Version 1.8.56 of the
  `tdlib` package came with the library 1.8.15, whose answers it could not read, so uploads waited forever.
- **TDLib continues unfinished messages after a restart.** The app does not know them any more, so `_dropUnsent` removes
  them before anything new is sent.
- **Never run a login on an account's active client.** Telethon accepts any code on a client that is already logged in.
- **Never write a list next to ones the passphrase cannot open.** A mistyped passphrase once replaced all folders.
- **"Not found" and "not reachable" are different.** Only the first one means that something was deleted.
- **A failed decryption is an error.** Do not fall back to returning the encrypted bytes.

## Bridge

An aiohttp server that keeps one Telethon client per account. The `guard` middleware demands a token for every route
that is not explicitly public, so new routes are private by default. Public are the login steps and reading shares.

The web app and the bridge are one unit. If you change a route, change both.

## Tests

```bash
flutter test
python -m unittest server/test_telegram_bridge.py embedded/test_gateway.py
```

They use a fake Telegram that copies its unpleasant habits, such as repeating message IDs. Nothing connects to a real
account. The tests in `integration_test` need an Android device and cover the Kotlin code. Not covered are logging in and
uploading with `TdlibNativeBackend`, and the camera firmware on a real board.
