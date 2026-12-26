#!/usr/bin/env bash
# Is a host video encoder worth building for kib? Times x264 inside a throwaway gVisor box, the
# hardware encoder on the host, and the link between them. Run in a HOST terminal, macOS or Linux.
#   scripts/encode-probe.sh [--sidecar] [clip.mp4]
# clip: a finished 1080p video of yours, read once and decoded only inside the box; without one a
# synthetic clip is used. Installs nothing on the host: the box downloads ffmpeg and is deleted.
# --sidecar (Linux): also encode in a non-gVisor container that is given the GPU's render node.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
eval "$(grep -E '^(GVISOR_VERSION|GVISOR_RUNTIME|LIMA_HOST_IP|KIB_VM_NAME)=' "$ROOT/host/vm.sh")"
IMAGE=keep-it-in-your-box
W=1920 H=1080 FRAMES=240 LOOPS=2 LINK_MB=3000
TOTAL=$((FRAMES * LOOPS))
FRAME_BYTES=$((W * H * 3 / 2))
OS="$(uname -s)"
BOX="kib-encode-probe-$$"
SIDE="$BOX-side"
TMP="$(mktemp -d)"
STEP=0 SIDECAR=0 CLIP=""
for arg; do
    case "$arg" in
        --sidecar) SIDECAR=1 ;;
        -*) echo "usage: $0 [--sidecar] [clip.mp4]" >&2 && exit 2 ;;
        *) CLIP="$arg" ;;
    esac
done

cleanup() {
    docker rm -f "$BOX" "$SIDE" >/dev/null 2>&1
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

die() { echo "❌ $*" >&2 && exit 1; }
step() { STEP=$((STEP + 1)) && printf '\n[%s/6] %s\n' "$STEP" "$*"; }
row() { printf '  %-34s %s\n' "$1" "$2"; }
inbox() { docker exec -i -e HOME=/tmp "$BOX" bash -c "$@"; }
why() { tail -n 4 "$TMP/err" | cut -c1-200 | sed 's/^/      /'; }

# Runs a function or command, leaving its seconds in $TOOK and its stderr in $TMP/err.
timed() {
    local rc TIMEFORMAT=%R
    { time "$@" >"$TMP/out" 2>"$TMP/err"; } 2>"$TMP/took"
    rc=$?
    TOOK="$(tail -n 1 "$TMP/took")"
    return "$rc"
}
fps_row() { # <label> <function or command…>: encodes $TOTAL frames
    local label="$1"
    shift
    if timed "$@"; then
        row "$label" "$(awk -v n="$TOTAL" -v t="$TOOK" 'BEGIN {
            printf "%.0f fps, %.1fx real time (%.1f s)", n / t, n / t / 30, t }')"
    else
        row "$label" "FAILED:" && why
    fi
}

# ── Small programs, passed as text ──────────────────────────────
ZEROS='import sys
for _ in range(int(sys.argv[1])): sys.stdout.buffer.write(bytes(1 << 20))'
SEND='import socket, sys
c = socket.create_connection((sys.argv[1], int(sys.argv[2])), 10)
for _ in range(int(sys.argv[3])): c.sendall(bytes(1 << 20))'
COUNT='import sys, time
size = 0; start = None
while True:
    data = sys.stdin.buffer.read1(1 << 20)
    start = start or time.time()
    if not data: break
    size += len(data)
print("%.0f MB/s" % (size / 1e6 / max(time.time() - start, 1e-6)))'
# One connection, then gone: "count" prints its speed, "cat" copies it to stdout.
LISTEN='import socket, sys, time
s = socket.socket(); s.bind((sys.argv[1], int(sys.argv[2]))); s.listen(1); s.settimeout(30)
with open(sys.argv[3], "w") as f: f.write("%d\n" % s.getsockname()[1])
c, _ = s.accept(); c.settimeout(30)
size, start = 0, time.time()
while True:
    data = c.recv(1 << 20)
    if not data: break
    size += len(data)
    if sys.argv[4] == "cat": sys.stdout.buffer.write(data)
