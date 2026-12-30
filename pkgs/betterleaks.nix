# Packaged here rather than taken from nixpkgs, which is still on 1.10.1 (the
# pre-2.0 line) in both stable and unstable. Drop this for pkgs.betterleaks
# once nixpkgs carries 2.x.
{
  lib,
  buildGoModule,
  sources,
  vendorHashes,
  ...
}:
let
  source = sources.betterleaks;
in
buildGoModule {
  inherit (source) pname src;
  version = lib.removePrefix "v" source.version;

  vendorHash = vendorHashes.betterleaks;

  subPackages = [ "." ];
  # Static: no dependency on a /nix/store glibc (the failure mode of
  # pre-commit's own gitleaks build after garbage collection).
  env.CGO_ENABLED = 0;
  ldflags = [
    "-s"
    "-X=github.com/betterleaks/betterleaks/v2/version.Version=${lib.removePrefix "v" source.version}"
  ];

  # No shell completions: 2.x dropped the `completion` subcommand that
  # nixpkgs' 1.x recipe calls (2.x treats the word as a scan target).

  meta = {
    homepage = "https://github.com/betterleaks/betterleaks";
    description = "Secrets scanner, the successor to gitleaks";
    changelog = "https://github.com/betterleaks/betterleaks/releases/tag/${source.version}";
    license = lib.licenses.mit;
    mainProgram = "betterleaks";
  };
}
