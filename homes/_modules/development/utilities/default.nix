{
  pkgs,
  flake-packages,
  inputs,
  lib,
  config,
  ...
}:
let
  cfg = config.modules.development;
in
{
  config = lib.mkIf cfg.enable {
    home.packages = with pkgs; [
      cue
      alejandra
      _1password-cli
      nixd
      nil
      nixfmt
      statix
      prettier
      pre-commit
      # For the betterleaks-system hook in .pre-commit-config.yaml (gitleaks'
      # successor; packaged in pkgs/). An installed binary rather than a
      # pre-commit-built one, which links a /nix/store glibc that nh clean
      # later deletes, leaving a binary that can't start.
      flake-packages.${pkgs.stdenv.hostPlatform.system}.betterleaks
      shellcheck
      shfmt
      # yamllint
      unstable.helm-ls
      # Same version as unstable, which marks it insecure (abandoned upstream).
      # Expect 26.11 to flag it too; rclone or awscli2 are the replacements.
      minio-client
      nix-inspect
    ];
  };
}
