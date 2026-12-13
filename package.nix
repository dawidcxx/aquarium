{
  lib,
  stdenv,
  fetchzip,
  makeWrapper,
  pkg-config,
  zig_0_17,
  wayland,
  wayland-scanner,
  wayland-protocols,
  libxkbcommon,
  systemdLibs,
  ncnn,
  vulkan-loader,
  river,
  dbus,
  at-spi2-core,
}:
let
  # Populate Zig's package directory before the sandboxed build.
  zio = fetchzip {
    url = "https://codeload.github.com/lalinsky/zio/tar.gz/f5e314ac18a15698b4b0f1b4d8fa4dba8718cd7b";
    extension = "tar.gz";
    hash = "sha256-wFcWTEVZ33/dCiSKRL5j0S0bDJvHSAmGf+M3oZ6vTng=";
  };
  zig-wayland = fetchzip {
    url = "https://codeberg.org/ifreund/zig-wayland/archive/v0.7.0.tar.gz";
    hash = "sha256-9rsYFmaWySpCWuNLYuSmgrMFT+QXbdJAY2uEKW48+I8=";
  };
in
stdenv.mkDerivation {
  pname = "aquarium";
  version = "0.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./build.zig
      ./build.zig.zon
      ./protocol
      ./src
    ];
  };

  strictDeps = true;
  nativeBuildInputs = [
    zig_0_17
    pkg-config
    makeWrapper
  ];
  buildInputs = [
    wayland
    wayland-scanner
    wayland-protocols
    libxkbcommon
    systemdLibs
    ncnn
  ];

  postConfigure = ''
    mkdir zig-pkg
    ln -s ${zio} zig-pkg/zio-0.20.1-xHbVVPHUMAAFhaSlcS9Z0LVPQzRgGBb7dDm2Son0ELWB
    ln -s ${zig-wayland} zig-pkg/wayland-0.7.0-lQa1kuP8AQD5dW7_o-VKLVD_QbqXe7Zob78r2su7Pyex
  '';
  doCheck = true;

  postInstall = ''
    wrapProgram "$out/bin/aquarium" \
      --prefix PATH : ${
        lib.makeBinPath [
          river
          dbus
        ]
      } \
      --set-default AQUARIUM_AT_SPI_REGISTRY ${at-spi2-core}/libexec/at-spi2-registryd \
      --suffix LD_LIBRARY_PATH : ${lib.makeLibraryPath [ vulkan-loader ]}
  '';

  meta = {
    description = "Headless Wayland desktop for agents over stdio MCP";
    mainProgram = "aquarium";
    platforms = lib.platforms.linux;
  };
}
