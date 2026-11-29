# llama-cpp-src: community-scripts llama.cpp LXC that builds from source

This is the community-scripts `llama-cpp` LXC with one change: it compiles llama.cpp from
source instead of downloading release tarballs (upstream stopped publishing those, which
is why the official script was pulled). Everything else is the standard community-scripts
engine: the same install wizard, GPU passthrough, MOTD, and `update` command.

## Layout

```
ct/llama-cpp-src.sh                 host-side script (wizard, container creation, update_script)
install/llama-cpp-src-install.sh    runs inside the new container
tools/llama-cpp-build.sh            → /usr/local/bin/llama-cpp-build  (fetch, build, swap, rollback)
tools/llama-benchmark.sh            → /usr/local/bin/llama-benchmark  (CPU vs GPU vs CPU+GPU)
tools/llama-gpu-check.sh            → /usr/local/bin/llama-gpu-check  (warns when a GPU build lost its GPU)
tools/llama-top.sh                  → /usr/local/bin/llama-top        (live per-request speed and cache hits)
tools/llama-nvidia-host.sh          runs on the Proxmox HOST: NVIDIA driver for the CUDA backend
```

## One-time setup

1. Push this folder to a repo. The engine downloads files with plain `curl`, so the repo
   has to be **public**, or at least readable without signing in, from both the PVE host
   and the container.
2. In `ct/llama-cpp-src.sh`, set `_CS_DEFAULT_URL` to the repo's raw base URL:
   - Forgejo: `https://<forgejo-host>/<user>/<repo>/raw/branch/main`
   - GitHub:  `https://raw.githubusercontent.com/<user>/<repo>/main`

## Install (Proxmox host shell)

```bash
bash -c "$(curl -fsSL https://<raw-base>/ct/llama-cpp-src.sh)"
```

- **Wizard:** pick a backend (`auto`, `cuda`, `vulkan` or `cpu`) and what to track: `release`
  (latest vX.Y.Z tag) or `master` (newest code, may break). `auto` picks CUDA when an NVIDIA
  card is passed through, Vulkan for other GPUs, and the CPU otherwise.
- **GPU:** keep GPU passthrough on so the GPU (`/dev/dri`, or `/dev/nvidia*`) reaches the
  container. If an iGPU has no integer dot product (Intel Gen9 such as the UHD 630), the
  installer still builds with Vulkan but serves from the CPU, because that's faster. See
  "Tuning for fast responses".
- **NVIDIA:** install the driver on the host first. See "NVIDIA GPUs (CUDA)".
- **Without the wizard**, set the choices up front:
  `var_backend=vulkan var_track=release var_cpu=12 bash -c "$(curl ...)"`
- **First build time:** about 10–25 min with 6 cores. Later builds go through ccache and
  are much faster.
- **Default model:** `LiquidAI/LFM2-8B-A1B-GGUF:Q4_K_M` (MoE, 8.3B total / 1.5B active,
  about 5 GB). You can change it in `/opt/llama-cpp.env`.

## Update (inside the container)

```bash
update                          # pull + rebuild if the tracked ref moved, else "up to date"
LLAMA_TRACK=master update       # switch to tracking master (remembered)
LLAMA_BACKEND=cpu update        # rebuild with a different backend (remembered)
LLAMA_FORCE=1 update            # rebuild even if nothing moved
```

With the CUDA backend, every `update` first matches the container's NVIDIA libraries to the
host driver, so a host driver upgrade is picked up even when llama.cpp itself hasn't moved.

Every `update` also re-downloads `llama-cpp-build` and `llama-benchmark` from this repo,
so changes you push take effect on the next update.

Direct control:

```bash
llama-cpp-build --status        # ref / commit / backend / rollback available?
llama-cpp-build --check         # is there something new?
llama-cpp-build --rollback      # put the previous build back
llama-cpp-build --sync-nvidia   # CUDA: match the NVIDIA libraries to the host driver now
```

### How a build is protected

