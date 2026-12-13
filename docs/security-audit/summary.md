# Sower security audit: decisions for operators and maintainers

**Baseline:** `d2cbd30c84da49a06bb903e8d32c344efdfc6348` on `main`, 2026-12-13. Five reviewers inspected repository code, configuration, specifications and test definitions. This is a static assessment of controls, not a penetration test, a dependency advisory scan or a certification of a running installation. Priorities reflect the consequence of an unresolved decision, not confirmed incident severity.

## Main conclusion

The first question for fleet operators is **who can authorize a particular build to run on a particular host?** Sower authenticates gardens, checks organization context, applies deployment policies and restricts privileged local operations. Each control answers a different question. A valid garden credential identifies a garden; a trusted cache signature identifies a source of store contents. Neither alone records an operator's approval to activate a release.

The same distinction matters for offboarding. Garden access tokens last 15 minutes, but the socket authenticates at connection time. Hourly cleanup removes inactive token rows; it does not set a deadline for ending an established session. [PR #29](https://git.junco.dev/adam/sower/pulls/29) removes proactive renewal and is outside this snapshot. That change concerns issuance frequency, not session revocation.

## Decisions to prioritize

| Priority | Decision and owner | Evidence to request before relying on the control |
| --- | --- | --- |
| High | Fleet operators and release maintainers: decide whether cache publication constitutes approval or requires separate promotion. | Trace a revision through recorded checks, artifact identity and target approval to activation. Cover direct, subscription and override modes, including artifacts already in the store. Distinguish the proposed seed trust design from current enforcement. |
| High | Platform operators: establish who can publish and activate. | Verify runner isolation, publication credential scope and disposal, effective activator groups and recovery access. Record actual ingress, TLS and database policy, and compare ordinary and VM-enabled host profiles. |
| High | Organization owners: define who can delegate API permissions and manage gardens. | Document the intended browser roles. Show two-organization tests covering reads, writes and queued effects, including intentional exceptions to repository scoping. |
| High | Identity owners: set deadlines for withdrawing access. | Demonstrate what happens to a current browser session, an API request, a new garden connection and an already connected garden after removal or key replacement. Measure each against its deadline. |
| Medium | Maintainers and operators: agree on routine lifecycle checks. | Record credential rotation and restore exercises, dependency advisory checks, and the intended role of `garden:agent` at channel join. Verify cleanup history independently of cron configuration. |

Start with one representative deployment and one offboarding exercise. Record which decisions the server, host and operator each make, and which evidence is still missing. Before enforcing new trust roots or tighter host restrictions, verify an upgrade and rollback with existing gardens so a policy change cannot cut off recovery.

## Supporting reviews

- [Threat model and trust boundaries](threat-model.md) — assets, independent authorities and recovery paths.
- [Authentication and credential lifecycle](authentication.md) — browser, API, garden and forge credentials.
- [Authorization and tenant isolation](authorization.md) — organization scoping, permission delegation and channel membership.
- [Deployment integrity and supply chain](deployment.md) — build publication, artifact selection and activation.
- [Host hardening and infrastructure](infrastructure.md) — service isolation, privileged operations, secrets and dependencies.