if sys.argv[4] == "count": print("%.0f MB/s" % (size / 1e6 / (time.time() - start)))'
FRAMES_PY='import os, sys
size, total = int(sys.argv[1]), int(sys.argv[2])
noise = os.urandom(1 << 16)
frames = [(noise[i:] * (size // len(noise) + 2))[:size].translate(bytes(96 + b // 4 for b in range(256)))
          for i in range(0, 8 * 997, 997)]
for n in range(total): sys.stdout.buffer.write(frames[n % 8])'

# ── Engine ──────────────────────────────────────────────────────
command -v python3 >/dev/null || die "python3 is not on PATH."
PATH="$PATH:$HOME/.local/bin:$HOME/.local/docker"
if [ "$OS" = Darwin ]; then
    [ "$(limactl list --format '{{.Status}}' "$KIB_VM_NAME" 2>/dev/null)" = Running ] \
        || die "kib's VM is not running. Open a kib session in another terminal, then rerun."
    DOCKER_HOST="unix://$(limactl list --format '{{.Dir}}' "$KIB_VM_NAME")/sock/docker.sock"
    export DOCKER_HOST DOCKER_CONFIG="$HOME/.local/docker"
    HOST_IP="$LIMA_HOST_IP"
else
    sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/docker.sock"
    [ ! -S "$sock" ] || export DOCKER_HOST="unix://$sock"
    HOST_IP=10.0.2.2 # RootlessKit's host loopback, blocked by default
fi
docker image inspect "$IMAGE" >/dev/null 2>&1 || die "no kib image in this Docker. Run: kib build"
[ -z "$CLIP" ] || [ -r "$CLIP" ] || die "cannot read the clip."

mkdir -p "$ROOT/logs"
LOG="$ROOT/logs/encode-probe-$OS-$(date +%Y%m%d-%H%M%S).txt"
exec > >(tee "$LOG") 2>&1

step "Machine"
if [ "$OS" = Darwin ]; then
    row "host" "$(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) cores, macOS $(sw_vers -productVersion)"
    row "VM" "$(limactl list --format '{{.CPUs}} CPUs, {{.Memory}} bytes' "$KIB_VM_NAME")"
    row "Lima" "$(limactl --version)"
else
    row "host" "$(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -n 1), $(nproc) threads, Linux $(uname -r)"
    row "Docker" "$(docker info --format '{{.ServerVersion}} {{.SecurityOptions}}')"
fi
row "other boxes running" "$(docker ps -q | wc -l | tr -d ' ') (close busy ones for a fair result)"

# ── Box ─────────────────────────────────────────────────────────
step "Throwaway gVisor box: downloading ffmpeg into it (1-3 min)"
docker run -d --name "$BOX" --runtime "$GVISOR_RUNTIME" --cap-drop=ALL \
    --security-opt no-new-privileges --entrypoint sleep "$IMAGE" infinity >/dev/null \
    || die "could not start the box."
# shellcheck disable=SC2016 # the box's shell expands it
inbox 'pixi exec -s "ffmpeg=*=gpl*" which ffmpeg >/tmp/ffpath && ln -s "$(tail -n 1 /tmp/ffpath)" /tmp/ff' \
    || die "could not get ffmpeg inside the box (its log is above)."
row "ffmpeg" "$(inbox '/tmp/ff -version | head -n 1 | cut -d" " -f1-3')"
row "CPUs, architecture" "$(inbox 'echo "$(nproc), $(uname -m)"')"

SOURCE="-f lavfi -i testsrc2=s=${W}x$H:r=30,noise=alls=6:allf=t"
if [ -n "$CLIP" ]; then
    inbox 'cat >/tmp/clip' <"$CLIP" || die "could not copy the clip into the box."
    SOURCE="-i /tmp/clip"
fi
inbox "/tmp/ff -v error -nostdin -y $SOURCE -an -vf scale=$W:$H,fps=30 -frames:v $FRAMES -pix_fmt nv12 -f rawvideo /tmp/raw" \
    || die "could not decode the source inside the box."
got="$(inbox 'stat -c %s /tmp/raw')"
[ "$got" = $((FRAMES * FRAME_BYTES)) ] || die "the clip is too short: it needs $FRAMES frames at 30 fps."
row "source" "$([ -n "$CLIP" ] && echo "your clip" || echo synthetic), $FRAMES frames x $LOOPS"

step "x264 in the box, CRF 23, raw frames already decoded"
for preset in medium faster veryfast ultrafast; do
    # shellcheck disable=SC2016 # the box's shell expands it
    result="$(inbox 'TIMEFORMAT="%R %U %S"
        time /tmp/ff -v info -nostdin -y -stream_loop "$2" -f rawvideo -pix_fmt nv12 -s "$3" -r 30 \
            -i /tmp/raw -c:v libx264 -preset "$1" -crf 23 -pix_fmt yuv420p /tmp/o.mp4 2>/tmp/x264.log \
            || { tail -n 4 /tmp/x264.log && exit 1; }
        stat -c "size %s" /tmp/o.mp4' _ "$preset" "$((LOOPS - 1))" "${W}x$H" 2>&1)" \
        || { row "$preset" "FAILED: $result" && continue; }
    row "$preset" "$(echo "$result" | awk -v n="$TOTAL" '
        /^size/ { mbit = $2 * 8 / (n / 30) / 1e6; next } { t = $1; cores = ($2 + $3) / $1 }
        END { printf "%.0f fps, %.1fx real time, %.1f cores, %.1f Mbit/s", n / t, n / t / 30, cores, mbit }')"
done
row "x264 instructions" "$(inbox 'sed -n "s/.*using cpu capabilities: //p" /tmp/x264.log | head -n 1')"

# ── Host encoder ────────────────────────────────────────────────
write_mac_encoder() {
    cat >"$TMP/enc.swift" <<'SWIFT'
// Raw 1080p NV12 frames on stdin → VideoToolbox H.264, hardware only; prints frames and bytes.
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import VideoToolbox

func fail(_ what: String, _ code: OSStatus) -> Never {
    FileHandle.standardError.write("\(what): error \(code)\n".data(using: .utf8)!)
    exit(1)
}

final class Totals {
    let lock = NSLock()
    var frames = 0
    var bytes = 0
    var error: OSStatus = 0
}

let width = 1920, height = 1080
let frameBytes = width * height * 3 / 2
let totals = Totals()
let inFlight = DispatchSemaphore(value: 8)

let hardwareOnly: [CFString: Any] = [
    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
]
let pixels: [CFString: Any] = [
    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelBufferWidthKey: width,
    kCVPixelBufferHeightKey: height,
]
var created: VTCompressionSession?
let status = VTCompressionSessionCreate(
    allocator: nil, width: Int32(width), height: Int32(height),
    codecType: kCMVideoCodecType_H264, encoderSpecification: hardwareOnly as CFDictionary,
    imageBufferAttributes: pixels as CFDictionary, compressedDataAllocator: nil,
    outputCallback: nil, refcon: nil, compressionSessionOut: &created)
guard status == noErr, let session = created else { fail("no hardware encoder", status) }

let bitrate = 8_000_000 as CFNumber
VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate)
VTSessionSetProperty(
    session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
VTCompressionSessionPrepareToEncodeFrames(session)
guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { fail("no pixel pool", -1) }

// False at end of input; a partial last frame is dropped, never encoded.
let frame = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
func readFrame() -> Bool {
    var filled = 0
    while filled < frameBytes {
        let count = read(0, frame + filled, frameBytes - filled)
        if count <= 0 { return false }
        filled += count
    }
    return true
}

func copyFrame(into buffer: CVPixelBuffer) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    var source = UnsafeRawPointer(frame)
    for (plane, rows) in [(0, height), (1, height / 2)] {
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for row in 0..<rows {
            memcpy(base + row * stride, source, width)
            source += width
        }
    }
}

var index: Int64 = 0
while readFrame() {
    inFlight.wait()
    var fresh: CVPixelBuffer?
    let made = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &fresh)
    guard made == kCVReturnSuccess, let buffer = fresh else { fail("no pixel buffer", made) }
    copyFrame(into: buffer)
    let sent = VTCompressionSessionEncodeFrame(
        session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: index, timescale: 30),
        duration: .invalid, frameProperties: nil, infoFlagsOut: nil
    ) { code, _, sample in
        totals.lock.lock()
        if code != noErr { totals.error = code }
        if let sample = sample {
            totals.frames += 1
            totals.bytes += CMSampleBufferGetTotalSampleSize(sample)
        }
        totals.lock.unlock()
        inFlight.signal()
    }
    if sent != noErr { fail("encode", sent) }
    index += 1
}
VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
if totals.error != noErr { fail("encode", totals.error) }
if index == 0 || totals.frames == 0 { fail("no frames encoded", -1) }
print("frames \(totals.frames) bytes \(totals.bytes)")
SWIFT
}
# Strict: nothing but system files and Apple's encoder service (the names Chromium and WebKit
# allow). Loose: everything except the network, file writes and the home folder.
write_mac_profiles() {
    cat >"$TMP/strict.sb" <<SB
(version 1)
(deny default)
(import "system.sb")
(allow process-exec* file-read* file-map-executable (literal "$1"))
(allow file-read* (subpath "/System") (subpath "/usr/lib"))
(allow mach-lookup (xpc-service-name "com.apple.coremedia.videoencoder"))
(allow iokit-open (iokit-user-client-class "IOSurfaceRootUserClient"))
(allow iokit-get-properties)
SB
    cat >"$TMP/loose.sb" <<SB
(version 1)
(allow default)
(deny network*)
(deny file-write*)
(deny file-read* (subpath "$HOME"))
SB
}

