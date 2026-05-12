# scanbridge-for-paperless

> Headless Raspberry Pi as a USB scan bridge to Paperless-ngx.
> Drop paper in the ADF — three seconds later it's in Paperless. No buttons.

Turn a USB-only document scanner (e.g. **Epson WorkForce DS-530**) and a
Raspberry Pi into a fully automated scan station that pushes multi-page
duplex PDFs straight into [Paperless-ngx](https://docs.paperless-ngx.com/)
via the REST API.

```
Paper in ADF
   │
   ▼
scan-watch (polls every 3s)
   │
   ▼
scanimage --batch → JPG per page
   │
   ▼
img2pdf → multi-page PDF
   │
   ▼
curl POST → Paperless API → OCR + tagging
```

## Status

Tested on:

- Raspberry Pi 5 (4 GB)
- Raspberry Pi OS Lite **Trixie 32-bit** (armhf userspace)
- Epson WorkForce DS-530 (USB ID `04b8:0155`)
- Paperless-ngx (Docker)

The scripts work for any Epson DS-series scanner that the `epsonscan2`
driver supports, as long as the device string starts with `epsonscan2:DS-`.
For other models, adjust the `grep -oP` pattern in the scripts.

## Why this exists

Getting a DS-530 to talk to Linux is more painful than it should be:

1. The open `epsonds` SANE backend does not recognise the DS-530.
2. Epson's proprietary `epsonscan2` driver does ship a working backend,
   but **not for arm64**. Only `armv7l` (32-bit) packages exist.
3. On modern glibc (e.g. Trixie's 2.41), Epson's non-free plugin crashes
   with `corrupted size vs. prev_size` because it was built against
   an older glibc.
4. Even when scanning works, `scanimage --format=pdf` only writes the
   first page, even when the ADF feeds a whole stack.

This project solves all of the above:

- Runs on **32-bit Pi OS** so the `armv7l` Epson packages install cleanly.
- Replaces glibc's allocator with **tcmalloc** via `LD_PRELOAD` to avoid the crash.
- Uses **batch JPEG + img2pdf** instead of `scanimage --format=pdf` so
  multi-page stacks land as one multi-page PDF.
- Polls the ADF so **no buttons** or front-panel interaction is needed.

## Requirements

- Raspberry Pi (or any ARM SBC) running **32-bit Pi OS Lite (Trixie)** —
  the `armhf` userspace is required for the Epson plugin. The 64-bit kernel
  that Pi OS uses by default on the Pi 5 is fine.
- A supported Epson DS-series scanner connected via USB.
- Network access from the Pi to your Paperless-ngx instance.
- An API token in Paperless (Settings → API Tokens).

## Install

```bash
git clone https://github.com/YOUR-USERNAME/scanbridge-for-paperless.git
cd scanbridge-for-paperless
sudo ./install.sh
```

The installer will:

1. Install APT dependencies (sane-utils, curl, img2pdf, tcmalloc, Qt5).
2. Download and install the Epson `epsonscan2` armv7l bundle + non-free plugin.
3. Disable conflicting SANE backends (`epsonds`, `epson2`).
4. Add `LD_PRELOAD=…libtcmalloc…` to `/etc/environment`.
5. Add the current user to the `scanner` group.
6. Install `scan-doc` and `scan-watch` to `/usr/local/bin`.
7. Install systemd units (service + healthcheck timer).
8. Create `/etc/scanbridge.env` from the template.

### Configure

Edit `/etc/scanbridge.env`:

```bash
PAPERLESS_URL=http://paperless.local:8000
PAPERLESS_TOKEN=your-paperless-api-token
POLL_INTERVAL=3
SCAN_SOURCE=ADF
SCAN_DUPLEX=yes
SCAN_MODE=Color
SCAN_RESOLUTION=300
```

**Note on Paperless URL:** point at the container's host:port directly
(e.g. `http://192.168.1.10:8000`). Some reverse-proxy setups break
multipart/form-data uploads. If you must use HTTPS, test with `curl` first.

### Verify

After log-out/log-in (so the new group membership takes effect):

```bash
scanimage -L
# device 'epsonscan2:DS-530:...' is a EPSON DS-530 ...

# Place a sheet in the ADF, then:
scan-doc
# OK: scan-20260512-194212.pdf (2 pages, 412381 bytes) uploaded to Paperless
```

### Enable continuous mode

```bash
sudo systemctl enable --now scan-watch
sudo systemctl enable --now scanner-healthcheck.timer
journalctl -u scan-watch -f
```

Now drop paper in the ADF. Within `POLL_INTERVAL` seconds it scans and
uploads.

## How it works

### tcmalloc workaround

Epson's `epsonscan2-non-free-plugin` (version 1.0.0.6, from 2019) was
linked against an older glibc. On Trixie's glibc 2.41 it produces
heap corruption (`corrupted size vs. prev_size`) on practically every
call into the plugin, including listing devices.

`tcmalloc` from gperftools replaces glibc's `malloc`/`free` family with a
different implementation that does not trip the bug. Loading it via
`LD_PRELOAD` makes scans stable.

This is a workaround, not a fix. If a future Epson release links cleanly
against modern glibc, the `LD_PRELOAD` line can be removed.

### Batch scanning

`scanimage --format=pdf` with the `epsonscan2` backend only writes the
first scanned page to the output file. Pages 2..N are silently dropped.
The workaround:

```bash
scanimage --source ADF --duplex=yes --format=jpeg --batch=page-%03d.jpg
img2pdf page-*.jpg -o final.pdf
```

`--batch` keeps pulling pages from the ADF until it's empty.

### ADF polling

There is no clean way to ask the DS-530 "is paper in the ADF?" without
reading the front-panel buttons. The script just attempts a scan every
N seconds; if the ADF is empty `scanimage` returns "Document feeder out
of documents" and produces zero pages, which the script treats as a no-op.

## File layout

```
.
├── install.sh                            One-shot installer
├── .env.example                          Config template
├── scripts/
│   ├── scan-doc                          Manual single-batch scan + upload
│   └── scan-watch                        Continuous ADF-polling daemon
└── systemd/
    ├── scan-watch.service                Runs scan-watch on boot
    ├── scanner-healthcheck.service       Logs scanner reachability
    └── scanner-healthcheck.timer         Runs healthcheck every 5 min
```

Installed paths:

| Path | Purpose |
|---|---|
| `/usr/local/bin/scan-doc` | Manual scan + upload |
| `/usr/local/bin/scan-watch` | Auto-scan daemon |
| `/etc/scanbridge.env` | Local config (URL, token, scan params) |
| `/etc/systemd/system/scan-watch.service` | Auto-start unit |
| `/etc/systemd/system/scanner-healthcheck.{service,timer}` | Health monitor |
| `/etc/environment` | `LD_PRELOAD=…libtcmalloc…` |

## Troubleshooting

### `scanimage -L` shows nothing

```bash
lsusb | grep Epson                # is the device on the USB bus?
echo $LD_PRELOAD                  # tcmalloc set?
groups | grep scanner             # in scanner group? (re-login after install)
```

### Heap corruption / SIGSEGV

`LD_PRELOAD` is not set. Either log out and back in, or:

```bash
export LD_PRELOAD=/usr/lib/arm-linux-gnueabihf/libtcmalloc_minimal.so.4
```

### `Error during device I/O`

The scanner is already locked by another process (probably `scan-watch`).
Stop it before running manual scans:

```bash
sudo systemctl stop scan-watch
scan-doc
sudo systemctl start scan-watch
```

### Upload returns non-200

Test the API manually:

```bash
source /etc/scanbridge.env
curl -v -X POST "${PAPERLESS_URL}/api/documents/post_document/" \
  -H "Authorization: Token ${PAPERLESS_TOKEN}" \
  -F "document=@/some/test.pdf"
```

Common causes: wrong URL, wrong token, reverse proxy stripping the
multipart body, Paperless's `PAPERLESS_URL` setting differing from the
host you're posting to.

### Only one page lands in Paperless

This was the pre-fix behaviour and should not happen with the current
scripts (batch JPEG → img2pdf). Verify locally:

```bash
sudo systemctl stop scan-watch
TMP=$(mktemp -d) && cd "$TMP"
DEVICE=$(scanimage -L | grep -oP "epsonscan2:DS-[0-9]+:[^']+" | head -1)
scanimage -d "$DEVICE" --source ADF --duplex=yes --mode Color \
  --resolution 300 --format=jpeg --batch=page-%03d.jpg
ls page-*.jpg               # Should list multiple files
img2pdf page-*.jpg -o t.pdf
pdfinfo t.pdf | grep Pages  # Should match the number of physical pages
```

## Contributing

PRs welcome. Especially interesting:

- Support for other Epson models / non-DS USB scanners.
- A non-Epson backend path (e.g. ESCL / AirScan / sane-airscan).
- Native aarch64 support if Epson ever ships it.
- Better blank-page handling (currently delegated to Paperless).

If you confirm this works on a different Pi model, scanner, or OS,
please open a PR adding a row to the "Tested on" list.

## License

[MIT](LICENSE)

## Acknowledgements

- [Paperless-ngx](https://docs.paperless-ngx.com/) — the reason this exists.
- The SANE project for the open-source scanner ecosystem.
- Everyone who reverse-engineered why glibc 2.41 makes Epson's plugin sad.
