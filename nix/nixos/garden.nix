{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.sower.garden;
  activatorCfg = config.services.sower.activator;
  json = pkgs.formats.json { };
  jsonType = json.type;
  subscriptions = import ../garden-subscriptions.nix { inherit lib pkgs; };
  profiles = subscriptions.profiles cfg.settings.subscriptions;
  profilesDirectory = "/nix/var/nix/profiles/sower";
  profileDirectories = lib.unique (
    [ profilesDirectory ]
    ++ lib.concatMap (sub: [
      "${profilesDirectory}/${sub.seed_type}"
      "${profilesDirectory}/${sub.seed_type}/${sub.name}"
    ]) profiles
  );
  restartUnits = lib.unique (lib.concatMap (sub: sub.restart_units or [ ]) profiles);

  # The garden BEAM binds this admin socket itself (no .socket unit); the dir is
  # provided by RuntimeDirectory below.
  adminSocketPath = "/run/sower-garden/admin.sock";

  # Build garden settings, optionally including activator socket path
  gardenSettings =
    cfg.settings
    // {
      admin_socket = adminSocketPath;
      profiles_directory = profilesDirectory;
      systemd_scope = "system";
    }
    // (lib.optionalAttrs activatorCfg.enable { activator_socket = activatorCfg.socketPath; });

  jsonConfig = json.generate "sower-client.json" gardenSettings;
  networkCleanup = "+${lib.getExe activatorCfg.package} activator --network-policy ${activatorCfg.network.policyFile} --network-cleanup --network-instance sower-garden.service";

  adminScript = pkgs.writeShellApplication {
    name = "sower-garden";

    text =
      (lib.concatStringsSep "\n" (
        lib.mapAttrsToList (name: val: ''
          ${name}="${val}"
          export ${name}
        '') config.systemd.services.sower-garden.environment
      ))
      + ''
        RELEASE_COOKIE=$(cat /var/lib/sower-garden/release-cookie)
        export RELEASE_COOKIE
        exec ${lib.getExe cfg.package} "$@"
      '';
  };

  secretsScript = pkgs.writeShellApplication {
    name = "sower-garden-init-secrets";
    runtimeInputs = [ pkgs.openssl ];
    text = ''
      if [ ! -e release-cookie ]; then
        echo "Generating release cookie"
        openssl rand -hex 48 > release-cookie
      fi
    '';
  };

  startScript = pkgs.writeShellApplication {
    name = "sower-garden-start";
    text = ''
      RELEASE_COOKIE=$(cat release-cookie)
      export RELEASE_COOKIE

      exec ${lib.getExe cfg.package} start
    '';
  };