ENCODER=()
# The senders are muted: when an encoder dies, its own error is the one to show.
frames_to() { python3 -c "$FRAMES_PY" "$FRAME_BYTES" "$TOTAL" 2>/dev/null | "$@"; }
vaapi() { # <ffmpeg command…>: raw NV12 on stdin → the AMD encoder
    "$@" -v error -vaapi_device "$DRI" -f rawvideo -pix_fmt nv12 -s "${W}x$H" -r 30 -i - \
        -vf hwupload -c:v h264_vaapi -b:v 8M -f null -
}

step "Hardware encoder on the host, 8 Mbit/s"
if [ "$OS" = Darwin ]; then
    write_mac_encoder
    if swiftc -O -swift-version 5 "$TMP/enc.swift" -o "$TMP/enc" 2>"$TMP/err"; then
        real="$(cd "$TMP" && pwd -P)/enc" # the sandbox matches /private/var, not /var
        write_mac_profiles "$real"
        ENCODER=("$real")
        fps_row "VideoToolbox" frames_to "$real"
        fps_row "  in a strict sandbox" frames_to sandbox-exec -f "$TMP/strict.sb" "$real"
        fps_row "  in a loose sandbox" frames_to sandbox-exec -f "$TMP/loose.sb" "$real"
    else
        row "Swift helper" "did not compile:" && grep error: "$TMP/err" | sed "s|$TMP/||" | head -n 12
    fi
