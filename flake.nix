{
  description = "ZTerm terminal for Wayland and macOS";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    ghostty.url = "github:ghostty-org/ghostty";
    ghostty.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, ghostty }:
    let
      inherit (nixpkgs) lib;
      # Zig and Swift must both discover the system SDK through Apple's xcrun.
      macEnv = ''
        unset SDKROOT DEVELOPER_DIR
        export PATH="/usr/bin:$PATH"
      '';
      eachSystem = lib.genAttrs [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
    in {
      packages = eachSystem (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          mac = pkgs.stdenv.hostPlatform.isDarwin;
          vt = ghostty.packages.${system}.libghostty-vt;
        in {
          default = pkgs.stdenv.mkDerivation ({
            pname = "zterm";
            version = lib.removePrefix "VERSION = " (lib.findFirst
              (lib.hasPrefix "VERSION = ") null (lib.splitString "\n" (builtins.readFile ./Makefile)));
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [ ./Makefile ./macos ./src ];
            };

            nativeBuildInputs = [ pkgs.zig_0_17 ] ++ lib.optionals (!mac) [
              pkgs.pkg-config pkgs.wayland-scanner
            ];
            buildInputs = [ vt ] ++ lib.optionals (!mac) (with pkgs; [
              wayland wayland-protocols libxkbcommon fontconfig freetype libpng
            ]);

            dontUseZigBuild = true;
            dontUseZigInstall = true;
            buildFlags = [ (if mac then "mac" else "wayland") ];
            meta.mainProgram = "zterm";
          } // (if mac then {
            MAC_VT = vt.dev;
            # Preserve the signature created by the mac target.
            dontFixup = true;
            preBuild = ''
              export HOME="$TMPDIR"
              ${macEnv}
            '';
            installPhase = ''
              mkdir -p "$out/Applications" "$out/bin"
              cp -R dist/ZTerm.app "$out/Applications/"
              ln -s ../Applications/ZTerm.app/Contents/MacOS/ZTerm "$out/bin/zterm"
            '';
          } else {
            installTargets = [ "wayland-install" ];
            makeFlags = [ "PREFIX=$(out)" ];
          }));
        });

      devShells = eachSystem (system: {
        default = nixpkgs.legacyPackages.${system}.mkShell {
          inputsFrom = [ self.packages.${system}.default ];
          packages = [ nixpkgs.legacyPackages.${system}.python3 ];
          MAC_VT = self.packages.${system}.default.MAC_VT or null;
          shellHook = lib.optionalString (system == "aarch64-darwin") macEnv;
        };
      });
    };
}
