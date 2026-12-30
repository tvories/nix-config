# Custom packages, that can be defined similarly to ones from nixpkgs
# You can build them using 'nix build .#example' or (legacy) 'nix-build -A example'
{
  pkgs ? (import ../nixpkgs.nix) { },
  ...
}@inputs:
let
  inherit (pkgs) callPackage;
  # Versions and source hashes come from nvfetcher (pkgs/nvfetcher.toml).
  # Dependency hashes (vendorHash/cargoHash) can't be computed by nvfetcher, so
  # scripts/update-vendor-hashes.sh keeps them in vendorhash.json instead.
  sources = callPackage ./_sources/generated.nix { };
  vendorHashes = pkgs.lib.importJSON ./vendorhash.json;
  args = inputs // {
    inherit sources vendorHashes;
  };
in
{
  nvim = callPackage ./nvim.nix inputs;
  betterleaks = callPackage ./betterleaks.nix args;
  shcopy = callPackage ./shcopy.nix args;
  # usage = callPackage ./usage.nix args;
}
