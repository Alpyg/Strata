{
  description = "Strata — local AI, tuned to one model. Terminal CLI, App Host and a NixOS service.";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = {
    self,
    nixpkgs,
  }: let
    systems = ["x86_64-linux" "aarch64-linux"];
    forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);

    perSystem = {system}: let
      pkgs = nixpkgs.legacyPackages.${system};
      lib = nixpkgs.lib;
      version = "0.2.28";

      pythonEnv = pkgs.python3.withPackages (ps: [
        ps.numpy
        ps.jinja2
        ps.regex
        ps.pyyaml
        ps.tqdm
        ps.requests
        ps.pillow
        ps.psutil
        ps.zstandard
        ps.truststore
        ps.rich
        ps.textual
      ]);

      strataCli = pkgs.stdenvNoCC.mkDerivation {
        pname = "strata-terminal-cli";
        inherit version;
        src = ./terminal;

        nativeBuildInputs = [pythonEnv pkgs.makeWrapper];

        installPhase = ''
          runHook preInstall

          dir="$out/lib/strata/terminal"
          mkdir -p "$dir" "$out/bin"
          cp -r strata.py setup.py strata_cli strata_control serve data tools "$dir/"
          chmod +x "$dir/setup.py" "$dir/strata.py"
          find "$dir" -name __pycache__ -type d -exec rm -rf {} +

          makeWrapper ${pythonEnv}/bin/python3 "$out/bin/strata" \
            --add-flags "$dir/strata.py" \
            --prefix PYTHONPATH : "$dir" \
            --set STRATA_PYTHON ${pythonEnv}/bin/python3 \
            --run 'export PYTHONNOUSERSITE=1; unset PYTHONHOME PYTHONPATH'

          install -Dm755 ${./nix/link-hf-cache.py} "$dir/cache-link.py"
          makeWrapper ${pythonEnv}/bin/python3 "$out/bin/strata-cache-link" \
            --add-flags "$dir/cache-link.py" \
            --prefix PYTHONPATH : "$dir" \
            --set STRATA_PYTHON ${pythonEnv}/bin/python3

          runHook postInstall
        '';

        passthru.python = pythonEnv;

        meta = with lib; {
          description = "Strata Terminal, without the FHS wrapper — the strata command (setup, launch, serve, monitor)";
          homepage = "https://github.com/Niko1221/Strata";
          license = licenses.mit;
          mainProgram = "strata";
          platforms = systems;
        };
      };

      strataFhsEnv = pkgs.buildFHSEnv {
        pname = "strata-fhs";
        inherit version;
        executableName = "strata-fhs";
        targetPkgs = ps: [pythonEnv ps.zlib ps.stdenv.cc.cc.lib];
        runScript = ''
          # libcuda is not a Nix package; it comes through the bind
          export LD_LIBRARY_PATH="/run/opengl-driver/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
          # Unwrapped commands first on PATH: a process started inside the root
          # never re-enters the sandbox
          export PATH="${strataInner}/bin:$PATH"
          exec "''${STRATA_FHS_ENTRY:-strata}" "$@"
        '';
      };

      strataInner = pkgs.runCommand "strata-inner-${version}" {} ''
        mkdir -p $out/bin
        ln -s ${strataCli}/bin/strata $out/bin/strata
        ln -s ${strataCli}/bin/strata-cache-link $out/bin/strata-cache-link
        ln -s ${strataHostCli}/bin/strata-host $out/bin/strata-host
      '';

      fhsEntry = name:
        pkgs.writeShellScriptBin name ''
          loader="$(${lib.getExe' pkgs.coreutils "readlink"} -f /lib64/ld-linux-x86-64.so.2 2>/dev/null || true)"
          case "$loader" in
            "" | *stub-ld*)
              export STRATA_FHS_ENTRY=${name}
              exec ${strataFhsEnv}/bin/strata-fhs "$@" ;;
          esac
          exec ${strataInner}/bin/${name} "$@"
        '';

      strataHostCli = pkgs.buildNpmPackage {
        pname = "strata-host-cli";
        inherit version;
        src = ./app/host;

        npmDepsHash = "sha256-2CtpLKkbu6o/K7KkYdlf5C2RY1LiWIwFQP3Qdh0/ZVQ=";
        npmBuildScript = "build";

        postInstall = ''
          dir="$out/lib/node_modules/strata"
          mkdir -p "$out/bin"
          makeWrapper ${lib.getExe pkgs.nodejs} "$out/bin/strata-host" \
            --add-flags "$dir/server/index.mjs" \
            --add-flags "--dist" \
            --add-flags "$dir/dist" \
            --prefix PATH : "${lib.makeBinPath [strataCli pythonEnv]}"
        '';

        meta = with lib; {
          description = "Strata App Host, without the FHS wrapper — Node server: hardware detection, model library, inference API, web UI";
          homepage = "https://github.com/Niko1221/Strata";
          license = licenses.mit;
          mainProgram = "strata-host";
          platforms = systems;
        };
      };

      strataTerminal = pkgs.symlinkJoin {
        name = "strata-terminal-${version}";
        paths = [(fhsEntry "strata") (fhsEntry "strata-cache-link")];
        meta =
          strataCli.meta
          // {
            description = "Strata Terminal — the strata command (setup, launch, serve, monitor), in the FHS root";
          };
      };

      strataHost = fhsEntry "strata-host";

      strata = pkgs.symlinkJoin {
        name = "strata-${version}";
        paths = [strataTerminal strataHost];
        meta =
          strataCli.meta
          // {
            description = "Strata bundle — terminal CLI and App Host, in the FHS root";
          };
      };
    in {
      inherit strata strataTerminal strataHost strataCli strataHostCli pythonEnv;

      packages = {
        default = strata;
        inherit strata strataTerminal strataHost strataCli strataHostCli;
      };

      devShells.default = pkgs.mkShell {
        packages = [
          pythonEnv
          pkgs.nodejs_24
          pkgs.cargo
          pkgs.rustc
          pkgs.cmake
          pkgs.ninja
          pkgs.pkg-config
        ];
        env = {
          STRATA_PYTHON = "${pythonEnv}/bin/python3";
        };
      };
    };
  in {
    packages = forAllSystems (system: (perSystem {inherit system;}).packages);
    devShells = forAllSystems (system: (perSystem {inherit system;}).devShells);

    homeModules.default = import ./nix/module.nix self;

    overlays.default = final: prev: {
      strata = self.packages.${final.system}.strata;
      strataTerminal = self.packages.${final.system}.strataTerminal;
      strataHost = self.packages.${final.system}.strataHost;
      strataCli = self.packages.${final.system}.strataCli;
      strataHostCli = self.packages.${final.system}.strataHostCli;
    };

    checks = forAllSystems (system: {
      strata = (perSystem {inherit system;}).packages.strata;
      strataTerminal = (perSystem {inherit system;}).packages.strataTerminal;
      strataHost = (perSystem {inherit system;}).packages.strataHost;
      strataCli = (perSystem {inherit system;}).packages.strataCli;
      strataHostCli = (perSystem {inherit system;}).packages.strataHostCli;
    });
  };
}
