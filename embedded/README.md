# UnboundDrive hardware

| Part | What it does |
| --- | --- |
| **UnboundBox** | A Raspberry Pi folder whose files are encrypted and uploaded to your vault |
| **UnboundCam** | An ESP32-CAM that sends motion clips to the UnboundBox |
| **YubiKey** | Unlocks the vault passphrase saved in the Android app |

```mermaid
flowchart LR
    PC["PC, TV, phone"] -->|Samba| Box["UnboundBox (Raspberry Pi)"]
    Cam["UnboundCam (ESP32-CAM)"] -->|"signed JPEG frames, home Wi-Fi"| Box
    Box -->|"encrypted (AES-256 + HMAC)"| Vault["Private Telegram channel"]
    Vault --> App["UnboundDrive app"]
```

## UnboundBox

Works on any Linux board with Python 3.9 or newer. Files show up in the app at the top level after the next sync.

### 1. Install

```bash
sudo apt install python3-venv ffmpeg
git clone <your fork> ~/unbounddrive
mkdir -p ~/.unboundbox && chmod 700 ~/.unboundbox
python3 -m venv ~/.unboundbox/venv
~/.unboundbox/venv/bin/pip install -r ~/unbounddrive/embedded/requirements.txt
```

### 2. Settings

Create `~/.unboundbox/env`. The API values come from <https://my.telegram.org>.

```ini
TELEGRAM_API_ID=12345
TELEGRAM_API_HASH=0123456789abcdef
UNBOUND_PASSPHRASE=the vault passphrase from the app
```

```bash
chmod 600 ~/.unboundbox/env
```

This file can open your vault, and the folder next to it holds your Telegram login. Keep the Pi itself safe.

### 3. Log in and start

```bash
cd ~/unbounddrive/embedded
set -a; . ~/.unboundbox/env; set +a
~/.unboundbox/venv/bin/python unbound_box_gateway.py login
~/.unboundbox/venv/bin/python unbound_box_gateway.py run --watch-dir ~/UnboundShared
```

At the start the gateway checks the passphrase against your vault and stops if it does not fit.
Otherwise you would get files that the app cannot open.

Options of `run`:

| Option | Meaning |
| --- | --- |
| `--after delete` | Delete a file once Telegram confirmed all of its parts. Default is `keep` |
| `--settle 30` | Seconds a file must stay unchanged before it is uploaded. Default is 10 |
| `--phone +880...` | Your number as typed in the app, if the passphrase check fails although it is right |

Good to know:

- An interrupted upload continues after a restart. Files over 50 MB are sent in 20 MB parts, and only missing parts are sent again.
- A file that changes is uploaded as a new version. The old one stays in the vault.
- Deleting a file from the folder does not delete it from the vault.
- Subfolders are uploaded too, but their structure is not carried over to the app.
- Hidden, temporary and empty files are skipped.

### 4. Start with the Pi

Adjust the user and paths in [unboundbox.service](unboundbox.service) if you are not `pi`.

```bash
sudo cp unboundbox.service /etc/systemd/system/
sudo systemctl enable --now unboundbox
journalctl -u unboundbox -f
```

### 5. Network folder

```bash
sudo apt install samba
sudo smbpasswd -a pi
```

Add this to `/etc/samba/smb.conf` and run `sudo systemctl restart smbd`:

```ini
[UnboundShared]
path = /home/pi/UnboundShared
valid users = pi
read only = no
```

## UnboundCam

Hardware: an AI-Thinker ESP32-CAM with PSRAM and a USB programmer.

1. Make a secret on the Pi, add it to `~/.unboundbox/env` as `UNBOUND_CAM_SECRET=...` and restart the gateway:

   ```bash
   openssl rand -hex 32
   ```

2. Copy `unbound_cam/config.example.h` to `unbound_cam/config.h` and fill in the Wi-Fi, the address of the Pi and the same secret.
3. Open `unbound_cam/unbound_cam.ino` in the Arduino IDE with the ESP32 boards installed, choose **AI Thinker ESP32-CAM** and upload.

When something moves, the camera sends about 6 pictures per second until 5 seconds after the last motion. The
gateway turns them into an MP4 in `UnboundShared/UnboundCam`, from where it is encrypted and uploaded. Without
`ffmpeg` it keeps up to 10 pictures per clip.

The camera signs every picture, so nobody can send fake ones without the secret. The pictures are **not encrypted
between the camera and the Pi**. Use this only on a Wi-Fi network you trust.

## YubiKey

In the Android app, **Settings > Unlock with YubiKey** encrypts the saved vault passphrase with your key. After every
app start the app then asks for the key, over NFC or USB. Whoever has your unlocked phone cannot open the vault
without it.

The passphrase still opens the vault without the key. That is on purpose: if the key gets lost, your files do not.

The key needs an HMAC-SHA1 secret in slot 2. This replaces whatever is in that slot:

```bash
ykman otp chalresp --generate 2
```

## Tests

```bash
python -m unittest embedded/test_gateway.py
```
