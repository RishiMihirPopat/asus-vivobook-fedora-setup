#!/usr/bin/env bash
# Fresh Fedora Workstation setup script for ASUS Vivobook S14 S3407CA
# Hardware: Intel Core Ultra 5 225H (Arrow Lake) + Intel AI Boost NPU
#           + Intel SOF/ALC256 DMIC audio + Sonix 3277:0018 FHD/IR webcam
#
# Run as your normal user (NOT root); sudo will be prompted when needed.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
export PATH="$HOME/.local/bin:$PATH"

# Colors
if [[ -t 1 ]]; then
    C_BLUE='\033[1;34m'
    C_GREEN='\033[1;32m'
    C_YELLOW='\033[1;33m'
    C_RED='\033[1;31m'
    C_RESET='\033[0m'
else
    C_BLUE='' C_GREEN='' C_YELLOW='' C_RED='' C_RESET=''
fi

info() { printf "${C_BLUE}==>${C_RESET} %s\n" "$*"; }
ok()   { printf "${C_GREEN}[ok]${C_RESET} %s\n" "$*"; }
warn() { printf "${C_YELLOW}[warn]${C_RESET} %s\n" "$*" >&2; }
err()  { printf "${C_RED}[err]${C_RESET} %s\n" "$*" >&2; }

if [[ $EUID -eq 0 ]]; then
    err "Do not run this script as root. Run as your normal user (it uses sudo internally)."
    exit 1
fi

# ------------------------------------------------------------------------------
# Configuration
# ------------------------------------------------------------------------------
FEDORA_PKGS=(
    # Intel NPU runtime & compute stack
    intel-npu-driver
    intel-npu-firmware
    oneapi-level-zero
    intel-level-zero
    intel-compute-runtime
    # Audio (PipeWire WebRTC AEC) & Camera (V4L2 + GStreamer PipeWire)
    pipewire
    pipewire-pulseaudio
    pipewire-utils
    wireplumber
    pipewire-gstreamer
    gstreamer1-plugins-base
    gstreamer1-plugins-good
    webrtc-audio-processing
    v4l-utils
    # System GNOME extension & helper tools
    gnome-shell-extension-launch-new-instance
    binutils
    curl
    git
    python3
    unzip
)

FLATHUB_APPS=(
    io.github.kolunmi.Bazaar
    com.github.johnfactotum.Foliate
    net.nokyan.Resources
    org.videolan.VLC
)

# Extensions installed from extensions.gnome.org
EGO_EXTENSIONS=(
    "user-theme@gnome-shell-extensions.gcampax.github.com"
    "caffeine@patapon.info"
    "carmenta@szymonwilczek.dev"
    "dhruva@narkagni"
    "clipboard-history@manouchehr"
    "light-style@gnome-shell-extensions.gcampax.github.com"
    "rounded-window-corners@ztrahmet.github.io"
)

# Full list of extensions to enable (EGO + bundled local + system RPM)
ALL_ACTIVE_EXTENSIONS=(
    "${EGO_EXTENSIONS[@]}"
    "asus-profile@local"
    "launch-new-instance@gnome-shell-extensions.gcampax.github.com"
    "gaze@gundulabs.com"
)

YUNET_URL="https://github.com/opencv/opencv_zoo/raw/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx"

# Keep sudo session alive until script exits
info "Authenticating sudo..."
sudo -v
(
    while true; do
        sleep 50
        sudo -n true 2>/dev/null || exit 0
    done
) &
SUDO_KEEPALIVE_PID=$!

