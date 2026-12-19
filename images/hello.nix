{ pkgs ? import <nixpkgs> {} }:
let
  config = pkgs.writeText "config.json" (builtins.toJSON {
    Entrypoint = [ "${pkgs.hello}/bin/hello" ];
  });
  closure = pkgs.closureInfo { rootPaths = [ config ]; };
in pkgs.runCommand "nix-image-hello.tar" {} ''
  echo '[]' > empty.json
  ${pkgs.nix-snapshotter}/bin/nix2container build --config ${config} \
    --closure ${closure}/store-paths --copy-to-root empty.json "$out"
''
