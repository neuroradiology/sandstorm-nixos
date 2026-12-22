# NixOS module for Sandstorm.
#
# Sandstorm is *not* a normal application: the bundle it ships is a chroot image
# containing its own glibc, node, MongoDB and sandbox tooling, and the launcher
# (`sandstorm`) insists on living next to its own data. Concretely, from the
# directory that contains the `sandstorm` executable it:
#
#   * reads the config file          at  ../sandstorm.conf
#   * keeps all state                at  ../var      (mongo, grains, apps, keys)
#   * uses a scratch directory       at  ../tmp
#   * requires "..", ".", "./sandstorm" and "../sandstorm.conf" to be root-owned
#   * chroots into "." and bind-mounts ../var, ../tmp, /proc, /etc and /run
#
# (`/proc/self/exe` is used to find that directory, so symlinks are resolved:
# the bundle cannot simply be run out of the read-only Nix store.)
#
# Therefore the module copies the store bundle to
# `<installDir>/sandstorm-<build>` once per version and points a `latest`
# symlink at it, which is exactly the layout upstream's install.sh produces.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.sandstorm;
  inherit (lib)
    mkIf mkOption mkEnableOption literalExpression
    types optional concatStringsSep mapAttrsToList boolToString;

  # Sandstorm needs to know the URL users will visit, and derives the hostname
  # apps are served from (WILDCARD_HOST) from it.
  #
  # The port matters: the shell builds each grain's iframe URL *and* the
  # `frame-src` CSP directive from WILDCARD_HOST verbatim, so on a non-default
  # port a wildcard without the port sends the browser to :80 and CSP blocks the
  # app (permanent spinner, no request in devtools). Upstream's install.sh
  # captures the port from BASE_URL for the same reason.
  baseUrlMatch = builtins.match "(https?)://([^/:]+)(:[0-9]+)?/?" cfg.baseUrl;
  baseUrlScheme = if baseUrlMatch == null then "http" else builtins.elemAt baseUrlMatch 0;
  baseUrlHost = if baseUrlMatch == null then "localhost" else builtins.elemAt baseUrlMatch 1;
  baseUrlPort = if baseUrlMatch == null then null else builtins.elemAt baseUrlMatch 2;
  defaultPort = if baseUrlScheme == "https" then ":443" else ":80";

  wildcardHost =
    if cfg.wildcardHost != null then cfg.wildcardHost
    else "*.${baseUrlHost}${if baseUrlPort == null || baseUrlPort == defaultPort then "" else baseUrlPort}";

  renderValue = v:
    if builtins.isBool v then boolToString v else toString v;

  # The keys upstream's install.sh writes (save_config in
  # https://install.sandstorm.org/), plus the optional ones it appends.
  settings = {
    SERVER_USER = cfg.serverUser;
    PORT = toString cfg.port;
    MONGO_PORT = toString cfg.mongoPort;
    BIND_IP = cfg.bindIp;
    BASE_URL = cfg.baseUrl;
    WILDCARD_HOST = wildcardHost;
    SMTP_LISTEN_PORT = toString cfg.smtpListenPort;

    # Updates are managed by Nix. Upstream documents "none" as the way to turn
    # its self-updater off.
    UPDATE_CHANNEL = "none";

    ALLOW_DEV_ACCOUNTS = boolToString cfg.allowDevAccounts;
    ALLOW_DEMO_ACCOUNTS = boolToString cfg.allowDemoAccounts;
  }
  // lib.optionalAttrs (cfg.httpsPort != null) {
    HTTPS_PORT = toString cfg.httpsPort;
  }
  // lib.optionalAttrs cfg.sandcats.enable {
    SANDCATS_BASE_DOMAIN = cfg.sandcats.baseDomain;
  }
  // cfg.extraConfig;

  configFile = pkgs.writeText "sandstorm.conf" (
    concatStringsSep "\n" (mapAttrsToList (k: v: "${k}=${renderValue v}") settings) + "\n"
  );

  versionDirName = "sandstorm-${toString (cfg.package.sandstormBuild or cfg.package.version)}";

  # Idempotent "install/upgrade" step, run before every start: copy the bundle
  # for this version if it is not there yet, refresh the config, repoint the
  # symlinks and drop bundles from previous versions.
  installScript = pkgs.writeShellScript "sandstorm-install-bundle" ''
    set -eu

    installDir=${lib.escapeShellArg cfg.installDir}
    bundle=${lib.escapeShellArg "${cfg.package}"}
    configFile=${lib.escapeShellArg "${configFile}"}
    versionDirName=${lib.escapeShellArg versionDirName}
    serverUser=${lib.escapeShellArg cfg.serverUser}
    versionDir="$installDir/$versionDirName"

    # Refuse to manage anything that looks like a mistake.
    case "$installDir" in
      /|/nix|/nix/store|"")
        echo "sandstorm: refusing to manage installDir '$installDir'" >&2
        exit 1
        ;;
    esac

    mkdir -p "$installDir"

    if ! [ -x "$versionDir/sandstorm" ]; then
      echo "sandstorm: installing bundle $versionDirName into $versionDir"
      staging="$installDir/.sandstorm-staging.$$"
      rm -rf "$staging"
      mkdir -p "$staging"
      cp -a "$bundle/." "$staging/"
      rm -rf "$versionDir"
      mv "$staging" "$versionDir"
    fi

    ln -sfn "$versionDirName" "$installDir/latest"
    ln -sfn "latest/sandstorm" "$installDir/sandstorm"

    install -m 0644 "$configFile" "$installDir/sandstorm.conf"

    # Upstream marks fresh installs as "MongoDB 7" so the bundle initialises the
    # new database directly instead of running the 2.6 -> 7 migration
    # (make_runtime_directories in install.sandstorm.org). Only do that when the
    # data directory really is empty: writing it over data left behind by a
    # legacy (MongoDB 2.6) install would skip that migration.
    mongoDir="$installDir/var/mongo"
    if [ -x "$versionDir/bin/mongod7" ] \
       && [ -d "$mongoDir" ] \
       && [ ! -e "$mongoDir/version" ] \
       && [ -z "$(ls -A "$mongoDir")" ]; then
      echo 7 > "$mongoDir/version"
      chown "$serverUser" "$mongoDir/version"
    fi

    for old in "$installDir"/sandstorm-*; do
      if [ -d "$old" ] && [ "$old" != "$versionDir" ]; then
        echo "sandstorm: removing bundle from a previous version: $old"
        rm -rf "$old"
      fi
    done
  '';

  # systemd validates ExecStart before ExecStartPre runs, so the entry point has
  # to be something that already exists: a wrapper that execs the launcher
  # through <installDir>/latest. The launcher then still sees its real path
  # inside <installDir>/sandstorm-<build>, which is what it requires.
  ctl = pkgs.writeShellScript "sandstorm-ctl" ''
    exec ${lib.escapeShellArg "${cfg.installDir}/latest/sandstorm"} "$@"
  '';

  cli = pkgs.writeShellScriptBin "sandstorm" ''
    exec ${lib.escapeShellArg "${cfg.installDir}/latest/sandstorm"} "$@"
  '';

  spk = pkgs.writeShellScriptBin "spk" ''
    exec ${lib.escapeShellArg "${cfg.installDir}/latest/sandstorm"} spk "$@"
  '';

  stateDirs = [
    "var/log" "var/pid" "var/mongo"
    "var/sandstorm" "var/sandstorm/apps" "var/sandstorm/grains" "var/sandstorm/downloads"
  ];
