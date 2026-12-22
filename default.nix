# Importing this directory as a NixOS module gives you `services.sandstorm`:
#
#   { ... }: {
#     imports = [
#       (builtins.fetchTarball "https://github.com/neuroradiology/sandstorm-nix-flake/archive/refs/heads/main.tar.gz")
#     ];
#     services.sandstorm.enable = true;
#   }
#
# `import` on a directory evaluates this file, which re-exports the module in
# ./nix; that module builds the bundle from the same tree, so the whole thing
# works without flakes and without copying anything by hand.
#
# Flake users should use `nixosModules.default` instead of this file.
import ./nix/module.nix
