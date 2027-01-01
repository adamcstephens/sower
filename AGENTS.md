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
- For Tidewave `project_eval`, point your MCP client at `$(nix develop --command just dev-url)/tidewave/mcp`.

## Workspace setup

Run `nix develop --command just start-background`, then `nix develop --command just dev-seed`.
The first command prints the login URL; `nix develop --command just dev-url` prints the base URL.

Inside `nix develop`:

```sh
agent-browser open "$(just dev-url)/dev/login"
agent-browser find role button click --name 'Sign in as dev@localhost'
agent-browser wait --fn 'location.pathname === "/"'
agent-browser open "$(just dev-url)/gardens"
agent-browser screenshot /tmp/sower-gardens.png
```

Demo detail paths: `/gardens/grdn_demo_harbor-edge`, `/seeds/seed_demo_edge-gateway`, `/deployments/dply_demo_harbor-edge`.

In an isolated container without a Chromium sandbox, set `AGENT_BROWSER_ARGS=--no-sandbox` for the browser commands.
Stop with `agent-browser close` and `process-compose down` in the same shell.
