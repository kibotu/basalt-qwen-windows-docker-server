# Basalt

<video src="https://github.com/kibotu/basalt-qwen-windows-docker-server/releases/download/v0.1.0/recording.mp4" controls width="100%"></video>

A private, OpenAI-compatible LLM server for one Windows + NVIDIA machine. A single Docker container,
`basalt`, serves two Qwen models through Basalt's router: one model is loaded at a time, and the router
swaps when a request names the other one.

| Alias | Model | Context | Vision | Pack |
|---|---|---|---|---|
| `qwen4` | Qwen4-35B-A3B (NVFP4) | 640K | yes | `Qwen4-35B-A3B-NVFP4.basalt` |
| `qwen38` | Qwen3.8-Flash-Next (UD-IQ3_XXS) | 256K | yes | `Qwen3.8-FN-UD-IQ3_XXS.basalt` |

`qwen4` loads at start. Both models run on a 16 GB RTX 4080: `kv: int8`, and experts that do not fit in
VRAM stay in page-locked RAM (`resident-experts: true`). Built on
[Basalt-RTX40](https://github.com/FahadAlAlawi/Basalt-RTX40) v0.3.20. Tested scope: RTX 4080 16 GB
(Ada, `sm_89`); the image compiles CUDA for `sm_89` only, so other GPUs are untested.

## Quick start

You need Windows 10/11 with PowerShell 5.1 or 7, a current NVIDIA driver, Docker Desktop on WSL2 with its
disk image off `C:`, plus `git` and the Hugging Face CLI (`pip install -U huggingface_hub`) when the
installer has to fetch the source or the packs. Keep about 140 GB free on a data drive. Copy this repo to
one, for example `E:\basalt`, and run the first install from an elevated PowerShell:

```powershell
cd E:\basalt
.\Install-Basalt.ps1          # checks, config, API key, image, model packs, firewall, start
.\Switch-Basalt.ps1 status    # basalt   running  qwen4 loaded
```

The first run is the slow one: the image compiles CUDA for `sm_89` (think tens of minutes, not seconds) and
the two packs come to about 114 GB. Reruns reuse whatever already exists. To authenticate Hugging Face
downloads, put `HF_TOKEN=hf_…` in `.env` (copy `.env.example`); the download cache stays in `.hf-home`.
Follow progress from a second window:

```powershell
docker logs -f basalt
```

## Everyday use

```powershell
.\Switch-Basalt.ps1                   # status
.\Switch-Basalt.ps1 start             # create the container if needed, start it, wait for qwen4
.\Switch-Basalt.ps1 qwen38            # swap now and wait until it is loaded
.\Switch-Basalt.ps1 qwen4             # back again
.\Switch-Basalt.ps1 restart           # after editing basalt-data\basalt_config.json
.\Switch-Basalt.ps1 stop              # free the GPU
.\Switch-Basalt.ps1 logs              # follow the container log
```

- **Swaps happen on request.** Any client can send `"model": "qwen38"` while `qwen4` is loaded. The router
  stops `qwen4`, loads `qwen38`, then answers. Waiting requests queue; streamed requests get keep-alive
  comments every 10 s. The `<alias>` command triggers the same swap with visible progress.
- **One GPU owner.** `start` and `<alias>` stop any running `strata-*` container first. If you start Strata
  later, run `.\Switch-Basalt.ps1 stop` first; Strata's scripts do not know about Basalt.
- **Drift is repaired.** If the container's image, port, mounts, environment or command no longer match the
  scripts, `start` and `<alias>` recreate it. Data and model packs are kept.

## API

The API is `http://127.0.0.1:8898/v1`; the key is in `basalt-config\api-key.txt`. The web console is
`http://127.0.0.1:8898/`. `/health` needs no key. Any OpenAI-compatible client works:

```powershell
$key = (Get-Content .\basalt-config\api-key.txt -Raw).Trim()
curl.exe http://127.0.0.1:8898/v1/models -H "Authorization: Bearer $key"
```

From another machine on your LAN, use `http://<windows-ip>:8898/v1`. The firewall rule admits the local
subnet and Tailscale (`100.64.0.0/10`) only. Do not port-forward this API on your router.

## Configure

`basalt-data\basalt_config.json` is read once at process start. Edit it, then run
`.\Switch-Basalt.ps1 restart`. `basalt_config.default.json` is the template the installer copies on a fresh
machine.

| Field | Value | Meaning |
|---|---|---|
| `version` | `2` | config format |
| `models[].alias` | `qwen4`, `qwen38` | name clients, scripts and OpenCode use |
| `models[].model` | `/models/…basalt` | model pack path inside the container |
| `models[].gpu` | `"0"` | GPU index |
| `models[].kv` | `int8` | KV cache precision |
| `models[].max-context` | `655360`, `262144` | per-conversation token limit; reserves no memory |
| `models[].vision` | `dynamic` | images through the in-engine encoder |
| `models[].ple-io` | `ram` (`qwen4` only) | keep Qwen4's n-gram table in RAM (~10.7 GiB); faster than `direct` |
| `engine.resident-experts` | `true` | keep experts that do not fit in VRAM in page-locked RAM |
| `server.host` / `server.port` | `0.0.0.0` / `8080` | inside the container; the host port is 8898 |
| `server.lazy` | unset (`false`) | the first `models` entry loads at start |
| `server.max-loaded-models` | unset (`1`) | one model at a time; more would need another slot |

Common edits:

- **Preload another model:** move its entry to the top of `models`.
- **Change context:** `max-context` limits one conversation. The real cap is the elastic KV ceiling the
  engine reports after loading: search `ceiling=` in `docker logs basalt`, or read
  `context.elastic_kv_ceiling` from `/v1/status`. Qwen4's native context is 1M; on this 16 GB card its
  ceiling measured 802,816–873,984 tokens across loads because it follows free VRAM. The configured
  655,360 caps the ceiling at 640K with about 1.7 GiB of KV headroom, so starts stay clean.
  Qwen3.8-Flash-Next reports 262,144. If the ceiling drops below `max-context` after a config edit, lower
  `max-context` or free VRAM; the start log names the shortfall.
- **Add a model:** drop its pack in `basalt-models\`, add an entry with a unique alias and a `/models/…`
  path, then restart.
- **Validate without a GPU:**

  ```powershell
  docker run --rm --entrypoint basalt -v E:/basalt/basalt-data:/data:ro basalt-rtx40:0.3.20 config check /data/basalt_config.json
  ```

- `.\Test-Basalt.ps1` checks config parsing, run arguments and drift detection; it needs no Docker and runs
  in CI.

## OpenCode

On this machine OpenCode already has the `basalt` provider beside `kira` in
`%USERPROFILE%\.config\opencode\opencode.jsonc`; the default model and title agent are unchanged. On another
machine, copy [`opencode/opencode.jsonc`](opencode/opencode.jsonc) there, or merge its `providers.basalt`
block into your existing config. Pick `basalt/qwen4` or `basalt/qwen38` in `/models`.

- **Keys must match aliases.** Basalt answers 404 for an unknown model name; keep `qwen4` and `qwen38`.
- **`{file:E:/basalt/basalt-config/api-key.txt}`** reads the key at startup, so the key never sits in JSON.
  Change the path if the repo lives elsewhere. `headerTimeout` and `chunkTimeout` (900000 ms) cover model
  swaps and long thinking.
- **Reasoning variants:** no suffix is the server default; `#low` sends low effort with a 2,048-token
  reasoning budget; `#none` turns thinking off; `#budget` caps reasoning at 4,096 tokens. Thinking arrives in
  `reasoning_content`.
- **Limits:** `limit.context` matches `max-context` (655,360 and 262,144) and must not exceed the measured
  KV ceiling. OpenCode's compaction buffer is a global percentage and scales with each model's limit.

Quick check from a terminal (each answers `ok`):

```powershell
opencode run --model basalt/qwen4 "Reply with exactly: ok"
opencode run --model basalt/qwen38 "Reply with exactly: ok"
```

## Files

| File | Purpose |
|---|---|
| `Install-Basalt.ps1` | first-time Windows setup; safe to rerun |
| `Switch-Basalt.ps1` | status, start, stop, restart, logs, or an alias to load |
| `Basalt-Common.ps1` | config parser, Docker arguments, drift checks, API waiters |
| `Test-Basalt.ps1` | self-check for config, run arguments and drift (no Docker) |
| `basalt_config.default.json` | template for `basalt-data\basalt_config.json` |
| `opencode/opencode.jsonc` | ready-made OpenCode config for the `basalt` provider |
| `.env.example` | copy to `.env` and add `HF_TOKEN` |
| `.github/workflows/` | CI on `main`; release on `v*` tags |
| `CHANGELOG.md` | release notes, Keep a Changelog format |
| `basalt-data/`, `basalt-models/`, `basalt-src/`, `.hf-home/`, `basalt-config/`, `.env` | local state, caches and secrets (ignored by git) |

## Good to know

- **Nothing on `C:`:** packs, config, engine data, the HF cache and the source checkout live under the repo
  folder; Docker's disk image is at `E:\docker` and WSL's swap at `E:\wsl`. Only OpenCode's own config sits
  in your user profile.
- **WSL memory:** `%USERPROFILE%\.wslconfig` gives WSL 64 GB. WSL2 caps page-locked memory at 45% of that
  (about 28.8 GB), which bounds the resident-expert arena. After editing `.wslconfig`, run `wsl --shutdown`
  and restart Docker Desktop.
- **Pagefile:** resident experts draw on system commit (RAM + pagefile). The 16 GB pagefile has held so far;
  if a load reports `commit charge`, raise it.
- **TDR:** the GPU also drives the desktop. If a long prefill trips the driver timeout, raise `TdrDelay`
  under `HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers` (Basalt-RTX40 docs recommend this).
- **Docker memory limit:** do not set one. The engine plans from host RAM, and a low limit gets the container
  killed.
- **Windows Defender:** exclude the repo folder and `E:\docker`; scans slow down model loads.
- **Hugging Face:** `Install-Basalt.ps1` reads `HF_TOKEN` (or `HF_CLI_TOKEN`) from `.env` and never prints
  it. The xet downloader does not resume a failed file; rerun the installer and the failed pack starts over.
- **Upgrades:** bump `$Script:BasaltVersion` and the `$Script:BasaltPacks` entries (file, size, SHA256) in
  `Basalt-Common.ps1`, then run `.\Install-Basalt.ps1`. The installer builds the new image tag and moves
  `basalt-src` to the pinned tag itself (fetch + checkout; delete the folder and rerun if it carries local
  changes). `Switch-Basalt.ps1` recreates the container when the image changes.
- **Backups:** `basalt-models\` and `basalt-data\` are local state. Back them up only if re-downloading
  114 GB is expensive.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `Docker Desktop is not running` | Start Docker Desktop, wait for the engine, rerun. |
| `Port 8898 is still held by …` | The script stops a stale `wslrelay` on that port when no running container publishes it. Otherwise stop the owner or pick another host port. |
| Container exits before the API answers | `docker logs --tail 100 basalt` shows why. Rerun `.\Switch-Basalt.ps1 start`; image and packs are reused. |
| First start seems stuck | Normal: tens of GB of weights are loading. `docker logs -f basalt` shows progress. |
| Config changes ignored | The config is read at process start: run `.\Switch-Basalt.ps1 restart`. |
| Load fails with 503 or is refused at start | `docker logs --tail 200 basalt` names the limit. Lower `max-context`, switch `ple-io` to `direct` if RAM is short, or adjust `vram-reserve-mib` (default 700 on WSL2). |
| OpenCode answers 404 | The model key in OpenCode is not an alias in `basalt_config.json`. Use `qwen4` or `qwen38`. |

## License

Scripts and docs: [Apache-2.0](LICENSE). Basalt-RTX40, Qwen and the model packs keep their own licenses.

## Support

If this saved you a weekend of Docker and CUDA arguments, consider
[buying me a coffee](https://www.buymeacoffee.com/kibotu).
