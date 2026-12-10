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
      && builtins.attrNames sub.retention == [ "keep_generations" ]
      && builtins.isInt sub.retention.keep_generations
      && sub.retention.keep_generations > 0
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
      Garden-managed subscriptions may set retention.keep_generations to a positive
      integer to prune older generations after successful activation. Omission
      disables pruning for that subscription. Protected generations may exceed the
      limit; this does not run garbage collection. Explicit limits on the same NixOS
      or Home Manager profile must agree. Home Manager subscriptions without a
      username rule can overlap any Home Manager profile.
    '';
    apply =
      subscriptions:
      assert lib.assertMsg (lib.all validProfile (
        profiles subscriptions
      )) "Profile subscriptions need a safe name and the rule ${hostRule}";
      assert lib.assertMsg (lib.all validRestarts (
        normalize subscriptions
      )) "Only service subscriptions may set restart_units, a list of literal systemd unit names";
      assert lib.assertMsg (lib.all validRetention (
        normalize subscriptions
      )) "retention.keep_generations must be a positive integer on a Garden-managed subscription";
      subscriptions;
  };
}
