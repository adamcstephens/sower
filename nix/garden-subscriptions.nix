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
in
{
  inherit profiles;
  option = lib.mkOption {
    type = lib.types.either (lib.types.attrsOf json) (lib.types.listOf json);
    default = { };
    description = ''
      Garden subscriptions keyed by name. Package and devshell subscriptions
      require an explicit system equality rule matching ${pkgs.stdenv.hostPlatform.system}.
    '';
    apply =
      subscriptions:
      assert lib.assertMsg (lib.all validProfile (
        profiles subscriptions
      )) "Profile subscriptions need a safe name and the rule ${hostRule}";
      subscriptions;
  };
}