in
{
  options = {
    services.sower.garden = {
      enable = lib.mkEnableOption "Sower garden";

      package = lib.mkOption { type = lib.types.package; };

      accessTokenFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        description = "path to access token";
        default = null;
      };

      credentials = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "systemd credentials";
        default = [ ];
      };

      settings = lib.mkOption {
        type = lib.types.submodule {
          freeformType = jsonType;

          options.endpoint = lib.mkOption {
            type = lib.types.strMatching ".*[^[:space:]].*";
            description = "Sower server endpoint";
          };

          options.subscriptions = subscriptions.option;
        };
        description = "Sower client (garden and cli) configuration file";
        default = { };
      };

      distribution = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Enable Erlang distribution for the garden.

          When disabled (default), the garden runs without distribution.
          Lifecycle is driven by systemd signals (SIGTERM for stop, SIGHUP
          for reload); release CLI subcommands that need distribution
          (rpc, remote, pid, stop) will not work, and the `sower-garden`
          admin wrapper is not installed.

          Enable to allow ad-hoc RPC into the running BEAM. Multiple
          gardens on one host require distinct RELEASE_NODE values to
          avoid collisions on epmd.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = activatorCfg.enable || !config.security.sudo-rs.enable;
        message = "sudo-rs is not supported";
      }
    ];

    environment.etc."sower/client.json".source = jsonConfig;

    environment.systemPackages = lib.optionals cfg.distribution [
      adminScript
    ];

    services.sower.activator = {
      enable = lib.mkDefault true;
      allowedGroups = [ "sower-garden" ];
    };

    systemd.tmpfiles.rules = map (dir: "d ${dir} 0755 sower-garden sower-garden -") profileDirectories;

    systemd.services.sower-garden = {
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
      ]
      ++ lib.optionals config.services.sower.server.enable [ "sower.service" ]
      ++ lib.optionals activatorCfg.enable [ "sower-activator.socket" ];
      requires = [
        "network-online.target"
      ];
      wants =
        lib.optionals activatorCfg.enable [ "sower-activator.socket" ]
        ++ lib.optionals config.services.sower.server.enable [ "sower.service" ];

      path = [
        config.nix.package
        config.systemd.package
      ]
      ++ lib.optionals (!activatorCfg.enable) [
        "/run/wrappers"
      ]
      ++ lib.optionals activatorCfg.enable [
        activatorCfg.package
      ]
      ++ lib.optionals activatorCfg.network.enable [
        pkgs.iproute2
        pkgs.nftables
        pkgs.conntrack-tools
        pkgs.coreutils
      ];

      environment = {
        # load code on demand, reduces memory requirement
        RELEASE_MODE = "interactive";

        SOWER_CONFIG_FILE = "/etc/sower/client.json";
        VM_MANAGER_BOOT_ID_FILE = "%d/vm-manager-boot-id";
      }
      // lib.optionalAttrs (!cfg.distribution) {
        RELEASE_DISTRIBUTION = "none";
        # the release start script reads RELEASE_COOKIE unconditionally;
        # with distribution off the value is unused but must be set so
        # the script doesn't try to read a non-existent releases/COOKIE.
        RELEASE_COOKIE = "disabled";
      }
      // lib.optionalAttrs (cfg.accessTokenFile != null) {
        SOWER_ACCESS_TOKEN_FILE = cfg.accessTokenFile;
      };

      # reload is an async notification to the garden
      reloadIfChanged = true;
      # avoid restarting mid-switch
      restartIfChanged = false;
      restartTriggers = [
        config.environment.etc."sower/client.json".source
      ];

      serviceConfig = {
        Type = "notify";
        WatchdogSec = "10s";
        KillMode = "control-group";

        # automatic recovery is preferred
        Restart = lib.mkDefault "always";
        RestartSec = "5";
        # back off to reduce load from beam startups
        RestartMaxDelaySec = "120s";
        RestartSteps = "7";

        LoadCredential = cfg.credentials ++ [ "vm-manager-boot-id:/proc/sys/kernel/random/boot_id" ];

        # DynamicUser = true;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        PrivateDevices = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        RemoveIPC = true;
        CapabilityBoundingSet = "";
        SystemCallArchitectures = "native";
        # omit @privileged and @resources — BEAM VM may need them
        SystemCallFilter = [
          "~@mount"
          "~@reboot"
          "~@swap"
          "~@obsolete"
          "~@clock"
          "~@cpu-emulation"
          "~@debug"
          "~@module"
          "~@raw-io"
        ];
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ]
        ++ lib.optionals activatorCfg.network.enable [ "AF_NETLINK" ];
        SupplementaryGroups =
          lib.optionals activatorCfg.enable [ activatorCfg.socketGroup ]
          ++ lib.optionals activatorCfg.network.enable [ "kvm" ];
        User = "sower-garden";
        Group = "sower-garden";
        BindPaths =
          lib.optionals activatorCfg.enable [ activatorCfg.socketPath ]
          ++ lib.optionals activatorCfg.network.enable [
            "/dev/kvm"
            "/dev/net/tun"
          ];
        DeviceAllow = lib.optionals activatorCfg.network.enable [
          "/dev/kvm rw"
          "/dev/net/tun rw"
        ];
        ReadWritePaths = [
          profilesDirectory
        ]
        ++ lib.optionals activatorCfg.network.enable [
          activatorCfg.network.stateDirectory
          "/run/sower-network-ownership"
        ];
        UMask = "0077";

        StateDirectory = "sower-garden";
        StateDirectoryMode = "0700";
        WorkingDirectory = "%S/sower-garden";

        # Dir for the BEAM-bound admin socket (/run/sower-garden/admin.sock).
        # Group-traversable so sower-garden members can reach the socket.
        RuntimeDirectory = "sower-garden";
        RuntimeDirectoryMode = "0750";

        ExecStartPre =
          lib.optionals cfg.distribution [
            (lib.getExe secretsScript)
          ]
          ++ lib.optionals activatorCfg.network.enable [ networkCleanup ];
        ExecStopPost = lib.optionals activatorCfg.network.enable [ networkCleanup ];
        ExecStart = if cfg.distribution then lib.getExe startScript else "${lib.getExe cfg.package} start";
        # SIGHUP triggers Garden.SignalHandler; the garden restarts itself at
        # end of the deployment in progress.
        ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";

        MemoryAccounting = true;
        MemoryMax = lib.mkDefault (if activatorCfg.network.enable then "infinity" else "300M");
      };
    };

    security.sudo.extraRules = lib.mkIf (!activatorCfg.enable) [
      {
        users = [ "sower-garden" ];
        commands = [
          {
            command = lib.getExe activatorCfg.package;
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];

    # TODO this should really be guarded with an assertion
    # to avoid setting this on users unaware
    # and it seems to need a boot switch to apply cleanly
    services.dbus.implementation = "broker";

    security.polkit = {
      enable = true;
      extraConfig = # javascript
        ''
          polkit.addRule(function(action, subject) {
            // old dbus may not support system_unit, debugging is available if needed
            // if (action.id == "org.freedesktop.systemd1.manage-units") {
            //   polkit.log("sower polkit: unit=" + action.lookup("unit") +
            //     " verb=" + action.lookup("verb") +
            //     " user=" + subject.user +
            //     " system_unit=" + subject.system_unit +
            //     " pid=" + subject.pid);
            // }

            if (action.id == "org.freedesktop.systemd1.manage-units" &&
                action.lookup("unit") == "sower-garden.service" &&
                action.lookup("verb") == "restart" &&
                subject.system_unit == "sower-garden.service") {
              return polkit.Result.YES;
            }
            if (action.id == "org.freedesktop.systemd1.manage-units" &&
                action.lookup("verb") == "reload-or-try-restart" &&
                ${builtins.toJSON restartUnits}.indexOf(action.lookup("unit")) != -1 &&
                subject.user == "sower-garden" &&
                subject.system_unit == "sower-garden.service") {
              return polkit.Result.YES;
            }
          });
        '';
    };

    users.groups.sower-garden = { };
    users.users.sower-garden = {
      isSystemUser = true;
      group = "sower-garden";
    };
  };
}
