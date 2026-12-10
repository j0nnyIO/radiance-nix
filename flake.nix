{
  description = "Radiance: the HIP inference engine build, and a devenv shell for development";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    devenv.url = "github:cachix/devenv";
    radiance.url = "git+https://codeberg.org/StillDeadcode/radiance?ref=main";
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