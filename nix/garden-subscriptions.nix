{ lib, pkgs }:
let
  json = (pkgs.formats.json { }).type;
  normalize =
    subscriptions:
    if builtins.isList subscriptions then
      subscriptions
    else
      lib.mapAttrsToList (name: sub: sub // { inherit name; }) subscriptions;
  profiles =
    subscriptions:
    lib.filter (
      sub:
      builtins.elem (sub.seed_type or null) [
        "package"
        "devshell"
        "service"
      ]
    ) (normalize subscriptions);
  system = pkgs.stdenv.hostPlatform.system;
  hostRule = "system=${system}";
  localSystem =
    rule:
    rule == hostRule
    || (
      builtins.isAttrs rule
      && rule.key or null == "system"
      && rule.op or null == "eq"
      && rule.value or null == system
    );
  validProfile =
    sub:
    builtins.match "[A-Za-z0-9][A-Za-z0-9_.@+-]*" sub.name != null
    && lib.any localSystem (sub.rules or [ ]);
  literalUnit =
    unit:
    builtins.isString unit && builtins.match "[A-Za-z0-9_:][A-Za-z0-9_.:@-]*\\.[A-Za-z]+" unit != null;
  validRestarts =
    sub:
    !(sub ? restart_units)
    || (
      sub.seed_type or null == "service"
      && builtins.isList sub.restart_units
      && lib.all literalUnit sub.restart_units
    );
  validRetention =
    sub:
    !(sub ? retention)
    || (
      builtins.elem (sub.seed_type or null) [
        "nixos"
        "home-manager"
        "package"
        "devshell"
        "service"
      ]
      && builtins.isAttrs sub.retention
      && lib.all (
        key:
        builtins.elem key [
          "keep_generations"
          "schedule"
        ]
      ) (builtins.attrNames sub.retention)
      && builtins.isInt (sub.retention.keep_generations or null)
      && sub.retention.keep_generations > 0
      && (
        !(sub.retention ? schedule)
        || (
          builtins.isString sub.retention.schedule
          &&
            builtins.match "[[:space:]]*[^[:space:]@][^[:space:]]*([[:space:]]+[^[:space:]]+){4}[[:space:]]*" sub.retention.schedule
            != null
        )
      )
    );
in
{
  inherit profiles;
  option = lib.mkOption {
    type = lib.types.either (lib.types.attrsOf json) (lib.types.listOf json);
    default = { };
    description = ''
      Garden subscriptions keyed by name. Package, devshell and service subscriptions
      require an explicit system equality rule matching ${pkgs.stdenv.hostPlatform.system}.
      Service subscriptions may set restart_units to exact names of existing local
      systemd units to try-reload-or-restart after installation.
      NixOS, Home Manager, package, devshell and service subscriptions may set
      retention.keep_generations to a positive integer and retention.schedule to
      a five-field cron expression (default: 0 0 * * *). Retention is local and
      opt-in; explicit limits for the same profile must agree and schedules are
      combined. System garden Home Manager subscriptions with retention require
      an explicit username equality rule.
    '';
    apply =
      subscriptions:
      assert lib.assertMsg (lib.all validProfile (
        profiles subscriptions
      )) "Profile subscriptions need a safe name and the rule ${hostRule}";
      assert lib.assertMsg (lib.all validRestarts (
        normalize subscriptions
      )) "Only service subscriptions may set restart_units, a list of literal systemd unit names";
      assert lib.assertMsg (lib.all validRetention (normalize subscriptions))
        "Retention is supported only on NixOS, Home Manager, package, devshell and service subscriptions and requires a positive integer keep_generations and an optional five-field schedule";
      subscriptions;
  };
}
