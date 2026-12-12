//! Hand-written serde for the garden admin socket protocol.
//!
//! Mirrors `SowerClient.Admin` (sow-201): newline-delimited compact JSON,
//! **adjacently tagged** — the request envelope is `{v, id, kind, payload}`
//! where `kind` selects the command and `payload` carries its fields (omitted
//! for the field-less `reload`/`status`). The garden replies with `ok`/`error`
//! frames then a terminal `complete` frame carrying the exit code.
//!
//! These types are CLI<->garden only and intentionally do not flow through
//! `openapi.json`; see the `SowerClient.Admin` moduledoc.

use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};

/// Protocol version stamped on every request envelope.
pub const PROTOCOL_VERSION: u32 = 1;

/// Maximum length of a single newline-delimited line, mirroring the garden's
/// `@max_line_bytes`. Requests over this are refused before sending and reply
/// frames over this abort the read.
pub const MAX_LINE_BYTES: usize = 65_536;

const KIND_DEPLOY: &str = "deploy";
const KIND_RELOAD: &str = "reload";
const KIND_REREGISTER: &str = "reregister";
const KIND_STATUS: &str = "status";

/// Request envelope sent CLI -> garden.
#[derive(Debug, Serialize)]
struct Envelope<'a, P: Serialize> {
    v: u32,
    id: &'a str,
    kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    payload: Option<P>,
}

/// `deploy` payload. Without a scope, the garden deploys pending seeds.
#[derive(Debug, Serialize)]
struct DeployPayload<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    seed_type: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    sid: Option<&'a str>,
    force: bool,
    wait: bool,
    timeout: u32,
}

/// Encode a `deploy` request to a single JSON line.
pub fn deploy_request(
    id: &str,
    seed_type: Option<&str>,
    sid: Option<&str>,
    force: bool,
    wait: bool,
    timeout: u32,
) -> Result<String> {
    encode(&Envelope {
        v: PROTOCOL_VERSION,
        id,
        kind: KIND_DEPLOY,
        payload: Some(DeployPayload {
            seed_type,
            sid,
            force,
            wait,
            timeout,
        }),
    })
}

/// Encode a `reload` request to a single JSON line.
pub fn reload_request(id: &str) -> Result<String> {
    encode(&Envelope::<()> {
        v: PROTOCOL_VERSION,
        id,
        kind: KIND_RELOAD,
        payload: None,
    })
}

/// Encode a `reregister` request to a single JSON line.
pub fn reregister_request(id: &str) -> Result<String> {
    encode(&Envelope::<()> {
        v: PROTOCOL_VERSION,
        id,
        kind: KIND_REREGISTER,
        payload: None,
    })
}

/// Encode a `status` request to a single JSON line.
pub fn status_request(id: &str) -> Result<String> {
    encode(&Envelope::<()> {
        v: PROTOCOL_VERSION,
        id,
        kind: KIND_STATUS,
        payload: None,
    })
}

fn encode<P: Serialize>(envelope: &Envelope<P>) -> Result<String> {
    let line = serde_json::to_string(envelope).map_err(anyhow::Error::from)?;
    if line.len() > MAX_LINE_BYTES {
        bail!("request exceeds {MAX_LINE_BYTES} byte limit");
    }
    Ok(line)
}