TMP_DIR="$(mktemp -d)"
cleanup() {
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# ------------------------------------------------------------------------------
# 1. System repositories, hardware drivers, and RPM packages
# ------------------------------------------------------------------------------
setup_dnf_and_repos() {
    info "Installing core Fedora packages (NPU, PipeWire, GStreamer, V4L2)..."
    sudo dnf install -y 'dnf-command(copr)' "${FEDORA_PKGS[@]}"

    info "Enabling COPR repositories (helium, asus-linux, carmenta)..."
    sudo dnf copr enable -y imput/helium
    sudo dnf copr enable -y lukenukem/asus-linux
    sudo dnf copr enable -y szymon-wilczek/carmenta

    info "Installing Helium, asusctl, and Carmenta..."
    sudo dnf install -y \
        helium-bin \
        asusctl \
        carmenta

    info "Configuring ASUS WMI modprobe options (Fn-lock default)..."
    sudo install -Dm644 "$SCRIPT_DIR/configs/modprobe/asus_wmi.conf" /etc/modprobe.d/asus_wmi.conf

    # asusd is udev-activated (static) on ASUS hardware; start it now if available
    sudo systemctl start asusd.service 2>/dev/null || true
    ok "System packages and repositories ready."
}

# ------------------------------------------------------------------------------
# 1b. Gaze (Windows Hello-style IR + RGB face authentication)
# ------------------------------------------------------------------------------
setup_gaze() {
    info "Installing and configuring Gaze (repo, RPMs, PAM authselect, SELinux, gazed)..."
    curl -fsSL https://gaze.gundulabs.com/install.sh | sh -s -- --yes

    # Ensure GNOME extension is installed even if setup.sh is run from a TTY
    sudo dnf install -y gaze gaze-gui gaze-gnome-extension

    info "Installing ASUS Vivobook S14 Gaze config (IR camera + emitter + TPM encryption)..."
    sudo install -Dm644 "$SCRIPT_DIR/configs/gaze/config.toml" /etc/gaze/config.toml

    info "Enabling Intel AI Boost NPU runtime for Gaze..."
    if [[ -f "$HOME/.local/share/face-meter/lib/libnpu_driver_compiler.so" ]]; then
        sudo "$SCRIPT_DIR/scripts/enable-gaze-npu.sh" \
            --compiler-so "$HOME/.local/share/face-meter/lib/libnpu_driver_compiler.so"
    else
        sudo "$SCRIPT_DIR/scripts/enable-gaze-npu.sh"
    fi

    sudo systemctl enable --now gazed.service
    sudo systemctl restart gazed.service

    if command -v gsettings >/dev/null 2>&1; then
        gsettings set org.gnome.shell.extensions.gaze enable-face-authentication true 2>/dev/null || true
        gsettings set org.gnome.shell.extensions.gaze face-retry-mode 'fixed' 2>/dev/null || true
        gsettings set org.gnome.shell.extensions.gaze max-face-tries 3 2>/dev/null || true
    fi

    info "Running gaze doctor..."
    gaze doctor || true
    ok "Gaze configured with Intel NPU acceleration."
}

# ------------------------------------------------------------------------------
# 1c. ASUS Vivobook S14 (Core Ultra 5 225H) Power & Thermal Optimizations
# ------------------------------------------------------------------------------
setup_power_optimizations() {
    info "Installing power management stack (TLP, tlp-pd, intel-lpmd, thermald)..."
    # --allowerasing allows tlp-pd to cleanly replace Fedora's default tuned-ppd / power-profiles-daemon
    sudo dnf install -y --allowerasing \
        tlp \
        tlp-pd \
        tlp-rdw \
        intel-lpmd \
        thermald

    info "Installing Vivobook S14 power profiles, Arrow Lake-H LPMD, RAPL/TCC hook, and asusd config..."
    sudo install -Dm644 "$SCRIPT_DIR/configs/tlp/50-vivobook-profiles.conf" /etc/tlp.d/50-vivobook-profiles.conf
    sudo install -Dm644 "$SCRIPT_DIR/configs/intel_lpmd/intel_lpmd_config_F6_M197.xml" /etc/intel_lpmd/intel_lpmd_config_F6_M197.xml
    sudo install -Dm644 "$SCRIPT_DIR/configs/asusd/asusd.ron" /etc/asusd/asusd.ron
    sudo install -Dm755 "$SCRIPT_DIR/bin/power-profile-hook" /usr/local/bin/power-profile-hook
    sudo install -Dm644 "$SCRIPT_DIR/configs/systemd/power-profile-hook.service" /etc/systemd/system/power-profile-hook.service

    sudo systemctl daemon-reload
    sudo systemctl enable --now \
        tlp.service \
        tlp-pd.service \
        intel_lpmd.service \
        thermald.service
    # Reenable ensures the graphical.target WantedBy symlink is clean if upgrading from an older unit
    sudo systemctl reenable power-profile-hook.service
    sudo systemctl restart \
        tlp.service \
        tlp-pd.service \
        intel_lpmd.service \
        power-profile-hook.service
    sudo systemctl try-restart asusd.service 2>/dev/null || true

    ok "Vivobook S14 power optimizations configured and active."
}

# ------------------------------------------------------------------------------
# 2. Flatpak apps (Flathub)
# ------------------------------------------------------------------------------
setup_flatpaks() {
    info "Adding Flathub (user) remote and installing Bazaar, Foliate, Resources, VLC..."
    flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
    flatpak install --user -y flathub "${FLATHUB_APPS[@]}"
    ok "Flatpak apps installed."
}

# ------------------------------------------------------------------------------
# 3. Google Antigravity CLI (agy)
# ------------------------------------------------------------------------------
setup_antigravity() {
    info "Installing Antigravity CLI (agy)..."
    curl -fsSL https://antigravity.google/cli/install.sh | bash
    ok "Antigravity CLI installed ($(command -v agy || echo "$HOME/.local/bin/agy"))."
}

# ------------------------------------------------------------------------------
# 4. PipeWire system-wide WebRTC echo cancellation
# ------------------------------------------------------------------------------
setup_pipewire_aec() {
    info "Configuring PipeWire WebRTC echo cancellation..."
    install -Dm644 \
        "$SCRIPT_DIR/configs/pipewire/60-echo-cancel.conf" \
        "$HOME/.config/pipewire/pipewire.conf.d/60-echo-cancel.conf"

    if systemctl --user is-active pipewire.service >/dev/null 2>&1; then
        systemctl --user restart pipewire.service pipewire-pulse.service wireplumber.service
        sleep 2

        local ec_id
        ec_id="$(pw-dump 2>/dev/null | python3 -c '
import sys, json
for obj in json.load(sys.stdin):
    props = obj.get("info", {}).get("props", {})
    if props.get("node.name") == "echo-cancel-source":
        print(obj["id"])
        break
' || true)"

        if [[ -n "$ec_id" ]]; then
            wpctl set-default "$ec_id"
            wpctl set-mute "$ec_id" 0 || true
            ok "PipeWire echo cancellation active (default source: echo-cancel-source #$ec_id)."
        else
            warn "PipeWire restarted, but echo-cancel-source node was not detected yet. Select 'Echo Cancelled Microphone' in Sound Settings after login."
        fi
    else
        ok "PipeWire echo cancellation config written (will activate on next user session)."
    fi
}

# ------------------------------------------------------------------------------
# 5. Live Intel NPU camera face-metering (face-meter)
# ------------------------------------------------------------------------------
install_npu_compiler_lib() {
    local lib_dir="$HOME/.local/share/face-meter/lib"
    mkdir -p "$lib_dir"

    local npu_ver
    npu_ver="$(rpm -q --qf '%{VERSION}' intel-npu-driver 2>/dev/null || true)"
    info "Fetching matching Intel NPU driver compiler library (driver version: ${npu_ver:-latest})..."

    local dl_url=""
    dl_url="$(python3 - "$npu_ver" <<'PY'
import json, sys, urllib.request

ver = sys.argv[1].strip()
urls = []
if ver:
    urls.append(f"https://api.github.com/repos/intel/linux-npu-driver/releases/tags/v{ver}")
urls.append("https://api.github.com/repos/intel/linux-npu-driver/releases/latest")

for api_url in urls:
    try:
        req = urllib.request.Request(api_url, headers={"User-Agent": "vivobook-s14-fedora-setup"})
        with urllib.request.urlopen(req, timeout=15) as r:
            data = json.loads(r.read().decode())
        assets = data.get("assets", [])
        # Prefer ubuntu2404 tarball (clean glibc/libstdc++ compatibility on Fedora), then ubuntu2604
        for pref in ("ubuntu2404.tar.gz", "ubuntu2604.tar.gz", ".tar.gz"):
            for a in assets:
                name = a.get("name", "")
                if pref in name and "android" not in name:
                    print(a["browser_download_url"])
                    sys.exit(0)
    except Exception:
        continue
PY
)"

    if [[ -z "$dl_url" ]]; then
        warn "Could not resolve intel/linux-npu-driver release URL. face-meter will fall back to CPU."
        return 0
    fi

    local npu_tmp="$TMP_DIR/npu"
    mkdir -p "$npu_tmp/extract"
    curl -fL --retry 2 -o "$npu_tmp/npu.tar.gz" "$dl_url"
    tar -xzf "$npu_tmp/npu.tar.gz" -C "$npu_tmp"

    local comp_deb
    comp_deb="$(find "$npu_tmp" -maxdepth 2 -name '*compiler*.deb' | head -n 1 || true)"
    if [[ -z "$comp_deb" ]]; then
        warn "Compiler .deb not found in Intel NPU tarball. face-meter will fall back to CPU."
        return 0
    fi

    (
        cd "$npu_tmp/extract"
        ar x "$comp_deb"
        tar -xf data.tar.*
    )

    local comp_so
    comp_so="$(find "$npu_tmp/extract" -name 'libnpu_driver_compiler.so' | head -n 1 || true)"
    if [[ -n "$comp_so" ]]; then
        install -Dm755 "$comp_so" "$lib_dir/libnpu_driver_compiler.so"
        ok "Installed $lib_dir/libnpu_driver_compiler.so"
    else
        warn "libnpu_driver_compiler.so not found in extracted package."
    fi
}

