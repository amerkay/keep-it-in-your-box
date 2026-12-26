# Plan: host hardware video encoder

**Status, 2026-12-26: measure first. Nothing is built.** Question: can a box use the Mac's hardware video encoder without weakening kib's isolation? The case: a 2:46 1080p render takes ~6 min on an M1, encoding on the CPU with libx264.

## Hard limits

- No box without gVisor, and no raw device passthrough that skips it.
- The box never chooses what the host executes or reads: no paths, filter strings or ffmpeg options.

## Checklist

- ✅ Research the routes and the threat model
- ✅ Write the probe (`scripts/encode-probe.sh`)
- ⬜ Run the probe on the M1 (kib in its VM)
- ⬜ Run the probe on the Ryzen AI 9 HX 370 (rootless Docker)
- ⬜ Time the real render with no encoding (below)
- ⬜ Decide: build or drop

## Run the probe

On the Mac, keep one kib session open so the VM is running. The clip is a finished 1080p video of at least 8 s; leave it out for a synthetic one.

```bash
# HOST terminal, from the kib checkout
bash scripts/encode-probe.sh ~/Movies/your-clip.mp4
```

The probe can't see your render command, so time that separately, in the video project's box:

```bash
# BOX: your real inputs, filters and any -map
RENDER=(-i input.mp4 -vf "scale=1920:1080")

# BOX: T = today's settings, V = veryfast, N = no encoding
time ffmpeg -nostdin -y "${RENDER[@]}" -an -pix_fmt yuv420p -c:v libx264 -preset medium /tmp/t.mp4 &&
time ffmpeg -nostdin -y "${RENDER[@]}" -an -pix_fmt yuv420p -c:v libx264 -preset veryfast /tmp/v.mp4 &&
time ffmpeg -nostdin "${RENDER[@]}" -an -pix_fmt yuv420p -f null -
```

## Decide

| Result | Decision |
|---|---|
| N is at least 70% of T | ❌ Drop: rendering is the bottleneck |
| V is within 25% of N | ❌ Drop: use `-preset veryfast` |
| End to end (probe step 6) is not clearly faster than `veryfast` | ❌ Drop |
| None of the above, and the strict sandbox works | ✅ Build |

Cheaper gains to take first: `-preset veryfast`, rendering segments in parallel, temporary frames in `/tmp` (the project is a synchronous NFS mount), more VM cores (Lima gives 4).

## Design, if built

- **Helper:** a small Swift program calling VideoToolbox, not ffmpeg. It takes fixed-size raw frames, so there is no container, codec or filter parser to attack. H.264 goes back on the same connection; the box adds the audio.
- **Header:** secret, width, height, fps, bitrate, frame count. Numbers only.
- **Model:** the redaction view (host process, random loopback port), not the broker, which runs inside the VM. Reuse `detach_pgrp`, `kill_pgrp`, `lock_fd`, `sticky_set` and the `--publish` attach check.
- **Opt-in:** `kib --encoder`, per project, off by default, a banner every launch. One process and one secret per project.
- **Sandbox:** `sandbox-exec`, deny by default, allowing only its port, IOSurface and `com.apple.coremedia.videoencoder`.
- **Limits:** up to 3840×2160, 60 fps, 50 Mbit/s and 60 min of video; 30 s stall, 2 h total; 4 frames in memory, nothing on disk; one job per Mac.
- **If the box-to-host link is too slow:** the host reads from the box instead. Never compress the frames: that puts a decoder on the host.

**Accepted risk if built:** box pixels reach Apple's encoder and driver directly, past gVisor and the VM. A bug there could compromise the Mac's kernel, and the sandbox can't stop it.

**Linux:** a broker-style sidecar holding only the render node would fit better than a host process, but x264 is already fast there. In a gVisor box on the Ryzen, synthetic 1080p ran at 83 fps (`medium`) and 196 fps (`veryfast`).

## Ruled out

- **virtio-media (`/dev/video1`, as in fieldwork-ai/lighter):** needs another VM engine, a patched guest kernel and a device passed through gVisor.
- **macOS 27 custom virtio devices:** someone must write the device and Lima must adopt it; same gVisor problem.
- **krunkit and Vulkan video:** MoltenVK's encode support is an unmerged PR (#2836), and nothing shows Venus forwarding it. Lima can't enforce read-only mounts there.
- **gVisor GPU support:** NVIDIA, plus a draft compute-only AMD proxy (google/gvisor #15744).

## Known and unknown

- VideoToolbox files are reported 1.4–4.8× larger than x264 `veryfast` at similar quality (peach-mitao/peach #178, epheterson/immich-apple-silicon #162).
- One M1 test at 1080p: 6.5× real time in hardware, 2.1× with `veryfast` (the same peach issue).
- Unknown until measured: the encode share of the render, the M1's box-to-host speed, whether the sandbox profile works. The Swift helper in the probe has never been compiled.