else
    DRI="$(ls /dev/dri/renderD* 2>/dev/null | head -n 1)"
    row "render node" "${DRI:-none}"
    if [ -n "$DRI" ] && command -v ffmpeg >/dev/null; then
        ENCODER=(vaapi ffmpeg)
        fps_row "VAAPI, host ffmpeg" frames_to vaapi ffmpeg
    else
        row "VAAPI, host ffmpeg" "skipped: no render node, or no ffmpeg on the host"
    fi
    if [ -n "$DRI" ] && [ "$SIDECAR" = 1 ]; then
        docker run -d --name "$SIDE" --device "$DRI" --entrypoint sleep "$IMAGE" infinity >/dev/null
        echo "  sidecar: installing ffmpeg and Mesa in it (1-2 min)"
        if docker exec -u 0 "$SIDE" sh -c 'apt-get update -qq && apt-get install -y -qq \
            --no-install-recommends ffmpeg mesa-va-drivers' >"$TMP/err" 2>&1; then
            fps_row "VAAPI, sidecar container" frames_to vaapi docker exec -i -u 0 "$SIDE" ffmpeg
        else
            row "VAAPI, sidecar container" "FAILED to install:" && why
        fi
        docker rm -f "$SIDE" >/dev/null 2>&1
    fi
fi

