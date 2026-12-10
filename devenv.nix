{ pkgs, ... }:

let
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
  runtimeLibraries = pkgs.lib.makeLibraryPath [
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
in
{
  packages = [
    pkgs.cmake
    pkgs.ninja
    pkgs.git
    pkgs.pkg-config
    pkgs.python3
    pkgs.clang
    rocm.hipcc
    rocm.rocminfo
    pkgs.ffmpeg-full
    pkgs.ffmpeg-full.dev
  ];

  env = {
    ROCM_PATH = rocmRoot;
    HIP_PATH = rocmRoot;
    CMAKE_PREFIX_PATH = rocmRoot;
    PKG_CONFIG_PATH = "${pkgs.ffmpeg-full.dev}/lib/pkgconfig";
    LD_LIBRARY_PATH = runtimeLibraries;
  };

  enterShell = ''
    echo "radiance dev shell"
    echo "  ROCm:   ${rocmRoot}"
    echo "  hipcc:  $(command -v hipcc)"
    echo "Build:    cmake -S . -B build -G Ninja"
    echo "          cmake --build build -j\$(nproc)"
    echo "Or cross-compile for a specific GPU:"
    echo "          cmake -S . -B build -G Ninja -DRAD_GPU_TARGETS=gfx1030"
  '';
}