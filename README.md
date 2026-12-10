# radiance-nix

A Nix flake for [Radiance](https://codeberg.org/StillDeadcode/radiance) — the
HIP inference engine for AMD GPUs — modeled on the Strata-nix flake.

## What's in here

| File | Purpose |
|------|---------|
| `flake.nix` | Flake: `packages` (the built engine) and `devShells` (devenv shell) |
| `devenv.nix` | Development environment: cmake, ninja, clang, ROCm (hipcc), ffmpeg |
| `radiance` input | Pinned source of the engine (`git+https://codeberg.org/StillDeadcode/radiance`, branch `main`) |

## Usage

```bash
# Build the engine (device kernels for gfx1030 by default)
nix build .#

# Development shell (devenv CLI, in this directory)
devenv

```

The flake's `devShells.default` exists so `nix flake check` and downstream
flakes can evaluate it (it pins `devenv.root` to the flake source for pure
evaluation). Entering via `nix develop` is not practical — devenv wants to write
`.devenv/` next to the source, which is read-only in the store — so use the
`devenv` CLI above.

Inside the dev shell:

```bash
git clone https://codeberg.org/StillDeadcode/radiance src
cd src
cmake -S . -B build -G Ninja -DRAD_GPU_TARGETS=gfx1030
cmake --build build -j$(nproc)
export RADIANCE_HOME=$PWD/build/radiance_home
build/bin/radiance --config radiance.yaml
```

## Other GPU targets

```nix
# flake.nix consumers
radiance-nix.lib.mkRadiance { gpuTarget = "gfx1201"; }   # RDNA4
radiance-nix.lib.mkRadiance { gpuTarget = null; }        # CPU-only host backend
radiance-nix.lib.mkRadiance { gpuTarget = "gfx1151"; }   # Strix Halo
```

## NixOS module

`nixosModules.radiance` installs the engine and defines a systemd service that
is **not** auto-started (`wantedBy = []`):

```nix
# flake.nix inputs
radiance-nix.url = "github:j0nnyIO/radiance-nix";  # or a local path: URL while developing

# configuration.nix
imports = [ inputs.radiance-nix.nixosModules.radiance ];
programs.radiance = {
  enable = true;
  gpuTarget = "gfx1030";
  settings = {          # rendered to /etc/radiance/radiance.yaml
    server = { host = "127.0.0.1"; port = 8000; };
    models = {
      minicpm5-2b-iq8r = { model = "StillDeadcode/minicpm5-2b-iq8r"; tp = 1; };
    };
  };
};
```

Alternatively set `configFile` to point at a hand-written YAML.

```bash
sudo systemctl start radiance    # start manually
sudo systemctl stop radiance     # stop
journalctl -u radiance -f        # logs
```

## Notes

- nixpkgs unstable ships ROCm 7.2, which Radiance supports (tested with the
  clang in ROCm 10.1; 7.2 also works). `ROCM_PATH`/`HIP_PATH` point at a
  `symlinkJoin` of the ROCm pieces, same as the Strata-nix flake.
- A small shim provides `$ROCM_PATH/lib/llvm/bin/clang++`, the layout `hipcc`
  expects (nixpkgs puts the compilers in `bin/` instead).
- `hardeningDisable = [ "format" ]` — nixpkgs' format hardening injects
  `-Werror=format-security`, which the engine's sources trip over.
- ffmpeg is built in (`RAD_WITH_FFMPEG=ON` by default) for the image/video/audio
  APIs. Pass `withFFmpeg = false` to drop it.
- The `radiance` binary is wrapped with `LD_LIBRARY_PATH` for the ROCm and
  ffmpeg runtime libraries.