in
{
  options.services.sandstorm = {
    enable = mkEnableOption "the Sandstorm personal cloud server";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ./package.nix { };
      defaultText = "the bundle pinned in nix/package.nix";
      description = ''
        The Sandstorm bundle to run. Defaults to the release pinned in
        `nix/package.nix`; set it to any other Sandstorm bundle derivation to
        track a different build.
      '';
    };

    installDir = mkOption {
      type = types.str;
      default = "/opt/sandstorm";
      description = ''
        Directory holding the installed bundle, the generated `sandstorm.conf`
        and all data (in `{file}`installDir`/var`). This mirrors upstream's
        layout, so Sandstorm's own documentation and commands apply unchanged.

        Must be on a writable, persistent filesystem, and must not be inside the
        Nix store. Note that Sandstorm stores data in the `var` subdirectory
        *of this directory*, not in `/var`.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 6080;
      description = "Port for plain HTTP traffic (`PORT` in `sandstorm.conf`).";
    };

    httpsPort = mkOption {
      type = types.nullOr types.port;
      default = null;
      description = ''
        Port for HTTPS traffic (`HTTPS_PORT`). Sandstorm terminates TLS itself
        using its own certificate; leave this unset when TLS is handled by a
        reverse proxy.
      '';
    };

    mongoPort = mkOption {
      type = types.port;
      default = 6081;
      description = "Port the bundled MongoDB listens on (`MONGO_PORT`).";
    };

    bindIp = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = ''
        Address to listen on (`BIND_IP`). Set to `0.0.0.0` to serve the network
        directly, and set {option}`baseUrl` to the address users will visit.
      '';
    };

    baseUrl = mkOption {
      type = types.str;
      default = "http://localhost:${toString cfg.port}";
      defaultText = literalExpression ''"http://localhost:${toString config.services.sandstorm.port}"'';
      example = "https://sandstorm.example.com";
      description = ''
        The URL users visit (`BASE_URL`). Sandstorm uses it to build absolute
        links, so it must match reality; a wrong value here is the most common
        cause of a server that loads but cannot log in.
      '';
    };

    wildcardHost = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "*.example.com";
      description = ''
        Hostname apps are served from (`WILDCARD_HOST`). Defaults to
        `*.<host of baseUrl>`, plus its port when that is not the default for
        the scheme.

        Include the port whenever the server runs on one (e.g.
        `*.example.com:6080`): Sandstorm builds each grain's iframe URL and its
        `frame-src` CSP rule from this value verbatim, so a missing port makes
        browsers look on port 80 and the app never loads.
      '';
    };

    smtpListenPort = mkOption {
      type = types.port;
      default = 30025;
      description = ''
        Port to listen on for inbound email to apps (`SMTP_LISTEN_PORT`). 25
        requires privileges Sandstorm does not have here; forward from your MTA
        or reverse proxy instead.
      '';
    };

    serverUser = mkOption {
      type = types.str;
      default = "sandstorm";
      description = ''
        Unprivileged account that Sandstorm and its apps run as
        (`SERVER_USER`). It is created if missing. The service itself runs as
        root, because Sandstorm needs mount and chroot privileges to build its
        sandbox.
      '';
    };

    allowDevAccounts = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Allow logging in as the passwordless dev accounts "Alice" and "Bob"
        (`ALLOW_DEV_ACCOUNTS`). Enabled by default, matching upstream.
      '';
    };

    allowDemoAccounts = mkOption {
      type = types.bool;
      default = false;
      description = "Allow logging in as a temporary demo account (`ALLOW_DEMO_ACCOUNTS`).";
    };

    sandcats = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Offer Sandstorm's free dynamic-DNS service (sandcats.io) in the
          admin UI, so the server can get a `*.sandcats.io` name and an
          automatically renewed certificate. Registration is confirmed
          interactively in the web UI, so it cannot be fully declarative.
        '';
      };

      baseDomain = mkOption {
        type = types.str;
        default = "sandcats.io";
        description = "Base domain for sandcats (`SANDCATS_BASE_DOMAIN`).";
      };
    };

    extraConfig = mkOption {
      type = types.attrsOf (types.oneOf [ types.str types.int types.bool ]);
      default = { };
      example = {
        ALLOW_DEMO_ACCOUNTS = true;
        PRIVATE_KEY_PASSWORD = "secret";
      };
      description = ''
        Extra `sandstorm.conf` entries, written verbatim as `KEY=value`. They
        override the options above. Note that `sandstorm.conf` is mode 0644 (as
        upstream writes it, so that members of the server group can run `spk`),
        so do not put secrets in here.
      '';
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open {option}`port` and {option}`httpsPort` in the firewall.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.hasPrefix "/" cfg.installDir;
        message = "services.sandstorm.installDir must be an absolute path.";
      }
      {
        assertion = cfg.installDir != "/";
        message = "services.sandstorm.installDir must not be /.";
      }
      {
        assertion = !(lib.hasPrefix "/nix/store" cfg.installDir);
        message = "services.sandstorm.installDir must not be inside the Nix store; Sandstorm writes next to its bundle.";
      }
      {
        assertion = cfg.serverUser != "root";
        message = "services.sandstorm.serverUser must not be root; Sandstorm refuses to run its server as root.";
      }
    ];

    warnings =
      optional (cfg.bindIp != "127.0.0.1" && baseUrlHost == "localhost")
        "services.sandstorm: bindIp is ${cfg.bindIp} but baseUrl is ${cfg.baseUrl}. Set services.sandstorm.baseUrl to the URL users will visit, or they will be sent to localhost."
      ++ optional (cfg.httpsPort != null && cfg.httpsPort != 443)
        "services.sandstorm: HTTPS_PORT is ${toString cfg.httpsPort}; certificates Sandstorm obtains itself are only valid for the standard port."
      ++ optional
        (cfg.wildcardHost != null && baseUrlPort != null && baseUrlPort != defaultPort
          && !(lib.hasInfix ":" cfg.wildcardHost))
        "services.sandstorm: baseUrl uses port ${baseUrlPort} but wildcardHost '${cfg.wildcardHost}' has no port, so Sandstorm will send browsers to port 80. Use '${cfg.wildcardHost}${baseUrlPort}'.";

    users.users.${cfg.serverUser} = {
      isSystemUser = true;
      group = cfg.serverUser;
      description = "Sandstorm server";
      home = cfg.installDir;
    };
    users.groups.${cfg.serverUser} = { };

    systemd.tmpfiles.rules =
      [ "d ${cfg.installDir} 0755 root root -" ]
      ++ map (d: "d ${cfg.installDir}/${d} 0770 root ${cfg.serverUser} -") stateDirs
      ++ [ "d ${cfg.installDir}/tmp 1770 root ${cfg.serverUser} -" ];

    systemd.services.sandstorm = {
      description = "Sandstorm personal cloud server";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
        "local-fs.target"
        "remote-fs.target"
        "systemd-tmpfiles-setup.service"
      ];

      # The launcher shells out to id(1) to resolve SERVER_USER, and to openssl
      # for sandcats keys; updates (disabled here) would want curl/tar/xz.
      path = with pkgs; [ coreutils openssl curl gnutar xz ];

      restartTriggers = [ configFile cfg.package ];

      serviceConfig = {
        Type = "forking";
        ExecStartPre = "${installScript}";
        ExecStart = "${ctl} start";
        ExecStop = "${ctl} stop";
        ExecReload = "${ctl} restart";

        Restart = "always";
        RestartSec = 10;
        TimeoutStartSec = 600;
        TimeoutStopSec = 180;

        # The daemon moves into its own PID namespace, so kill the whole cgroup.
        KillMode = "control-group";
        LimitNOFILE = 65536;

        # Sandstorm builds its sandbox with mounts and a chroot, but it only
        # ever writes inside installDir.
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [ cfg.installDir ];
        PrivateTmp = true;
      };
    };

    # `sandstorm` and `spk` for interactive use (as root: `sudo sandstorm status`).
    environment.systemPackages = [ cli spk ];

    networking.firewall.allowedTCPPorts =
      mkIf cfg.openFirewall ([ cfg.port ] ++ optional (cfg.httpsPort != null) cfg.httpsPort);
  };
}