setup_face_meter() {
    info "Setting up Intel NPU live camera face-metering (face-meter)..."

    if ! command -v uv >/dev/null 2>&1; then
        info "Installing uv..."
        curl -LsSf https://astral.sh/uv/install.sh | sh
        export PATH="$HOME/.local/bin:$PATH"
    fi

    local data_dir="$HOME/.local/share/face-meter"
    local venv_dir="$data_dir/venv"
    local model_file="$data_dir/face_detection_yunet_2023mar.onnx"
    mkdir -p "$data_dir" "$HOME/.local/bin" "$HOME/.cache/face-meter/ov_cache"

    if [[ ! -x "$venv_dir/bin/python" ]]; then
        uv venv --python 3.13 "$venv_dir"
    fi
    uv pip install --python "$venv_dir/bin/python" opencv-python-headless openvino

    if [[ ! -f "$model_file" ]]; then
        info "Downloading YuNet ONNX face detection model..."
        curl -fL --retry 2 -o "$model_file" "$YUNET_URL"
    fi

    if [[ ! -f "$data_dir/lib/libnpu_driver_compiler.so" ]]; then
        if [[ -f /opt/onnxruntime-openvino/libnpu_driver_compiler.so ]]; then
            install -Dm755 /opt/onnxruntime-openvino/libnpu_driver_compiler.so "$data_dir/lib/libnpu_driver_compiler.so"
            ok "Reused libnpu_driver_compiler.so from /opt/onnxruntime-openvino/"
        else
            install_npu_compiler_lib
        fi
    fi

    # Install face-meter script with local venv shebang
    {
        printf '#!%s/bin/python\n' "$venv_dir"
        tail -n +2 "$SCRIPT_DIR/bin/face-meter"
    } > "$HOME/.local/bin/face-meter"
    chmod +x "$HOME/.local/bin/face-meter"

    install -Dm644 \
        "$SCRIPT_DIR/configs/systemd/face-meter.service" \
        "$HOME/.config/systemd/user/face-meter.service"

    # Pre-warm OpenVINO NPU compiled blob cache when NPU device is present
    if [[ -e /dev/accel/accel0 && -f "$data_dir/lib/libnpu_driver_compiler.so" ]]; then
        info "Pre-compiling YuNet for Intel AI Boost NPU..."
        LD_LIBRARY_PATH="$data_dir/lib" "$venv_dir/bin/python" - "$model_file" <<'PY' || warn "NPU pre-warm failed; daemon will fall back automatically."
import os, sys, openvino as ov
core = ov.Core()
core.set_property({"CACHE_DIR": os.path.expanduser("~/.cache/face-meter/ov_cache")})
if "NPU" in core.available_devices:
    m = core.read_model(sys.argv[1])
    m.reshape({m.input(0).any_name: [1, 3, 192, 320]})
    core.compile_model(m, "NPU")
    print("Compiled and cached YuNet for NPU:", core.get_property("NPU", "FULL_DEVICE_NAME"))
else:
    print("NPU not currently visible to OpenVINO:", core.available_devices)
PY
    fi

    if systemctl --user status >/dev/null 2>&1; then
        systemctl --user daemon-reload
        systemctl --user enable --now face-meter.service
        ok "face-meter.service enabled and running."
    else
        ok "face-meter installed (enable with: systemctl --user enable --now face-meter.service)."
    fi
}

