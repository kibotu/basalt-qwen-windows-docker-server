# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Model packs verify SHA256 after download; the hashes are the LFS oids Hugging Face publishes for these
  files and ship in `Basalt-Common.ps1`.
- `Install-Basalt.ps1` checks `basalt-src` out at the pinned upstream tag before building, fetching and
  checking out the tag when an older clone is present.

### Changed

- README: states the tested hardware scope (RTX 4080, Ada `sm_89`), corrects the upgrade steps, adds
  pagefile and TDR notes.

## [0.1.0] - 2026-12-28

### Added

- Windows setup for [Basalt-RTX40](https://github.com/FahadAlAlawi/Basalt-RTX40) v0.3.20 in one Docker container, `basalt`.
- `Install-Basalt.ps1`: checks PowerShell, disk, Docker, GPU and storage location; creates the default config and API key; builds the image for `sm_89`; downloads both model packs; runs `basalt doctor`; opens the firewall for LAN and Tailscale; starts the container.
- `Switch-Basalt.ps1`: `status`, `start`, `stop`, `restart`, `logs`, and swap-by-alias; recreates drifted containers; stops `strata-*` containers before taking the GPU.
- `Basalt-Common.ps1`: config validation, `docker run` arguments, drift detection, health and load waiters.
- Default config `basalt_config.default.json`: `qwen4` (Qwen4-35B-A3B NVFP4, 640K context, preloaded) and `qwen38` (Qwen3.8-Flash-Next UD-IQ3_XXS, 256K), both with vision and `kv: int8`.
- OpenCode provider `basalt` in `opencode/opencode.jsonc` with reasoning variants and per-model limits.
- Self-check `Test-Basalt.ps1` (no Docker) and GitHub Actions: CI on `main`, release from this changelog on `v*` tags.
