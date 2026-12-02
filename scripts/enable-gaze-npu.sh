#!/usr/bin/env bash
# Installs and registers an Intel AI Boost NPU-capable OpenVINO ONNX Runtime for Gaze
# under /opt/onnxruntime-openvino and /usr/lib/gaze/runtimes/openvino.
#
# Usage:
#   sudo ./scripts/enable-gaze-npu.sh [--compiler-so /path/to/libnpu_driver_compiler.so]

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run as root (e.g., sudo $0 $*)" >&2
    exit 1
fi

COMPILER_SO=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --compiler-so)
            COMPILER_SO="${2:-}"
            shift 2
            ;;
        -h|--help)
            echo "Usage: sudo $0 [--compiler-so /path/to/libnpu_driver_compiler.so]"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

OPT_DIR="/opt/onnxruntime-openvino"
GAZE_RT_DIR="/usr/lib/gaze/runtimes/openvino"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> Resolving latest onnxruntime-openvino wheel from PyPI..."
ORT_WHL_URL="$(python3 - <<'PY'
import json, sys, urllib.request

req = urllib.request.Request(
    "https://pypi.org/pypi/onnxruntime-openvino/json",
    headers={"User-Agent": "vivobook-s14-fedora-setup"},
)
with urllib.request.urlopen(req, timeout=20) as r:
    data = json.loads(r.read().decode())

ver = data["info"]["version"]
files = data["releases"].get(ver, [])
for pref in ("cp313", "cp312", "cp311", "cp310"):
    for f in files:
        fn = f.get("filename", "")
        if pref in fn and "manylinux" in fn and "x86_64" in fn and fn.endswith(".whl"):
            print(f["url"])
            sys.exit(0)
sys.exit(1)
PY
)"

echo "==> Downloading $ORT_WHL_URL"
curl -fL --retry 2 -o "$TMP_DIR/ort.whl" "$ORT_WHL_URL"

echo "==> Extracting ONNX Runtime + OpenVINO NPU plugin libraries to $OPT_DIR..."
mkdir -p "$TMP_DIR/ort"
unzip -qo "$TMP_DIR/ort.whl" "onnxruntime/capi/*.so*" -d "$TMP_DIR/ort"
rm -f "$TMP_DIR"/ort/onnxruntime/capi/onnxruntime_pybind11_state*.so

rm -rf "$OPT_DIR"
install -d -m 0755 -o root -g root "$OPT_DIR"
cp -a "$TMP_DIR"/ort/onnxruntime/capi/*.so* "$OPT_DIR/"

# Install Intel NPU driver compiler (needed by Fedora's intel-npu-driver)
if [[ -n "$COMPILER_SO" && -f "$COMPILER_SO" ]]; then
    echo "==> Copying provided libnpu_driver_compiler.so from $COMPILER_SO..."
    install -Dm755 -o root -g root "$COMPILER_SO" "$OPT_DIR/libnpu_driver_compiler.so"
else
    NPU_VER="$(rpm -q --qf '%{VERSION}' intel-npu-driver 2>/dev/null || true)"
    echo "==> Fetching matching Intel NPU driver compiler (driver version: ${NPU_VER:-latest})..."
    NPU_URL="$(python3 - "$NPU_VER" <<'PY'
import json, sys, urllib.request

ver = sys.argv[1].strip()
urls = []
if ver:
    urls.append(f"https://api.github.com/repos/intel/linux-npu-driver/releases/tags/v{ver}")
urls.append("https://api.github.com/repos/intel/linux-npu-driver/releases/latest")

for api_url in urls:
    try:
        req = urllib.request.Request(api_url, headers={"User-Agent": "vivobook-s14-fedora-setup"})
        with urllib.request.urlopen(req, timeout=20) as r:
            data = json.loads(r.read().decode())
        assets = data.get("assets", [])
        for pref in ("ubuntu2404.tar.gz", "ubuntu2604.tar.gz", ".tar.gz"):
            for a in assets:
                name = a.get("name", "")
                if pref in name and "android" not in name:
                    print(a["browser_download_url"])
                    sys.exit(0)
    except Exception:
        continue
sys.exit(1)
PY
)"
    mkdir -p "$TMP_DIR/npu/extract"
    curl -fL --retry 2 -o "$TMP_DIR/npu/npu.tar.gz" "$NPU_URL"
    tar -xzf "$TMP_DIR/npu/npu.tar.gz" -C "$TMP_DIR/npu"
    COMP_DEB="$(find "$TMP_DIR/npu" -maxdepth 2 -name '*compiler*.deb' | head -n 1)"
    (cd "$TMP_DIR/npu/extract" && ar x "$COMP_DEB" && tar -xf data.tar.*)
    COMP_SO="$(find "$TMP_DIR/npu/extract" -name 'libnpu_driver_compiler.so' | head -n 1)"
    install -Dm755 -o root -g root "$COMP_SO" "$OPT_DIR/libnpu_driver_compiler.so"
fi

chown -R root:root "$OPT_DIR"
chmod 0755 "$OPT_DIR"/*.so*

ORT_SO="$(find "$OPT_DIR" -maxdepth 1 -name 'libonnxruntime.so.*' | sort -V | tail -n 1)"
if [[ -z "$ORT_SO" ]]; then
    echo "Failed to find libonnxruntime.so.* in $OPT_DIR" >&2
    exit 1
fi

echo "==> Registering OpenVINO runtime for Gaze at $GAZE_RT_DIR..."
install -d -m 0755 -o root -g root "$GAZE_RT_DIR"
ln -sfn "$ORT_SO" "$GAZE_RT_DIR/libonnxruntime.so"
printf '%s\n' "$OPT_DIR" > "$GAZE_RT_DIR/library-path"
chmod 0644 "$GAZE_RT_DIR/library-path"

# Ensure SELinux persistently allows gazed to dlopen libraries under /opt/onnxruntime-openvino
if selinuxenabled 2>/dev/null; then
    if command -v semanage >/dev/null 2>&1; then
        semanage fcontext -a -t lib_t "${OPT_DIR}(/.*)?" 2>/dev/null \
            || semanage fcontext -m -t lib_t "${OPT_DIR}(/.*)?" 2>/dev/null || true
        restorecon -Rv "$OPT_DIR" "$GAZE_RT_DIR" >/dev/null 2>&1 || true
    elif command -v chcon >/dev/null 2>&1; then
        chcon -R -t lib_t "$OPT_DIR" || true
        restorecon -Rv "$GAZE_RT_DIR" >/dev/null 2>&1 || true
    fi
fi

if systemctl list-unit-files gazed.service >/dev/null 2>&1; then
    echo "==> Restarting gazed.service..."
    systemctl restart gazed.service
    sleep 2
    echo "==> Recent gazed logs:"
    journalctl -u gazed.service -n 20 --no-pager || true
fi

echo "==> Done! Run 'gaze doctor' to verify OpenVINO NPU acceleration."
