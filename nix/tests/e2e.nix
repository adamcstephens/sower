# Debug like this:
# $ nix run .#checks.x86_64-linux.nixos-test.driverInteractive
# >>> start_all()
# >>> machine.shell_interact()
{
  flake,
  pkgs,
  testers,
}:
let
  system = pkgs.stdenv.hostPlatform.system;

  npins = import ./npins;

  gardenPkg = flake.packages.${system}.garden;
  activatorPkg = flake.packages.${system}.activator;
  delayedActivatorPkg = pkgs.writeShellApplication {
    name = "sower";
    text = ''
      ${pkgs.lib.getExe' pkgs.coreutils "sleep"} 2
      exec ${pkgs.lib.getExe activatorPkg} "$@"
    '';
  };
  serverPkg = flake.packages.${system}.server;

  # `sower` on PATH is the Rust CLI wrapped with the Elixir `sower-build` build
  # engine, so seed/garden commands run natively and `sower build` forwards.
  sowerPkg = flake.packages.${system}.sower;

  # Public test-only key: retain signature verification during garden downloads.
  cachePublicKey = "sower-e2e-cache:SqIMhQSUh14wpAZMTgOGBX5hd9233ZAF9TXSBYlRQdk=";
  cacheSecretKey = pkgs.writeText "sower-e2e-cache-secret" "sower-e2e-cache:H5DCkmI4YSh4uZ0vZS9dG0or5AYtvHgzmNsg5mzHmshKogyFBJSHXjCkBkxOA4YFfmF33bfdkAX1NdIFiVFB2Q==";

  profileRoot = "/nix/var/nix/profiles/sower";
in
testers.runNixOSTest {
  name = "sower";

  nodes = {
    server =
      {
        lib,
        pkgs,
        ...
      }:
      let
        profileSubscription = seed_type: seed_name: action: {
          inherit seed_type seed_name;
          retention.keep_generations = 1;
          rules = [
            {
              key = "system";
              value = system;
              op = "eq";
            }
          ];
          policy.manual = {
            actions = [ action ];
            triggers = [ "manual" ];
          };
        };
        restartUnits = [
          "sower-profile-fixture@running.service"
          "sower-profile-fixture@stopped.service"
        ];
        recordReload = pkgs.writeShellScript "record-profile-fixture-reload" ''
          marker=$(${pkgs.lib.getExe' pkgs.coreutils "cat"} ${profileRoot}/service/installed-service/profile/marker)
          test "$marker" != canonical-failed || exit 1
          printf %s "$marker" > "/run/sower-profile-fixture-$1/reloaded"
        '';
      in
      {
        imports = [
          ../nixos/module.nix
          "${npins.home-manager}/nixos"
        ];

        config = {
          # need switch-to-configuration
          system.switch.enable = true;
          # without trying to install grub
          boot.loader.grub.enable = false;

          environment.systemPackages = [
            sowerPkg
            pkgs.python3
          ];

          networking.firewall.allowedTCPPorts = [ 4000 ];

          nix.settings = {
            experimental-features = [
              "flakes"
              "nix-command"
            ];
            substituters = lib.mkForce [ "http://builder:8080" ];
            trusted-public-keys = [ cachePublicKey ];
            hashed-mirrors = null;
            connect-timeout = 1;
          };

          services.sower = {
            activator.package = delayedActivatorPkg;

            garden = {
              enable = true;
              package = gardenPkg;
              # kept on to exercise the distribution-on lifecycle subtest;
              # deploys now go over the admin socket (sow-204 drops distribution).
              distribution = true;

              settings = {
                access_token_file = "/run/sower/test_token";
                endpoint = "http://localhost:4000";
                name = "server";
                policy = {
                  direct = {
                    actions = [ "activate" ];
                    triggers = [ "direct" ];
                  };
                };
                subscriptions = {
                  server = {
                    seed_name = "server";
                    seed_type = "nixos";
                    retention.keep_generations = 1;
                  };
                  installed-package = profileSubscription "package" "fixture-package" "activate";
                  installed-devshell = profileSubscription "devshell" "fixture-devshell" "activate";
                  installed-service = profileSubscription "service" "fixture-service" "activate" // {
                    restart_units = restartUnits;
                  };
                  staged-service = profileSubscription "service" "fixture-staged" "stage" // {
                    restart_units = restartUnits;
                  };
                };
              };
            };
          };
          # if garden fails to start, fail immediately
          systemd.services.sower-garden.serviceConfig.Restart = "no";
          systemd.services."sower-profile-fixture@" = {
            serviceConfig = {
              ExecStart = "${pkgs.lib.getExe' pkgs.coreutils "sleep"} infinity";
              ExecReload = "${recordReload} %i";
              RuntimeDirectory = "sower-profile-fixture-%i";
            };
          };

          services.sower.server = {
            enable = true;
            package = serverPkg;
            initSecrets = true;
            e2eTest = true;

            settings = {
              listen_address = "0.0.0.0";
              public_url = "http://server:4000";

              database = {
                socket = "/run/postgresql/.s.PGSQL.5432";
                username = "sower";
                database = "sower";
                encryption_key_file = "${pkgs.writeText "database-encryption-key" "b2s="}"; # ok in b64
              };

              log_level = "debug";

              clients."${system}".path = builtins.toString sowerPkg;
            };
          };
          # if server fails to start, fail immediately
          systemd.services.sower.serviceConfig.Restart = "no";

          services.postgresql = {
            enable = true;

            initialScript = pkgs.writeText "sower-pg-init" ''
              CREATE USER sower;
              CREATE DATABASE sower OWNER sower;
            '';
          };

          # Home-manager test user
          users.users.testuser = {
            isNormalUser = true;
          };

          home-manager.users.testuser = {
            imports = [ ../home/module.nix ];

            home.stateVersion = "24.11";

            services.sower.garden = {
              enable = true;
              package = gardenPkg;
              activatorPackage = activatorPkg;
              accessTokenFile = "/run/sower/test_token";
              # kept on to exercise the distribution-on lifecycle subtest;
              # deploys now go over the admin socket (sow-204 drops distribution).
              distribution = true;

              settings = {
                endpoint = "http://localhost:4000";
                subscriptions = {
                  testuser = {
                    seed_name = "testuser";
                    seed_type = "home-manager";
                    retention.keep_generations = 1;
                    rules = [
                      {
                        key = "username";
                        value = "testuser";
                        op = "eq";
                      }
                    ];
                  };
                };
              };
            };
          };

          # Test overrides for home-manager garden
          home-manager.users.testuser.systemd.user.services.sower-garden.Service = {
            Restart = lib.mkForce "no";
          };

          # Second HM user exercises the signal-driven lifecycle with
          # distribution disabled (module default).
          users.users.nodist-user = {
            isNormalUser = true;
          };

          home-manager.users.nodist-user = {
            imports = [ ../home/module.nix ];

            home.stateVersion = "24.11";

            services.sower.garden = {
              enable = true;
              package = gardenPkg;
              activatorPackage = activatorPkg;
              accessTokenFile = "/run/sower/test_token";

              settings = {
                endpoint = "http://localhost:4000";
              };
            };
          };

          home-manager.users.nodist-user.systemd.user.services.sower-garden.Service = {
            Restart = lib.mkForce "no";
          };

          virtualisation.diskSize = 4096;
          # Do not expose the host store: the builder's deployment targets must
          # be genuinely absent here until a garden downloads them.
          virtualisation.useNixStoreImage = true;
          virtualisation.writableStore = true;
          virtualisation.writableStoreUseTmpfs = false;
          virtualisation.memorySize = 2048;
        };

      };

    builder =
      { nodes, pkgs, ... }:
      let
        fixturePkgs = import pkgs.path { inherit system; };
        # Rebuild real generations with a marker, preserving their activation
        # scripts. Only the builder receives these new paths initially.
        nixosTarget = nodes.server.system.build.toplevel.overrideAttrs (old: {
          name = "nixos-system-wrapper-e2e";
          buildCommand = old.buildCommand + ''
            echo canonical-nixos > "$out/sower-wrapper-e2e"
          '';
        });
        homeConfig = nodes.server.home-manager.users.testuser;
        homeTarget = homeConfig.home.activationPackage.overrideAttrs (old: {
          name = "home-manager-wrapper-e2e";
          buildCommand = old.buildCommand + ''
            echo canonical-home-manager > "$out/sower-wrapper-e2e"
          '';
        });
        jobs = pkgs.writeText "sower-wrapper-jobs.nix" ''
          {}:
          let
            pkgs = import ${pkgs.path} { system = "${system}"; };
            sowerLib = import ${../.}/sowerlib.nix {
              inputs = {};
              lib = pkgs.lib;
            };
          in
            (sowerLib.genNixosPackages {
              server = {
                inherit pkgs;
                config = {
                  system.build.toplevel = builtins.storePath "${nixosTarget}";
                  system.nixos.version = "${nodes.server.system.nixos.version}";
                };
              };
            }).${system}
            // (sowerLib.genHomeManagerPackages {
              testuser = {
                inherit pkgs;
                activationPackage = builtins.storePath "${homeTarget}";
                config.home = {
                  username = "${homeConfig.home.username}";
                  homeDirectory = "${homeConfig.home.homeDirectory}";
                  version.release = "${homeConfig.home.version.release}";
                };
              };
            }).${system}
        '';
      in
      {
        environment.systemPackages = [
          sowerPkg
          pkgs.python3
        ];
        environment.etc."sower/client.json".source =
          (pkgs.formats.json { }).generate "builder-client.json"
            {
              endpoint = "http://server:4000";
              access_token_file = "/run/sower/test_token";
            };
        environment.etc."sower/wrapper-jobs.nix".source = jobs;
        virtualisation = {
          useNixStoreImage = true;
          writableStore = true;
          writableStoreUseTmpfs = false;
          diskSize = 8192;
          memorySize = 2048;
          additionalPaths = [
            # Wrapper outputs are deliberately NOT included: sower must build
            # them inside this VM, with no network substituters.
            fixturePkgs.stdenv
            fixturePkgs.stdenvNoCC
            (fixturePkgs.callPackage ../packages/seed-manifest-validator.nix { })
            cacheSecretKey
          ];
        };
        nix.settings = {
          experimental-features = [
            "flakes"
            "nix-command"
          ];
          substituters = pkgs.lib.mkForce [ ];
        };
        networking.firewall.allowedTCPPorts = [ 8080 ];
        systemd.tmpfiles.rules = [
          "d /srv/sower-cache 0755 root root -"
          "d /run/sower 0755 root root -"
        ];
        systemd.services.sower-test-cache = {
          wantedBy = [ "multi-user.target" ];
          after = [ "systemd-tmpfiles-setup.service" ];
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8080 --directory /srv/sower-cache";
            Restart = "no";
          };
        };
      };

    # Second NixOS host runs only the system garden module with the
    # default distribution=false, so the no-distribution path is exercised
    # for the system service (different state dir, hardening, and unit
    # config than the home-manager case).
    client =
      { ... }:
      {
        imports = [
          ../nixos/module.nix
        ];

        config = {
          boot.loader.grub.enable = false;

          services.sower = {
            activator.package = activatorPkg;

            garden = {
              enable = true;
              package = gardenPkg;
              # endpoint/access_token are required by config validation;
              # this VM never actually reaches a server, the lifecycle test
              # only cares that the BEAM starts and answers signals.
              settings = {
                endpoint = "http://localhost:1";
                access_token = "dummy";
              };
            };
          };
          # if garden fails to start, fail immediately
          systemd.services.sower-garden.serviceConfig.Restart = "no";
        };
      };
  };

  testScript = # python
    ''
      import json
      import re
      import shlex
      start_all()
      server.wait_for_unit("postgresql.service")
      server.wait_for_unit("sower.service")
      server.wait_for_unit("sower-activator.socket")
      server.wait_for_unit("sower-garden.service")
      server.wait_for_open_port(4000)

      def assert_host_boot_identity(machine, pid):
          environment = dict(
              entry.split("=", 1)
              for entry in machine.succeed(f"cat /proc/{pid}/environ").split(chr(0))
              if "=" in entry
          )
          identity_path = environment["VM_MANAGER_BOOT_ID_FILE"]
          machine.succeed(
              f"cmp -- /proc/sys/kernel/random/boot_id /proc/{pid}/root{identity_path}"
          )

      with subtest("system garden receives actual host boot identity"):
          pid = server.succeed(
              "systemctl show --property=MainPID --value sower-garden.service"
          ).strip()
          assert_host_boot_identity(server, pid)

      with subtest("activator socket activation"):
          server.succeed("test -S /run/sower-activator/activator.sock")
          server.succeed("test \"$(stat -c '%a' /run/sower-activator/activator.sock)\" = 660")
          server.succeed("test \"$(stat -c '%G' /run/sower-activator/activator.sock)\" = sower-activator")

      with subtest("get client token"):
          token = server.succeed("cat /run/sower/test_token")
          server.succeed("mkdir -p /run/sower")
          server.succeed(f"echo -n {token} > /run/sower/test_token")

      with subtest("nixos garden registration"):
          server.wait_until_succeeds(
              "journalctl --no-pager -u sower-garden"
              " --grep='Joined channel topic'",
              timeout=15,
          )

      with subtest("basic cli submission and activation"):
          server_profile = server.succeed("readlink -f /run/booted-system").strip()
          server.succeed(f"RUST_LOG=debug sower seed --name server --type nixos submit --path {server_profile}")
          server.succeed("RUST_LOG=debug sower seed --name server --type nixos upgrade")

      with subtest("rust cli forwards build to the elixir cli"):
          server.succeed("echo '_: { }' > /root/empty.nix")
          server.succeed("sower build --eval-only --eval-type path /root/empty.nix")

      with subtest("nixos garden deployment"):
          # Resolve the admin socket from the garden's client.json
          # (admin_socket). The CLI bounds its own reply wait.
          server.wait_until_succeeds(
              "sower garden trigger --type nixos"
              " --config-file /etc/sower/client.json",
              timeout=30,
          )
          server.wait_until_succeeds(
              "journalctl --no-pager -u sower-garden"
              " --grep='Completed.activation'",
              timeout=15,
          )

      def api(method, path, body=None):
          auth = '-H "Authorization: Bearer $(cat /run/sower/test_token)"'
          data = " -H 'Content-Type: application/json' -d '" + body + "'" if body else ""
          url = "'http://localhost:4000/api/v1" + path + "'"
          return "curl -sf -X " + method + " " + auth + data + " " + url

      def api_field(method, path, field, body=None):
          extract = "python3 -c 'import json,sys; print(json.load(sys.stdin)[\"" + field + "\"])'"
          return server.succeed(api(method, path, body) + " | " + extract).strip()

      def set_profile(profile, target, user=None):
          run_as = f"runuser --user {user} -- " if user else ""
          server.succeed(f"{run_as}nix-env --profile {profile} --set {shlex.quote(target)}")

      def generations(profile):
          return dict(line.split(" ", 1) for line in server.succeed(
              f"for link in {profile}-*-link; do "
              'test -L "$link" || continue; '
              'printf "%s %s\\n" "$link" "$(readlink --canonicalize-existing "$link")"; done'
          ).splitlines())

      def assert_retained(profile, selected, *protected):
          actual = generations(profile)
          assert sorted(actual.values()) == sorted((selected, *protected)), actual
          assert server.succeed(f"readlink --canonicalize-existing {profile}").strip() == selected

      def wait_for_deployment(feedback, name, seed_type, expected="success"):
          started = re.search(
              rf"started {name} \({seed_type}\), deployment (dply_[A-Za-z0-9_-]+)",
              feedback,
          )
          assert started, feedback
          wait_for_deployment_result(started[1], expected)

      def wait_for_deployment_result(deployment_sid, expected="success"):
          deployment = f"/deployments/{deployment_sid}"
          server.wait_until_succeeds(
              api("GET", deployment)
              + " | python3 -c 'import json,sys; sys.exit(json.load(sys.stdin)[\"state\"] != \"completed\")'",
              timeout=120,
          )
          result = json.loads(server.succeed(api("GET", deployment)))
          assert result["result"] == expected, result
          return result

      def wait_for_polled_activation(seed_sid, journal_scope):
          pattern = rf'Completed activation.*seed_sid: "{re.escape(seed_sid)}"'
          event = server.wait_until_succeeds(
              f"journalctl --no-pager {journal_scope} --grep={shlex.quote(pattern)}",
              timeout=120,
          )
          deployments = set(re.findall(r'deployment_sid: "(dply_[A-Za-z0-9_-]+)"', event))
          assert len(deployments) == 1, event
          result = wait_for_deployment_result(deployments.pop())
          seed, = result["seeds"]
          assert seed["seed_sid"] == seed_sid, seed
          assert seed["state"] == "completed" and seed["result"] == "success", seed

      deploy = "sower deploy --config-file /etc/sower/client.json --to server"

      with subtest("direct deployment of a registered seed"):
          seed_sid = api_field("GET", "/seeds/latest?name=server&seed_type=nixos", "sid")
          server.succeed(f"RUST_LOG=debug {deploy} --seed {seed_sid} --force")

      with subtest("garden restart waits for the deployment that requested it"):
          pid_before = server.succeed(
              "systemctl show -p MainPID --value sower-garden.service"
          ).strip()
          before = server.succeed("date -u +%s").strip()
          sower = server.succeed("command -v sower").strip()
          server.succeed(
              f"systemd-run --unit=sower-deferred-reload-test"
              f" {sower} deploy --config-file /etc/sower/client.json"
              f" --to server --seed {seed_sid} --force"
          )
          server.wait_until_succeeds(
              f"journalctl --no-pager -u sower-garden.service"
              f" --since=@{before} --grep='Activating seed'",
              timeout=15,
          )
          server.systemctl("reload sower-garden.service")
          server.wait_until_succeeds(
              f"journalctl --no-pager -u sower-garden.service"
              f" --since=@{before} --grep='Received SIGHUP'",
              timeout=10,
          )
          assert (
              server.succeed(
                  "systemctl show -p MainPID --value sower-garden.service"
              ).strip()
              == pid_before
          ), "garden restarted before its active deployment completed"
          server.wait_until_succeeds(
              f"[ \"$(systemctl show -p MainPID --value sower-garden.service)\""
              f" != \"{pid_before}\" ]"
              " && [ \"$(systemctl is-active sower-garden.service)\" = active ]",
              timeout=30,
          )
          assert (
              server.succeed(
                  "systemctl show -p Result --value sower-deferred-reload-test.service"
              ).strip()
              == "success"
          )

      with subtest("direct deployment of a store path"):
          server.succeed(f"RUST_LOG=debug {deploy} --path {server_profile} --force")

      with subtest("deploy --no-wait prints a deployment sid"):
          sid = server.succeed(
              f"{deploy} --seed {seed_sid} --force --no-wait"
          ).strip()
          assert sid.startswith("dply_"), f"unexpected deployment sid {sid}"
          server.wait_until_succeeds(
              api("GET", f"/deployments/{sid}")
              + " | python3 -c 'import json,sys; d=json.load(sys.stdin);"
              + " assert d[\"state\"] == \"completed\" and d[\"result\"] == \"success\"'",
              timeout=120,
          )

      with subtest("deploy rejects an override with no reason"):
          server.fail(f"{deploy} --seed {seed_sid} --override --action activate")

      with subtest("break-glass override requires a reason"):
          body = (
              '{"garden": "server", "seed": "' + seed_sid + '",'
              ' "override": true, "action": "activate"}'
          )
          server.fail(api("POST", "/deployments", body))

      with subtest("activator handled nixos request"):
          server.succeed(
              "journalctl --no-pager -u 'sower-activator@*'"
              " --grep='Received request.*type=nixos'"
          )

      def start_user_garden(user):
          server.succeed(f"loginctl enable-linger {user}")
          uid = server.succeed(f"id -u {user}").strip()
          server.wait_for_unit(f"user@{uid}.service")
          # HM activation ran before the user manager was up, so reload and start manually
          server.systemctl("daemon-reload", user)
          server.systemctl("start sower-garden.service", user)
          server.wait_for_unit("sower-garden.service", user)
          pid = server.succeed(
              f"su --login {user} --command '"
              f"XDG_RUNTIME_DIR=/run/user/{uid} "
              f"DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/{uid}/bus "
              "systemctl --user show --property=MainPID --value sower-garden.service'"
          ).strip()
          assert_host_boot_identity(server, pid)

      with subtest("start home-manager garden"):
          server.wait_for_unit("home-manager-testuser.service")
          start_user_garden("testuser")

      with subtest("home-manager garden registration"):
          server.wait_until_succeeds(
              "su -l testuser -c '"
              "journalctl --user --no-pager -u sower-garden"
              " --grep=Joined.channel.topic'",
              timeout=15,
          )

      with subtest("direct deployment is denied by a garden with no policy"):
          body = '{"garden": "testuser@server", "seed": "' + seed_sid + '", "force": true}'
          server.fail(api("POST", "/deployments", body))

      with subtest("home-manager garden deployment"):
          hm_generation = server.succeed(
              "readlink -f /home/testuser/.local/state/home-manager/gcroots/current-home"
          ).strip()
          server.succeed(
              f"sower seed --name testuser --type home-manager submit"
              f" --path {hm_generation}"
              f" --tag username=testuser"
          )
          # testuser's garden binds its socket under its own XDG_RUNTIME_DIR;
          # root connects to it explicitly (authorized as uid 0).
          hm_uid = server.succeed("id -u testuser").strip()
          hm_socket = f"/run/user/{hm_uid}/sower-garden/admin.sock"
          hm_seed_sid = api_field(
              "GET", "/seeds/latest?name=testuser&seed_type=home-manager", "sid"
          )
          status = server.succeed(f"sower garden status --socket {hm_socket}")
          assert "SEED" in status and "TYPE" in status and "STATE" in status
          assert "SEED UPDATED" in status
          pending_row = next(line for line in status.splitlines() if hm_seed_sid in line)
          assert "testuser" in pending_row and "home-manager" in pending_row
          assert "pending" in pending_row
          assert "unknown" not in pending_row
          assert re.search(
              r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})",
              pending_row,
          )
          assert chr(27) + "]8;;" in pending_row
          feedback = server.succeed(f"sower garden trigger --socket {hm_socket}")
          assert "enqueued 1 seeds" in feedback
          assert "started testuser (home-manager)" in feedback
          assert "testuser" in feedback and "home-manager" in feedback
          assert hm_seed_sid in feedback
          server.wait_until_succeeds(
              "su -l testuser -c '"
              "journalctl --user --no-pager -u sower-garden"
              " --grep=Completed.activation'",
              timeout=15,
          )
          feedback = server.succeed(f"sower garden trigger --socket {hm_socket}")
          assert "no pending deployments" in feedback.lower()
          assert "enqueued" not in feedback.lower()
          status = server.succeed(f"sower garden status --socket {hm_socket}")
          assert "pending deployments: none" in status

      with subtest("direct NixOS path deployment leaves manual generations intact"):
          system_profile = "/nix/var/nix/profiles/system"
          set_profile(system_profile, server_profile)
          set_profile(system_profile, "${pkgs.coreutils}")
          set_profile(system_profile, server_profile)
          before = generations(system_profile)
          assert list(before.values()).count(server_profile) >= 2, before
          boot_link = max(
              (link for link, target in before.items() if target == server_profile),
              key=lambda link: int(link.rsplit("-", 2)[1]),
          )
          server.succeed(f"{deploy} --path {shlex.quote(server_profile)} --force")
          assert generations(system_profile) == before

      with subtest("canonical wrappers are built, published, and register their targets"):
          # Stop consumers while publishing so absence cannot race a deployment.
          server.systemctl("stop sower-garden.service")
          server.systemctl("stop sower-garden.service", "testuser")
          builder.wait_for_unit("sower-test-cache.service")
          builder.wait_for_open_port(8080)
          builder.succeed(f"printf %s {shlex.quote(token.strip())} > /run/sower/test_token")
          wrappers = json.loads(builder.succeed(
              "nix eval --impure --json --file /etc/sower/wrapper-jobs.nix"
              " --apply 'jobs: builtins.mapAttrs (_: job: job.outPath) (jobs {})'"
          ))
          assert set(wrappers) == {"nixos/server", "home/testuser"}
          for wrapper in wrappers.values():
              builder.succeed(f"test ! -e {shlex.quote(wrapper)}")
              builder.fail(f"nix-store --check-validity {shlex.quote(wrapper)}")

          builder.succeed(
              "timeout --signal=KILL 900s"
              " sower build --eval-type path --eval-jobs 1 --build-jobs 1"
              " --seed --tag e2e=wrapper"
              " --cache 'file:///srv/sower-cache?secret-key=${cacheSecretKey}&compression=zstd&compression-level=1'"
              " /etc/sower/wrapper-jobs.nix",
              timeout=960,
          )

          manifests = {}
          wrapper_seed_sids = {}
          for attr, wrapper in wrappers.items():
              manifest = json.loads(builder.succeed(f"cat {shlex.quote(wrapper)}/seed.json"))
              manifests[attr] = manifest
              seed = json.loads(server.succeed(api(
                  "GET",
                  f"/seeds/latest?name={manifest['name']}&seed_type={manifest['seed_type']}",
              )))
              wrapper_seed_sids[attr] = seed["sid"]
              assert seed["artifact"] == manifest["artifact"]
              assert seed["artifact"] != wrapper, "registered the wrapper instead of its target"
              tags = {(tag["key"], tag["value"]) for tag in seed["tags"]}
              assert ("e2e", "wrapper") in tags
              assert set(manifest["tags"].items()) <= tags
              for path in (wrapper, manifest["artifact"]):
                  server.succeed(f"test ! -e {shlex.quote(path)}")
                  server.fail(f"nix-store --check-validity {shlex.quote(path)}")

          wrapper_args = " ".join(shlex.quote(path) for path in wrappers.values())
          built_closure = set(builder.succeed(
              f"nix path-info --recursive {wrapper_args}"
          ).splitlines())
          published_closure = set(server.succeed(
              f"nix path-info --store http://builder:8080 --recursive {wrapper_args}",
              timeout=120,
          ).splitlines())
          assert published_closure == built_closure, "cache is missing wrapper closure paths"
          assert {manifest["artifact"] for manifest in manifests.values()} <= published_closure

      with subtest("home-manager garden downloads and activates the manifest target"):
          home_target = manifests["home/testuser"]["artifact"]
          server.succeed(f"test ! -e {shlex.quote(home_target)}")
          server.fail(f"nix-store --check-validity {shlex.quote(home_target)}")
          hm_profile = "/home/testuser/.local/state/nix/profiles/home-manager"
          set_profile(hm_profile, hm_generation, "testuser")
          set_profile(hm_profile, "${pkgs.coreutils}", "testuser")
          set_profile(hm_profile, hm_generation, "testuser")
          assert "${pkgs.coreutils}" in generations(hm_profile).values()
          server.systemctl("start sower-garden.service", "testuser")
          server.wait_for_unit("sower-garden.service", "testuser")
          wait_for_polled_activation(
              wrapper_seed_sids["home/testuser"],
              f"_SYSTEMD_USER_UNIT=sower-garden.service _UID={hm_uid}",
          )
          server.wait_until_succeeds(
              "test \"$(readlink -f /home/testuser/.local/state/home-manager/gcroots/current-home)\""
              f" = {shlex.quote(home_target)}",
              timeout=30,
          )
          server.succeed(
              f"test \"$(cat {shlex.quote(home_target)}/sower-wrapper-e2e)\" = canonical-home-manager"
          )
          server.succeed(f"nix-store --check-validity {shlex.quote(home_target)}")
          server.succeed(f"test ! -e {shlex.quote(wrappers['home/testuser'])}")
          assert_retained(hm_profile, home_target)

      with subtest("nixos garden downloads and activates the manifest target"):
          nixos_target = manifests["nixos/server"]["artifact"]
          server.systemctl("start sower-garden.service")
          server.wait_for_unit("sower-garden.service")
          wait_for_polled_activation(wrapper_seed_sids["nixos/server"], "--unit=sower-garden.service")
          server.wait_until_succeeds(
              f"test \"$(readlink -f /run/current-system)\" = {shlex.quote(nixos_target)}",
              timeout=30,
          )
          server.succeed(f"test \"$(cat {shlex.quote(nixos_target)}/sower-wrapper-e2e)\" = canonical-nixos")
          server.succeed(f"nix-store --check-validity {shlex.quote(nixos_target)}")
          server.succeed(f"test ! -e {shlex.quote(wrappers['nixos/server'])}")
          assert_retained(system_profile, nixos_target, server_profile)
          assert boot_link in generations(system_profile)
          server.succeed(
              f"test \"$(readlink --canonicalize-existing /run/booted-system)\" = {shlex.quote(server_profile)}"
          )

      with subtest("native seed subscriptions stage or install exact profile targets"):
          trigger = "sower garden trigger --config-file /etc/sower/client.json"
          service = "sower-profile-fixture@running.service"
          stopped_service = "sower-profile-fixture@stopped.service"
          reloaded = "/run/sower-profile-fixture-running/reloaded"
          main_pid = f"systemctl show --property=MainPID --value {service}"

          server.succeed("test \"$(stat --format=%U ${profileRoot})\" = sower-garden")
          server.systemctl(f"start {service}")
          server.wait_for_unit(service)
          pid = server.succeed(main_pid).strip()
          # Generate these in the builder so no VM image can contain them.
          fixtures = {}
          for fixture in (
              "package", "devshell", "service", "staged",
              "package-update", "devshell-update", "service-update", "staged-update", "failed",
          ):
              directory = f"/tmp/sower-profile-fixture-{fixture}"
              fixtures[fixture] = builder.succeed(
                  f"mkdir {directory} && printf %s canonical-{fixture} > {directory}/marker"
                  f" && nix-store --add {directory}"
              ).strip()
          fixture_args = " ".join(shlex.quote(path) for path in fixtures.values())
          for path in fixtures.values():
              server.fail(f"nix-store --check-validity {shlex.quote(path)}")
          builder.succeed(
              "nix copy --to 'file:///srv/sower-cache?secret-key=${cacheSecretKey}'"
              f" {fixture_args}"
          )

          def deploy_fixture(name, seed_type, fixture, expected="success"):
              builder.succeed(
                  f"sower seed --name fixture-{name} --type {seed_type} submit"
                  f" --path {shlex.quote(fixtures[fixture])} --tag system=${system}"
              )
              wait_for_deployment(server.succeed(trigger), f"fixture-{name}", seed_type, expected)

          deploy_fixture("staged", "service", "staged")
          server.succeed(f"nix-store --check-validity {shlex.quote(fixtures['staged'])}")
          staged_profile = "${profileRoot}/service/staged-service/profile"
          server.succeed(f"test ! -e {staged_profile} && test ! -L {staged_profile}")
          server.succeed(f"test ! -e {reloaded}")
          server.succeed(f"runuser --user sower-garden -- mkdir --parents {staged_profile.rsplit('/', 1)[0]}")
          set_profile(staged_profile, "${pkgs.coreutils}", "sower-garden")
          set_profile(staged_profile, "${pkgs.bash}", "sower-garden")
          staged_before = generations(staged_profile)
          deploy_fixture("staged", "service", "staged-update")
          assert generations(staged_profile) == staged_before
          server.succeed(
              f"test \"$(readlink --canonicalize-existing {staged_profile})\" = ${pkgs.bash}"
          )
          server.succeed(f"test ! -e {reloaded}")

          for seed_type in ("package", "devshell", "service"):
              deploy_fixture(seed_type, seed_type, seed_type)
              profile = f"${profileRoot}/{seed_type}/installed-{seed_type}/profile"
              assert_retained(profile, fixtures[seed_type])
              set_profile(profile, "${pkgs.coreutils}", "sower-garden")
              before = generations(profile)
              assert len(before) == 2, before
              update = f"{seed_type}-update"
              deploy_fixture(seed_type, seed_type, update)
              assert_retained(profile, fixtures[update])
              if seed_type != "service":
                  server.succeed(f"test ! -e {reloaded}")

          server.succeed(f"test \"$(cat {reloaded})\" = canonical-service-update")
          assert server.succeed(main_pid).strip() == pid, "reload restarted the running unit"
          server.succeed(f"test \"$(systemctl is-active {stopped_service})\" = inactive")
          service_profile = "${profileRoot}/service/installed-service/profile"
          deploy_fixture("service", "service", "failed", expected="failure")
          assert_retained(service_profile, fixtures["failed"], fixtures["service-update"])
          server.succeed(f"test \"$(cat {reloaded})\" = canonical-service-update")

      def assert_lifecycle(machine, unit, user=None):
          ctl = f"systemctl --machine={user}@.host --user" if user else "systemctl"
          if user:
              grep_prefix = (
                  f"su -l {user} -c '"
                  f"journalctl --user --no-pager -u {unit}"
              )
              grep_suffix = "'"
          else:
              grep_prefix = f"journalctl --no-pager -u {unit}"
              grep_suffix = ""

          # systemctl reload sends SIGHUP; Garden.SignalHandler logs receipt
          # and Garden.Socket triggers an in-app self-restart via busctl,
          # which cycles the BEAM. Verify both the signal log and that the
          # MainPID actually changed and the unit ended back up active.
          before = machine.succeed("date -u +%s").strip()
          pid_before = machine.succeed(f"{ctl} show -p MainPID --value {unit}").strip()
          machine.systemctl(f"reload {unit}", user)
          machine.wait_until_succeeds(
              f"{grep_prefix} --since=@{before} --grep=Received.SIGHUP{grep_suffix}",
              timeout=10,
          )
          machine.wait_until_succeeds(
              f"[ \"$({ctl} show -p MainPID --value {unit})\" != \"{pid_before}\" ]"
              f" && [ \"$({ctl} is-active {unit})\" = active ]",
              timeout=20,
          )

          # systemctl restart cycles the unit cleanly.
          machine.systemctl(f"restart {unit}", user)
          machine.wait_for_unit(unit, user)

          # systemctl stop sends SIGTERM; BEAM shuts down before SIGKILL fallback.
          machine.systemctl(f"stop {unit}", user)
          status, _ = machine.systemctl(f"is-active {unit}", user)
          assert status != 0, f"{unit} still active after stop (user={user})"

      with subtest("nixos signal-driven lifecycle (distribution off)"):
          client.wait_for_unit("sower-garden.service")
          assert_lifecycle(client, "sower-garden.service")

      with subtest("home-manager signal-driven lifecycle (distribution off)"):
          start_user_garden("nodist-user")
          assert_lifecycle(server, "sower-garden.service", "nodist-user")

      with subtest("home-manager signal-driven lifecycle (distribution on)"):
          # testuser's garden is still running from prior subtests.
          assert_lifecycle(server, "sower-garden.service", "testuser")

      with subtest("nixos signal-driven lifecycle (distribution on)"):
          # system garden on server has distribution=true; run last because
          # the stop call leaves it inactive.
          assert_lifecycle(server, "sower-garden.service")

    '';
}