- **Before swapping:** the new build is compiled next to the running one and must pass a
  `--version` smoke test. If it fails, nothing changes.
- **After swapping:** if the service doesn't stay up on the new build, the old one is put
  back automatically.
- **Build log:** `/opt/llama-cpp_data/last-build.log`.

## Benchmark CPU vs GPU vs CPU+GPU

```bash
llama-benchmark                                     # every .gguf in /opt/llama-cpp_data/models
llama-benchmark -hf LiquidAI/LFM2-8B-A1B-GGUF:Q4_K_M    # or any org/repo:QUANT, repeatable
```

Each model is run in these configurations:

| Run | Flags | What it measures |
|---|---|---|
| CPU only | `-dev none -ngl 0` | baseline; the GPU isn't touched |
| GPU sweep | `-ngl 0,8,16,99` | layers split between CPU and iGPU, from none to all |
| MoE split | `-ngl 99 -ncmoe 99` | attention on the iGPU, experts on the CPU (MoE models only) |

- **pp512:** prompt processing speed. This is what Home Assistant's long prompts hit.
- **tg128:** reply generation speed.

The benchmark stops the service while it runs and starts it again afterwards. Results are
saved to `/opt/llama-cpp_data/bench/`. Put the winning settings in `/opt/llama-cpp.env`
(`LLAMA_ARG_N_GPU_LAYERS`, `LLAMA_ARG_N_CPU_MOE`), then `systemctl restart llama-cpp`.

## Live view: llama-top

```bash
llama-top               # refreshes every second, q quits
llama-top -n 30         # keep the last 30 requests on screen
llama-top --once        # one snapshot, e.g. over SSH in a script
```

It reads llama-server's own log lines, so it needs no `/metrics` endpoint and no API key.

- **Header:** model, build, CPU use as a share of `LLAMA_ARG_THREADS` (one of four threads
  busy shows 25%), memory, and how many requests were rejected for a bad or missing API key.
- **Slots:** each slot shows idle, or the prompt's progress while it's being processed.
- **One row per request:**
  - `new`: prompt tokens processed.
  - `cached`: prompt tokens reused from the cache.
  - `hit`: the share of the prompt that came from the cache.
  - prompt time and t/s, reply tokens and t/s, and the total, colored green under 3 s,
    yellow under 10 s and red beyond.
- **Footer:** averages over the last 50 requests.

If Home Assistant requests keep showing a low `hit`, its prompt is changing near the start
on every request.

## Tuning for fast responses

The installer writes these defaults to `/opt/llama-cpp.env`. Each one came from measurements
on an i5-10500T with UHD 630, CPU only, using LFM2-8B-A1B Q4_K_M:

| Setting | Default | Why |
|---|---|---|
| `LLAMA_ARG_N_GPU_LAYERS` / `LLAMA_ARG_DEVICE` | `0` / `none` on an iGPU without int dot product | That iGPU managed 28 t/s prompt and 10 t/s reply. The CPU managed 113 and 29. |
| `LLAMA_ARG_THREADS` | Physical cores the container can use | Hyperthreads cost about 15% reply speed and made results noisier. |
| `LLAMA_ARG_BATCH` / `LLAMA_ARG_UBATCH` | `64` when serving from the CPU | Keeps the prompt cache useful on hybrid models (see below). |

- **Give the container every host thread anyway.** With `cores: 6` on a 6-core/12-thread
  CPU, the container can end up on hyperthread pairs. Prompt speed was 73 t/s that way and
  113 t/s with all 12 threads visible.
- **Hybrid models and the prompt cache:** LFM2, Granite 4.0 H and similar models can only
  reuse the cache up to a checkpoint about one batch before the end of the previous prompt.
  With the default batch of 512, each request re-read about 512 tokens (4.6 s). With 64 it
  re-reads about 64 (0.7 s), and cold prompts are about 8% slower. On a real GPU, leave
  these unset.
