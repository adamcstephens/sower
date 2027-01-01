- Updating of documentation should only follow existing patterns. New content MUST NOT be added to the readme without permission.
- SowerClient schemas MUST be added to `sower_client.ex`
- Minor releases SHOULD NOT break deployments or strand gardens such that they cannot apply an upgrade.
- Ensure backwards compatibility or migration paths for changes that affect contracts between components (e.g. garden/server), but otherwise assume breaking changes are ok. The garden admin socket to rust CLI are excluded from backwards compatbility, as they are shipped together on a system and assumed compatible.

## Definition of done
- formatting done, `just format`
- tests pass, `just check-elixir`, `just check-rust`, or `just check-e2e`
- relevant nix package is built. e.g. `.#garden` for the garden, `.#sower` for the cli.

## Testing

- Test nix end to end with `just check-e2e`
- You can access a running dev server live over tidewave project_eval, allowing for introspection of a live environment.

## Workspace setup

After creating a workspace, run: `mix deps.get && mix compile`
