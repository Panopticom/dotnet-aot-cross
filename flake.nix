{
  description = "dotnet-aot-cross: C# Native AOT Windows exes built on Linux, with no Windows machine, Visual Studio or Wine";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});
      # One package per .NET SDK the pinned nixpkgs offers: dotnet-aot-cross-8 ... -11.
      # The default follows the current LTS.
      sdkVersions = [ "8" "9" "10" "11" ];
      defaultSdk = "10";
      # .NET's ILCompiler plus LLVM's lld-link. Microsoft's CRT and Windows SDK are downloaded into
      # the user's cache at run time, never into the Nix store, so no binary cache redistributes them.
      mkTool = pkgs: version: pkgs.writeShellApplication {
        name = "dotnet-aot-cross";
        runtimeInputs = [
          pkgs."dotnet-sdk_${version}"
          pkgs.lld
          pkgs.xwin
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnused
          pkgs.patchelf
        ];
        runtimeEnv = {
          DOTNET_AOT_CROSS_LD = pkgs.stdenv.cc.bintools.dynamicLinker;
          DOTNET_AOT_CROSS_RPATH = lib.makeLibraryPath [ pkgs.stdenv.cc.cc.lib pkgs.zlib pkgs.icu pkgs.openssl ];
        };
        text = builtins.readFile ./dotnet-aot-cross.sh;
        meta = {
          description = "C# Native AOT Windows exes built on Linux with .NET ${version}";
          license = lib.licenses.mit;
          platforms = systems;
        };
      };
      perSdk = pkgs: name: lib.listToAttrs (map (v: lib.nameValuePair "${name}${v}" (mkTool pkgs v)) sdkVersions);
    in
    {
      # dotnet-aot-cross-8 ... -11, and dotnet-aot-cross for the default SDK.
      packages = forAllSystems (system: pkgs:
        perSdk pkgs "dotnet-aot-cross-" // {
          dotnet-aot-cross = mkTool pkgs defaultSdk;
          default = self.packages.${system}.dotnet-aot-cross;
        });

      # For your own NixOS configuration or flake: pkgs.dotnet-aot-cross (default SDK) and
      # pkgs.dotnet-aot-cross_8 ... _11, built from your nixpkgs.
      overlays.default = final: prev:
        perSdk final "dotnet-aot-cross_" // { dotnet-aot-cross = mkTool final defaultSdk; };

      apps = forAllSystems (system: pkgs:
        lib.mapAttrs (name: tool: { type = "app"; program = "${tool}/bin/dotnet-aot-cross"; })
          (removeAttrs self.packages.${system} [ "default" ]) // {
          default = self.apps.${system}.dotnet-aot-cross;
        });

      # `nix develop` (default SDK) or `nix develop .#dotnet-8`: the SDK, for building and testing
      # as usual, with dotnet-aot-cross for the Windows build.
      devShells = forAllSystems (system: pkgs:
        lib.listToAttrs (map (v: lib.nameValuePair "dotnet-${v}" (pkgs.mkShell {
          packages = [ pkgs."dotnet-sdk_${v}" self.packages.${system}."dotnet-aot-cross-${v}" ];
          DOTNET_CLI_TELEMETRY_OPTOUT = "1";
          DOTNET_NOLOGO = "1";
        })) sdkVersions) // {
          default = self.devShells.${system}."dotnet-${defaultSdk}";
        });

      # A ready-made app for your own flake, so `nix run .#windows` builds your project:
      #
      #   apps.x86_64-linux.windows = dotnet-aot-cross.lib.mkApp {
      #     inherit pkgs;
      #     project = "src/MyGame/MyGame.csproj";   # relative to where you run it
      #     dotnet = "10";
      #     acceptMicrosoftLicense = true;
      #   };
      lib.mkApp =
        { pkgs, project, dotnet ? defaultSdk, arch ? "x64", output ? null, publishArgs ? [ ]
        , acceptMicrosoftLicense ? false }:
        assert lib.assertMsg acceptMicrosoftLicense
          "dotnet-aot-cross: set acceptMicrosoftLicense = true to accept Microsoft's license for the CRT and Windows SDK (https://go.microsoft.com/fwlink/?LinkId=2086102)";
        assert lib.assertMsg (lib.elem dotnet sdkVersions)
          "dotnet-aot-cross: dotnet must be one of ${lib.concatStringsSep ", " sdkVersions}, not ${dotnet}";
        let
          tool = self.packages.${pkgs.stdenv.hostPlatform.system}."dotnet-aot-cross-${dotnet}";
          args = [ project "--arch" arch ] ++ lib.optionals (output != null) [ "--output" output ];
          app = pkgs.writeShellApplication {
            name = "dotnet-aot-cross-app";
            text = ''
              export DOTNET_AOT_CROSS_ACCEPT_LICENSE=1
              exec ${tool}/bin/dotnet-aot-cross ${lib.escapeShellArgs args} -- ${lib.escapeShellArgs publishArgs} "$@"
            '';
          };
        in
        { type = "app"; program = "${app}/bin/dotnet-aot-cross-app"; };
    };
}
