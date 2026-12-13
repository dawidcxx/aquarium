{
  description = "Aquarium, a headless Wayland desktop for agents";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs, ... }:
    let
      eachSystem =
        f:
        nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (
          system:
          f (
            import nixpkgs {
              inherit system;
              overlays = [ self.overlays.default ];
            }
          )
        );
    in
    {
      overlays.default = final: _prev: {
        aquarium = final.callPackage ./package.nix { };
      };

      packages = eachSystem (pkgs: {
        inherit (pkgs) aquarium;
        default = pkgs.aquarium;
      });

      devShells = eachSystem (pkgs: {
        default = pkgs.mkShell {
          inputsFrom = [ pkgs.aquarium ];
          packages = with pkgs; [
            git
            zls
            python3
            river
            dbus
          ];
          AQUARIUM_AT_SPI_REGISTRY = "${pkgs.at-spi2-core}/libexec/at-spi2-registryd";
          shellHook = ''
            export LD_LIBRARY_PATH="${
              pkgs.lib.makeLibraryPath [ pkgs.vulkan-loader ]
            }''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
          '';
        };
      });
    };
}