# ------------------------------------------------------------------------------
# 6. GNOME Shell extensions (bundled asus-profile@local + all active extensions)
# ------------------------------------------------------------------------------
install_ego_extension() {
    local uuid="$1"
    local shell_ver="$2"

    local dl_path=""
    dl_path="$(python3 - "$uuid" "$shell_ver" <<'PY'
import json, sys, urllib.parse, urllib.request

uuid, shell_ver = sys.argv[1], sys.argv[2]
candidates = []
if shell_ver:
    candidates.append(f"https://extensions.gnome.org/extension-info/?uuid={urllib.parse.quote(uuid)}&shell_version={shell_ver}")
candidates.append(f"https://extensions.gnome.org/extension-info/?uuid={urllib.parse.quote(uuid)}")

for url in candidates:
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "vivobook-s14-fedora-setup"})
        with urllib.request.urlopen(req, timeout=15) as r:
            data = json.loads(r.read().decode())
        dl = data.get("download_url")
        if dl:
            print(dl)
            sys.exit(0)
    except Exception:
        continue
PY
)"

    if [[ -z "$dl_path" ]]; then
        warn "Could not find download URL on extensions.gnome.org for $uuid"
        return 1
    fi

    local zip_file="$TMP_DIR/${uuid}.zip"
    curl -fsSL --retry 2 -o "$zip_file" "https://extensions.gnome.org${dl_path}"

    # Try official gnome-extensions CLI first; fall back to direct unzip (works headless/before login)
    if command -v gnome-extensions >/dev/null 2>&1 && gnome-extensions install --force "$zip_file" >/dev/null 2>&1; then
        ok "Installed extension: $uuid"
    else
        local dest="$HOME/.local/share/gnome-shell/extensions/$uuid"
        rm -rf "$dest"
        mkdir -p "$dest"
        unzip -qo "$zip_file" -d "$dest"
        ok "Unpacked extension: $uuid"
    fi
}

