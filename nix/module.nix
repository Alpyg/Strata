flake: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.programs.strata;

  system = pkgs.stdenv.hostPlatform.system;
  flakePackages = flake.packages or {};

  missing = name: throw "programs.strata.${name}: set it explicitly (e.g. from the flake's packages) when importing this module outside a flake";

  defaultPackage =
    if lib.hasAttr system flakePackages
    then flakePackages.${system}.strata
    else missing "package";

  defaultHostPackage =
    if lib.hasAttr system flakePackages
    then
      if cfg.engineSupport
      then flakePackages.${system}.strataHost
      else flakePackages.${system}.strataHostCli
    else missing "hostPackage";
in {
  options.programs.strata = {
    enable = lib.mkEnableOption "the Strata App Host (local inference API and web UI)";

    package = lib.mkOption {
      type = lib.types.package;
      default = defaultPackage;
      defaultText = lib.literalExpression "the Strata bundle from this flake";
      description = ''
        The bundle for `home.packages`: terminal CLI and App Host,
        each entered through the flake's FHS root. The service uses
        `programs.strata.hostPackage`.
      '';
    };

    hostPackage = lib.mkOption {
      type = lib.types.package;
      default = defaultHostPackage;
      defaultText = lib.literalExpression "this flake's strataHostCli";
      description = ''
        The App Host the service runs. By default this is the flake's
        `strataHost` with `engineSupport` on: the host enters the flake's FHS
        root, where the downloaded engine finds the libraries it expects.
        With `engineSupport` off, or when set explicitly, the bare
        `strataHostCli` runs instead.
      '';
    };

    engineSupport = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Make the engine Strata downloads at the first launch run on NixOS.

        The engine is a prebuilt binary for a generic Linux: it asks for
        /lib64/ld-linux-x86-64.so.2 and libstdc++, which NixOS does not have.
        The flake's commands handle this in an FHS root themselves, so with
        this on the service runs the host through that same FHS root (which
        also puts the NVIDIA driver's library folder on the library path).
        Turn it off on a machine that already handles prebuilt binaries
        itself.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8791;
      description = "Port the App Host listens on (STRATA_PORT).";
    };

    bind = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = ''
        Address the host binds to (STRATA_BIND). Keep it on loopback unless
        you know why you need more. Note that opening a non-loopback port in
        the firewall is a NixOS-level setting, not something this module can
        do.
      '';
    };

    stateDir = lib.mkOption {
      type = lib.types.path;
      default = "${config.home.homeDirectory}/.cache/strata";
      defaultText = lib.literalExpression "config.home.homeDirectory + \"/.cache/strata\"";
      description = ''
        State directory (STRATA_HOME): model library, profiles, serving log.
        Created by the service before it starts.
      '';
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      example = lib.literalExpression ''{ STRATA_API_KEY = "..."; }'';
      description = "Extra environment variables for the host process.";
    };

    startService = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Start the App Host as a systemd user service.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [cfg.package];

    systemd.user.services.strata-host = lib.mkIf cfg.startService {
      Unit = {
        Description = "Strata App Host (local inference API + web UI)";
        After = ["network.target"];
      };

      Service = {
        Type = "simple";
        ExecStartPre = "${lib.getExe' pkgs.coreutils "mkdir"} -p ${toString cfg.stateDir}";
        ExecStart = "${cfg.hostPackage}/bin/strata-host";
        Restart = "on-failure";
        RestartSec = 5;
        WorkingDirectory = cfg.stateDir;

        Environment =
          [
            "STRATA_PORT=${toString cfg.port}"
            "STRATA_BIND=${cfg.bind}"
            "STRATA_HOME=${toString cfg.stateDir}"
            "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
          ]
          ++ lib.mapAttrsToList (name: value: "${name}=${value}") cfg.environment;
      };

      Install.WantedBy = ["default.target"];
    };
  };

  meta.maintainers = [];
}