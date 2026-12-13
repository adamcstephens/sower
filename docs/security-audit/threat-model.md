# Threat model and trust boundaries

**Decision:** Treat the server as an authority over deployment metadata, not just a message relay. An authenticated garden connection identifies the peer; it does not establish who built an artifact or whether the operator approved it. The baseline is `d2cbd30c`; PR #29 is not included. This is a static assessment of intended controls, not a production attestation.

## Assets and authority

Operators need to preserve three things: the integrity of the configuration activated on each host; separation of one organization's seeds, credentials and deployment records from another's; and a working upgrade or recovery path. Seed publishers supply metadata, cache operators supply closures, the server selects and dispatches work, and the garden resolves the requested action. These are distinct authorities even if one operator runs them all.

## Observed boundaries

| Crossing | Control and limit |
| --- | --- |
| Browser or API client → server → PostgreSQL | `apps/sower/lib/sower_web/router.ex` separates authenticated LiveViews from token-authenticated `/api/v1` routes. `Sower.Authorization.Permissions.can/1` in `apps/sower/lib/sower/authorization/permissions.ex` maps token roles to organization-scoped permissions. `Sower.Repo.prepare_query/3` in `apps/sower/lib/sower/repo.ex` requires organization context on ordinary queries, with explicit exceptions. These are application controls, not evidence of database-enforced isolation. |
| External services ↔ server | `SowerWeb.Plugs.Webhook` in `apps/sower/lib/sower_web/plugs/webhook.ex` checks the raw Forgejo payload against the repository's HMAC before decoding it. That authenticates an event, not a build. `Sower.Storage.presign_upload/2` in `apps/sower/lib/sower/storage.ex` grants a time-limited PUT for a specific object; its scope is narrower than the server's underlying storage credentials. |
| Garden ↔ server | `connect/3` in `apps/sower/lib/sower_web/garden_socket.ex` validates a Boruta token and derives garden and organization identity from the registered client. `authorize_private_join/3` in `apps/sower/lib/sower_web/garden_channel.ex` binds the private topic to that garden. `apps/sower/test/sower_web/channels/garden_channel_test.exs` contains acceptance and rejection cases for socket credentials; these assertions were inspected, not run. |
| Deployment metadata → Nix store → action | In `apps/garden/lib/garden/deployer.ex`, `realize_seed/2` invokes the local Nix store; `plan_deployment/4` checks native subscription profiles against local selectors and policy. `resolve_action/3` separately handles direct actions and server-authorized overrides for supported seed types. Do not generalize profile checks to every mode. On the CLI download path, `run` in `src/commands/seed/download.rs` fetches both the artifact reference and cache list from the server; `realize` in `src/commands/seed/ops.rs` passes cache keys to Nix. Signature acceptance there is not independent publisher approval. |
| Local operator or garden → privileged host | The garden admin socket checks OS peer credentials (`Garden.AdminSocket.authorized?/2`, `apps/garden/lib/garden/admin_socket.ex`). The separate activator socket has root ownership, a configured group and mode `0660` (`nix/nixos/activator.nix`); `handle_request` in `src/commands/activator/handler.rs` validates and dispatches operations. SSH/sudo recovery in `src/commands/deploy/sudo.rs` deliberately uses the target's sudo authority rather than either socket. |
| Builder guest → host | `VMManager` in `apps/vm_manager/lib/vm_manager.ex` distinguishes guest commands from host lifecycle operations. `services.sower.activator.network` in `nix/nixos/activator.nix` defines optional privileged networking with authorized garden units and protected destinations. These interfaces do not establish that every build runs inside a configured VM. |

## Priorities and assurance limits

1. **First: record who may authorize a closure for each fleet.** If independent publisher approval is required, treat operator-owned trust roots and final privileged verification in `docs/spec-seed-trust.md` as design goals, not delivered controls. Plan key rotation and a recoverable transition before enforcing them; a trust change can strand otherwise healthy gardens.
2. **Next: record effective authority per installation.** Identify who owns garden registration, deployment overrides, activator groups, cache keys and SSH/sudo recovery. Review each grant against its intended host or organization. These grants govern different decisions; removing one does not revoke the others.

The model assumes operators control host policy and trusted credentials. Effective TLS, service identities, database and bucket permissions, hypervisor isolation and recovery readiness depend on deployment configuration. No live configuration, secrets, workloads or external services were examined.