- **Check the cache:** send the same long system prompt twice with different questions and
  compare `timings.cache_n` (tokens reused) with `timings.prompt_n` (tokens processed).

## NVIDIA GPUs (CUDA)

The container can't load kernel drivers, so the NVIDIA driver goes on the Proxmox host and
the container gets only the matching user-space libraries.

1. **On the host**, as root:

   ```bash
   bash -c "$(curl -fsSL https://<raw-base>/tools/llama-nvidia-host.sh)"
   ```

   - **First run:** if `nouveau` (the open-source driver) holds the card, the script blocks
     it and asks you to reboot. Run it again after the reboot.
   - **Version:** it installs the newest driver that NVIDIA's CUDA apt repo also carries.
     The container takes its libraries from that repo at the host's exact version, and a
     host driver the repo doesn't have yet would leave the container without a match.
   - **What it sets up:** DKMS rebuilds the module on kernel updates. It loads `nvidia` and
     `nvidia_uvm` at boot and creates `/dev/nvidia-uvm`, which CUDA needs and which LXC
     passthrough only finds if the node already exists.
   - **Options:** `--check` shows installed vs. target and changes nothing.
     `--version X` installs that exact version. `--proprietary` uses the closed kernel
     module, which pre-Turing cards (GTX 10-series and older) need.
2. **Create the container** with the usual install command. Keep GPU passthrough on, and
   pick `cuda` or `auto`. The engine passes `/dev/nvidia*` through and installs libcuda at
   the host driver's version. The build then adds the newest CUDA toolkit parts the driver
   supports and compiles kernels only for the GPU present (`LLAMA_CUDA_ARCH=75` builds for
   Turing without the GPU visible).
3. **Host driver upgrades:** stop GPU containers, rerun the host script, start them, and
   run `update` inside each one. That re-matches the libraries.

Expect the first CUDA build to take noticeably longer than a CPU build. The CUDA toolkit
parts take about 3 GB of disk.

## GPU watchdog (host kernel/driver changes)

A Vulkan or CUDA build with no visible GPU doesn't crash. It quietly runs on the CPU.
`llama-gpu-check` checks for this so you find out right away:

- **When it runs:** before every service start (`ExecStartPre`, so every container boot and
  restart), after every `update`, and in `llama-cpp-build --status`.
- **What it does:** it never stops the service. It only reports. It logs to
  `journalctl -t llama-gpu-check` and writes `ok`, `missing` or `n/a` to
  `/opt/llama-cpp_data/.gpu_status`.
- **Optional alert:** set `LLAMA_GPU_ALERT_WEBHOOK=http://<ha>:8123/api/webhook/<id>` in
  `/opt/llama-cpp.env`. Home Assistant then gets a POST only when the state changes (GPU
  lost or GPU back), with `host`, `state`, `backend` and `message`. Point a webhook-triggered
  automation at it to get a notification.
- **What it can tell apart:**
  - No `/dev/dri/renderD*` in the container: fix the LXC device passthrough on the host.
  - The device node is there but Vulkan sees nothing: a render group permission or Mesa
    driver problem inside the container.
  - CUDA: no `/dev/nvidia0` (passthrough), no host driver version, a container libcuda that
    doesn't match the host driver (fix: `llama-cpp-build --sync-nvidia`), or everything
    matching but no device (usually a missing `/dev/nvidia-uvm`).
- **Existing installs:** the next `update` adds the hook to the service automatically.

## Notes

- **Custom slug:** the app is named `llama-cpp-src` on purpose. The upstream `llama-cpp`
  entry is marked deleted in the community-scripts database, and the engine's status check
  would refuse to install or update anything under that slug.
- **CPU-specific build:** `GGML_NATIVE=ON` tunes the build to the host CPU. If the
  container moves to a different CPU, run `LLAMA_FORCE=1 update`.
- **Security:** the web UI and API have no authentication by default. Set
  `LLAMA_API_KEY` in `/opt/llama-cpp.env`, or keep the container firewalled to your
  LAN.