/// A reply frame received garden -> CLI. The `v`/`id` envelope fields are
/// ignored (serde drops unknown fields); only `kind` and its data matter.
#[derive(Debug, Deserialize)]
pub struct Reply {
    pub kind: ReplyKind,
    #[serde(default)]
    pub data: Option<String>,
    #[serde(default)]
    pub exit_code: Option<i32>,
    #[serde(default)]
    pub status: Option<StatusReport>,
    pub progress: Option<Progress>,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum Progress {
    Checking {
        request_id: String,
    },
    Queued {
        deployment_id: String,
        seeds: Vec<ProgressSeed>,
    },
    Started {
        sid: String,
    },
    Succeeded {
        sid: String,
    },
    Failed {
        sid: String,
        reason: String,
    },
    Current,
}

#[derive(Debug, Deserialize)]
pub struct ProgressSeed {
    pub sid: String,
    pub name: String,
    pub seed_type: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ReplyKind {
    Ok,
    Error,
    Complete,
}

/// A seed awaiting deployment, with its web page for status output.
#[derive(Debug, Deserialize)]
pub struct PendingDeployment {
    pub seed_sid: String,
    pub seed_url: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub seed_type: Option<String>,
    #[serde(default)]
    pub updated_at: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct RunningDeployment {
    pub deployment_sid: String,
    pub deployment_url: String,
    #[serde(default)]
    pub seeds: Vec<PendingDeployment>,
}

/// Garden status returned on the ok frame of a `status` request.
#[derive(Debug, Deserialize)]
pub struct StatusReport {
    pub version: String,
    #[serde(default)]
    pub active_deployments: Vec<String>,
    #[serde(default)]
    pub running_deployments: Option<Vec<RunningDeployment>>,
    /// Missing or null means pending deployments could not be determined.
    #[serde(default)]
    pub pending_deployments: Option<Vec<PendingDeployment>>,
    /// Set when the server rejected this garden's credentials and it is waiting
    /// on an operator to re-register it.
    #[serde(default)]
    pub credentials_rejected_at: Option<String>,
}

/// Parse a single newline-stripped JSON line into a reply frame.
pub fn parse_reply(line: &str) -> Result<Reply> {
    serde_json::from_str(line).map_err(anyhow::Error::from)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn value(line: &str) -> Value {
        serde_json::from_str(line).unwrap()
    }

    #[test]
    fn deploy_by_type_omits_sid() {
        let line = deploy_request("7", Some("nixos"), None, false, true, 30).unwrap();
        assert_eq!(
            value(&line),
            json!({"v": 1, "id": "7", "kind": "deploy",
                   "payload": {"seed_type": "nixos", "force": false, "wait": true, "timeout": 30}})
        );
    }

    #[test]
    fn deploy_by_sid_omits_seed_type_and_carries_force() {
        let line = deploy_request("7", None, Some("abc"), true, false, 30).unwrap();
        assert_eq!(
            value(&line),
            json!({"v": 1, "id": "7", "kind": "deploy",
                   "payload": {"sid": "abc", "force": true, "wait": false, "timeout": 30}})
        );
    }

    #[test]
    fn deploy_carries_scope_force_and_custom_timeout() {
        let line = deploy_request("7", Some("nixos"), Some("abc"), true, true, 75).unwrap();
        assert_eq!(
            value(&line),
            json!({"v": 1, "id": "7", "kind": "deploy",
                   "payload": {"seed_type": "nixos", "sid": "abc", "force": true, "wait": true, "timeout": 75}})
        );
    }

    #[test]
    fn reload_has_no_payload() {
        let line = reload_request("7").unwrap();
        assert_eq!(value(&line), json!({"v": 1, "id": "7", "kind": "reload"}));
    }

    #[test]
    fn status_has_no_payload() {
        let line = status_request("7").unwrap();
        assert_eq!(value(&line), json!({"v": 1, "id": "7", "kind": "status"}));
    }

    #[test]
    fn parse_ok_data_frame() {
        let reply = parse_reply(r#"{"v":1,"id":"7","kind":"ok","data":"enqueued"}"#).unwrap();
        assert_eq!(reply.kind, ReplyKind::Ok);
        assert_eq!(reply.data.as_deref(), Some("enqueued"));
        assert!(reply.status.is_none());
    }

    #[test]
    fn parse_status_frame() {
        let reply = parse_reply(
            r#"{"v":1,"id":"7","kind":"ok","status":{"version":"1.2.3","active_deployments":["a","b"]}}"#,
        )
        .unwrap();
        let status = reply.status.unwrap();
        assert_eq!(status.version, "1.2.3");
        assert_eq!(status.active_deployments, vec!["a", "b"]);
    }

    #[test]
    fn parse_pending_metadata_and_legacy_rows() {
        let reply = parse_reply(
            r#"{"kind":"ok","status":{"version":"1.2.3","pending_deployments":[{"seed_sid":"old","seed_url":"https://sower.example/seeds/old"},{"seed_sid":"new","seed_url":"https://sower.example/seeds/new","name":"新しい seed","seed_type":"nixos","updated_at":"2026-11-14T19:00:00Z"}]}}"#,
        )
        .unwrap();
        let pending = reply.status.unwrap().pending_deployments.unwrap();
        assert!(pending[0].name.is_none());
        assert!(pending[0].seed_type.is_none());
        assert!(pending[0].updated_at.is_none());
        assert_eq!(pending[1].name.as_deref(), Some("新しい seed"));
        assert_eq!(pending[1].seed_type.as_deref(), Some("nixos"));
        assert_eq!(
            pending[1].updated_at.as_deref(),
            Some("2026-11-14T19:00:00Z")
        );
    }

    #[test]
    fn parse_complete_frame_carries_exit_code() {
        let reply = parse_reply(r#"{"v":1,"id":"7","kind":"complete","exit_code":1}"#).unwrap();
        assert_eq!(reply.kind, ReplyKind::Complete);
        assert_eq!(reply.exit_code, Some(1));
    }

    #[test]
    fn parse_error_frame() {
        let reply = parse_reply(r#"{"id":"7","kind":"error","data":"boom"}"#).unwrap();
        assert_eq!(reply.kind, ReplyKind::Error);
        assert_eq!(reply.data.as_deref(), Some("boom"));
    }
}
