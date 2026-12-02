{
  lib,
  buildGoModule,
  sources,
  vendorHashes,
  ...
}:
let
  source = sources.shcopy;
in
buildGoModule {
  inherit (source) pname src;
  version = lib.removePrefix "v" source.version;

  vendorHash = vendorHashes.shcopy;

  meta = {
    homepage = "https://github.com/aymanbagabas/shcopy";
    description = "Copy text to your system clipboard locally and remotely using ANSI OSC52 sequence";
    changelog = "https://github.com/aymanbagabas/shcopy/releases/tag/${source.version}";
    license = lib.licenses.mit;
    maintainers = with lib.maintainers; [ bjw-s ];
    mainProgram = "shcopy";
  };
}
