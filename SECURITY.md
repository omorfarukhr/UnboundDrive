# Security

UnboundDrive encrypts files on your device before they are uploaded to Telegram. This page explains what that
protects, what it does not, and which weaknesses are known. The design and code have not been independently audited.

## Reporting a vulnerability

Please do not describe a security problem in a public issue. Use
[a private report](https://github.com/omorfarukhr/UnboundDrive/security/advisories/new) instead. If that page is not
available, open an issue that only says you found a security problem, without details, and you will be contacted.

## Who can see what

| Who | Can see | Cannot see |
| --- | --- | --- |
| Telegram, or someone with access to your Telegram account | File names, approximate sizes, upload times, how many files there are | File contents, folders, new names after renaming (unless you share the file) |
| Someone with a share link | The shared file and its name | Everything else |
| Whoever runs the bridge | The Telegram account of everyone logged in to it, plus names, sizes and phone numbers of shares | File contents without the passphrase or the share link |
| Someone who can read the app's storage on your device | The list of your files with thumbnails and text previews, the Telegram login | The saved passphrase, as long as the system's secure storage holds |

## What is protected, and how

- **Contents:** AES-256-CBC with a random IV for every part, then HMAC-SHA256 over IV and ciphertext. The signature is
  checked in constant time before anything is decrypted.
- **File and folder list:** stored in Telegram in the same encrypted format.
- **Passphrase:** never leaves the device. Android keeps it in secure storage backed by the Android Keystore, where it
  can also be locked with a YubiKey. The passphrase still works without the YubiKey. Browsers have no such storage:
  there it is saved together with its key, so anyone who can use your browser profile can get it.
- **Share links:** the file is encrypted again with a random key that only exists in the part of the link after `#`.
  Browsers do not send that part to the server. Links work until you turn them off.
- **Bridge:** every private request needs a token that is issued after a login confirmed by Telegram. The server
  stores only hashes of the tokens. Logging out revokes all of them.

If you forget the passphrase, nobody can recover your files.

## Known weaknesses

- **Key derivation is not a standard algorithm.** The code calls it Argon2id, but it is a custom function that uses
  about 128 KB of memory. The salt is derived from the phone number, so it is not secret. Telegram, or anyone with
  access to the channel, can try passphrases offline and fast. The app accepts passphrases from 4 characters. Use a
  long one, for example five or more random words.
- **The same key encrypts and signs.** No attack on this combination is known, but separate keys are better practice.
- **Parts are not tied to their file.** The signature does not cover the file name or the position of a part. Someone
  who can write to the channel could swap parts or files. The app notices this only for files whose checksums are in
  the encrypted file list, not for files it found by a sync alone.
- **Unencrypted files are accepted.** You can put files into the channel with a normal Telegram app, and they open
  without a warning. Someone who can write to the channel could replace a file that way, with the same exception as above.
- **Local data is not encrypted by the app.** This is true for the file list, previews and the Telegram login. They
  rely on the protection of the operating system. The Android app keeps them out of cloud backups and transfers to a
  new phone.
- **The bridge uses plain HTTP.** With `--lan`, others in the same network can read login codes and tokens. Reach it
  over the internet only through a reverse proxy with HTTPS.
- **Tokens do not expire** until you log out.
- **The share page comes from the bridge.** Whoever controls the bridge could change the page so that it reveals the key.
- **UnboundCam pictures** are signed but not encrypted on their way to the Raspberry Pi.

Fixes for these are welcome. Changes to the key derivation or the file format need a way to keep existing files readable.

## Running it safely

- Turn on two-step verification in Telegram.
- Never share or commit `server/*.session`, `server/bridge_tokens.json`, `server/shares.json` or `~/.unboundbox`.
- Run the bridge only on a computer you control, and without `--lan` unless you need it.
- Keep another copy of files you cannot afford to lose.