# ── Link ────────────────────────────────────────────────────────
listen() { # <count|cat>: one connection on a random loopback port, named in $TMP/port
    python3 -c "$LISTEN" 127.0.0.1 0 "$TMP/port" "$1"
}
port() { # waits up to 5 s for a listener's port
    local _
    for _ in $(seq 50); do
        [ ! -s "$TMP/port" ] || { cat "$TMP/port" && return 0; }
        sleep 0.1
    done
    return 1
}

step "Link from the box, $LINK_MB MB each (3x real time needs 280 MB/s)"
rm -f "$TMP/port"
listen count >"$TMP/speed" 2>/dev/null &
listener=$!
PUSH=0
if inbox 'python3 -c "$1" "$2" "$3" "$4"' _ "$SEND" "$HOST_IP" "$(port)" "$LINK_MB" 2>"$TMP/err"; then
    wait "$listener"
    PUSH=1
    row "box connects to the host" "$(cat "$TMP/speed")"
else
    kill "$listener" 2>/dev/null
    wait "$listener" 2>/dev/null
    row "box connects to the host" "blocked (expected with rootless Docker):" && tail -n 1 "$TMP/err" | sed 's/^/      /'
fi
row "host reads from the box" \
    "$(inbox 'python3 -c "$1" "$2"' _ "$ZEROS" "$LINK_MB" | python3 -c "$COUNT")"
if [ "$OS" != Darwin ]; then
    # The broker's shape: a plain container beside the box, no GPU, on the same Docker network.
    docker run -d --name "$SIDE" --cap-drop=ALL --entrypoint python3 "$IMAGE" \
        -u -c "$LISTEN" 0.0.0.0 5001 /tmp/port count >/dev/null
    sleep 2
    side_ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$SIDE")"
    inbox 'python3 -c "$1" "$2" 5001 "$3"' _ "$SEND" "$side_ip" "$LINK_MB" 2>"$TMP/err" || why
    docker wait "$SIDE" >/dev/null 2>&1
    row "box connects to a sidecar" "$(docker logs "$SIDE" 2>&1 | tail -n 1)"
fi

# ── End to end ──────────────────────────────────────────────────
RAW_TWICE="for i in \$(seq $LOOPS); do cat /tmp/raw; done"
pull() { inbox "$RAW_TWICE" 2>/dev/null | "${ENCODER[@]}"; }
push() {
    rm -f "$TMP/port"
    { inbox "exec 3<>/dev/tcp/$HOST_IP/$(port) && { $RAW_TWICE; } >&3" 2>/dev/null || true; } &
    listen cat | "${ENCODER[@]}"
}
step "End to end: the box's frames into the host's hardware encoder"
if [ "${#ENCODER[@]}" = 0 ]; then
    row "skipped" "no working host encoder above"
else
    fps_row "host reads from the box" pull
    [ "$PUSH" = 0 ] || fps_row "box connects to the host" push
fi

printf '\nDone. Paste everything above, or this file:\n  %s\n' "${LOG#"$ROOT"/}"
