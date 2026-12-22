{
  description = "Sandstorm (sandstorm.org) for Nix: pinned bundle, turn-key NixOS module, and an installer for non-NixOS systems";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      # The upstream Sandstorm bundle is x86_64 Linux only.
      systems = [ "x86_64-linux" ];

      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f {
        inherit system;
        pkgs = nixpkgs.legacyPackages.${system};
      });
    in
    {
      packages = forAllSystems ({ pkgs, system, ... }: {
        sandstorm = pkgs.callPackage ./nix/package.nix { };
        installer = pkgs.callPackage ./nix/installer.nix {
          sandstorm = self.packages.${system}.sandstorm;
        };
        default = self.packages.${system}.sandstorm;
      });

      apps = forAllSystems ({ system, ... }: {
        install = {
          type = "app";
          program = "${self.packages.${system}.installer}/bin/sandstorm-install";
          meta.description = "Install Sandstorm on this machine (needs root)";
        };
        default = self.apps.${system}.install;
      });

      overlays.default = final: prev: {
        sandstorm = self.packages.${final.stdenv.hostPlatform.system}.sandstorm;
      };

      nixosModules.sandstorm = ./nix/module.nix;
      nixosModules.default = self.nixosModules.sandstorm;

      templates.default = {
        path = ./templates/default;
        description = "NixOS configuration that runs Sandstorm on http://localhost:6080";
      };

      # `nix flake check` verifies the pinned bundle still fetches with the
      # recorded hash and unpacks to the expected layout, and that the module
      # evaluates into a working unit.
      checks = forAllSystems ({ pkgs, system, ... }:
        let
          # A NixOS evaluation needs a root filesystem and a boot loader; these
          # values are throwaway, they only exist to make the module checkable.
          evaluated = nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.sandstorm
              {
                services.sandstorm.enable = true;
                boot.loader.grub.devices = [ "/dev/sda" ];
                fileSystems."/" = {
                  device = "/dev/sda1";
                  fsType = "ext4";
                };
              }
            ];
          };
        in
        {
          default = self.packages.${system}.sandstorm;

          module = pkgs.runCommand "sandstorm-module-eval" { } ''
            echo ${nixpkgs.lib.escapeShellArg evaluated.config.systemd.services.sandstorm.serviceConfig.ExecStart} > $out
          '';
        });
    };
}
