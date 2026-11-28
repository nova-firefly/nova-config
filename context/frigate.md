# Frigate NVR + Mosquitto (home stack)

Frigate records the cameras and runs object detection; Home Assistant consumes it
through MQTT and the Frigate custom integration. The HA side lives in
`kjsb25/home-assistant-config` (`docs/frigate.md` there).

```
cameras ──RTSP──▶ go2rtc (in frigate) ──restream :8554──▶ Frigate detect/record
                                         └──────────────▶ HA camera entities / Frigate card
Frigate ──MQTT──▶ mosquitto:1883 ◀──127.0.0.1:1883── Home Assistant (host network)
HA Frigate integration ──HTTP──▶ 127.0.0.1:5000 (unauthenticated API, loopback only)
Browser ──HTTPS──▶ Traefik ──▶ frigate:8971 (Frigate login; TLS off in Frigate)
```

| Service | Image | Ports | Notes |
|---------|-------|-------|-------|
| mosquitto | eclipse-mosquitto:2 | 127.0.0.1:1883 | Auth required; password file in `mosquitto_data` volume |
| frigate | ghcr.io/blakeblackshear/frigate:0.17.2 | 8971 via Traefik, 127.0.0.1:5000, 127.0.0.1:8554 | Config: `home/frigate/config.yml` (bind-mounted, source of truth) |

## Hardware choices

- **Detector: OpenVINO on the Intel CPU.** Frigate 0.17 dropped GTX 900-series
  support for GPU detection (ONNX Runtime update), so the GTX 970 can't run the
  detector. OpenVINO supports 6th-gen Intel (Skylake) and newer, which covers any
  CPU on the B250 board. The built-in SSDLite MobileNet v2 model needs no download.
- **Faster: OpenVINO on the Intel iGPU.** If the CPU has an iGPU and it's enabled
  in BIOS (it is often disabled when a discrete card is in), `ls -l /dev/dri` on
  the host shows `renderD128`. Then uncomment `devices: /dev/dri` in compose, set
  `detectors.ov.device: GPU` and `ffmpeg.hwaccel_args: preset-vaapi` in
  `config.yml`. This is the setup Frigate's docs recommend for servers.
- **GTX 970 for decode only (optional).** NVDEC can decode H.264 (not H.265 on
  this card). It needs the `0.17.2-tensorrt` image, the same `deploy.resources`
  GPU reservation Plex uses, and `hwaccel_args: preset-nvidia`. It shares the card
  with Plex transcodes; only worth it with many cameras.
- **Upgrade paths if CPU detection is too slow** (inference speed shows in
  Frigate → System): enable the iGPU as above, or add a GTX 1650-class card
  (Turing+, driver >= 545, `-tensorrt` image + ONNX detector), or a Hailo-8L.
  Google Coral is no longer recommended by Frigate for new installs.

### Better model (optional)

The built-in model is fast but less accurate. Frigate's recommended upgrade is
YOLOv9-s at 320, exported to ONNX with the `docker build` recipe in the Frigate
object-detector docs, copied to `/config/model_cache/yolo.onnx` in the
`frigate_config` volume, then:

```yaml
model:
  model_type: yolo-generic
  width: 320
  height: 320
  input_tensor: nchw
  input_dtype: float
  path: /config/model_cache/yolo.onnx
  labelmap_path: /labelmap/coco-80.txt
```

## First-time setup (on the host)

1. **Storage.** Create the media dir, ideally on its own LV/disk, and set
   `FRIGATE_MEDIA_PATH` in `.env` (default `/srv/frigate`). Add the mount point to
   `MONITOR_MOUNTS` in `host-scripts/disk-space-guard.sh` if it is a new filesystem.
2. **Env.** Fill the `FRIGATE_*` vars in `.env` (see `.env.example`).
3. **Volumes.** `./nova.sh init` (creates `frigate_config` and `mosquitto_data`).
   Without this, `up home` fails for the whole stack, Home Assistant included.
4. **Broker users.** Mosquitto refuses to start until the password file exists.
   Create it with one user for Frigate and one for Home Assistant:
   ```bash
   docker run --rm --user 1883:1883 -v mosquitto_data:/mosquitto/data eclipse-mosquitto:2 \
     mosquitto_passwd -c -b /mosquitto/data/passwd frigate "$FRIGATE_MQTT_PASSWORD"
   docker run --rm --user 1883:1883 -v mosquitto_data:/mosquitto/data eclipse-mosquitto:2 \
     mosquitto_passwd -b /mosquitto/data/passwd homeassistant '<ha-mqtt-password>'
   ```
   (`-c` only on the first command — it overwrites the file.)
5. **Cameras.** In `home/frigate/config.yml`, rename `front_door`, set the RTSP
   paths for the camera model in `go2rtc.streams`, match `detect` width/height to
   the sub-stream, and flip `enabled: true`. Add one block per camera.
6. **Start.** `./nova.sh up home`. Frigate prints the generated `admin` password
   in its first-start log (`docker logs frigate`); log in at `https://frigate.${NOVA_DOMAIN}`.
7. **Home Assistant.** Follow `docs/frigate.md` in home-assistant-config: add the
   MQTT integration (broker `127.0.0.1`, port 1883, user `homeassistant`), install
   the Frigate integration from HACS, point it at `http://127.0.0.1:5000`.

## Gotchas

- Config edits in the Frigate UI are written to `home/frigate/config.yml` on the
  host. Commit them, or the next `nova-config-sync` reset wipes them.
- Port 5000 is unauthenticated by design. It is bound to 127.0.0.1; never change
  that to a LAN publish.
- The Frigate image is a pinned version (no `wud.watch.digest`). Read release
  notes before bumping minor versions — they routinely migrate config.