setup_gnome_extensions() {
    info "Installing bundled ASUS Thermal extension (asus-profile@local)..."
    local ext_root="$HOME/.local/share/gnome-shell/extensions"
    mkdir -p "$ext_root"
    rm -rf "$ext_root/asus-profile@local"
    cp -a "$SCRIPT_DIR/extensions/asus-profile@local" "$ext_root/asus-profile@local"
    ok "Installed asus-profile@local"

    local shell_ver=""
    if command -v gnome-shell >/dev/null 2>&1; then
        shell_ver="$(gnome-shell --version | grep -oE '[0-9]+' | head -n 1 || true)"
    fi
    info "Installing GNOME Shell extensions (detected GNOME Shell: ${shell_ver:-unknown})..."

    for uuid in "${EGO_EXTENSIONS[@]}"; do
        install_ego_extension "$uuid" "$shell_ver" || true
    done

    info "Enabling all active GNOME Shell extensions..."
    if command -v gnome-extensions >/dev/null 2>&1; then
        for uuid in "${ALL_ACTIVE_EXTENSIONS[@]}"; do
            gnome-extensions enable "$uuid" >/dev/null 2>&1 || true
        done
    fi

    # Also ensure every UUID is listed in gsettings so newly unpacked extensions
    # activate automatically after the next GNOME Shell login.
    if command -v gsettings >/dev/null 2>&1; then
        local current_list merged_list
        current_list="$(gsettings get org.gnome.shell enabled-extensions 2>/dev/null || echo '[]')"
        merged_list="$(python3 - "$current_list" "${ALL_ACTIVE_EXTENSIONS[@]}" <<'PY'
import ast, sys
raw = sys.argv[1].strip()
if raw.startswith("@as "):
    raw = raw[4:]
try:
    items = list(ast.literal_eval(raw))
except Exception:
    items = []
for uuid in sys.argv[2:]:
    if uuid not in items:
        items.append(uuid)
print("[" + ", ".join(repr(x) for x in items) + "]")
PY
)"
        gsettings set org.gnome.shell enabled-extensions "$merged_list" 2>/dev/null || true
    fi
    ok "GNOME Shell extensions installed and queued/enabled."
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
main() {
    info "Starting ASUS Vivobook S14 S3407CA Fedora setup..."
    setup_dnf_and_repos
    setup_gaze
    setup_power_optimizations
    setup_flatpaks
    setup_antigravity
    setup_pipewire_aec
    setup_face_meter
    setup_gnome_extensions

    if [[ -t 0 ]] && command -v gaze >/dev/null 2>&1; then
        printf "\n"
        read -r -p "Enroll your face with Gaze now? [Y/n]: " enroll_ans
        case "${enroll_ans:-Y}" in
            [yY]|[yY][eE][sS]|"")
                gaze setup || warn "gaze setup exited early; you can re-run 'gaze setup' anytime."
                ;;
        esac
    fi

    printf "\n${C_GREEN}Setup complete!${C_RESET}\n\n"
    cat <<'EOF'
Manual one-time steps remaining:
  1. Log out and back in (or reboot) so GNOME Shell loads all newly installed
     extensions and asus_wmi fnlock_default=N takes effect.
  2. In Helium, open chrome://flags/#enable-webrtc-pipewire-camera, set
     "PipeWire Camera support" to Enabled, and relaunch so Helium shares the
     webcam with face-meter.
  3. Run `agy` to authenticate Antigravity CLI.
  4. If you skipped face enrollment above, run `gaze setup` when ready.
EOF
}

main "$@"
