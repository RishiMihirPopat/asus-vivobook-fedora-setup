# ASUS Vivobook S14 (S3407CA) — Fedora Workstation Setup

Idempotent bootstrap script and configs for a fresh Fedora Workstation install on the **ASUS Vivobook S14 S3407CA** (Intel Core Ultra 5 225H Arrow Lake, Intel AI Boost NPU, Intel SOF/ALC256 DMIC audio, Sonix `3277:0018` FHD + IR webcam).

## Usage

```bash
git clone https://github.com/RishiMihirPopat/asus-vivobook-fedora-setup.git
cd asus-vivobook-fedora-setup
chmod +x setup.sh
./setup.sh
```

Run as your normal user (not `root`); the script invokes `sudo` only for DNF, repos, and `/etc` config files.

## What It Configures

### Hardware, Audio & Camera
- **PipeWire WebRTC Echo Cancellation** ([60-echo-cancel.conf](configs/pipewire/60-echo-cancel.conf)): enables `libpipewire-module-echo-cancel` (`aec/libspa-aec-webrtc`) in `monitor.mode = true`, restarts PipeWire, unmutes the mic, and sets **Echo Cancelled Microphone** as the default input.
- **Intel NPU Live Camera Face-Metering** ([face-meter](bin/face-meter), [face-meter.service](configs/systemd/face-meter.service)):
  - Installs Fedora Intel NPU runtime packages (`intel-npu-driver`, `intel-npu-firmware`, `oneapi-level-zero`, `intel-compute-runtime`) plus the matching `libnpu_driver_compiler.so` from Intel's `linux-npu-driver` GitHub release into `~/.local/share/face-meter/lib/`.
  - Sets up a user-space Python 3.13 venv (`uv`) with `openvino` and `opencv-python-headless` + OpenCV's YuNet ONNX model.
  - Event-driven via PipeWire (`pw-dump -m`): stays completely idle (webcam LED off, NPU powered down) until an app streams `/dev/video0` over PipeWire, then tracks your face at 3 FPS on the **Intel AI Boost NPU** (~2 ms/frame) and updates the camera's hardware UVC 1.5 `region_of_interest_rectangle` Auto-Exposure control (`backlight_compensation=2`).
- **Gaze IR + RGB Face Authentication on Intel NPU** ([configs/gaze/config.toml](configs/gaze/config.toml), [scripts/enable-gaze-npu.sh](scripts/enable-gaze-npu.sh)):
  - Runs the official Gaze installer (`--yes`) to configure the Gundu Labs RPM repo, install `gaze`, `gaze-gui`, and `gaze-gnome-extension`, load the GDM camera SELinux policy, switch `authselect` to the `gaze` PAM profile (preserving existing features), and enable `gazed.service`.
  - Installs an NPU-capable OpenVINO ONNX Runtime + matching `libnpu_driver_compiler.so` into `/opt/onnxruntime-openvino/` and registers it under `/usr/lib/gaze/runtimes/openvino/` (with persistent SELinux `lib_t` labeling) so Gaze's face recognition & liveness models run on the **Intel AI Boost NPU**.
  - Applies this laptop's hardware config (`/etc/gaze/config.toml`): Sonix IR camera (`v4l2_input.pci-0000_00_14.0-usb-0_7_1.2`), IR emitter LED enabled, parallel RGB+IR capture, liveness anti-spoofing, TPM 2.0 template encryption, and lock-screen GNOME settings (`enable-face-authentication=true`, `face-retry-mode='fixed'`, `max-face-tries=3`).
  - Runs `gaze doctor` and prompts to run `gaze setup` interactively to enroll your face (no biometric data is stored in this repo).
- **Vivobook S14 Power & Thermal Optimizations**:
  - **TLP + `tlp-pd`** ([configs/tlp/50-vivobook-profiles.conf](configs/tlp/50-vivobook-profiles.conf)): replaces `tuned-ppd`/`power-profiles-daemon` with smart AC/battery auto-switching, hybrid CPU governor/EPP/frequency caps, RTL8852BE Wi-Fi PM, PCIe ASPM, and USB autosuspend.
  - **Intel LPMD** ([configs/intel_lpmd/intel_lpmd_config_F6_M197.xml](configs/intel_lpmd/intel_lpmd_config_F6_M197.xml)): Arrow Lake-H workload-hint tuning (Performance = all cores, Balanced = P-cores parked on E+LP cores, Power-saver = 4 E + 2 LP cores).
  - **RAPL / TCC / iGPU Hook** ([bin/power-profile-hook](bin/power-profile-hook), [configs/systemd/power-profile-hook.service](configs/systemd/power-profile-hook.service)): applies per-profile PL1/PL2 package limits (50/60W, 40/50W, 12/22W), TCC thermal offsets, and Arc 130T iGPU clock caps on profile changes and resume (scheduled on `graphical.target` to avoid the `multi-user.target` ordering cycle with `tlp.service`).
  - **ASUS WMI & `asusd`** ([configs/modprobe/asus_wmi.conf](configs/modprobe/asus_wmi.conf), [configs/asusd/asusd.ron](configs/asusd/asusd.ron)): installs `asusctl` (`lukenukem/asus-linux` COPR), sets `fnlock_default=N`, and sets an 80% battery charge limit.

### Applications
- **Antigravity CLI (`agy`)** via official installer (`https://antigravity.google/cli/install.sh`)
- **Helium** (`helium-bin` via `imput/helium` COPR)
- **Bazaar** (`io.github.kolunmi.Bazaar` via Flathub)
- **Foliate** (`com.github.johnfactotum.Foliate` via Flathub)
- **Resources** (`net.nokyan.Resources` via Flathub)
- **VLC** (`org.videolan.VLC` via Flathub)
- Extension companions: **asusctl**, **Carmenta** (`szymon-wilczek/carmenta` COPR), and **Gaze** (`gaze`, `gaze-gui`, `gaze-gnome-extension` via Gundu Labs RPM repo)

### Active GNOME Shell Extensions
- **ASUS Thermal (`asus-profile@local`)** — bundled in [extensions/asus-profile@local](extensions/asus-profile@local)
- **User Themes** (`user-theme@gnome-shell-extensions.gcampax.github.com`)
- **Caffeine** (`caffeine@patapon.info`)
- **Carmenta** (`carmenta@szymonwilczek.dev`)
- **Dhruva** (`dhruva@narkagni`)
- **Clipboard History** (`clipboard-history@manouchehr`)
- **Light Style** (`light-style@gnome-shell-extensions.gcampax.github.com`)
- **Rounded Window Corners Native** (`rounded-window-corners@ztrahmet.github.io`)
- **Launch New Instance** (`launch-new-instance@gnome-shell-extensions.gcampax.github.com`)
- **Gaze** (`gaze@gundulabs.com`)

## Post-Install Steps
1. **Log out and back in** (or reboot) so GNOME Shell loads all newly installed extensions and `asus_wmi` options take effect.
2. **Helium PipeWire camera:** open `chrome://flags/#enable-webrtc-pipewire-camera`, set **PipeWire Camera support** to **Enabled**, and relaunch so Helium shares the webcam with `face-meter`.
3. **Antigravity CLI:** run `agy` to sign in.
4. **Gaze:** if you skipped the interactive prompt at the end of `setup.sh`, run `gaze setup` to enroll your face.
