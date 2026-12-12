{
  description = "Radiance: the HIP inference engine build, and a devenv shell for development";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    devenv.url = "github:cachix/devenv";
    # RDNA2 (gfx1030 / RX 6800) engine source. Upstream libr2d has wave32 VALU
    # kernels only and NO quantized MoE GEMM (moe_gemm_q), so Qwen MoE IQ8R/IQR
    # containers cannot compute their routed experts on this card. The
    # opengfx1030 fork adds libgfx1030 -- a full RDNA2 kernel library that takes
    # priority over upstream libr2d -- with r2d_moe_gemm_q / r2d_moe_iqr /
    # r2d_moe_gemv, which resolves the Qwen3.6/Qwen4 MoE IQ8R bands on gfx1030.
    radiance.url = "git+https://github.com/opengfx1030/radiance?ref=gfx1030";
    radiance.flake = false;
  };

  nixConfig = {
    extra-substituters = [ "https://devenv.cachix.org" ];
    extra-trusted-public-keys = [ "devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9ZRZ445C1VE+xgff8yQ=" ];
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      devenv,
      radiance,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = nixpkgs.lib;

      # The same ROCm root and runtime libraries the devenv shell imports.
      rocm = pkgs.rocmPackages;
      # hipcc looks for the host compiler at $ROCM_PATH/lib/llvm/bin/clang++, but
      # nixpkgs puts it elsewhere; provide the layout hipcc expects. The wrapper sets
      # argv[0] to the real binary so clang still finds its resource directory.
      rocmLLVMShim = pkgs.runCommand "radiance-rocm-llvm-shim" { }
        ''
          mkdir -p $out/lib/llvm/bin
          for b in clang clang++ clang-cl; do
            cat > $out/lib/llvm/bin/$b <<EOF
          #!/bin/sh
          exec -a ${rocm.llvm.clang}/bin/$b ${rocm.llvm.clang}/bin/$b "\$@"
          EOF
            chmod +x $out/lib/llvm/bin/$b
          done
        '';
      rocmRoot = pkgs.symlinkJoin {
        name = "radiance-rocm";
        paths = [
          rocmLLVMShim
          rocm.clr
          rocm.hip-common
          rocm.hipcc
          rocm.llvm.clang
          rocm.rocm-comgr
          rocm.rocm-device-libs
          rocm.rocm-runtime
          rocm.hipblas-common
          rocm.hipblas
          rocm.hipblaslt
          rocm.rocblas
          rocm.rocminfo
        ];
      };

      runtimeLibraries = lib.makeLibraryPath [
        rocm.clr
        rocm.hip-common
        rocm.rocm-comgr
        rocm.rocm-device-libs
        rocm.rocm-runtime
        pkgs.stdenv.cc.cc.lib
        rocm.hipblas-common
        rocm.hipblas
        rocm.hipblaslt
        rocm.rocblas
        pkgs.ffmpeg-full
        pkgs.libdrm
        pkgs.zlib
        pkgs.zstd
      ];

      # Build radiance from the flake input. gpuTarget is the offload architecture
      # device kernels are compiled for (null = let CMake auto-detect, which finds
      # nothing inside the sandbox and falls back to the host backend).
      radiancePackage =
        {
          gpuTarget ? "gfx1030",
          withFFmpeg ? true,
        }:
        pkgs.stdenv.mkDerivation {
          pname = "radiance";
          version = radiance.shortRev or radiance.dirtyShortRev or "dev";
          src = radiance;

          nativeBuildInputs = [
            pkgs.cmake
            pkgs.ninja
            pkgs.git
            pkgs.pkg-config
            pkgs.makeWrapper
            rocm.hipcc
            rocm.rocminfo
          ]
          ++ lib.optionals withFFmpeg [ pkgs.ffmpeg-full.dev ];

          # nixpkgs' "format" hardening injects -Werror=format-security, which the
          # engine's sources trip over; upstream builds with clang and no hardening.
          hardeningDisable = [ "format" ];

          buildInputs = lib.optionals withFFmpeg [ pkgs.ffmpeg-full.dev ];

          cmakeFlags =
            [ "-DCMAKE_BUILD_TYPE=Release" ]
            ++ lib.optionals (gpuTarget != null) [ "-DRAD_GPU_TARGETS=${gpuTarget}" ]
            ++ lib.optionals (!withFFmpeg) [ "-DRAD_WITH_FFMPEG=OFF" ];

          # The engine's core device kernels (core/device/aql_blit.hip, compiled
          # into rad_core and linked into the radiance binary) must NOT be built
          # as compressed offload bundles: the loader rejects CCOB-compressed
          # bundles when delivering staged weights (core/device/aql_code.cpp),
          # which makes every kernel that moves weights onto the card
          # undispatchable. Plugins already get --no-offload-compress via
          # cmake/RadAddPlugin.cmake; the core does not. This toolchain's hipcc
          # compresses by default, so pin the engine's own RAD_HIP_FLAGS override
          # (CMakeLists.txt: "Override by name with RAD_HIP_FLAGS_<CONFIG>") to
          # the Release level plus the flag. The override replaces the whole
          # optimization level, so -O3 -DNDEBUG must ride along.
          #
          # Delivery: nixpkgs' cmake hook does concatTo flagsArray cmakeFlags
          # cmakeFlagsArray, and a plain cmakeFlags string is split on whitespace
          # -- a value with spaces would shatter into bogus arguments. A real
          # bash array in cmakeFlagsArray is appended element-wise with its
          # spaces intact, and preConfigure runs before that concatTo.
          preConfigure = ''
            cmakeFlagsArray=("-DRAD_HIP_FLAGS_RELEASE=-O3 -DNDEBUG --no-offload-compress")
          '';

          # Upstream keeps a hard-coded 8 GiB host floor (kHostFloor) for
          # multi-model fleets (codeberg.org/StillDeadcode/radiance#1075):
          # with 2+ models in the file, a load is refused unless 8 GiB of
          # MemAvailable stays free beside the pin, and host-headroom-mib
          # cannot lower it. On this 32 GB host that floor is what refused
          # qwen4-35B's reload after a 3D job ("pins ~18.8 GiB, only ~18.4
          # can be freed above the floor"). Patch it to 4 GiB -- the value
          # the issue reporter validated (17/18 swaps answered, 3.4-5.4 GiB
          # RAM left, worst stall 13 ms). Drop this postPatch if upstream
          # lands a host-floor-mib setting.
          postPatch = ''
            sed -i 's/constexpr int64_t kHostFloor = (int64_t)8 << 30;/constexpr int64_t kHostFloor = (int64_t)4 << 30;/' core/fleet/fleet.cpp
            grep -q 'kHostFloor = (int64_t)4 << 30' core/fleet/fleet.cpp
          '';

          env = {
            ROCM_PATH = rocmRoot;
            HIP_PATH = rocmRoot;
            CMAKE_PREFIX_PATH = rocmRoot;
            NIX_CFLAGS_COMPILE = "-isystem ${rocmRoot}/include";
          };

          installPhase = ''
            runHook preInstall
            # The phase runs inside the cmake build directory, so install from it.
            cmake --install . --prefix "$out"
            runHook postInstall
          '';

          # Wrap the server binary so it finds the runtime libraries.
          postFixup = ''
            wrapProgram "$out/bin/radiance" \
              --prefix LD_LIBRARY_PATH : "${runtimeLibraries}" \
              --prefix PATH : "${lib.makeBinPath [ rocm.rocminfo pkgs.ffmpeg-full ]}"
          '';
        };
    in
    {
      packages.${system} = {
        default = radiancePackage { };
      };

      lib.mkRadiance = radiancePackage;

      # NixOS module: install the engine and define a systemd service that is
      # NOT auto-started (wantedBy = []); start it manually with
      # `sudo systemctl start radiance`.
      nixosModules.radiance =
        { config, lib, ... }:
        let
          cfg = config.programs.radiance;
          package = radiancePackage {
            gpuTarget = cfg.gpuTarget;
            withFFmpeg = cfg.withFFmpeg;
          };
          configFile =
            if cfg.configFile != null then
              cfg.configFile
            else
              config.environment.etc."radiance/radiance.yaml".source;
        in
        {
          options.programs.radiance = {
            enable = lib.mkEnableOption "the Radiance HIP inference server";

            gpuTarget = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = "gfx1030";
              description = "GPU target the device kernels are compiled for (null = host CPU backend).";
            };

            withFFmpeg = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Build with ffmpeg support (image/video/audio APIs).";
            };

            configFile = lib.mkOption {
              type = lib.types.nullOr lib.types.path;
              default = null;
              description = "Path to an existing radiance.yaml. When null, `settings` below is rendered to /etc/radiance/radiance.yaml.";
            };

            settings = lib.mkOption {
              type = lib.types.attrs;
              default = { };
              description = "Server configuration, rendered as YAML into /etc/radiance/radiance.yaml (see docs/GUIDE.md and docs/MULTIMODEL.md). Ignored when configFile is set.";
            };
          };

          config = lib.mkIf cfg.enable {
            environment.etc."radiance/radiance.yaml".text = lib.generators.toYAML { } cfg.settings;

            systemd.services.radiance = {
              description = "Radiance HIP inference server";
              # Manual start only: `sudo systemctl start radiance`.
              wantedBy = [ ];
              after = [ "network.target" ];
              serviceConfig = {
                ExecStart =
                  "${package}/bin/radiance --config ${configFile}";
                # Plugin/kernel search path (compiled-in default is the same,
                # set explicitly so it survives prefix changes).
                Environment = "RADIANCE_HOME=${package}/share/radiance";
                Restart = "on-failure";
                RestartSec = 5;
                # The expert-tiered host pool (tens of GiB of pinned RAM) and the
                # pinned VRAM ranges must be locked against swap. The default
                # RLIMIT_MEMLOCK (8 MiB) leaves every pin past it swappable and the
                # startup memory ledger fails -- the engine names this fix itself:
                # "systemd: LimitMEMLOCK=infinity".
                LimitMEMLOCK = "infinity";
                # Stop cleanly on shutdown/restart. KillMode and TimeoutStopSec
                # are [Service] keys, not [Unit] keys (systemd warned and
                # ignored them in unitConfig).
                KillMode = "mixed";
                TimeoutStopSec = "60";
              };
            };
          };
        };

      devShells.${system}.default = devenv.lib.mkShell {
        inherit inputs pkgs;
        modules = [
          ./devenv.nix
          # Pin the project root so the shell evaluates in pure mode
          # (nix flake check / nix develop without --no-pure-eval).
          { config.devenv.root = self.outPath; }
        ];
      };
    };
}